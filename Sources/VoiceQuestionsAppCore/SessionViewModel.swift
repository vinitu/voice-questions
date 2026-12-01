import AppKit
import AVFoundation
import Foundation
import VoiceQuestionsCore

// Arrow/Space/Enter/Esc interview state machine:
//   Up/Down select a question or the submit row; Space starts/stops capture on a
//   question (a recognised answer is accepted on its own and the next row is
//   selected) and sends the batch from the submit row; any printable key starts
//   typing the answer, Enter accepts it and moves on (Control+Return is a line
//   break); Esc cancels a question that has no decision yet, or gives back the
//   answer that was being edited. A click on an offered choice accepts it.
// Capture remains bound to its question while navigation is busy-blocked.

/// Interview phases mirroring the mockup:
/// ready → starting → recording → transcribing → answer → confirm → sending
/// (→ closed). A silent attempt returns to `ready` (retry hint).
package enum InterviewStage: String, Equatable {
    case ready
    case starting
    case recording
    case transcribing
    case answer              // nonempty draft on the current question
    case confirm             // submit row selected; Space sends, unanswered questions included
    case sending
    case emptyAfterAttempt   // silent capture: «Записать заново»
    case editing             // overlays the verb with Esc «Закончить правку»
}

/// Keeps the app lock transactional with the first session-record update.
/// Callers can safely retry attachment if persistence fails.
package func withSessionAppLock<T>(
    store: SessionStore, sessionID: UUID, operation: () throws -> T
) throws -> T {
    let lock = store.appLock(sessionID)
    try lock.acquire()
    do {
        return try operation()
    } catch {
        lock.releaseIfMine()
        throw error
    }
}

@MainActor
package final class SessionViewModel: ObservableObject {
    /// Inline failure for the hint line; no transcript text is ever stored.
    @Published package var failureHint: String = ""
    package enum InterviewPhase: Equatable {
        case loading
        case interviewing
        case finished(ResultStatus)
        case failed(String)
    }
    @Published package private(set) var phase: InterviewPhase = .loading
    /// Speech capture for this session; created in prepare before first use.
    @Published package var speech: (any SpeechCapturing)?
    /// The visible stage rendered by the hint line.
    @Published package var stage: InterviewStage = .ready
    /// Whether the user deliberately entered text editing.
    @Published package var isEditing = false
    /// Per-question accepted/edited texts (draft store mirrors both).
    @Published var texts: [String: String] = [:]
    /// accepted | draft | unanswered progress per question.
    @Published package var progress: [String: QuestionProgress] = [:]
    /// The offered choice an answered question was taken from, if any.
    @Published package var choiceIDs: [String: String] = [:]
    @Published package var activeIndex = 0
    @Published package private(set) var isSubmissionSelected = false

    package private(set) var sessionID: UUID?
    private(set) var input: SessionInput?
    private(set) var outputPath: String?
    private var player: AVAudioPlayer?
    private var closedWithoutSubmission = false
    private var activeAttemptQuestionID: String?
    private var speechFailureQuestionID: String?
    /// Set while a recording started on a question that already had a decision: its
    /// transcript may replace that answer. Without it a late transcript never does.
    private var rerecordingQuestionID: String?
    /// The accepted answer of a decided question while it is being edited, so Esc can
    /// give it back.
    private var editSnapshot: (questionID: String, text: String, choiceID: String?,
                               progress: QuestionProgress)?

    let store: SessionStore
    package let keyboard: any KeyboardRouting
    private let makeSpeech: (SessionStore, UUID) -> any SpeechCapturing
    private let terminate: () -> Void
    private let resignFocus: () -> Void

    private var committing = false

    package init(
        store: SessionStore = SessionStore(),
        keyboard: any KeyboardRouting = KeyboardRouter(),
        makeSpeech: ((SessionStore, UUID) -> any SpeechCapturing)? = nil,
        terminate: @escaping () -> Void = { NSApp.terminate(nil) },
        resignFocus: @escaping () -> Void = { NSApp.keyWindow?.makeFirstResponder(nil) }
    ) {
        self.store = store
        self.keyboard = keyboard
        self.makeSpeech = makeSpeech ?? { SpeechCaptureController(store: $0, sessionID: $1) }
        self.terminate = terminate
        self.resignFocus = resignFocus
    }

    // MARK: loading

    package func prepare(sessionID id: UUID) {
        speechDebugLog.line("prepare: start")
        do {
            let record = try store.loadRecord(id)
            speechDebugLog.line("prepare: record loaded, state=\(record.state)")
            if record.state == .complete {
                // A committed session has nothing left to interview.
                terminate()
                return
            }
            if let holder = store.appLock(id).liveHolder() {
                phaseFailed("Сессия открыта в другом процессе (pid \(holder)).")
                return
            }

            input = try store.loadInput(id)
            outputPath = record.outputPath

            let draft = try store.loadDraft(id)
            for question in input!.questions {
                let entry = draft.entries[question.id]
                texts[question.id] = entry?.text ?? ""
                let mapped: QuestionProgress
                switch entry?.state {
                case .answered: mapped = .answered
                case .draft: mapped = .draft
                case .skipped: mapped = .skipped
                default: mapped = .unanswered
                }
                progress[question.id] = mapped
                if mapped == .answered, let stored = entry?.choiceID,
                   question.choices?.contains(where: { $0.id == stored }) == true {
                    choiceIDs[question.id] = stored
                }
            }

            let controller = makeSpeech(store, id)
            // The interview has no device picker. Always use the current
            // macOS default instead of restoring an unavailable old choice.
            controller.persistedDeviceUID = nil
            controller.refreshDevices()
            controller.onTranscript = { [weak self] questionID, rawText, _ in
                self?.applyTranscript(questionID: questionID, rawText: rawText)
            }
            controller.onStateChange = { [weak self] _ in
                self?.refreshStage()
            }
            speech = controller

            // The interview window holds the session until it is committed:
            // take the lock and reflect it in the stored state.
            try withSessionAppLock(store: store, sessionID: id) {
                var opened = record
                opened.state = .drafting
                try store.updateRecord(opened)
            }

            activeIndex = firstRemainingIndex()
            isSubmissionSelected = false
            sessionID = id

            keyboard.onSpace = { [weak self] in self?.handleSpace() }
            keyboard.onUp = { [weak self] in self?.moveUp() }
            keyboard.onDown = { [weak self] in self?.moveDown() }
            keyboard.onEnter = { [weak self] in self?.handleReturn() }
            keyboard.onEscape = { [weak self] in self?.escapeInEditor() }
            keyboard.onStartTyping = { [weak self] in self?.beginTyping() ?? false }
            keyboard.onCancel = { [weak self] in self?.cancelCurrent() }
            speechDebugLog.line("prepare: installing keyboard")
            keyboard.install()

            selectInitialQuestion()
        } catch let error as SessionError {
            store.appLock(id).releaseIfMine()
            phaseFailed(String(describing: error))
        } catch {
            store.appLock(id).releaseIfMine()
            phaseFailed(String(describing: error))
        }
    }

    private func selectInitialQuestion() {
        // Question 1 shows first unless an older draft sits further ahead.
        activeIndex = firstRemainingIndex()
        isSubmissionSelected = false
        phase = .interviewing
        refreshStage()
    }

    /// The mic-visible flag and the footer hint fields (published for the view).
    @Published package var statusText: String = ""
    @Published package var spaceVerb: String = ""
    @Published package var enterVerb: String = ""
    @Published package var cancelVerb: String = ""

    // MARK: view helpers

    package var questions: [Question] { input?.questions ?? [] }
    package var currentQuestion: Question? {
        guard !isSubmissionSelected, questions.indices.contains(activeIndex) else { return nil }
        return questions[activeIndex]
    }
    var totalCount: Int { questions.count }
    var acceptedCount: Int {
        progress.values.filter { $0 == .answered || $0 == .skipped }.count
    }
    package var allAccepted: Bool { !questions.isEmpty && acceptedCount == questions.count }
    /// Questions without an answer or a cancellation; they are sent as unanswered.
    package var unansweredQuestions: [Question] {
        questions.filter {
            let state = progress[$0.id] ?? .unanswered
            return state != .answered && state != .skipped
        }
    }

    package var currentTranscript: String {
        guard let question = currentQuestion else { return "" }
        return texts[question.id] ?? ""
    }

    private func phaseFailed(_ message: String) {
        failureHint = message
        phase = .failed(message)
    }

    /// Recomputes the visible stage and key hints from selection and live state.
    package func refreshStage() {
        guard phase == .interviewing else { return }
        if isEditing {
            stage = .editing
            statusText = failureHint
            spaceVerb = ""
            let hasText = !currentTranscript
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            enterVerb = hasText
                ? InterviewText.acceptVerbOrLastVerb(activeIndex: activeIndex, count: questions.count)
                : ""
            cancelVerb = editSnapshot != nil ? InterviewText.restoreVerb : InterviewText.cancelVerb
            return
        }
        if committing {
            stage = .sending
            statusText = InterviewText.sendingStatus
            spaceVerb = ""
            enterVerb = ""
            cancelVerb = ""
            return
        }
        if isSubmissionSelected {
            stage = .confirm
            // The pane's title already says "all ready" or how many are unanswered;
            // the hint line only carries an error such as a failed send.
            statusText = failureHint
            spaceVerb = InterviewText.submitVerb
            enterVerb = ""
            cancelVerb = ""
            return
        }

        enterVerb = ""
        let decidedNow = currentQuestion.flatMap { progress[$0.id] }
            .map { $0 == .answered || $0 == .skipped } ?? false
        let captureBusy = speech?.phase.isBusy ?? false
        cancelVerb = decidedNow
            ? (captureBusy ? InterviewText.cancelRecordingVerb : "")
            : InterviewText.cancelVerb
        if let speech {
            switch speech.phase {
            case .starting:
                stage = .starting
                statusText = InterviewText.startingStatus
                spaceVerb = InterviewText.stopVerb
                return
            case .recording:
                stage = .recording
                statusText = ""
                spaceVerb = InterviewText.stopVerb
                return
            case .transcribing:
                stage = .transcribing
                statusText = InterviewText.transcribingStatus
                spaceVerb = ""
                return
            case .failed(let reason):
                if speechFailureQuestionID == nil {
                    speechFailureQuestionID = activeAttemptQuestionID
                }
                let failedCurrentQuestion = speechFailureQuestionID == currentQuestion?.id
                let hasDraft = !currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard failedCurrentQuestion && (!hasDraft || decidedNow) else {
                    if failureHint == reason { failureHint = "" }
                    break
                }
                failureHint = reason
                stage = .emptyAfterAttempt
                statusText = reason
                spaceVerb = reason.hasPrefix("Речь не распознана")
                    ? InterviewText.retryVerb : InterviewText.startingVerb
                return
            case .done, .idle: break
            }
        }

        let draft = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentProgress = currentQuestion.flatMap { progress[$0.id] } ?? .unanswered
        let decided = currentProgress == .answered || currentProgress == .skipped
        if !draft.isEmpty {
            stage = .answer
            statusText = decided
                ? (currentProgress == .skipped ? InterviewText.skippedStatus : InterviewText.acceptedStatus)
                : failureHint
            spaceVerb = InterviewText.retryVerb
            enterVerb = decided ? ""
                : InterviewText.acceptVerbOrLastVerb(activeIndex: activeIndex, count: questions.count)
        } else {
            stage = .ready
            statusText = decided
                ? (currentProgress == .skipped ? InterviewText.skippedStatus : InterviewText.acceptedStatus)
                : failureHint
            spaceVerb = InterviewText.startingVerb
        }
    }

    private func firstRemainingIndex() -> Int {
        for (index, question) in questions.enumerated() {
            let state = progress[question.id] ?? .unanswered
            if state == .unanswered || state == .draft {
                return index
            }
        }
        return 0
    }

    // MARK: selection and keyboard actions

    package func moveUp() { moveSelection(by: -1) }
    package func moveDown() { moveSelection(by: 1) }

    private func moveSelection(by delta: Int) {
        guard !closedWithoutSubmission, phase == .interviewing,
              !isEditing, !committing, !(speech?.phase.isBusy ?? false),
              !questions.isEmpty else { return }
        let currentRow = isSubmissionSelected ? questions.count : activeIndex
        let nextRow = max(0, min(questions.count, currentRow + delta))
        isSubmissionSelected = nextRow == questions.count
        activeIndex = isSubmissionSelected ? questions.count - 1 : nextRow
        failureHint = ""
        refreshStage()
    }

    /// Space controls microphone capture on a question, also on one that already has an
    /// answer (the new text replaces it), and sends the batch from the submit row.
    /// Enter accepts typed or edited text and never submits.
    package func handleSpace() {
        guard !closedWithoutSubmission, phase == .interviewing, !isEditing else { return }
        if isSubmissionSelected {
            commitAll()
            return
        }
        guard let speech else { return }

        switch speech.phase {
        case .starting:
            speech.requestStopForCurrentAttempt()
            return
        case .recording:
            speech.stopRecording()
            return
        case .transcribing:
            return
        case .idle, .done, .failed:
            break
        }

        guard !committing, let question = currentQuestion,
              let currentProgress = progress[question.id] else { return }
        failureHint = ""
        statusText = ""
        activeAttemptQuestionID = question.id
        rerecordingQuestionID = (currentProgress == .answered || currentProgress == .skipped)
            ? question.id : nil
        speechFailureQuestionID = nil
        speech.startRecording(questionID: question.id)
        refreshStage()
    }

    /// Enter accepts the typed or edited text and selects the next row. While the
    /// answer editor is focused it accepts what is being typed. It does nothing on the
    /// submit row: the batch is sent with Space.
    package func handleReturn() {
        guard !closedWithoutSubmission, phase == .interviewing,
              !committing, !isSubmissionSelected else { return }
        if isEditing {
            acceptTyped()
        } else if acceptCurrent() {
            advanceAfterDecision()
        }
    }

    /// A transcript arrived for the current recording. A recognised answer is accepted
    /// on its own and the next row is selected; a silent capture changes nothing on a
    /// question that already has an answer. A late transcript never replaces a decision
    /// unless a deliberate re-recording is running for that question.
    private func applyTranscript(questionID: String, rawText: String) {
        let cleaned = TranscriptCleaner.clean(rawText)
        let state = progress[questionID]
        let decided = state == .answered || state == .skipped
        guard !closedWithoutSubmission,
              questions.contains(where: { $0.id == questionID }),
              !decided || rerecordingQuestionID == questionID else { return }
        activeAttemptQuestionID = questionID
        if cleaned.isEmpty {
            rerecordingQuestionID = nil
            if !decided {
                texts[questionID] = cleaned
                choiceIDs[questionID] = nil
                progress[questionID] = .unanswered
                autosave()
            }
            refreshStage()
            return
        }
        rerecordingQuestionID = nil
        texts[questionID] = cleaned
        choiceIDs[questionID] = nil
        progress[questionID] = .answered
        failureHint = ""
        speechFailureQuestionID = nil
        guard autosave() else {
            // The text stays as an unaccepted draft: Enter retries the acceptance.
            progress[questionID] = .draft
            refreshStage()
            return
        }
        if currentQuestion?.id == questionID && !isSubmissionSelected {
            advanceAfterDecision()
        } else {
            refreshStage()
        }
    }

    /// Enter on a question accepts its nonempty draft without changing the
    /// user's selection. Up/Down explicitly choose the next question or submit.
    @discardableResult
    package func acceptCurrent() -> Bool {
        guard let question = currentQuestion,
              let currentProgress = progress[question.id],
              currentProgress == .draft || currentProgress == .unanswered,
              let text = texts[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return false }
        texts[question.id] = text
        progress[question.id] = .answered
        guard autosave() else {
            progress[question.id] = currentProgress
            refreshStage()
            return false
        }
        failureHint = ""
        refreshStage()
        return true
    }

    // MARK: choices and cancelling

    /// Clicking an offered choice takes its label as the accepted answer and moves
    /// on to the next question. It also ends any capture or editing in progress.
    package func selectChoice(_ choiceID: String) {
        guard !closedWithoutSubmission, phase == .interviewing, !committing,
              !isSubmissionSelected, let question = currentQuestion,
              let choice = question.choices?.first(where: { $0.id == choiceID })
        else { return }
        let previousProgress = progress[question.id] ?? .unanswered
        let previousText = texts[question.id]
        let previousChoice = choiceIDs[question.id]
        stopCaptureForDecision()
        isEditing = false
        resignFocus()
        texts[question.id] = choice.label
        choiceIDs[question.id] = choice.id
        progress[question.id] = .answered
        guard autosave() else {
            texts[question.id] = previousText
            choiceIDs[question.id] = previousChoice
            progress[question.id] = previousProgress
            refreshStage()
            return
        }
        failureHint = ""
        speechFailureQuestionID = nil
        advanceAfterDecision()
    }

    /// Escape cancels the selected question that has no decision yet: it becomes
    /// `skipped`, any draft or capture is dropped and the next row is selected.
    package func cancelCurrent() {
        guard !closedWithoutSubmission, phase == .interviewing,
              !isEditing, !committing, !isSubmissionSelected,
              let question = currentQuestion,
              let current = progress[question.id]
        else { return }
        if current == .answered || current == .skipped {
            // A decided question is not cancelled again; Esc only stops a re-recording.
            if speech?.phase.isBusy ?? false {
                stopCaptureForDecision()
                refreshStage()
            }
            return
        }
        let previousText = texts[question.id]
        stopCaptureForDecision()
        texts[question.id] = ""
        choiceIDs[question.id] = nil
        progress[question.id] = .skipped
        guard autosave() else {
            texts[question.id] = previousText
            progress[question.id] = current
            refreshStage()
            return
        }
        failureHint = ""
        speechFailureQuestionID = nil
        advanceAfterDecision()
    }

    private func stopCaptureForDecision() {
        rerecordingQuestionID = nil
        if speech?.phase.isBusy ?? false {
            speech?.cancelRecording()
        }
    }

    /// After a question is decided the next question is selected; after the last
    /// one the submit row is.
    private func advanceAfterDecision() {
        if activeIndex < questions.count - 1 {
            activeIndex += 1
        } else {
            isSubmissionSelected = true
        }
        refreshStage()
    }

    // MARK: editing

    /// The editor binding: manual edits land as the draft text.
    package func editDraft(_ text: String) {
        guard !closedWithoutSubmission, isEditing, !(speech?.phase.isBusy ?? false),
              let question = currentQuestion else { return }
        texts[question.id] = text
        choiceIDs[question.id] = nil
        progress[question.id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .draft
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            failureHint = ""
            speechFailureQuestionID = nil
        }
        autosave()
        refreshStage()
    }

    /// AppleScript draft entry follows the same state and autosave rules as
    /// deliberate typing, then leaves editing so `accept answer` is explicit.
    package func setAnswerDraft(_ text: String) {
        guard !closedWithoutSubmission, phase == .interviewing,
              !(speech?.phase.isBusy ?? false), let question = currentQuestion else { return }
        isEditing = false
        resignFocus()
        texts[question.id] = text
        choiceIDs[question.id] = nil
        progress[question.id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .draft
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            failureHint = ""
            speechFailureQuestionID = nil
        }
        autosave()
        refreshStage()
    }

    package func enterEditing() {
        guard !closedWithoutSubmission, phase == .interviewing,
              currentQuestion != nil,
              !(speech?.phase.isBusy ?? false) else { return }
        guard !isEditing, let question = currentQuestion else { return }
        if let state = progress[question.id], state == .answered || state == .skipped {
            editSnapshot = (question.id, texts[question.id] ?? "", choiceIDs[question.id], state)
        } else {
            editSnapshot = nil
        }
        isEditing = true
        refreshStage()
        // The editor view picks the focus up from isEditing (FocusState).
    }

    /// A printable key outside the editor starts the answer: no click is needed.
    /// Returns whether typing started, so the key can be passed on to the editor.
    package func beginTyping() -> Bool {
        guard !closedWithoutSubmission, phase == .interviewing, !committing,
              !isSubmissionSelected, currentQuestion != nil,
              !(speech?.phase.isBusy ?? false) else { return false }
        enterEditing()
        return isEditing
    }

    /// Enter in the editor: the typed text becomes the accepted answer and the next
    /// row is selected. An empty field is not an answer.
    private func acceptTyped() {
        guard let question = currentQuestion else { return }
        let text = (texts[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let previousText = texts[question.id]
        let previousProgress = progress[question.id] ?? .unanswered
        texts[question.id] = text
        choiceIDs[question.id] = nil
        progress[question.id] = .answered
        guard autosave() else {
            texts[question.id] = previousText
            progress[question.id] = previousProgress
            refreshStage()
            return
        }
        editSnapshot = nil
        isEditing = false
        resignFocus()
        failureHint = ""
        speechFailureQuestionID = nil
        advanceAfterDecision()
    }

    /// Esc in the editor. If an accepted answer was being edited, it comes back as it
    /// was; otherwise the question is cancelled, as Esc does everywhere else.
    package func escapeInEditor() {
        guard !closedWithoutSubmission, phase == .interviewing, isEditing,
              let question = currentQuestion else { return }
        if let snapshot = editSnapshot, snapshot.questionID == question.id {
            texts[question.id] = snapshot.text
            choiceIDs[question.id] = snapshot.choiceID
            progress[question.id] = snapshot.progress
            autosave()
            leaveEditing()
            return
        }
        isEditing = false
        resignFocus()
        cancelCurrent()
    }

    package func leaveEditing() {
        guard !closedWithoutSubmission else { return }
        editSnapshot = nil
        isEditing = false
        resignFocus()
        refreshStage()
    }

    /// Closing or quitting keeps the latest autosaved draft and makes the
    /// session attachable again without committing a result.
    package func closeWithoutSubmitting() {
        guard !closedWithoutSubmission else { return }
        closedWithoutSubmission = true
        rerecordingQuestionID = nil
        keyboard.remove()
        speech?.onTranscript = nil
        speech?.onStateChange = nil
        speech?.cancelRecording()
        speech?.endRunCleanup()
        if let sessionID {
            store.appLock(sessionID).releaseIfMine()
        }
    }

    // MARK: draft persistence

    @discardableResult
    private func autosave() -> Bool {
        guard let sessionID else { return false }
        var draft = SessionDraft(sessionID: sessionID)
        draft.inputDeviceUID = speech?.persistedDeviceUID
        for question in questions {
            let state = progress[question.id] ?? .unanswered
            draft.entries[question.id] = DraftEntry(
                state: draftEntryState(state),
                text: state == .answered || state == .draft ? texts[question.id] : nil,
                updatedAtUnix: Date().timeIntervalSince1970,
                audioFile: audioFileNames[question.id],
                choiceID: state == .answered ? choiceIDs[question.id] : nil)
        }
        do {
            try store.saveDraft(draft)
            return true
        } catch {
            failureHint = "Не удалось сохранить черновик. Проверьте доступное место и повторите."
            return false
        }
    }

    @Published var audioFileNames: [String: String] = [:]

    private func draftEntryState(_ progress: QuestionProgress) -> DraftEntryState {
        switch progress {
        case .unanswered: return .unanswered
        case .draft: return .draft
        case .answered: return .answered
        case .skipped: return .skipped
        }
    }

    func audioFileURL(for questionID: String) -> URL? { nil } // playback removed with the menu

    // MARK: commit

    package func commitAll() {
        guard let sessionID, !committing else { return }
        committing = true
        stage = .sending
        statusText = InterviewText.sendingStatus
        spaceVerb = ""
        do {
            let input = try store.loadInput(sessionID)
            let result = buildResult()
            try validateSessionResult(result, against: input)
            try store.commitResult(result)
            speechDebugLog.line("commit ok: \(result.items.count) items")
            store.appLock(sessionID).releaseIfMine()
            committing = false
            phase = .finished(result.status)
            try? FileManager.default.removeItem(
                at: store.sessionDirectory(sessionID).appendingPathComponent("audio"))
            terminate()
        } catch {
            committing = false
            stage = .confirm
            phase = .interviewing
            speechDebugLog.line("commit FAILED: \(error)")
            failureHint = InterviewText.commitFailureStatus
            refreshStage()
        }
    }

    private func buildResult() -> SessionResult {
        guard let input, let sessionID else {
            fatalError("commit without a session")
        }
        let items = input.questions.map { question -> ResultItem in
            let text = texts[question.id] ?? ""
            if progress[question.id] == .answered, !text.isEmpty {
                return ResultItem(question: question, answerState: .answered, answerText: text,
                                  choiceID: choiceIDs[question.id])
            }
            if progress[question.id] == .skipped {
                return ResultItem(question: question, answerState: .skipped, answerText: nil)
            }
            return ResultItem(question: question, answerState: .unanswered, answerText: nil)
        }
        let status: ResultStatus = items.contains(where: { $0.answerState == .unanswered })
            ? .partial : .submitted
        return SessionResult(
            schemaVersion: exchangeSchemaVersion, sessionID: sessionID,
            status: status, items: items)
    }
}

/// Per-question progress for the interview flow.
package enum QuestionProgress: String, Codable, Equatable, Sendable {
    case unanswered
    case draft
    case answered
    case skipped

    package var symbol: String {
        switch self {
        case .unanswered, .draft: return "circle"
        case .answered: return "checkmark.circle.fill"
        case .skipped: return "xmark.circle.fill"
        }
    }

    /// The status name for VoiceOver and the tooltip; the list row shows only the icon.
    package var accessibilityName: String {
        switch self {
        case .unanswered, .draft: return "Не отвечен"
        case .answered: return "Отвечен"
        case .skipped: return "Отменён"
        }
    }
}

/// Hint-line texts, mirroring the mockup verbs.
package enum InterviewText {
    package static let spaceKey = "Пробел"
    package static let enterKey = "Enter"
    package static let escKey = "Esc"
    static let startingVerb = "Начать запись"
    static let stopVerb = "Остановить запись"
    static let acceptVerb = "Принять и продолжить"
    static let acceptLastVerb = "Принять ответ"
    package static let submitVerb = "Отправить ответы агенту"
    package static let cancelVerb = "Отменить вопрос"
    package static let cancelRecordingVerb = "Отменить запись"
    package static let choicesCaption = "Варианты"
    package static let unansweredNote = "Эти вопросы уйдут агенту как неотвеченные:"
    package static let recordingName = "Записывается"
    static let retryVerb = "Записать заново"
    package static let restoreVerb = "Вернуть ответ"
    package static let recordingLabel = "Запись"
    static let transcribingStatus = "Распознаём…"
    static let startingStatus = "Запускаем микрофон…"
    static let acceptedStatus = "Ответ принят"
    static let skippedStatus = "Вопрос отменён"
    package static func unansweredStatus(_ count: Int) -> String { "Без ответа: \(count)" }
    package static let confirmStatus = "Все ответы готовы"
    static let sendingStatus = "Отправляем…"
    static let commitFailureStatus = "Отправка не удалась. Пробел — повторить."
    static func acceptVerbOrLastVerb(activeIndex: Int, count: Int) -> String {
        activeIndex == count - 1 ? acceptLastVerb : acceptVerb
    }
}
