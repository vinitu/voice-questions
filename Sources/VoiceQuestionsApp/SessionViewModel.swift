import AppKit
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
        case .unanswered: return "circle.dashed"
        case .draft: return "circle.dotted"
        case .answered: return "checkmark.circle.fill"
        case .skipped: return "minus.circle"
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

    private func autosave() {
        guard let sessionID else { return }
        var draft = SessionDraft(sessionID: sessionID)
        for question in questions {
            draft.entries[question.id] = DraftEntry(
                state: draftEntryState(progress[question.id] ?? .unanswered),
                text: progress[question.id] == .answered || progress[question.id] == .draft
                    ? texts[question.id] : nil,
                updatedAtUnix: Date().timeIntervalSince1970)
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
        do {
            let input = try store.loadInput(sessionID)
            let result = buildResult()
            try validateSessionResult(result, against: input)
            try store.commitResult(result)
            try store.appLock(sessionID).releaseIfMine()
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
