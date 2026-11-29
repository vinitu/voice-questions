import AppKit
import AVFoundation
import SwiftUI
import VoiceQuestionsCore

/// One question's progress in the interview, derived from the autosaved draft.
enum QuestionProgress: String, Codable, Equatable, Sendable {
    case unanswered
    case draft
    case answered
    case skipped

    var symbol: String {
        switch self {
        case .unanswered: return "circle"
        case .draft: return "circle.dotted"
        case .answered: return "checkmark.circle.fill"
        case .skipped: return "checkmark.circle.fill"
        }
    }

    /// The tint at the usage sites: gray for unanswered, green for accepted,
    /// red for skipped.
    var tintRole: String {
        switch self {
        case .unanswered: return "secondary"
        case .draft: return "secondary"
        case .answered: return "green"
        case .skipped: return "red"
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

/// Owns the running interview: the validated questions, the autosaved draft,
/// and the transition into the review screen and the committed result.
@MainActor
final class SessionViewModel: ObservableObject {
    let store = SessionStore()

    // MARK: loaded state

    private(set) var sessionID: UUID?
    private(set) var input: SessionInput?
    private(set) var outputPath: String?

    @Published var activeIndex = 0
    @Published var texts: [String: String] = [:]
    @Published var progress: [String: QuestionProgress] = [:]
    @Published var phase: Phase = .loading
    @Published var showReview = false
    @Published var errorMessage: String?
    /// Speech capture for this session; created in prepare before first use.
    @Published var speech: SpeechCaptureController?
    /// Window keyboard routing (arrows navigate, held Space records).
    let keyboard = KeyboardRouter()
    /// A submit was requested from the question list; the view shows the
    /// partial-confirm dialog before the result goes to the agent.
    @Published var pendingSubmitFromList = false
    /// Latest local audio file name per question (inside session/audio).
    @Published var audioFileNames: [String: String] = [:]

    enum Phase: Equatable {
        case loading
        case interviewing
        case busy(pid: pid_t)
        case finished(ResultStatus)
        case failed(String)
    }

    // MARK: loading

    func prepare(sessionID id: UUID) {
        do {
            let record = try store.loadRecord(id)
            if record.state == .complete {
                phase = .finished(record.resultStatus ?? .submitted)
                return
            }
            if let holder = store.appLock(id).liveHolder() {
                phase = .busy(pid: holder)
                return
            }

            input = try store.loadInput(id)
            outputPath = record.outputPath

            let draft = try store.loadDraft(id)
            for question in input!.questions {
                let entry = draft.entries[question.id]
                texts[question.id] = entry?.text ?? ""
                progress[question.id] =
                    entry.flatMap { QuestionProgress(rawValue: $0.state.rawValue) } ?? .unanswered
            }

            try store.appLock(id).acquire()
            var opened = record
            opened.state = .drafting
            try store.updateRecord(opened)

            self.sessionID = id

            let controller = SpeechCaptureController(store: store, sessionID: id)
            controller.persistedDeviceUID = draft.inputDeviceUID
            controller.refreshDevices()
            controller.onTranscript = { [weak self] questionID, rawText, engine in
                self?.applyTranscript(
                    questionID: questionID, rawText: rawText, engine: engine)
            }
            for question in input!.questions {
                if let fileName = draft.entries[question.id]?.audioFile {
                    audioFileNames[question.id] = fileName
                }
            }

            speech = controller

            keyboard.onArrow = { [weak self] direction in
                self?.navigate(direction)
            }
            keyboard.onSpace = { [weak self] in
                self?.toggleVoiceRecording()
            }
            keyboard.onEscape = { [weak self] in
                self?.escapeToNextQuestion()
            }
            keyboard.install()

            phase = .interviewing
        } catch let error as SessionError {
            phase = .failed(String(describing: error))
        } catch {
            phase = .failed(String(describing: error))
        }
    }

    // MARK: draft

    var questions: [Question] { input?.questions ?? [] }
    var currentQuestion: Question? { questions.indices.contains(activeIndex) ? questions[activeIndex] : nil }

    func editDraft(_ text: String) {
        guard let question = currentQuestion, progress[question.id] != .answered,
              progress[question.id] != .skipped else { return }
        texts[question.id] = text
        progress[question.id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .draft
        autosave()
    }

    /// Accepts the edited text for the current question and moves on.
    func acceptCurrent() {
        guard let question = currentQuestion else { return }
        let text = texts[question.id] ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        progress[question.id] = .answered
        autosave()
        moveNext()
    }

    /// Re-record: the current question is reopened from a transcript flow.
    func prepareVoiceRecording(questionID: String) {
        guard speech?.canRecord == true else { return }
        speech?.startRecording(questionID: questionID)
    }

    func stopVoiceRecording() {
        guard let phase = speech?.phase, case .recording = phase else { return }
        speech?.stopRecording()
    }

    func discardRecording() {
        speech?.cancelRecording()
    }

    func skipCurrent() {
        guard let question = currentQuestion else { return }
        progress[question.id] = .skipped
        texts[question.id] = ""
        autosave()
        moveNext()
    }

    func reopenCurrent() {
        guard let question = currentQuestion else { return }
        if progress[question.id] == .answered || progress[question.id] == .skipped {
            progress[question.id] = .draft
            autosave()
        }
    }

    func moveNext() {
        guard activeIndex < questions.count - 1 else { showReview = true; return }
        activeIndex += 1
        showReview = false
    }

    func movePrevious() {
        guard activeIndex > 0 else { return }
        activeIndex -= 1
        showReview = false
    }

    /// Applies a late-arriving transcript only while its question is still
    /// unanswered or in draft; an accepted or skipped answer is never replaced
    /// by a new recording until the user reopens it.
    private func applyTranscript(questionID: String, rawText: String, engine: String) {
        let cleaned = TranscriptCleaner.clean(rawText)
        speechDebugLog.line("applyTranscript \(questionID) engine=\(engine) len=\(cleaned.count)")
        guard let currentProgress = self.progress[questionID],
              currentProgress == .unanswered || currentProgress == .draft else { return }
        texts[questionID] = cleaned
        self.progress[questionID] = cleaned.isEmpty ? .unanswered : .draft
        errorMessage = cleaned.isEmpty ? nil : "Распознано (\(engine)) — проверь текст и прими"
    }

    /// Latest recording file for the question, if any.
    func audioFileURL(for questionID: String) -> URL? {
        guard let sessionID, let fileName = audioFileNames[questionID] ?? nil,
              !fileName.isEmpty else { return nil }
        let url = store.sessionDirectory(sessionID)
            .appendingPathComponent("audio").appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Arrow navigation: plain arrows move between questions; ⌘-versions work
    /// even while the editor is focused. Leaving a question with non-empty
    /// text accepts it automatically (there is no separate accept button).
    func navigate(_ direction: KeyboardRouter.Direction) {
        guard phase == .interviewing else { return }
        acceptCurrentIfText()
        switch direction {
        case .up: movePrevious()
        case .down: moveNext()
        }
        showReview = false
    }

    /// Accepts the current question when its text is non-empty and it is not
    /// accepted or skipped yet.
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

    /// One Space press toggles the microphone on the active question.
    func toggleVoiceRecording() {
        guard phase == .interviewing, let speech else { return }
        if case .recording = speech.phase {
            stopVoiceRecording()
            return
        }
        guard speech.canRecord, let question = currentQuestion else { return }
        speech.startRecording(questionID: question.id)
    }

    /// Escape: drop the running capture, mark the active question skipped and
    /// move on.
    func escapeToNextQuestion() {
        guard phase == .interviewing else { return }
        if let speech, phase == .interviewing {
            if case .recording = speech.phase {
                speech.cancelRecording()
            }
        }
        skipCurrent()
    }

    var canRecordNow: Bool {
        phase == .interviewing && (speech?.canRecord ?? false)
    }

    /// The last item of the question list: send the batch to the agent. Fully
    /// answered or skipped sessions submit right away; a partial batch asks for
    /// confirmation first.
    func requestSubmitFromList() {
        guard phase == .interviewing else { return }
        acceptCurrentIfText()
        if outstandingCount == 0 {
            submit()
        } else {
            pendingSubmitFromList = true
        }
    }

    /// The «Обзор и отправка» button: accept the current draft first, then
    /// show the review.
    func openReview() {
        guard phase == .interviewing else { return }
        acceptCurrentIfText()
        withAnimation { showReview = true }
        stopPlayback()
    }

    func playRecording(questionID: String) {
        guard let url = audioFileURL(for: questionID) else { return }
        do {
            player = try AVAudioPlayer(contentsOf: url)
            player?.play()
        } catch {}
    }

    func stopPlayback() { player?.stop(); player = nil }

    private var player: AVAudioPlayer?

    private func autosave() {
        guard let sessionID else { return }
        var draft = SessionDraft(sessionID: sessionID)
        draft.inputDeviceUID = speech?.persistedDeviceUID
        for question in questions {
            draft.entries[question.id] = DraftEntry(
                state: draftEntryState(progress[question.id] ?? .unanswered),
                text: progress[question.id] == .answered || progress[question.id] == .draft
                    ? texts[question.id] : nil,
                updatedAtUnix: Date().timeIntervalSince1970,
                audioFile: audioFileNames[question.id])
        }
        do {
            try store.saveDraft(draft)
        } catch {
            errorMessage = String(describing: error)
        }
    }

    private func draftEntryState(_ progress: QuestionProgress) -> DraftEntryState {
        switch progress {
        case .unanswered: return .unanswered
        case .draft: return .draft
        case .answered: return .answered
        case .skipped: return .skipped
        }
    }

    // MARK: result export

    var answeredCount: Int { progress.values.filter { $0 == .answered }.count }
    var skippedCount: Int { progress.values.filter { $0 == .skipped }.count }
    var outstandingCount: Int {
        guard let input else { return 0 }
        return input.questions.count - answeredCount - skippedCount
    }

    var exportStatus: ResultStatus { outstandingCount == 0 ? .submitted : .partial }

    /// Builds the committed result from the accepted state. Drafts export as
    /// `unanswered` unless the user accepted an answer for the question.
    func buildResult() -> SessionResult {
        guard let input, let sessionID else { fatalError("result without a session") }
        let items = input.questions.map { question in
            let state = progress[question.id] ?? .unanswered
            switch state {
            case .answered:
                return ResultItem(
                    question: question, answerState: .answered,
                    answerText: texts[question.id])
            case .skipped:
                return ResultItem(question: question, answerState: .skipped, answerText: nil)
            case .draft, .unanswered:
                return ResultItem(question: question, answerState: .unanswered, answerText: nil)
            }
        }
        return SessionResult(
            schemaVersion: exchangeSchemaVersion, sessionID: sessionID,
            status: exportStatus, items: items)
    }

    func submit() {
        guard let sessionID else { return }
        speech?.endRunCleanup()
        speech?.cancelRecording()
        // Local audio is no longer needed once the batch is submitted.
        try? FileManager.default.removeItem(
            at: store.sessionDirectory(sessionID).appendingPathComponent("audio"))
        do {
            let input = try store.loadInput(sessionID)
            let result = buildResult()
            try validateSessionResult(result, against: input)
            try store.commitResult(result)
            store.appLock(sessionID).releaseIfMine()
            phase = .finished(result.status)
            // The interview window closes after a successful submission; the
            // CLI waiter picks the committed result up right away.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                NSApp.terminate(nil)
            }
        } catch {
            phase = .failed(String(describing: error))
        }
    }

    /// Explicit discard: removes the whole session with its draft. The waiting
    /// agent sees a timeout and no result file.
    func discard() {
        guard let sessionID else { return }
        _ = store.appLock(sessionID).releaseIfMine()
        if let record = try? store.loadRecord(sessionID), record.state != .complete {
            try? FileManager.default.removeItem(at: store.sessionDirectory(sessionID))
        }
        NSApp.terminate(nil)
    }
}
