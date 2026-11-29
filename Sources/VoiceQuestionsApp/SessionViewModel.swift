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

/// User-visible stage rendered by the hint line.
enum InterviewStage: Equatable {
    case starting
    case recording
    case transcribing
    case needsAcceptance   // transcript/draft present, Space accepts
    case editing           // deliberate text edit
    case readyToSubmit     // all accepted
    case committing
    case commitFailed(String)
    case failed(String)    // silent capture / permission / device
}

@MainActor
final class SessionViewModel: ObservableObject {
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
    @Published var stage: InterviewStage = .starting
    /// Whether the user deliberately entered text editing.
    @Published var isEditing = false
    /// Per-question accepted/edited texts (draft store mirrors both).
    @Published var texts: [String: String] = [:]
    /// accepted | draft | unanswered-derived progress per question.
    @Published var progress: [String: QuestionProgress] = [:]
    @Published var activeIndex = 0
    /// Latest failure text (kept out of history; rendered inline).
    private(set) var failureText: String = ""

    private(set) var sessionID: UUID?
    private(set) var input: SessionInput?
    private(set) var outputPath: String?
    private var player: AVAudioPlayer?

    let store = SessionStore()
    let keyboard = KeyboardRouter()

    private var committing = false

    // MARK: loading

    func prepare(sessionID id: UUID) {
        do {
            let record = try store.loadRecord(id)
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

            activeIndex = firstRemainingIndex()
            sessionID = id

            keyboard.onSpace = { [weak self] in self?.handleSpace() }
            keyboard.onEscape = { [weak self] in self?.leaveEditing() }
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

    /// The single hint line for the current stage.
    func hintLine() -> String {
        if let speech, isBusyCapture(speech.phase) {
            switch speech.phase {
            case .starting:
                return InterviewText.starting
            case .recording:
                return InterviewText.recording
            case .transcribing:
                return InterviewText.transcribing
            default: break
            }
        }
        switch stage {
        case .needsAcceptance:
            return InterviewText.needsAcceptance
        case .readyToSubmit:
            return InterviewText.readyToSubmit(acceptedCount: acceptedCount, total: totalCount)
        case .committing:
            return InterviewText.committing
        case .commitFailed(let detail):
            return InterviewText.commitFailed(detail)
        case .failed(let detail):
            return detail
        case .editing:
            return InterviewText.editing
        default:
            return InterviewText.idle(spaceHint: InterviewText.spaceHint)
        }
    }

    func isBusyCapture(_ phase: SpeechPhase) -> Bool {
        phase.isBusy
    }

    private func phaseFailed(_ message: String) {
        failureText = message
        stage = .failed(message)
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
        guard phase == .interviewing, let speech else { return }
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
        if allAccepted {
            commitAll()
            return
        }
        if (progress[currentQuestion?.id ?? ""] ?? .unanswered) == .draft,
           !(currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            acceptCurrentAndAdvance()
            return
        }
        // Silent failure or no draft yet: start (or retry) the capture.
        guard let question = currentQuestion else { return }
        speech.startRecording(questionID: question.id)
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
        if allAccepted {
            stage = .readyToSubmit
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
        stage = currentStageAfterEdit()
    }

    private func currentStageAfterEdit() -> InterviewStage {
        if allAccepted { return .readyToSubmit }
        return .needsAcceptance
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
        guard allAccepted else { return }
        committing = true
        stage = .committing
        do {
            let input = try store.loadInput(sessionID)
            let result = buildResult()
            try validateSessionResult(result, against: input)
            try store.commitResult(result)
            store.appLock(sessionID).releaseIfMine()
            phase = .finished(result.status)
            try? FileManager.default.removeItem(
                at: store.sessionDirectory(sessionID).appendingPathComponent("audio"))
            NSApp.terminate(nil)
        } catch {
            committing = false
            phaseFailed("Отправка не удалась: \(error). Пробел — повторить.")
            stage = .commitFailed(String(describing: error))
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

/// Text constants for the hint line, kept together for the docs copy.
enum InterviewText {
    static let starting = "Запуск микрофона…"
    static let recording = "Запись · Пробел — остановить"
    static let transcribing = "Распознаём…"
    static let needsAcceptance = "Пробел — принять и перейти"
    static let editing = "Редактирование · Пробел — пробел, Esc — вернуться"
    static let committing = "Отправляем…"
    static func readyToSubmit(acceptedCount: Int, total: Int) -> String {
        "Все \(total) ответов готовы. Пробел — отправить всё агенту"
    }
    static func commitFailed(_ detail: String) -> String {
        "Отправка не удалась. Пробел — повторить."
    }
    static func idle(spaceHint: String) -> String { spaceHint }
    static let spaceHint = "Пробел — записать"
}
