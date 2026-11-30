import AppKit
import AVFoundation
import Foundation
import VoiceQuestionsCore

// Space-only interview state machine. One press = one action per the plan
// table in docs/space-only-interview-plan.md:
//   no draft → start; starting → queue stop; recording → stop+transcribe;
//   transcribing → ignore; nonempty transcript outside editing → accept and
//   advance; silent/failure → retry; all accepted → commit; committing → ignore.
// Any press maps through handleSpace(); nothing else drives the interview.

/// Interview phases mirroring the mockup:
/// ready → starting → recording → transcribing → answer → confirm → sending
/// (→ closed). A silent attempt returns to `ready` (retry hint).
package enum InterviewStage: Equatable {
    case ready
    case starting
    case recording
    case transcribing
    case answer              // nonempty draft on the current question
    case confirm             // all accepted; Space sends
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
    @Published package var activeIndex = 0

    private(set) var sessionID: UUID?
    private(set) var input: SessionInput?
    private(set) var outputPath: String?
    private var player: AVAudioPlayer?
    private var closedWithoutSubmission = false
    private var activeAttemptQuestionID: String?
    private var speechFailureQuestionID: String?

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
            sessionID = id

            keyboard.onSpace = { [weak self] in self?.handleSpace() }
            keyboard.onEscape = { [weak self] in self?.leaveEditing() }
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
        phase = .interviewing
        refreshStage()
    }

    /// The mic-visible flag and the footer hint fields (published for the view).
    @Published package var statusText: String = ""
    @Published package var spaceVerb: String = ""

    // MARK: view helpers

    package var questions: [Question] { input?.questions ?? [] }
    package var currentQuestion: Question? { questions.indices.contains(activeIndex) ? questions[activeIndex] : nil }
    var totalCount: Int { questions.count }
    var acceptedCount: Int {
        progress.values.filter { $0 == .answered || $0 == .skipped }.count
    }
    package var allAccepted: Bool { !questions.isEmpty && acceptedCount == questions.count }

    package var currentTranscript: String {
        guard let question = currentQuestion else { return "" }
        return texts[question.id] ?? ""
    }

    private func phaseFailed(_ message: String) {
        failureHint = message
        phase = .failed(message)
    }

    /// Recomputes the visible stage + the footer hint from the live state.
    package func refreshStage() {
        guard phase == .interviewing else { return }
        if isEditing { stage = .editing; return }
        failureHint = failureHint.isEmpty ? "" : failureHint // stays until success
        if allAccepted && !committing {
            stage = .confirm
            statusText = failureHint.isEmpty ? InterviewText.confirmStatus : failureHint
            spaceVerb = InterviewText.submitVerb
            return
        }
        if committing { stage = .sending; statusText = InterviewText.sendingStatus; spaceVerb = ""; return }
        if let speech {
            switch speech.phase {
            case .starting: stage = .starting; statusText = ""; spaceVerb = InterviewText.startingVerb; return
            case .recording: stage = .recording; statusText = ""; spaceVerb = InterviewText.stopVerb; return
            case .transcribing: stage = .transcribing; statusText = InterviewText.transcribingStatus; spaceVerb = ""; return
            case .failed(let reason):
                if speechFailureQuestionID == nil {
                    speechFailureQuestionID = activeAttemptQuestionID
                }
                let failedCurrentQuestion = speechFailureQuestionID == currentQuestion?.id
                let hasDraft = !currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard failedCurrentQuestion && !hasDraft else {
                    if failureHint == reason { failureHint = "" }
                    break
                }
                failureHint = reason
                if !hasDraft {
                    stage = .emptyAfterAttempt
                    statusText = reason
                    spaceVerb = reason.hasPrefix("Речь не распознана")
                        ? InterviewText.retryVerb : InterviewText.startingVerb
                    return
                }
            case .done, .idle: break
            }
        }
        let draft = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty {
            stage = .answer
            statusText = failureHint
            spaceVerb = activeIndex == questions.count - 1
                ? InterviewText.acceptLastVerb : InterviewText.acceptVerb
        } else {
            stage = .ready
            statusText = failureHint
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

    // MARK: Space state machine

    func handleSpace() {
        guard !closedWithoutSubmission,
              phase == .interviewing, !isEditing, let speech else { return }

        let capturePhase = speech.phase

        switch capturePhase {
        case .starting:
            speech.requestStopForCurrentAttempt()
            return
        case .recording:
            speech.stopRecording()
            return
        case .transcribing:
            return // a press cannot accept the transcript that lands later
        case .idle, .done, .failed:
            break
        }

        if committing { return }

        // The confirmation state points at the first remaining index, which is
        // zero when every answer is accepted. Submit before looking at that
        // question's text; otherwise its accepted answer swallows final Space.
        if allAccepted {
            commitAll()
            return
        }
        let draft = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty {                    // phase: answer
            acceptCurrentAndAdvance()
            return
        }
        // silence/empty — the mock's `empty` phase: retry the capture
        failureHint = ""
        statusText = ""
        let questionID = currentQuestion?.id ?? ""
        activeAttemptQuestionID = questionID
        speechFailureQuestionID = nil
        speech.startRecording(questionID: questionID)
        refreshStage()
    }

    /// A transcript arrived for the current recording: store it as a draft
    /// immediately (never wait for the next Space).
    private func applyTranscript(questionID: String, rawText: String) {
        let cleaned = TranscriptCleaner.clean(rawText)
        guard !closedWithoutSubmission,
              questions.contains(where: { $0.id == questionID }),
              progress[questionID] != .answered else { return }
        activeAttemptQuestionID = questionID
        texts[questionID] = cleaned
        progress[questionID] = cleaned.isEmpty ? .unanswered : .draft
        if !cleaned.isEmpty {
            failureHint = ""
            speechFailureQuestionID = nil
        }
        autosave()
        refreshStage()
    }

    /// Space on a question with a draft: accept and advance to the first
    /// remaining question; when none is left the stage turns into the final
    /// confirmation.
    func acceptCurrentAndAdvance() {
        guard let question = currentQuestion,
              let currentProgress = progress[question.id],
              currentProgress == .draft || currentProgress == .unanswered,
              let text = texts[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return }
        progress[question.id] = .answered
        guard autosave() else {
            progress[question.id] = currentProgress
            refreshStage()
            return
        }
        activeIndex = firstRemainingIndex()
        failureHint = ""
        if allAccepted {
            stage = .confirm
            statusText = InterviewText.confirmStatus
            spaceVerb = InterviewText.submitVerb
        } else if let next = currentQuestion,
                  (texts[next.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stage = .ready    // «Начать запись»
            statusText = ""
            spaceVerb = InterviewText.startingVerb
        } else {
            stage = .answer   // a restored draft awaits acceptance
            statusText = failureHint
            spaceVerb = InterviewText.acceptVerbOrLastVerb(activeIndex: activeIndex, count: questions.count)
        }
    }

    // MARK: editing

    /// The editor binding: manual edits land as the draft text.
    package func editDraft(_ text: String) {
        guard !closedWithoutSubmission, isEditing, !(speech?.phase.isBusy ?? false),
              let question = currentQuestion else { return }
        texts[question.id] = text
        progress[question.id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .draft
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            failureHint = ""
            speechFailureQuestionID = nil
        }
        autosave()
    }

    package func enterEditing() {
        guard !closedWithoutSubmission, phase == .interviewing,
              !(speech?.phase.isBusy ?? false) else { return }
        isEditing = true
        stage = .editing
        // The editor view picks the focus up from isEditing (FocusState).
    }

    package func leaveEditing() {
        guard !closedWithoutSubmission else { return }
        isEditing = false
        resignFocus()
        refreshStage()
    }

    /// Closing or quitting keeps the latest autosaved draft and makes the
    /// session attachable again without committing a result.
    package func closeWithoutSubmitting() {
        guard !closedWithoutSubmission else { return }
        closedWithoutSubmission = true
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
                audioFile: audioFileNames[question.id])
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

    func commitAll() {
        guard let sessionID, !committing, allAccepted else { return }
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
            failureHint = "Отправка не удалась. Пробел — повторить."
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
                return ResultItem(question: question, answerState: .answered, answerText: text)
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
        case .answered, .skipped: return "checkmark.circle.fill"
        }
    }

    package var label: String {
        switch self {
        case .unanswered, .draft: return "Не отвечен"
        case .answered: return "Отвечен"
        case .skipped: return "Пропущен"
        }
    }
}

/// Hint-line texts, mirroring the mockup verbs.
package enum InterviewText {
    package static let spaceKey = "Пробел"
    package static let escKey = "Esc"
    static let startingVerb = "Начать запись"
    static let stopVerb = "Остановить запись"
    static let acceptVerb = "Принять и продолжить"
    static let acceptLastVerb = "Принять ответ"
    package static let submitVerb = "Отправить все ответы агенту"
    static let retryVerb = "Записать заново"
    package static let finishEditingVerb = "Закончить правку"
    package static let recordingLabel = "Запись"
    static let transcribingStatus = "Распознаём…"
    static let confirmStatus = "Все ответы готовы"
    static let sendingStatus = "Отправляем…"
    static func acceptVerbOrLastVerb(activeIndex: Int, count: Int) -> String {
        activeIndex == count - 1 ? acceptLastVerb : acceptVerb
    }
}
