import Foundation
@testable import VoiceQuestionsAppCore
import VoiceQuestionsCore

/// Framework-free MainActor tests for the real interview view model. Speech,
/// keyboard and process termination are fakes; session storage is a temporary
/// on-disk store, so persistence and result validation are still exercised.
final class Harness {
    nonisolated(unsafe) static var checks = 0
    nonisolated(unsafe) static var failures = 0

    static func check(_ condition: @autoclosure () -> Bool, _ why: String,
                      file: StaticString = #filePath, line: UInt = #line) {
        checks += 1
        if !condition() {
            failures += 1
            print("FAIL \(file):\(line) — \(why)")
        }
    }
}

@MainActor
final class FakeSpeech: SpeechCapturing {
    var phase: SpeechPhase = .idle {
        didSet { onStateChange?(phase) }
    }
    var persistedDeviceUID: String?
    var recordingQuestionID: String?
    var onTranscript: ((String, String, String) -> Void)?
    var onStateChange: ((SpeechPhase) -> Void)?

    var refreshCount = 0
    var startedQuestionIDs: [String] = []
    var queuedStopCount = 0
    var stopCount = 0
    var cancelCount = 0
    var cleanupCount = 0

    func refreshDevices() { refreshCount += 1 }
    func startRecording(questionID: String) {
        startedQuestionIDs.append(questionID)
        recordingQuestionID = questionID
        phase = .starting
    }
    func requestStopForCurrentAttempt() { queuedStopCount += 1 }
    func stopRecording() {
        stopCount += 1
        phase = .transcribing
    }
    func cancelRecording() { cancelCount += 1; phase = .idle }
    func endRunCleanup() { cleanupCount += 1 }
}

@MainActor
final class FakeKeyboard: KeyboardRouting {
    var onSpace: (() -> Void)?
    var onUp: (() -> Void)?
    var onDown: (() -> Void)?
    var onEnter: (() -> Void)?
    var onEscape: (() -> Void)?
    var onCancel: (() -> Void)?
    var onStartTyping: (() -> Bool)?
    var installCount = 0
    var removeCount = 0
    func install() { installCount += 1 }
    func remove() { removeCount += 1 }
}

@MainActor
final class AppFixture {
    let temp: URL
    let store: SessionStore
    let input: SessionInput
    let speech = FakeSpeech()
    let keyboard = FakeKeyboard()
    let terminationCounter: TerminationCounter
    let model: SessionViewModel

    init(questions: [Question]? = nil, prepare: Bool = true) throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vq-app-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        store = SessionStore(root: temp)
        input = SessionInput(
            schemaVersion: 1, sessionID: UUID(), locale: "ru-RU",
            questions: questions ?? [
                Question(id: "q1", prompt: "Synthetic question 1", context: "Synthetic context",
                         choices: [QuestionChoice(id: "a", label: "First")], sourceRef: "synthetic/q1"),
                Question(id: "q2", prompt: "Synthetic question 2"),
            ])
        _ = try store.createSession(
            input: input, inputPath: "synthetic", outputPath: temp.appendingPathComponent("out.json").path)

        let terminationCounter = TerminationCounter()
        self.terminationCounter = terminationCounter
        model = SessionViewModel(
            store: store, keyboard: keyboard,
            makeSpeech: { [speech] _, _ in speech },
            terminate: { terminationCounter.count += 1 }, resignFocus: {})
        if prepare { model.prepare(sessionID: input.sessionID) }
    }

    func transcript(_ questionID: String, _ text: String, phase: SpeechPhase = .done(engine: "fake")) {
        speech.phase = .transcribing
        speech.onTranscript?(questionID, text, "fake")
        speech.phase = phase
    }

    func addAudio() throws {
        let audio = store.sessionDirectory(input.sessionID).appendingPathComponent("audio")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: audio.appendingPathComponent("sample.caf"))
    }

    func cleanup() {
        keyboard.remove()
        store.appLock(input.sessionID).releaseIfMine()
        try? FileManager.default.removeItem(at: temp)
    }
}

final class TerminationCounter {
    var count = 0
}

@MainActor
func testCompleteVoiceStateMachineAndFinalSpace() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    Harness.check(model.phase == .interviewing, "prepared session is interactive")
    Harness.check(model.stage == .ready
        && model.statusText.isEmpty
        && model.spaceVerb == InterviewText.startingVerb,
        "the first open window already shows its Space hint")
    Harness.check(fixture.keyboard.installCount == 1, "keyboard installed once")
    Harness.check(speech.refreshCount == 1, "speech devices refreshed once")
    let attachedRecord = try fixture.store.loadRecord(fixture.input.sessionID)
    Harness.check(attachedRecord.state == .drafting,
                  "app attach records drafting")

    model.handleSpace()
    Harness.check(speech.startedQuestionIDs == ["q1"], "first Space starts q1")
    let resultBeforeRecording = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(resultBeforeRecording == nil,
                  "starting the first answer cannot submit the batch")
    model.handleSpace()
    Harness.check(speech.queuedStopCount == 1, "Space during startup queues stop")

    speech.phase = .recording(elapsed: 1)
    Harness.check(model.stage == .recording && model.spaceVerb == InterviewText.stopVerb,
                  "speech phase changes immediately update the observable interview stage")
    model.handleSpace()
    Harness.check(speech.stopCount == 1, "Space stops live capture")
    model.handleSpace()
    Harness.check(speech.stopCount == 1, "Space during transcription is ignored")

    fixture.transcript("q1", "Первый ответ  {\n}")
    Harness.check(model.texts["q1"] == "Первый ответ", "transcript is cleaned")
    Harness.check(model.progress["q1"] == .answered && model.activeIndex == 1
        && !model.isSubmissionSelected,
        "a recognised answer is accepted on its own and the next question is selected")
    let savedDraft = try fixture.store.loadDraft(fixture.input.sessionID)
    Harness.check(savedDraft.entries["q1"]?.state == .answered
        && savedDraft.entries["q1"]?.text == "Первый ответ",
        "the accepted answer is autosaved")
    Harness.check(model.stage == .ready && model.spaceVerb == InterviewText.startingVerb
        && model.enterVerb.isEmpty,
        "the next question offers recording and no Enter")

    fixture.transcript("q2", "Второй ответ")
    try fixture.addAudio()
    Harness.check(model.allAccepted && model.isSubmissionSelected && model.stage == .confirm
        && model.statusText.isEmpty,
        "the last recognised answer selects the ready submit row")
    let beforeConfirmation = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(beforeConfirmation == nil,
                  "confirmation has not committed yet")

    Harness.check(model.spaceVerb == InterviewText.submitVerb && model.enterVerb.isEmpty
        && model.cancelVerb.isEmpty,
        "the submit row offers only the Space send hint")
    model.handleReturn()
    Harness.check(model.phase == .interviewing, "Enter on the submit row never submits")
    model.handleSpace()
    Harness.check(model.phase == .finished(.submitted), "Space on the submit row commits the submitted result")
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(result?.status == .submitted && result?.items.count == 2,
                  "submitted result contains both items")
    Harness.check(result?.items.allSatisfy { $0.answerState == .answered } == true,
                  "both items are answered")
    Harness.check(result?.items.map(\.question) == fixture.input.questions,
                  "result preserves every original question and input order")
    Harness.check(result?.items.first?.question.sourceRef == "synthetic/q1"
        && result?.items.first?.answerText == "Первый ответ",
        "source reference and cleaned accepted answer survive submission")
    Harness.check(!FileManager.default.fileExists(
        atPath: fixture.store.sessionDirectory(fixture.input.sessionID).appendingPathComponent("audio").path),
        "commit removes local audio")
    Harness.check(fixture.store.appLock(fixture.input.sessionID).liveHolder() == nil,
                  "successful commit releases the app lock")
    model.handleSpace()
    let resultAfterRepeatedSpace = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(resultAfterRepeatedSpace == result
        && fixture.terminationCounter.count == 1,
        "a later Space cannot commit or terminate a second time")
}

@MainActor
func testIncompleteBatchIsSentAsPartial() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    fixture.transcript("q1", "Принятый ответ")
    Harness.check(model.progress["q1"] == .answered && model.activeIndex == 1,
                  "the recognised answer is accepted and q2 is selected")
    model.enterEditing()
    model.editDraft("Ещё черновик")
    model.leaveEditing()
    Harness.check(model.progress["q2"] == .draft, "typed text remains an unaccepted draft")
    model.moveDown()

    Harness.check(model.isSubmissionSelected && !model.allAccepted
        && model.unansweredQuestions.count == 1 && model.statusText.isEmpty
        && model.spaceVerb == InterviewText.submitVerb && model.enterVerb.isEmpty,
        "the submit row has unanswered questions and still offers Space")
    Harness.check(model.unansweredQuestions.map(\.id) == ["q2"],
                  "an unaccepted draft counts as unanswered")
    model.handleReturn()
    Harness.check(model.phase == .interviewing, "Enter never sends an incomplete batch")

    model.handleSpace()
    Harness.check(model.phase == .finished(.partial), "Space sends the incomplete batch")
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(result?.status == .partial
        && result?.items.map(\.answerState) == [.answered, .unanswered],
        "the unanswered question travels as unanswered")
    Harness.check(result?.items.first?.answerText == "Принятый ответ"
        && result?.items.last?.answerText == nil,
        "an unaccepted draft is not sent as text")
    Harness.check(result?.items.map(\.question) == fixture.input.questions,
                  "a partial result keeps every question and the input order")
    Harness.check(fixture.terminationCounter.count == 1, "the window closes after the send")
}

@MainActor
func testNothingAnsweredStillSubmits() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    model.moveDown()
    model.moveDown()
    Harness.check(model.isSubmissionSelected && model.unansweredQuestions.count == 2,
        "an empty batch can still reach the submit row")
    model.handleSpace()
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(model.phase == .finished(.partial)
        && result?.items.allSatisfy { $0.answerState == .unanswered && $0.answerText == nil } == true,
        "a batch with no answers is sent as all unanswered")
}

@MainActor
func testEscapeCancelsQuestionAndAdvances() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    Harness.check(model.cancelVerb == InterviewText.cancelVerb,
                  "an undecided question offers Esc")
    model.cancelCurrent()
    Harness.check(model.progress["q1"] == .skipped && model.activeIndex == 1
        && !model.isSubmissionSelected && model.texts["q1"] == "",
        "Esc marks the question cancelled and selects the next one")
    let draft = try fixture.store.loadDraft(fixture.input.sessionID)
    Harness.check(draft.entries["q1"]?.state == .skipped && draft.entries["q1"]?.text == nil,
                  "a cancelled question is saved as skipped without text")
    model.cancelCurrent()
    Harness.check(model.progress["q2"] == .skipped && model.isSubmissionSelected
        && model.allAccepted && model.cancelVerb.isEmpty,
        "cancelling the last question selects the submit row, which offers no Esc")
    model.cancelCurrent()
    Harness.check(model.progress["q2"] == .skipped && model.isSubmissionSelected,
                  "Esc on the submit row does nothing")
    model.handleSpace()
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(model.phase == .finished(.submitted)
        && result?.items.map(\.answerState) == [.skipped, .skipped]
        && result?.items.allSatisfy { $0.answerText == nil } == true,
        "cancelled questions are sent as skipped and the batch counts as submitted")
}

@MainActor
func testEscapeIgnoresDecidedQuestionsAndEditing() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    fixture.transcript("q1", "Принятый ответ")
    model.moveUp()
    Harness.check(model.progress["q1"] == .answered && model.cancelVerb.isEmpty,
                  "an accepted answer shows no Esc hint")
    model.cancelCurrent()
    Harness.check(model.progress["q1"] == .answered && model.texts["q1"] == "Принятый ответ",
                  "Esc cannot cancel an accepted answer")

    model.moveDown()
    model.enterEditing()
    model.editDraft("Черновик")
    model.cancelCurrent()
    Harness.check(model.isEditing && model.progress["q2"] == .draft,
                  "the outside-editor cancel does nothing while the editor is open")
    Harness.check(model.cancelVerb == InterviewText.cancelVerb
        && model.enterVerb == InterviewText.acceptLastVerb,
        "while typing, the hints are Enter to accept and Esc to cancel the question")
    model.escapeInEditor()
    Harness.check(!model.isEditing && model.progress["q2"] == .skipped && model.texts["q2"] == ""
        && model.isSubmissionSelected,
        "Esc in the editor cancels an undecided question and drops what was typed")
}

@MainActor
func testEscapeDuringRecordingCancelsCapture() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    model.handleSpace()
    speech.phase = .recording(elapsed: 1)
    Harness.check(model.cancelVerb == InterviewText.cancelVerb,
                  "Esc is offered while the question records")
    model.cancelCurrent()
    Harness.check(speech.cancelCount == 1 && speech.phase == .idle,
                  "Esc stops the running capture")
    Harness.check(model.progress["q1"] == .skipped && model.activeIndex == 1,
                  "the recording question is cancelled and the next one selected")
    fixture.transcript("q1", "Поздний текст")
    Harness.check(model.progress["q1"] == .skipped && model.texts["q1"] == "",
                  "a late transcript cannot revive a cancelled question")
}

@MainActor
func testRecordingAgainReplacesAnAnswerAndEscStopsOnlyTheRecording() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    fixture.transcript("q1", "Первый")
    model.moveUp()
    Harness.check(model.progress["q1"] == .answered && model.spaceVerb == InterviewText.retryVerb
        && model.cancelVerb.isEmpty && model.enterVerb.isEmpty,
        "an answered question offers recording again and no Esc or Enter")

    model.handleSpace()
    speech.phase = .recording(elapsed: 1)
    Harness.check(speech.startedQuestionIDs == ["q1"]
        && model.cancelVerb == InterviewText.cancelRecordingVerb,
        "Space records again on an answered question and Esc offers to cancel the recording")
    model.cancelCurrent()
    Harness.check(speech.cancelCount == 1 && model.progress["q1"] == .answered
        && model.texts["q1"] == "Первый" && model.activeIndex == 0,
        "Esc during a re-recording stops it and keeps the answer")
    fixture.transcript("q1", "Поздний текст")
    Harness.check(model.texts["q1"] == "Первый",
                  "a late transcript after that cannot replace the answer")

    model.handleSpace()
    fixture.transcript("q1", "Исправленный")
    Harness.check(model.texts["q1"] == "Исправленный" && model.progress["q1"] == .answered
        && model.activeIndex == 1,
        "the new recognised text replaces the answer and the next question is selected")
    let draft = try fixture.store.loadDraft(fixture.input.sessionID)
    Harness.check(draft.entries["q1"]?.text == "Исправленный", "the replacement is autosaved")

    model.moveUp()
    model.handleSpace()
    fixture.transcript("q1", "")
    Harness.check(model.texts["q1"] == "Исправленный" && model.progress["q1"] == .answered,
                  "a silent re-recording keeps the answer")
}

@MainActor
func testCancelledQuestionCanBeRecordedAgain() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    model.cancelCurrent()
    model.moveUp()
    Harness.check(model.progress["q1"] == .skipped && model.spaceVerb == InterviewText.startingVerb,
                  "a cancelled question offers recording")
    model.handleSpace()
    fixture.transcript("q1", "Всё-таки отвечу")
    Harness.check(model.progress["q1"] == .answered && model.texts["q1"] == "Всё-таки отвечу"
        && model.activeIndex == 1,
        "recording a cancelled question answers it and moves on")
}

@MainActor
func testTypingStartsWithoutAClickAndEnterAcceptsAndAdvances() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    Harness.check(model.beginTyping() && model.isEditing,
                  "a printable key starts typing without a click")
    Harness.check(model.enterVerb.isEmpty && model.cancelVerb == InterviewText.cancelVerb
        && model.spaceVerb.isEmpty,
        "with an empty field only Esc is offered, and Space is not a recording key")
    model.editDraft("Нет, ключ не нужен   \n")
    Harness.check(model.progress["q1"] == .draft && model.enterVerb == InterviewText.acceptVerb,
                  "typed text is a draft and Enter is offered")
    model.handleReturn()
    Harness.check(model.progress["q1"] == .answered && model.texts["q1"] == "Нет, ключ не нужен"
        && !model.isEditing && model.activeIndex == 1,
        "Enter accepts the typed text trimmed, leaves the editor and selects the next question")
    let saved = try fixture.store.loadDraft(fixture.input.sessionID)
    Harness.check(saved.entries["q1"]?.state == .answered
        && saved.entries["q1"]?.text == "Нет, ключ не нужен",
        "the trimmed answer is autosaved")

    Harness.check(model.beginTyping(), "typing starts on the selected question")
    model.handleReturn()
    Harness.check(model.isEditing && model.progress["q2"] == .unanswered && model.activeIndex == 1,
                  "Enter on an empty field is not an answer")
    model.leaveEditing()

    speech.phase = .recording(elapsed: 1)
    Harness.check(!model.beginTyping() && !model.isEditing,
                  "typing cannot start while the microphone records")
    speech.phase = .idle
    model.moveDown()
    Harness.check(model.isSubmissionSelected && !model.beginTyping(),
                  "typing does not start on the submit row")
}

@MainActor
func testEscapeInEditorGivesBackTheEditedAnswer() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    fixture.transcript("q1", "Первый")
    model.moveUp()
    Harness.check(model.beginTyping(), "typing starts on the selected question")
    model.editDraft("Первый и ещё что-то")
    Harness.check(model.progress["q1"] == .draft && model.cancelVerb == InterviewText.restoreVerb,
                  "editing an answer offers to give the old one back")
    model.escapeInEditor()
    Harness.check(model.texts["q1"] == "Первый" && model.progress["q1"] == .answered
        && !model.isEditing && model.activeIndex == 0,
        "Esc restores the accepted answer and stays on the question")
    let saved = try fixture.store.loadDraft(fixture.input.sessionID)
    Harness.check(saved.entries["q1"]?.state == .answered && saved.entries["q1"]?.text == "Первый",
                  "the restored answer is saved")

    // a cancelled question is restored as cancelled
    model.moveDown()
    model.cancelCurrent()
    model.moveUp()
    Harness.check(model.progress["q2"] == .skipped, "q2 was cancelled")
    Harness.check(model.beginTyping(), "typing starts on the selected question")
    model.editDraft("передумал")
    model.escapeInEditor()
    Harness.check(model.progress["q2"] == .skipped && model.texts["q2"] == "" && !model.isEditing,
                  "Esc restores a cancelled question as cancelled")

    // typing over an answer and pressing Enter replaces it
    model.moveUp()
    Harness.check(model.beginTyping(), "typing starts on the selected question")
    model.editDraft("Исправлено")
    model.handleReturn()
    Harness.check(model.texts["q1"] == "Исправлено" && model.progress["q1"] == .answered
        && model.activeIndex == 1,
        "Enter replaces an edited answer and moves on")
}

@MainActor
func testChoiceClickAnswersAndAdvances() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    model.selectChoice("missing")
    Harness.check(model.progress["q1"] == .unanswered && model.activeIndex == 0,
                  "an unknown choice id is ignored")
    model.selectChoice("a")
    Harness.check(model.progress["q1"] == .answered && model.texts["q1"] == "First"
        && model.choiceIDs["q1"] == "a" && model.activeIndex == 1,
        "a click takes the choice label as the accepted answer and selects the next question")
    let draft = try fixture.store.loadDraft(fixture.input.sessionID)
    Harness.check(draft.entries["q1"]?.state == .answered
        && draft.entries["q1"]?.text == "First" && draft.entries["q1"]?.choiceID == "a",
        "the choice is autosaved with its id")
    model.selectChoice("a")
    Harness.check(model.progress["q2"] == .unanswered && model.choiceIDs["q2"] == nil,
                  "a question without choices ignores a choice click")

    fixture.transcript("q2", "Свободный ответ")
    model.handleReturn()
    model.moveDown()
    model.handleSpace()
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(result?.items.first?.choiceID == "a" && result?.items.first?.answerText == "First"
        && result?.items.last?.choiceID == nil,
        "the result carries the choice id only for the answer taken from a choice")
}

@MainActor
func testChoiceStopsCaptureAndFreeAnswerClearsIt() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    model.handleSpace()
    speech.phase = .recording(elapsed: 1)
    model.selectChoice("a")
    Harness.check(speech.cancelCount == 1 && model.progress["q1"] == .answered
        && model.activeIndex == 1,
        "a click during recording stops the capture and answers from the choice")

    model.moveUp()
    model.enterEditing()
    model.editDraft("Свой ответ")
    Harness.check(model.choiceIDs["q1"] == nil && model.progress["q1"] == .draft,
                  "typing over a choice drops it and needs a new acceptance")
    model.leaveEditing()
    model.handleReturn()
    model.moveDown()
    model.moveDown()
    model.handleSpace()
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(result?.items.first?.answerText == "Свой ответ"
        && result?.items.first?.choiceID == nil,
        "a free answer is sent without a choice id")
}

@MainActor
func testChoiceSurvivesCloseAndResume() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    model.selectChoice("a")
    model.closeWithoutSubmitting()

    let resumed = SessionViewModel(
        store: fixture.store, keyboard: FakeKeyboard(),
        makeSpeech: { _, _ in FakeSpeech() }, terminate: {}, resignFocus: {})
    resumed.prepare(sessionID: fixture.input.sessionID)
    Harness.check(resumed.progress["q1"] == .answered && resumed.choiceIDs["q1"] == "a"
        && resumed.texts["q1"] == "First",
        "a resumed interview restores the selected choice")
    resumed.closeWithoutSubmitting()
}

@MainActor
func testEditingAcceptedAnswerRequiresReacceptance() throws {
    let fixture = try AppFixture(questions: [Question(id: "q1", prompt: "Synthetic question")])
    defer { fixture.cleanup() }
    let model = fixture.model

    fixture.transcript("q1", "Original answer")
    Harness.check(model.allAccepted && model.isSubmissionSelected,
                  "the only recognised answer is accepted and the submit row is selected")
    model.moveUp()
    Harness.check(model.progress["q1"] == .answered && !model.isSubmissionSelected
        && model.stage == .answer,
        "Up returns to the accepted answer")

    model.enterEditing()
    model.editDraft("Corrected answer")
    Harness.check(model.progress["q1"] == .draft && !model.allAccepted,
                  "editing an accepted answer demotes it to a draft")
    model.leaveEditing()
    Harness.check(model.stage == .answer,
                  "the corrected answer returns to the acceptance stage")

    model.handleReturn()
    Harness.check(model.allAccepted && model.isSubmissionSelected,
                  "the corrected answer must be accepted again, and Enter moves on")
    model.handleSpace()
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(result?.items.first?.answerText == "Corrected answer",
                  "submission contains the corrected, reaccepted text")
}

@MainActor
func testSpaceDoesNotSubmitWhileCaptureBusy() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    fixture.speech.phase = .recording(elapsed: 2)
    model.refreshStage()
    Harness.check(model.spaceVerb == InterviewText.stopVerb, "recording hint still offers stop")
    model.handleSpace()
    Harness.check(fixture.speech.stopCount == 1, "first Space stops recording instead of submitting")
    let duringRecording = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(duringRecording == nil, "recording was not committed")

    model.handleSpace()
    let duringTranscription = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(duringTranscription == nil,
                  "transcribing Space cannot commit")
    fixture.speech.phase = .idle
    model.refreshStage()
    model.handleSpace()
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(result == nil && fixture.speech.startedQuestionIDs == ["q1"],
                  "Space after capture retries the active question, not submission")
}

@MainActor
func testSilentTranscriptRetriesSameQuestion() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    fixture.transcript("q1", "  \n  ", phase: .failed(reason: "Речь не распознана (тишина или шум)."))
    Harness.check(model.progress["q1"] == .unanswered && model.currentTranscript.isEmpty,
                  "empty or whitespace-only transcription remains unanswered")
    Harness.check(model.stage == .emptyAfterAttempt
        && model.statusText.contains("Речь не распознана")
        && model.spaceVerb == InterviewText.retryVerb,
        "silent capture shows the failure and retry hint after transcription completes")
    let saved = try fixture.store.loadDraft(fixture.input.sessionID)
    Harness.check(saved.entries["q1"]?.state == .unanswered,
                  "silent transcription does not persist an accepted answer")

    model.handleSpace()
    Harness.check(fixture.speech.startedQuestionIDs == ["q1"] && model.activeIndex == 0,
                  "Space retries capture on the same question after silence")
    fixture.transcript("q1", "Успешный ответ после повтора")
    Harness.check(model.failureHint.isEmpty && model.statusText.isEmpty
        && model.progress["q1"] == .answered && model.activeIndex == 1,
        "a successful retry clears the previous silence error, is accepted and moves on")
}

@MainActor
func testEditingNavigationAndLateTranscript() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    model.enterEditing()
    model.editDraft("typed answer with spaces")
    model.handleSpace()
    Harness.check(fixture.speech.startedQuestionIDs.isEmpty, "editing Space does not start capture")
    Harness.check(model.progress["q1"] == .draft, "typed text remains draft")
    model.leaveEditing()
    Harness.check(!model.isEditing && model.stage == .answer, "leaving editor restores answer stage")

    model.handleReturn()
    Harness.check(model.progress["q1"] == .answered && model.activeIndex == 1,
                  "Enter accepts the draft and selects the next question")
    fixture.transcript("q1", "late replacement")
    Harness.check(model.texts["q1"] == "typed answer with spaces",
                  "late transcript cannot replace accepted text")
    fixture.transcript("unknown", "ignored")
    Harness.check(model.texts["unknown"] == nil, "unknown question is ignored")

}

@MainActor
func testAcceptanceSaveFailureKeepsDraft() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    let sessionURL = fixture.store.sessionDirectory(fixture.input.sessionID)
    let backupURL = fixture.temp.appendingPathComponent("session-backup")
    try FileManager.default.moveItem(at: sessionURL, to: backupURL)
    FileManager.default.createFile(atPath: sessionURL.path, contents: Data("not a directory".utf8))

    fixture.transcript("q1", "Synthetic answer")
    Harness.check(model.phase == .interviewing && model.activeIndex == 0,
                  "a failed save of the recognised answer stays on the current question")
    Harness.check(model.progress["q1"] == .draft && model.currentTranscript == "Synthetic answer",
                  "a failed save keeps the text as an unaccepted draft")
    Harness.check(!model.failureHint.isEmpty && model.stage == .answer,
                  "a failed save exposes an inline retryable error")

    try FileManager.default.removeItem(at: sessionURL)
    try FileManager.default.moveItem(at: backupURL, to: sessionURL)
    model.handleReturn()
    Harness.check(model.progress["q1"] == .answered && model.failureHint.isEmpty,
                  "Enter retries the acceptance once the storage is back")
}

@MainActor
func testSaveFailureSurvivesPriorSpeechFailure() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    model.handleSpace()
    fixture.speech.phase = .failed(reason: SpeechFailure.permissionDenied.message)
    model.enterEditing()
    model.editDraft("typed answer")
    model.leaveEditing()

    let sessionURL = fixture.store.sessionDirectory(fixture.input.sessionID)
    let backupURL = fixture.temp.appendingPathComponent("session-backup")
    try FileManager.default.moveItem(at: sessionURL, to: backupURL)
    FileManager.default.createFile(atPath: sessionURL.path, contents: Data("not a directory".utf8))

    model.enterEditing()
    model.editDraft("updated typed answer")
    model.leaveEditing()
    Harness.check(!model.failureHint.isEmpty && model.statusText == model.failureHint,
                  "a draft-save failure remains visible after a prior microphone failure")
    model.handleReturn()
    Harness.check(model.progress["q1"] == .draft && model.stage == .answer
        && model.statusText == model.failureHint && !model.failureHint.isEmpty,
        "a failed acceptance save stays retryable and keeps its error visible")
}

@MainActor
func testEditingIsBlockedWhileCaptureIsBusy() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    model.handleSpace()
    fixture.speech.phase = .recording(elapsed: 1)
    model.handleSpace()
    Harness.check(fixture.speech.phase == .transcribing,
                  "test reaches transcription before trying to edit")
    model.enterEditing()
    model.editDraft("typed while transcribing")
    Harness.check(!model.isEditing && model.currentTranscript.isEmpty,
                  "the answer editor cannot replace a transcript while capture is busy")
    fixture.transcript("q1", "completed transcript")
    Harness.check(model.texts["q1"] == "completed transcript"
        && model.progress["q1"] == .answered,
        "the finished transcript is kept and accepted when editing was attempted too early")
}

@MainActor
func testCommitFailureCanRetry() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    fixture.transcript("q1", "Первый ответ")
    model.handleReturn()
    model.moveDown()
    fixture.transcript("q2", "Второй ответ")
    model.handleReturn()
    model.moveDown()
    Harness.check(model.allAccepted && model.isSubmissionSelected,
                  "retry test reaches the selected complete-batch submit row")
    let inputURL = fixture.store.inputURL(fixture.input.sessionID)
    let saved = try Data(contentsOf: inputURL)

    try Data("broken".utf8).write(to: inputURL)
    model.handleSpace()
    Harness.check(model.phase == .interviewing && model.stage == .confirm,
                  "failed commit returns to retryable submit state")
    Harness.check(!model.failureHint.isEmpty && model.statusText == model.failureHint,
                  "failed commit keeps its error visible in the confirmation status")

    try saved.write(to: inputURL)
    model.handleSpace()
    Harness.check(model.phase == .finished(.submitted), "retry commits after input recovery")
}

@MainActor
func testDraftRestoreAndSkippedCompatibility() throws {
    let questions = [
        Question(id: "q1", prompt: "One"), Question(id: "q2", prompt: "Two"),
        Question(id: "q3", prompt: "Three"),
    ]
    let fixture = try AppFixture(questions: questions, prepare: false)
    defer { fixture.cleanup() }
    var draft = SessionDraft(sessionID: fixture.input.sessionID, inputDeviceUID: "synthetic-device")
    draft.entries = [
        "q1": DraftEntry(state: .answered, text: "accepted", updatedAtUnix: 1),
        "q2": DraftEntry(state: .draft, text: "draft", updatedAtUnix: 1),
        "q3": DraftEntry(state: .skipped, text: nil, updatedAtUnix: 1),
    ]
    try fixture.store.saveDraft(draft)
    var record = try fixture.store.loadRecord(fixture.input.sessionID)
    record.state = .drafting
    try fixture.store.updateRecord(record)
    let appLockURL = fixture.store.sessionDirectory(fixture.input.sessionID)
        .appendingPathComponent("app.lock")
    try Data("99999999\n".utf8).write(to: appLockURL)
    fixture.model.prepare(sessionID: fixture.input.sessionID)

    Harness.check(fixture.model.activeIndex == 1, "resume selects first unfinished question")
    Harness.check(fixture.model.progress["q1"] == .answered
        && fixture.model.progress["q2"] == .draft
        && fixture.model.progress["q3"] == .skipped,
        "a restored skipped entry keeps its visible status")
    Harness.check(fixture.speech.persistedDeviceUID == nil,
                  "resume uses the current default microphone instead of an old hidden selection")
    Harness.check(fixture.store.appLock(fixture.input.sessionID).liveHolder()
        == ProcessInfo.processInfo.processIdentifier,
        "a closed drafting session can reclaim a dead app lock")

    fixture.transcript("q2", "accepted draft")
    Harness.check(fixture.model.allAccepted && fixture.model.activeIndex == 2,
                  "a restored skip counts as a completed decision and the answer moved the selection on")
    fixture.model.moveDown()
    fixture.model.moveDown()
    Harness.check(fixture.model.isSubmissionSelected,
                  "navigation crosses the restored skipped row to the submit row")
    fixture.model.handleSpace()
    let result = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(result?.status == .submitted
        && result?.items.map(\.answerState) == [.answered, .answered, .skipped],
        "submission preserves the restored skip decision")
}

@MainActor
func testFailedSpeechHintDoesNotLeakAcrossEditsOrQuestions() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    model.handleSpace()
    fixture.speech.phase = .failed(reason: SpeechFailure.silent.message)
    Harness.check(model.statusText == SpeechFailure.silent.message,
                  "the failed capture message belongs to its question")

    model.enterEditing()
    model.editDraft("Typed replacement")
    model.leaveEditing()
    Harness.check(model.failureHint.isEmpty && model.statusText.isEmpty
        && model.stage == .answer,
        "typing a replacement clears the old speech failure")
    model.handleReturn()
    Harness.check(model.activeIndex == 1 && model.progress["q1"] == .answered,
                  "the typed replacement can be accepted and Enter selects the next question")

    model.enterEditing()
    model.leaveEditing()
    Harness.check(model.stage == .ready && model.statusText.isEmpty
        && model.spaceVerb == InterviewText.startingVerb,
        "a prior question's failure does not appear on the next question")
}

@MainActor
func testClosingDuringMicrophoneStartupCancelsAttempt() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    fixture.model.handleSpace()
    Harness.check(fixture.speech.phase == .starting,
                  "test closes while microphone startup is pending")
    let lateTranscript = fixture.speech.onTranscript
    fixture.model.closeWithoutSubmitting()
    lateTranscript?("q1", "Late answer after close", "fake")
    Harness.check(fixture.speech.phase == .idle
        && fixture.model.currentTranscript.isEmpty
        && fixture.store.appLock(fixture.input.sessionID).liveHolder() == nil,
        "closing cancels startup, releases the lock and ignores late transcripts")
}

@MainActor
func testCloseKeepsDraftAndMakesSessionResumable() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model

    model.enterEditing()
    model.editDraft("Synthetic draft on close")
    model.closeWithoutSubmitting()

    let saved = try fixture.store.loadDraft(fixture.input.sessionID)
    let resultAfterClose = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(saved.entries["q1"]?.state == .draft
        && saved.entries["q1"]?.text == "Synthetic draft on close",
        "closing preserves the last autosaved answer draft")
    Harness.check(fixture.store.appLock(fixture.input.sessionID).liveHolder() == nil
        && resultAfterClose == nil,
        "closing releases the app lock without creating a result")
    Harness.check(fixture.keyboard.removeCount == 1
        && fixture.speech.cancelCount == 1 && fixture.speech.cleanupCount == 1,
        "closing removes keyboard capture and stops speech")
    model.handleSpace()
    Harness.check(fixture.speech.startedQuestionIDs.isEmpty,
                  "a closed interview ignores later Space events")
    fixture.transcript("q1", "Late synthetic transcript")
    Harness.check(model.currentTranscript == "Synthetic draft on close",
                  "a late transcript cannot update a closed interview")
    model.closeWithoutSubmitting()
    Harness.check(fixture.keyboard.removeCount == 1,
                  "closing the same view twice is safe")

    let resumedSpeech = FakeSpeech()
    let resumedKeyboard = FakeKeyboard()
    let resumed = SessionViewModel(
        store: fixture.store, keyboard: resumedKeyboard,
        makeSpeech: { [resumedSpeech] _, _ in resumedSpeech },
        terminate: {}, resignFocus: {})
    resumed.prepare(sessionID: fixture.input.sessionID)
    Harness.check(resumed.phase == .interviewing
        && resumed.currentTranscript == "Synthetic draft on close"
        && resumed.progress["q1"] == .draft,
        "a new interview restores the saved draft")
    Harness.check(fixture.store.appLock(fixture.input.sessionID).liveHolder()
        == ProcessInfo.processInfo.processIdentifier,
        "resuming a closed session acquires its app lock")
    resumed.closeWithoutSubmitting()
}

@MainActor
func testPrepareFailuresAndCompletedSession() throws {
    let fixture = try AppFixture(prepare: false)
    defer { fixture.cleanup() }
    let model = fixture.model

    model.prepare(sessionID: UUID())
    guard case .failed = model.phase else {
        Harness.check(false, "unknown session did not fail")
        return
    }
    Harness.check(true, "unknown session has a visible failure")

    let heldFixture = try AppFixture(prepare: false)
    defer { heldFixture.cleanup() }
    try heldFixture.store.appLock(heldFixture.input.sessionID).acquire()
    heldFixture.model.prepare(sessionID: heldFixture.input.sessionID)
    Harness.check(heldFixture.model.phase != .interviewing
        && heldFixture.keyboard.installCount == 0
        && heldFixture.speech.refreshCount == 0,
        "an active session holder prevents a second app attachment")

    let completeFixture = try AppFixture(prepare: false)
    defer { completeFixture.cleanup() }
    let complete = SessionResult(
        schemaVersion: 1, sessionID: completeFixture.input.sessionID, status: .partial,
        items: completeFixture.input.questions.map {
            ResultItem(question: $0, answerState: .unanswered, answerText: nil)
        })
    try completeFixture.store.commitResult(complete)
    completeFixture.model.prepare(sessionID: completeFixture.input.sessionID)
    Harness.check(completeFixture.model.phase == .loading && completeFixture.speech.refreshCount == 0,
                  "completed session closes without attaching speech")

    let lockFixture = try AppFixture(prepare: false)
    defer { lockFixture.cleanup() }
    enum SyntheticWriteFailure: Error { case expected }
    var operationSawOwnedLock = false
    do {
        try withSessionAppLock(store: lockFixture.store, sessionID: lockFixture.input.sessionID) {
            operationSawOwnedLock = lockFixture.store.appLock(lockFixture.input.sessionID).liveHolder()
                == ProcessInfo.processInfo.processIdentifier
            throw SyntheticWriteFailure.expected
        }
        Harness.check(false, "failed first record write was swallowed")
    } catch is SyntheticWriteFailure {
        Harness.check(true, "first record write failure propagates")
    }
    Harness.check(operationSawOwnedLock
        && lockFixture.store.appLock(lockFixture.input.sessionID).liveHolder() == nil,
        "a failed first record write releases the app lock it acquired")
}

@MainActor
func testAutosaveFailureAndSmallHelpers() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    let sessionURL = fixture.store.sessionDirectory(fixture.input.sessionID)
    let backupURL = fixture.temp.appendingPathComponent("session-backup")
    try FileManager.default.moveItem(at: sessionURL, to: backupURL)
    FileManager.default.createFile(atPath: sessionURL.path, contents: Data("not a directory".utf8))

    model.enterEditing()
    model.editDraft("cannot save")
    Harness.check(model.phase == .interviewing && !model.failureHint.isEmpty,
                  "draft write failure surfaces and keeps the interview open")

    Harness.check(QuestionProgress.unanswered.symbol == "circle"
        && QuestionProgress.draft.symbol == "circle"
        && QuestionProgress.answered.symbol == "checkmark.circle.fill"
        && QuestionProgress.skipped.symbol == "xmark.circle.fill",
        "the four list statuses have four distinct icons (recording uses the microphone)")
    Harness.check(QuestionProgress.unanswered.accessibilityName == "Не отвечен"
        && QuestionProgress.draft.accessibilityName == "Не отвечен"
        && QuestionProgress.answered.accessibilityName == "Отвечен"
        && QuestionProgress.skipped.accessibilityName == "Отменён",
        "status names are kept for VoiceOver and the tooltip")
    let captureFailureText = [
        SpeechFailure.permissionDenied.message, SpeechFailure.deviceUnavailable.message,
        SpeechFailure.unsupportedFormat.message, SpeechFailure.silent.message,
        SpeechFailure.engineError("synthetic").message,
    ].joined(separator: " ")
    Harness.check(!captureFailureText.localizedCaseInsensitiveContains("пропусти")
        && !captureFailureText.localizedCaseInsensitiveContains("выбери устройство"),
        "capture errors mention only actions available in the space-only window")
    Harness.check(!SpeechPhase.starting.isRecording
        && SpeechPhase.recording(elapsed: 1).isRecording
        && !SpeechPhase.transcribing.isRecording,
        "the microphone status is active only during live recording")
    Harness.check(InterviewText.acceptVerbOrLastVerb(activeIndex: 1, count: 2)
        == InterviewText.acceptLastVerb, "last accept verb is selected")
    Harness.check(InterviewText.confirmStatus == "Все ответы готовы"
        && InterviewText.submitVerb == "Отправить ответы агенту"
        && InterviewText.unansweredStatus(2) == "Без ответа: 2"
        && InterviewText.cancelVerb == "Отменить вопрос",
        "the Space, Esc and unanswered hints are worded as designed")
    Harness.check(model.audioFileURL(for: "q1") == nil, "removed playback has no audio URL")
}

@MainActor
func testArrowSelectionAndScriptedDraft() throws {
    let fixture = try AppFixture(questions: [
        Question(id: "q1", prompt: "One"), Question(id: "q2", prompt: "Two"),
        Question(id: "q3", prompt: "Three"),
    ])
    defer { fixture.cleanup() }
    let model = fixture.model

    model.moveUp()
    Harness.check(model.activeIndex == 0 && !model.isSubmissionSelected,
                  "Up at the first question respects the boundary")
    fixture.keyboard.onDown?()
    Harness.check(model.activeIndex == 1, "the keyboard Down closure reaches the model")
    model.moveDown()
    model.moveDown()
    Harness.check(model.isSubmissionSelected && model.activeIndex == 2,
                  "Down after the last question selects submit")
    model.moveDown()
    Harness.check(model.isSubmissionSelected, "Down on submit respects the boundary")
    model.handleReturn()
    let notSent = try fixture.store.loadResult(fixture.input.sessionID)
    Harness.check(notSent == nil && model.stage == .confirm
        && model.enterVerb.isEmpty && model.spaceVerb == InterviewText.submitVerb
        && model.unansweredQuestions.count == 3
        && fixture.speech.startedQuestionIDs.isEmpty,
        "Enter on the submit row does nothing; the row offers Space and three questions are unanswered")

    model.moveUp()
    Harness.check(!model.isSubmissionSelected && model.currentQuestion?.id == "q3",
                  "Up from submit selects the last question")
    model.setAnswerDraft("Scripted draft with spaces")
    Harness.check(model.progress["q3"] == .draft && !model.isEditing,
                  "AppleScript draft entry leaves an unaccepted non-editing answer")
    let saved = try fixture.store.loadDraft(fixture.input.sessionID)
    Harness.check(saved.entries["q3"]?.text == "Scripted draft with spaces",
                  "AppleScript draft entry autosaves through the real store")
    fixture.keyboard.onEnter?()
    Harness.check(model.progress["q3"] == .answered && model.activeIndex == 2,
                  "the keyboard Enter closure accepts without advancing")

    model.moveUp()
    model.handleSpace()
    let busyIndex = model.activeIndex
    model.moveUp()
    model.moveDown()
    Harness.check(model.activeIndex == busyIndex && !model.isSubmissionSelected,
                  "arrows cannot detach startup/capture from its question")
}

func testStartupStopQueue() {
    var queue = StartupStopQueue()
    Harness.check(!queue.consume(), "startup does not stop without a second Space")
    queue.enqueue()
    Harness.check(queue.consume(), "Space during startup is queued for the started recording")
    Harness.check(!queue.consume(), "queued startup stop is consumed exactly once")
    queue.enqueue()
    queue.clear()
    Harness.check(!queue.consume(), "cancelling startup clears the queued stop")
}

func testCaptureFailureRoutes() {
    Harness.check(captureFailureRoute(
        phase: .recording(elapsed: 1), hasActiveRun: true) == .finishLiveRun,
        "a live capture failure finalizes and releases the active run")
    Harness.check(captureFailureRoute(
        phase: .starting, hasActiveRun: false) == .failStartup,
        "a startup failure clears the pending launch without a run")
    Harness.check(captureFailureRoute(
        phase: .transcribing, hasActiveRun: true) == .ignore,
        "a late capture failure cannot replace transcription state")
}

func testKeyboardEventPolicy() {
    func action(_ key: Int, down: Bool = true, repeatKey: Bool = false,
                editor: Bool = false, modifiers: Bool = false, control: Bool = false,
                printable: Bool = false) -> InterviewKeyboardAction {
        interviewKeyboardAction(
            keyCode: key, isKeyDown: down, isAutoRepeat: repeatKey,
            isTextEditor: editor, hasModifiers: modifiers || control,
            hasControlOnly: control, isPrintable: printable)
    }

    Harness.check(action(49) == .space, "one unmodified Space key-down triggers the flow")
    Harness.check(action(49, down: false) == .consume,
                  "Space key-up never triggers a second action")
    Harness.check(action(49, repeatKey: true) == .consume,
                  "held Space auto-repeat never triggers extra actions")
    Harness.check(action(49, editor: true) == .forward,
                  "Space in the answer editor remains ordinary text input")
    Harness.check(action(49, modifiers: true) == .forward,
                  "modified Space is left to macOS")
    Harness.check(action(53, editor: true) == .escapeInEditor,
                  "Escape in the answer editor gives back an edited answer or cancels the question")
    Harness.check(action(53, down: false, editor: true) == .consume
        && action(53, repeatKey: true, editor: true) == .consume,
        "Escape key-up and repeat in the editor do nothing")
    Harness.check(action(126) == .moveUp && action(125) == .moveDown,
                  "Up and Down select interview rows")
    Harness.check(action(126, repeatKey: true) == .moveUp,
                  "held arrows support ordinary list navigation")
    Harness.check(action(125, editor: true) == .forward
        && action(126, modifiers: true) == .forward,
        "editor arrows and modified arrows remain ordinary text/system input")
    Harness.check(action(36) == .acceptOrSubmit && action(76) == .acceptOrSubmit,
                  "Return and keypad Enter are routed to the accept handler")
    Harness.check(action(36, down: false) == .consume
        && action(36, repeatKey: true) == .consume,
        "Enter repeats and key-up cannot submit twice")
    Harness.check(action(36, editor: true) == .acceptOrSubmit
        && action(76, editor: true) == .acceptOrSubmit,
        "Enter in the answer editor accepts the typed answer")
    Harness.check(action(36, down: false, editor: true) == .consume
        && action(36, repeatKey: true, editor: true) == .consume,
        "Enter key-up and repeat in the editor cannot accept twice")
    Harness.check(action(36, editor: true, control: true) == .insertNewline
        && action(76, editor: true, control: true) == .insertNewline,
        "Control+Return in the editor inserts a line break")
    Harness.check(action(36, down: false, editor: true, control: true) == .consume
        && action(36, repeatKey: true, editor: true, control: true) == .consume,
        "a held Control+Return does not flood line breaks")
    Harness.check(action(36, editor: true, modifiers: true) == .forward,
                  "Shift or Command with Return is left to the editor")
    Harness.check(action(53) == .cancelQuestion,
                  "Escape outside the editor cancels the question")
    Harness.check(action(53, down: false) == .consume && action(53, repeatKey: true) == .consume,
                  "Escape key-up and auto-repeat cannot cancel a second question")
    Harness.check(action(53, modifiers: true) == .forward,
                  "modified Escape is left to macOS")
    Harness.check(action(12) == .forward,
                  "unassigned keyboard input cannot submit or cancel")
    Harness.check(action(12, printable: true) == .startTyping
        && action(12, modifiers: true, printable: true) == .startTyping,
        "a printable key, with Shift for capitals, starts typing without a click")
    Harness.check(action(12, down: false, printable: true) == .forward
        && action(12, editor: true, printable: true) == .forward,
        "key-up and keys inside the editor are ordinary input")
    Harness.check(interviewIsPrintable(charactersIgnoringModifiers: "ы", modifiers: [])
        && interviewIsPrintable(charactersIgnoringModifiers: "Я", modifiers: [.shift])
        && interviewIsPrintable(charactersIgnoringModifiers: "7", modifiers: [])
        && !interviewIsPrintable(charactersIgnoringModifiers: "ы", modifiers: [.command])
        && !interviewIsPrintable(charactersIgnoringModifiers: "ы", modifiers: [.control])
        && !interviewIsPrintable(charactersIgnoringModifiers: "ы", modifiers: [.option])
        && !interviewIsPrintable(charactersIgnoringModifiers: "\u{F700}", modifiers: [])
        && !interviewIsPrintable(charactersIgnoringModifiers: "\r", modifiers: [])
        && !interviewIsPrintable(charactersIgnoringModifiers: " ", modifiers: [])
        && !interviewIsPrintable(charactersIgnoringModifiers: nil, modifiers: []),
        "only character keys count as typing, not function, control or Command keys")
    Harness.check(!interviewHasChordModifiers([.capsLock])
        && !interviewHasChordModifiers([.function, .help])
        && interviewHasChordModifiers([.command]),
        "Caps Lock and function keys do not block Space, while real chord modifiers do")
}

@MainActor
func runTests() {
    let tests: [@MainActor () throws -> Void] = [
        testCompleteVoiceStateMachineAndFinalSpace,
        testIncompleteBatchIsSentAsPartial,
        testNothingAnsweredStillSubmits,
        testEscapeCancelsQuestionAndAdvances,
        testEscapeIgnoresDecidedQuestionsAndEditing,
        testEscapeDuringRecordingCancelsCapture,
        testRecordingAgainReplacesAnAnswerAndEscStopsOnlyTheRecording,
        testCancelledQuestionCanBeRecordedAgain,
        testTypingStartsWithoutAClickAndEnterAcceptsAndAdvances,
        testEscapeInEditorGivesBackTheEditedAnswer,
        testChoiceClickAnswersAndAdvances,
        testChoiceStopsCaptureAndFreeAnswerClearsIt,
        testChoiceSurvivesCloseAndResume,
        testEditingAcceptedAnswerRequiresReacceptance,
        testSpaceDoesNotSubmitWhileCaptureBusy,
        testSilentTranscriptRetriesSameQuestion,
        testEditingNavigationAndLateTranscript,
        testAcceptanceSaveFailureKeepsDraft,
        testSaveFailureSurvivesPriorSpeechFailure,
        testEditingIsBlockedWhileCaptureIsBusy,
        testCommitFailureCanRetry,
        testDraftRestoreAndSkippedCompatibility,
        testFailedSpeechHintDoesNotLeakAcrossEditsOrQuestions,
        testClosingDuringMicrophoneStartupCancelsAttempt,
        testCloseKeepsDraftAndMakesSessionResumable,
        testPrepareFailuresAndCompletedSession,
        testAutosaveFailureAndSmallHelpers,
        testArrowSelectionAndScriptedDraft,
    ]
    for test in tests {
        do { try test() } catch {
            Harness.failures += 1
            Harness.checks += 1
            print("FAIL app test threw: \(error)")
        }
    }
    testStartupStopQueue()
    testCaptureFailureRoutes()
    testKeyboardEventPolicy()
    print("voice-questions app tests: \(Harness.checks) checks, \(Harness.failures) failures")
    if Harness.failures > 0 { exit(1) }
}

runTests()
