import AppKit
import VoiceQuestionsAppCore

/// The single live interview exposed to AppleScript. Commands execute on the
/// same main-actor model as keyboard input, so automation cannot bypass draft,
/// capture, validation, or submission rules.
@MainActor
final class InterviewScriptingRegistry {
    static let shared = InterviewScriptingRegistry()
    weak var model: SessionViewModel?
    private init() {}
}

private func executeScriptAction(
    action: @MainActor (SessionViewModel) -> Void
) -> String? {
    // AppKit evaluates application script commands on the main thread.
    MainActor.assumeIsolated {
        guard let model = InterviewScriptingRegistry.shared.model else {
            return "No active Voice Questions interview."
        }
        action(model)
        return nil
    }
}

private func reportScriptError(_ message: String?, command: NSScriptCommand) {
    guard let message else { return }
    command.scriptErrorNumber = 1
    command.scriptErrorString = message
}

private func scriptValue<Value: Sendable>(
    _ default: Value,
    read: @MainActor @Sendable (SessionViewModel) -> Value
) -> Value {
    MainActor.assumeIsolated {
        InterviewScriptingRegistry.shared.model.map(read) ?? `default`
    }
}

extension NSApplication {
    @objc(vqSessionID)
    var scriptingSessionID: String {
        scriptValue("") { $0.sessionID?.uuidString ?? "" }
    }

    @objc(vqSelectedRow)
    var scriptingSelectedRow: Int {
        scriptValue(0) { $0.isSubmissionSelected ? $0.questions.count + 1 : $0.activeIndex + 1 }
    }

    @objc(vqQuestionCount)
    var scriptingQuestionCount: Int {
        scriptValue(0) { $0.questions.count }
    }

    @objc(vqCurrentQuestionID)
    var scriptingCurrentQuestionID: String {
        scriptValue("") { $0.currentQuestion?.id ?? "" }
    }

    @objc(vqInterviewState)
    var scriptingInterviewState: String {
        scriptValue("") { $0.stage.rawValue }
    }

    @objc(vqAnswerText)
    var scriptingAnswerText: String {
        scriptValue("") { $0.currentTranscript }
    }

    @objc(vqRecording)
    var scriptingRecording: Bool {
        scriptValue(false) { $0.speech?.phase.isRecording ?? false }
    }

    @objc(vqAllAccepted)
    var scriptingAllAccepted: Bool {
        scriptValue(false) { $0.allAccepted }
    }

    @objc(vqUnansweredCount)
    var scriptingUnansweredCount: Int {
        scriptValue(0) { $0.unansweredQuestions.count }
    }
}

@objc(VQMoveUpCommand)
final class MoveUpScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.moveUp() }, command: self)
        return nil
    }
}

@objc(VQMoveDownCommand)
final class MoveDownScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.moveDown() }, command: self)
        return nil
    }
}

@objc(VQToggleRecordingCommand)
final class ToggleRecordingScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.handleSpace() }, command: self)
        return nil
    }
}

@objc(VQTypeAnswerCommand)
final class TypeAnswerScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let text = directParameter as? String else {
            scriptErrorNumber = 2
            scriptErrorString = "type answer requires a text parameter."
            return nil
        }
        reportScriptError(executeScriptAction { $0.setAnswerDraft(text) }, command: self)
        return nil
    }
}

@objc(VQAcceptAnswerCommand)
final class AcceptAnswerScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.acceptCurrent() }, command: self)
        return nil
    }
}

@objc(VQCancelQuestionCommand)
final class CancelQuestionScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.cancelCurrent() }, command: self)
        return nil
    }
}

@objc(VQChooseOptionCommand)
final class ChooseOptionScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let choiceID = directParameter as? String else {
            scriptErrorNumber = 2
            scriptErrorString = "choose option requires a choice id parameter."
            return nil
        }
        reportScriptError(executeScriptAction { $0.selectChoice(choiceID) }, command: self)
        return nil
    }
}

@objc(VQSubmitAnswersCommand)
final class SubmitAnswersScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.commitAll() }, command: self)
        return nil
    }
}
