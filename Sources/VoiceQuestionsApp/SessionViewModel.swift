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
enum InterviewStage: Equatable {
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

@MainActor
final class SessionViewModel: ObservableObject {
    /// Inline failure for the hint line; no transcript text is ever stored.
    @Published var failureHint: String = ""
    enum InterviewPhase: Equatable {
        case loading
        case interviewing
        case finished(ResultStatus)
        case failed(String)
    }
    @Published private(set) var phase: InterviewPhase = .loading
    /// Speech capture for this session; created in prepare before first use.
    @Published var speech: SpeechCaptureController?
    /// The visible stage rendered by the hint line.
    @Published var stage: InterviewStage = .ready
    /// Whether the user deliberately entered text editing.
    @Published var isEditing = false
    /// Per-question accepted/edited texts (draft store mirrors both).
    @Published var texts: [String: String] = [:]
    /// accepted | draft | unanswered progress per question.
    @Published var progress: [String: QuestionProgress] = [:]
    @Published var activeIndex = 0

    private(set) var sessionID: UUID?
    private(set) var input: SessionInput?
    private(set) var outputPath: String?
    private var player: AVAudioPlayer?

    let store = SessionStore()
    let keyboard = KeyboardRouter()

    private var committing = false

    // MARK: loading

    func prepare(sessionID id: UUID) {
        speechDebugLog.line("prepare: start")
        do {
            let record = try store.loadRecord(id)
            speechDebugLog.line("prepare: record loaded, state=\(record.state)")
            if record.state == .complete {
                // A committed session has nothing left to interview.
                NSApp.terminate(nil)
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
                default: mapped = .unanswered // old `skipped` needs an answer
                }
                progress[question.id] = mapped
            }

            let controller = SpeechCaptureController(store: store, sessionID: id)
            controller.persistedDeviceUID = draft.inputDeviceUID
            controller.refreshDevices()
            controller.onTranscript = { [weak self] questionID, rawText, _ in
                self?.applyTranscript(questionID: questionID, rawText: rawText)
            }
            speech = controller

            // The interview window holds the session until it is committed:
            // take the lock and reflect it in the stored state.
            try store.appLock(id).acquire()
            var opened = record
            opened.state = .drafting
            try store.updateRecord(opened)

            activeIndex = firstRemainingIndex()
            sessionID = id

            keyboard.onSpace = { [weak self] in self?.handleSpace() }
            keyboard.onEscape = { [weak self] in self?.leaveEditing() }
            speechDebugLog.line("prepare: installing keyboard")
            keyboard.install()

            selectInitialQuestion()
        } catch let error as SessionError {
            phaseFailed(String(describing: error))
        } catch {
            phaseFailed(String(describing: error))
        }
    }

    private func selectInitialQuestion() {
        // Question 1 shows first unless an older draft sits further ahead.
        activeIndex = firstRemainingIndex()
        phase = .interviewing
    }

    /// The mic-visible flag and the footer hint fields (published for the view).
    @Published var captureActive = false
    @Published var statusText: String = ""
    @Published var spaceVerb: String = ""

    // MARK: space helpers

    /// Space на вопросе с черновиком: принять; иначе ничего.
    func acceptCurrentIfText() {
        guard let question = currentQuestion,
              let currentProgress = progress[question.id],
              currentProgress == .draft || currentProgress == .unanswered,
              let text = texts[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return }
        progress[question.id] = .answered
        autosave()
    }

    // MARK: list navigation and submission

    /// Click / arrow selection from the vertical list. Leaving a question
    /// with nonempty text accepts it automatically.
    func selectQuestion(_ index: Int) {
        guard phase == .interviewing,
              questions.indices.contains(index), index != activeIndex else { return }
        acceptCurrentIfText()
        activeIndex = index
    }

    /// The list-tail row: submit the batch to the agent right away. Unanswered
    /// questions export as `unanswered` (status `partial`).
    func requestSubmit() {
        guard phase == .interviewing else { return }
        acceptCurrentIfText()
        commitAll()
    }

    // MARK: view helpers

    var questions: [Question] { input?.questions ?? [] }
    var currentQuestion: Question? { questions.indices.contains(activeIndex) ? questions[activeIndex] : nil }
    var totalCount: Int { questions.count }
    var acceptedCount: Int { progress.values.filter { $0 == .answered }.count }
    var allAccepted: Bool { !questions.isEmpty && acceptedCount == questions.count }

    var currentTranscript: String {
        guard let question = currentQuestion else { return "" }
        return texts[question.id] ?? ""
    }

    private func phaseFailed(_ message: String) {
        failureHint = message
        phase = .failed(message)
    }

    /// Recomputes the visible stage + the footer hint from the live state.
    func refreshStage() {
        guard phase == .interviewing else { return }
        if isEditing { stage = .editing; return }
        failureHint = failureHint.isEmpty ? "" : failureHint // stays until success
        if allAccepted && !committing { stage = .confirm; statusText = InterviewText.confirmStatus; spaceVerb = InterviewText.submitVerb; return }
        if committing { stage = .sending; statusText = InterviewText.sendingStatus; spaceVerb = ""; return }
        if let speech {
            switch speech.phase {
            case .starting: stage = .starting; statusText = ""; spaceVerb = InterviewText.startingVerb; return
            case .recording: stage = .recording; statusText = ""; spaceVerb = InterviewText.stopVerb; return
            case .transcribing: stage = .transcribing; statusText = InterviewText.transcribingStatus; spaceVerb = ""; return
            case .done, .idle, .failed: break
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
        guard phase == .interviewing, !isEditing, let speech else { return }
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

        let draft = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty {                    // phase: answer
            acceptCurrentAndAdvance()
            return
        }
        if allAccepted {                        // everything accepted → confirm/sending
            commitAll()
            return
        }
        // silence/empty — the mock's `empty` phase: retry the capture
        failureHint = ""
        statusText = ""
        speech.startRecording(questionID: currentQuestion?.id ?? "")
        refreshStage()
    }

    /// A transcript arrived for the current recording: store it as a draft
    /// immediately (never wait for the next Space).
    private func applyTranscript(questionID: String, rawText: String) {
        let cleaned = TranscriptCleaner.clean(rawText)
        guard questions.contains(where: { $0.id == questionID }),
              progress[questionID] != .answered else { return }
        texts[questionID] = cleaned
        progress[questionID] = cleaned.isEmpty ? .unanswered : .draft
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
        autosave()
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
    func editDraft(_ text: String) {
        guard isEditing, let question = currentQuestion,
              progress[question.id] != .answered else { return }
        texts[question.id] = text
        progress[question.id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .draft
        autosave()
    }

    func enterEditing() {
        guard phase == .interviewing else { return }
        isEditing = true
        stage = .editing
        // The editor view picks the focus up from isEditing (FocusState).
    }

    func leaveEditing() {
        isEditing = false
        NSApp.keyWindow?.makeFirstResponder(nil)
        refreshStage()
    }

    // MARK: draft persistence

    private func autosave() {
        guard let sessionID else { return }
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
        } catch {
            phaseFailed(String(describing: error))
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
        guard let sessionID, !committing else { return }
        committing = true
        stage = .sending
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
            NSApp.terminate(nil)
        } catch {
            committing = false
            stage = .confirm
            phase = .interviewing
            speechDebugLog.line("commit FAILED: \(error)")
            failureHint = "Отправка не удалась. Пробел — повторить."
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
            return ResultItem(question: question, answerState: .unanswered, answerText: nil)
        }
        return SessionResult(
            schemaVersion: exchangeSchemaVersion, sessionID: sessionID,
            status: .submitted, items: items)
    }
}

/// Per-question progress for the interview flow.
enum QuestionProgress: String, Codable, Equatable, Sendable {
    case unanswered
    case draft
    case answered
    case skipped

    var symbol: String {
        switch self {
        case .unanswered: return "circle"
        case .draft: return "circle.dotted"
        case .answered, .skipped: return "checkmark.circle.fill"
        }
    }

    var label: String {
        switch self {
        case .unanswered: return "Без ответа"
        case .draft: return "Черновик"
        case .answered: return "Отвечено"
        case .skipped: return "Пропущен"
        }
    }
}

/// Hint-line texts, mirroring the mockup verbs.
enum InterviewText {
    static let spaceKey = "Пробел"
    static let escKey = "Esc"
    static let startingVerb = "Начать запись"
    static let stopVerb = "Остановить запись"
    static let acceptVerb = "Принять и продолжить"
    static let acceptLastVerb = "Принять ответ"
    static let submitVerb = "Отправить всё агенту"
    static let retryVerb = "Записать заново"
    static let finishEditingVerb = "Закончить правку"
    static let recordingLabel = "Запись"
    static let transcribingStatus = "Распознаём…"
    static let confirmStatus = "Все ответы готовы"
    static let sendingStatus = "Отправляем…"
    static func acceptVerbOrLastVerb(activeIndex: Int, count: Int) -> String {
        activeIndex == count - 1 ? acceptLastVerb : acceptVerb
    }
}
