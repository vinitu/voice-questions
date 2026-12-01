import Foundation
@testable import VoiceQuestionsCore

/// A framework-free test runner. The Command Line Tools toolchain on the build
/// Macs does not ship the XCTest module, and the bundled Swift Testing macro
/// plugin fails to load without a full Xcode, so the tests run from a plain
/// executable. `make check` invokes it; a nonzero exit fails the check.

final class Harness {
    nonisolated(unsafe) static var checks = 0
    nonisolated(unsafe) static var failures = 0

    static func check(_ condition: @autoclosure () throws -> Bool, _ why: @autoclosure () -> String,
                      file: StaticString = #filePath, line: UInt = #line) {
        checks += 1
        do {
            if try !condition() {
                failures += 1
                print("FAIL \(file):\(line) — \(why())")
            }
        } catch {
            failures += 1
            print("FAIL \(file):\(line) — \(why()); threw \(error)")
        }
    }

    static func summary(_ name: String) throws {
        guard failures == 0 else {
            print("voice-questions \(name): \(checks) checks, \(failures) failures")
            throw ExitCode.failure
        }
        print("voice-questions \(name): \(checks) checks, 0 failures")
    }
}

struct ExitCode: Error {
    static let failure = ExitCode()
}

func makeTempDirectory() -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("vq-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

// MARK: - Validation fixtures

let limits = InputLimits(
    maxInputBytes: 512_000, minQuestions: 1, maxQuestions: 5,
    maxIDBytes: 100, maxPromptBytes: 200, maxContextBytes: 100,
    maxChoicesPerQuestion: 3, maxChoiceIDBytes: 40, maxChoiceLabelBytes: 50,
    maxSourceRefBytes: 100)

let sessionID = UUID(uuidString: "3b9e2668-7706-43c9-bf45-158457ec3456")!

func makeInput(_ questions: [Question]) -> SessionInput {
    SessionInput(schemaVersion: 1, sessionID: sessionID, locale: "ru-RU", questions: questions)
}

func makeQuestion(
    id: String = "q1", prompt: String = "Вопрос?",
    context: String? = nil, choices: [QuestionChoice]? = nil, sourceRef: String? = nil,
    title: String? = nil
) -> Question {
    Question(id: id, prompt: prompt, context: context, choices: choices, sourceRef: sourceRef,
             title: title)
}

func expectError(_ expected: ValidationError, _ input: SessionInput, _ why: String) {
    do {
        try validateSessionInput(input, limits: limits)
        Harness.check(false, "\(why): expected \(expected), but input validated")
    } catch let error as ValidationError {
        Harness.check(error == expected, "\(why): expected \(expected), got \(error)")
    } catch {
        Harness.check(false, "\(why): unexpected error \(error)")
    }
}

// MARK: - Validation tests

func testValidInputPasses() {
    do {
        try validateSessionInput(
            makeInput([
                makeQuestion(
                    context: "контекст",
                    choices: [QuestionChoice(id: "a", label: "Первый")],
                    sourceRef: "example:schedule"),
            ]), limits: limits)
        Harness.check(true, "")
    } catch {
        Harness.check(false, "valid input rejected: \(error)")
    }
}

func testRejectsUnsupportedSchemaVersion() {
    var invalid = makeInput([makeQuestion()])
    invalid.schemaVersion = 2
    expectError(.unsupportedSchemaVersion(2), invalid, "stale schema")
}

func testRejectsUnsupportedLocale() {
    var invalid = makeInput([makeQuestion()])
    invalid.locale = "en-US"
    expectError(.unsupportedLocale("en-US"), invalid, "wrong locale")
}

func testRejectsEmptyQuestions() {
    expectError(.noQuestions, makeInput([]), "no questions")
}

func testRejectsTooManyQuestions() {
    let many = (1...6).map { makeQuestion(id: "q\($0)") }
    expectError(.tooManyQuestions(actual: 6, limit: 5), makeInput(many), "too many questions")
}

func testRejectsDuplicateQuestionIDs() {
    expectError(.duplicateQuestionID("q1"), makeInput([makeQuestion(), makeQuestion()]), "dup id")
}

func testRejectsEmptyIDsAndPrompts() {
    expectError(.emptyQuestionID, makeInput([makeQuestion(id: "   ")]), "blank id")
    expectError(.emptyPrompt, makeInput([makeQuestion(id: "q1", prompt: "")]), "blank prompt")
}

func testRejectsLimitExceededFields() {
    let longID = String(repeating: "и", count: 101)
    expectError(
        .limitExceeded(field: "id", actualBytes: longID.utf8.count, limitBytes: 100),
        makeInput([makeQuestion(id: longID)]), "long id")

    let longPrompt = String(repeating: "п", count: 201)
    expectError(
        .limitExceeded(field: "prompt", actualBytes: longPrompt.utf8.count, limitBytes: 200),
        makeInput([makeQuestion(prompt: longPrompt)]), "long prompt")

    expectError(
        .limitExceeded(field: "context", actualBytes: String(repeating: "к", count: 101).utf8.count, limitBytes: 100),
        makeInput([makeQuestion(context: String(repeating: "к", count: 101))]), "long context")

    expectError(
        .limitExceeded(field: "source_ref", actualBytes: 101, limitBytes: 100),
        makeInput([makeQuestion(sourceRef: String(repeating: "s", count: 101))]), "long ref")
}

func testRejectsChoiceProblems() {
    let four = (1...4).map { QuestionChoice(id: "c\($0)", label: "\($0)") }
    expectError(
        .tooManyChoices(questionID: "q1", actual: 4, limit: 3),
        makeInput([makeQuestion(choices: four)]), "too many choices")

    expectError(
        .invalidChoice(questionID: "q1", reason: "an id is empty or too long"),
        makeInput([makeQuestion(choices: [QuestionChoice(id: "  ", label: "Первый")])]),
        "blank choice id")

    expectError(
        .invalidChoice(questionID: "q1", reason: "a label is empty or too long"),
        makeInput([makeQuestion(
            choices: [QuestionChoice(id: "a", label: String(repeating: "п", count: 51))])]),
        "long choice label")

    expectError(
        .duplicateChoiceID(questionID: "q1", choiceID: "a"),
        makeInput([makeQuestion(choices: [
            QuestionChoice(id: "a", label: "Первый"), QuestionChoice(id: "a", label: "Второй"),
        ])]), "dup choice id")
}

func testQuestionTitle() throws {
    expectError(
        .emptyTitle(questionID: "q1"),
        makeInput([makeQuestion(title: "   ")]), "blank title")
    do {
        try validateSessionInput(makeInput([makeQuestion(title: "Склад: продление")]), limits: limits)
        Harness.check(true, "")
    } catch {
        Harness.check(false, "a short title was rejected: \(error)")
    }

    let over = String(repeating: "н", count: 6)
    let strict = InputLimits(maxTitleBytes: 10)
    do {
        try validateSessionInput(makeInput([makeQuestion(title: over)]), limits: strict)
        Harness.check(false, "an oversize title must fail")
    } catch let error as ValidationError {
        Harness.check(error == .limitExceeded(
            field: "title", actualBytes: over.utf8.count, limitBytes: 10),
            "an oversize title reports its field and the limit")
    }

    // The title travels through JSON and is optional on input.
    let withTitle = makeQuestion(prompt: "Полный текст вопроса", title: "Короткое название")
    let data = try JSONEncoder().encode(withTitle)
    Harness.check(try JSONDecoder().decode(Question.self, from: data) == withTitle,
                  "a question with a title round-trips")
    let json = String(decoding: data, as: UTF8.self)
    Harness.check(json.contains("\"title\""), "the title is encoded under the title key")
    let plain = try JSONEncoder().encode(makeQuestion())
    Harness.check(!String(decoding: plain, as: UTF8.self).contains("title"),
                  "a question without a title encodes no title key")
    let legacy = Data(#"{"id":"q1","prompt":"Вопрос?"}"#.utf8)
    Harness.check(try JSONDecoder().decode(Question.self, from: legacy).title == nil,
                  "an input without a title still loads")
}

func testResultChoiceID() throws {
    let choices = [QuestionChoice(id: "a", label: "Первый"), QuestionChoice(id: "b", label: "Второй")]
    let question = makeQuestion(choices: choices)
    let batch = makeInput([question])

    func result(_ item: ResultItem) -> SessionResult {
        SessionResult(schemaVersion: 1, sessionID: sessionID, status: .submitted, items: [item])
    }
    func accepts(_ item: ResultItem, _ why: String) {
        do { try validateSessionResult(result(item), against: batch); Harness.check(true, "") }
        catch { Harness.check(false, "\(why): rejected with \(error)") }
    }
    func rejects(_ item: ResultItem, _ why: String) {
        do {
            try validateSessionResult(result(item), against: batch)
            Harness.check(false, "\(why): expected a failure")
        } catch { Harness.check(true, "") }
    }

    accepts(ResultItem(question: question, answerState: .answered, answerText: "Первый",
                       choiceID: "a"), "an answer taken from a choice")
    accepts(ResultItem(question: question, answerState: .answered, answerText: "Свой ответ"),
            "a free answer without a choice id")
    rejects(ResultItem(question: question, answerState: .answered, answerText: "Первый",
                       choiceID: "zzz"), "an unknown choice id")
    rejects(ResultItem(question: question, answerState: .answered, answerText: "Второй",
                       choiceID: "a"), "a choice id that disagrees with the answer text")
    rejects(ResultItem(question: question, answerState: .skipped, answerText: nil,
                       choiceID: "a"), "a choice id on a cancelled question")
    do {
        // The input question offers no choices at all.
        let bare = makeInput([makeQuestion()])
        try validateSessionResult(
            result(ResultItem(question: makeQuestion(), answerState: .answered,
                              answerText: "Первый", choiceID: "a")),
            against: bare)
        Harness.check(false, "a choice id on a question that offers no choices must fail")
    } catch { Harness.check(true, "") }

    let item = ResultItem(question: question, answerState: .answered, answerText: "Первый",
                          choiceID: "a")
    let data = try JSONEncoder().encode(item)
    Harness.check(String(decoding: data, as: UTF8.self).contains("\"choice_id\":\"a\""),
                  "the choice id is encoded under choice_id")
    Harness.check(try JSONDecoder().decode(ResultItem.self, from: data) == item,
                  "an item with a choice id round-trips")
    let freeData = try JSONEncoder().encode(
        ResultItem(question: question, answerState: .answered, answerText: "Свой ответ"))
    Harness.check(!String(decoding: freeData, as: UTF8.self).contains("choice_id"),
                  "an item without a choice id encodes no choice_id key")
    let old = Data(#"{"question":{"id":"q1","prompt":"Вопрос?"},"answer_state":"unanswered","answer_text":null}"#.utf8)
    let decodedOld = try JSONDecoder().decode(ResultItem.self, from: old)
    Harness.check(decodedOld.choiceID == nil && decodedOld.answerState == .unanswered,
                  "a result written before choice_id still decodes")

    // Cancelled questions count as decided; unanswered ones make the result partial.
    let partial = SessionResult(
        schemaVersion: 1, sessionID: sessionID, status: .partial,
        items: [ResultItem(question: question, answerState: .unanswered, answerText: nil)])
    do { try validateSessionResult(partial, against: batch); Harness.check(true, "") }
    catch { Harness.check(false, "a partial result with an unanswered item was rejected: \(error)") }
}

func testLoadFromDisk() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let url = temp.appendingPathComponent("questions.json")
    try JSONEncoder().encode(makeInput([makeQuestion()])).write(to: url)

    do { _ = try loadSessionInput(from: url, limits: limits); Harness.check(true, "") }
    catch { Harness.check(false, "valid file rejected: \(error)") }

    try Data("{}".utf8).write(to: url)
    do {
        _ = try loadSessionInput(from: url, limits: limits)
        Harness.check(false, "empty object accepted as session input")
    } catch let error as ValidationError {
        guard case .malformedJSON = error else {
            Harness.check(false, "expected malformedJSON, got \(error)")
            return
        }
        Harness.check(true, "")
    } catch { Harness.check(false, "unexpected \(error)") }

    try Data("not json at all".utf8).write(to: url)
    do {
        _ = try loadSessionInput(from: url, limits: limits)
        Harness.check(false, "garbage accepted as session input")
    } catch let error as ValidationError {
        guard case .malformedJSON = error else {
            Harness.check(false, "expected malformedJSON, got \(error)")
            return
        }
        Harness.check(true, "")
    } catch { Harness.check(false, "unexpected \(error)") }

    var oversized = makeInput([makeQuestion()])
    oversized.questions = (1...5).map {
        makeQuestion(id: "q\($0)", prompt: String(repeating: "п", count: 200))
    }
    var bigData = try JSONEncoder().encode(oversized)
    bigData.append(Data(repeating: UInt8(32), count: 512_001 - bigData.count))
    try bigData.write(to: url)
    do {
        _ = try loadSessionInput(from: url, limits: limits)
        Harness.check(false, "oversized file accepted")
    } catch let error as ValidationError {
        Harness.check(
            error == .tooLarge(actualBytes: 512_001, limitBytes: 512_000),
            "expected tooLarge, got \(error)")
    } catch { Harness.check(false, "unexpected \(error)") }
}

// MARK: - Result binding tests

func testResultBinding() throws {
    let batch = makeInput([makeQuestion(), makeQuestion(id: "q2")])
    let answered = ResultItem(question: makeQuestion(), answerState: .answered, answerText: "Ответ")
    let skipped = ResultItem(question: makeQuestion(id: "q2"), answerState: .skipped, answerText: nil)

    var result = SessionResult(
        schemaVersion: 1, sessionID: sessionID, status: .submitted, items: [answered, skipped])

    do { try validateSessionResult(result, against: batch); Harness.check(true, "") }
    catch { Harness.check(false, "happy path failed: \(error)") }

    func expectFailure(_ why: String) {
        do {
            try validateSessionResult(result, against: batch)
            Harness.check(false, "\(why): expected failure, got a valid result")
        } catch { Harness.check(true, "") }
    }

    result.schemaVersion = 2
    expectFailure("stale schema")
    result.schemaVersion = 1

    result.sessionID = UUID()
    expectFailure("session mismatch")
    result.sessionID = sessionID

    result.items = [skipped, answered]
    expectFailure("wrong order")

    result.items = [ResultItem(question: makeQuestion(), answerState: .answered, answerText: nil), skipped]
    expectFailure("answered without text")

    result.items = [ResultItem(question: makeQuestion(), answerState: .answered, answerText: " "), skipped]
    expectFailure("answered with blank text")

    result.items = [
        answered,
        ResultItem(question: makeQuestion(id: "q2"), answerState: .skipped, answerText: "лишний"),
    ]
    expectFailure("skipped with text")

    result.items = [answered]
    expectFailure("count mismatch")
}

func testResultStatusMatchesItems() throws {
    let batch = makeInput([makeQuestion(), makeQuestion(id: "q2")])
    let answered = ResultItem(question: makeQuestion(), answerState: .answered, answerText: "Ответ")
    let skipped = ResultItem(question: makeQuestion(id: "q2"), answerState: .skipped, answerText: nil)
    let unanswered = ResultItem(question: makeQuestion(id: "q2"), answerState: .unanswered, answerText: nil)

    try validateSessionResult(SessionResult(
        schemaVersion: 1, sessionID: sessionID, status: .submitted,
        items: [answered, skipped]), against: batch)
    Harness.check(true, "answered + skipped is a complete submission")

    try validateSessionResult(SessionResult(
        schemaVersion: 1, sessionID: sessionID, status: .partial,
        items: [answered, unanswered]), against: batch)
    Harness.check(true, "an unanswered item makes a valid partial result")

    try validateSessionResult(SessionResult(
        schemaVersion: 1, sessionID: sessionID, status: .submitted,
        items: [answered, unanswered]), against: batch,
        allowLegacySubmittedUnanswered: true)
    Harness.check(true, "legacy submitted results with unanswered items remain exportable")

    let invalid = [
        SessionResult(schemaVersion: 1, sessionID: sessionID, status: .submitted,
                      items: [answered, unanswered]),
        SessionResult(schemaVersion: 1, sessionID: sessionID, status: .partial,
                      items: [answered, skipped]),
    ]
    for result in invalid {
        do {
            try validateSessionResult(result, against: batch)
            Harness.check(false, "status/items mismatch accepted: \(result.status)")
        } catch let error as SessionError {
            guard case .resultShapeMismatch = error else {
                Harness.check(false, "wrong status/items error: \(error)")
                continue
            }
            Harness.check(true, "")
        }
    }
}

// MARK: - Store tests

func testStoreLifecycle() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let store = SessionStore(root: temp)

    let input = makeInput([
        makeQuestion(context: "контекст", sourceRef: "example:one"),
        makeQuestion(id: "q2"),
    ])
    let inputPath = temp.appendingPathComponent("in.json").path
    let outputPath = temp.appendingPathComponent("out").appendingPathComponent("answers.json").path

    let record = try store.createSession(
        input: input, inputPath: inputPath, outputPath: outputPath)
    Harness.check(record.state == .waiting, "new session starts waiting")
    Harness.check(store.sessionExists(sessionID), "session exists after create")
    Harness.check(
        record.outputPath == outputPath && record.inputPath == inputPath,
        "output and input paths are kept")

    // duplicate create refuses
    do {
        _ = try store.createSession(
            input: input, inputPath: inputPath, outputPath: outputPath)
        Harness.check(false, "duplicate session accepted")
    } catch let error as SessionError {
        Harness.check(error == SessionError.sessionAlreadyExists(sessionID.uuidString),
                      "expected sessionAlreadyExists, got \(error)")
    }

    // files are user-only
    let attrs = try FileManager.default.attributesOfItem(atPath: store.sessionDirectory(sessionID).path)
    Harness.check(
        (attrs[.posixPermissions] as? Int) == 0o700, "session directory is 0700: \(String(attrs[.posixPermissions] as? Int ?? -1, radix: 8))")

    // drafting round trip
    var draft = try store.loadDraft(sessionID)
    draft.entries[makeQuestion().id] = DraftEntry(state: .draft, text: "черновик", updatedAtUnix: 1)
    try store.saveDraft(draft)
    let reloaded = try store.loadDraft(sessionID)
    Harness.check(reloaded.entries[makeQuestion().id]?.text == "черновик", "draft text persisted")

    // a result bound to another session rejects at commit
    let wrong = SessionResult(
        schemaVersion: 1, sessionID: UUID(), status: .submitted,
        items: [ResultItem(question: makeQuestion(), answerState: .skipped, answerText: nil)])
    do {
        try store.commitResult(wrong)
        Harness.check(false, "mismatched result committed")
    } catch { Harness.check(true, "") }

    // correct result commits and completes the session
    let good = SessionResult(
        schemaVersion: 1, sessionID: sessionID, status: .partial,
        items: [
            ResultItem(question: makeQuestion(), answerState: .answered, answerText: "Ответ один"),
            ResultItem(question: makeQuestion(id: "q2"), answerState: .unanswered, answerText: nil),
        ])
    try store.commitResult(good)
    let finished = try store.loadRecord(sessionID)
    Harness.check(finished.state == .complete && finished.resultStatus == .partial,
                  "session completes with partial status")

    // double commit refuses
    do {
        try store.commitResult(good)
        Harness.check(false, "second commit accepted")
    } catch let error as SessionError {
        Harness.check(error == .notTheWriter(sessionID.uuidString), "expected notTheWriter, got \(error)")
    }

    // export validates binding and refuses an existing destination
    let destination = URL(fileURLWithPath: outputPath)
    try? FileManager.default.removeItem(at: destination)
    let exported = try store.exportResult(of: finished, to: destination)
    Harness.check(exported.status == .partial && exported.items.count == 2, "exported result matches")
    let decoded = try JSONDecoder().decode(
        SessionResult.self, from: Data(contentsOf: destination))
    Harness.check(decoded == exported, "exported file decodes to the same result")
    do {
        _ = try store.exportResult(of: finished, to: destination)
        Harness.check(false, "second export accepted over existing output")
    } catch let error as SessionError {
        Harness.check(error == .outputExists(outputPath), "expected outputExists, got \(error)")
    }
}

func testLegacySubmittedResultExport() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let store = SessionStore(root: temp)
    let input = makeInput([makeQuestion(), makeQuestion(id: "q2")])
    let record = try store.createSession(
        input: input, inputPath: "synthetic", outputPath: temp.appendingPathComponent("legacy.json").path)
    let legacy = SessionResult(
        schemaVersion: 1, sessionID: input.sessionID, status: .submitted,
        items: [
            ResultItem(question: input.questions[0], answerState: .answered, answerText: "Old answer"),
            ResultItem(question: input.questions[1], answerState: .unanswered, answerText: nil),
        ])
    try store.commitResult(legacy)
    let exported = try store.exportResult(
        of: try store.loadRecord(input.sessionID),
        to: URL(fileURLWithPath: record.outputPath))
    Harness.check(exported == legacy,
                  "legacy completed results remain exportable without weakening new-result validation")
}

func testLocks() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let lock = SessionLock(fileURL: temp.appendingPathComponent("wait.lock"))

    try lock.acquire()
    // a lock held by this process is live, so a second acquire refuses
    do {
        try lock.acquire()
        Harness.check(false, "second acquire accepted")
    } catch let error as SessionError {
        Harness.check(error == .sessionBusy("wait.lock", pid: ProcessInfo.processInfo.processIdentifier),
                      "expected sessionBusy, got \(error)")
    }
    Harness.check(lock.releaseIfMine(), "releasing own lock succeeds")
    Harness.check(lock.liveHolder() == nil, "no holder after release")
    // foreign lock file
    try Data("999999999\n".utf8).write(to: lock.fileURL)
    Harness.check(lock.liveHolder() == nil, "dead pid yields no live holder")
    Harness.check(!lock.releaseIfMine(), "cannot release a foreign lock")
}


// MARK: - transcript cleaner and device resolution tests

func testTranscriptCleaner() {
    Harness.check(TranscriptCleaner.clean("Пробную встречу назначь на понедельник {\n}")
        == "Пробную встречу назначь на понедельник", "dictation markup stripped")
    Harness.check(TranscriptCleaner.clean("ответ  {\n}") == "ответ", "markup after text")
    Harness.check(TranscriptCleaner.clean("  a\n\nb\tc ") == "a b c", "whitespace collapsed")
    Harness.check(TranscriptCleaner.clean("") == "", "empty stays empty")
    Harness.check(TranscriptCleaner.clean("{}") == "", "pure markup becomes empty")
    Harness.check(TranscriptCleaner.clean("Иван Петрович") == "Иван Петрович", "clean text unchanged")
}

func testDeviceResolution() {
    let devices = [
        (uid: "webcam", name: "Insta360 Link 2 Pro", isDefault: false),
        (uid: "satechi", name: "Satechi Headphone Stand", isDefault: true),
    ]
    Harness.check(resolveDeviceUID(stored: "satechi", availableDevices: devices)?.uid
        == "satechi", "stored device wins while available")
    Harness.check(resolveDeviceUID(stored: "ghost", availableDevices: devices)?.uid
        == "satechi", "missing stored device falls back to the system default")
    Harness.check(resolveDeviceUID(stored: nil, availableDevices: devices)?.uid
        == "satechi", "no stored device falls back to the system default")
    let withoutDefault = [(uid: "webcam", name: "Insta360", isDefault: false)]
    Harness.check(resolveDeviceUID(stored: "ghost", availableDevices: withoutDefault)?.uid
        == "webcam", "fallback lands on the first listed device")
    Harness.check(resolveDeviceUID(stored: nil, availableDevices: []) == nil,
                  "no devices resolve to nothing")
}


func loadAcceptanceFixture() throws -> SessionInput {
    // Tests run from the package root; the fixture is committed source data.
    let candidates = [
        URL(fileURLWithPath: "Examples/acceptance-30.json"),
        URL(fileURLWithPath: "../../Examples/acceptance-30.json"),
    ]
    for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
        return try loadSessionInput(from: candidate)
    }
    throw SessionError.storeError("acceptance fixture missing")
}

/// The acceptance fixture flows through the full core pipeline: validation,
/// session creation, mixed draft states, an interrupted run that resumes, a
/// partial commit, a bound export, and every rejection on the way.
func testAcceptanceFixturePipeline() throws {
    let input = try loadAcceptanceFixture()
    try validateSessionInput(input, limits: InputLimits())
    Harness.check(input.questions.count == 30, "fixture has 30 questions")
    Harness.check(Set(input.questions.map(\.id)).count == 30, "all ids unique")

    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let store = SessionStore(root: temp)
    let outputPath = temp.appendingPathComponent("answers.json").path

    let record = try store.createSession(
        input: input, inputPath: "fixture", outputPath: outputPath)
    Harness.check(record.state == .waiting, "session starts waiting")

    // Draft: first third answered, second third skipped, tail left unanswered.
    var draft = try store.loadDraft(input.sessionID)
    for (index, question) in input.questions.enumerated() {
        if index < 10 {
            draft.entries[question.id] = DraftEntry(
                state: .answered, text: "ответ \(index + 1)", updatedAtUnix: 1)
        } else if index < 20 {
            draft.entries[question.id] = DraftEntry(
                state: .skipped, text: nil, updatedAtUnix: 1)
        }
    }
    try store.saveDraft(draft)

    // The committed result mirrors the draft; the tail exports as unanswered.
    let items = input.questions.map { question -> ResultItem in
        if let entry = draft.entries[question.id] {
            switch entry.state {
            case .answered: return .init(question: question, answerState: .answered, answerText: entry.text)
            case .skipped: return .init(question: question, answerState: .skipped, answerText: nil)
            default: return .init(question: question, answerState: .unanswered, answerText: nil)
            }
        }
        return .init(question: question, answerState: .unanswered, answerText: nil)
    }
    let result = SessionResult(
        schemaVersion: 1, sessionID: input.sessionID, status: .partial, items: items)
    try validateSessionResult(result, against: input)
    try store.commitResult(result)

    let finished = try store.loadRecord(input.sessionID)
    Harness.check(finished.resultStatus == .partial, "partial commit recorded")

    let destination = URL(fileURLWithPath: outputPath)
    let exported = try store.exportResult(of: finished, to: destination)
    Harness.check(exported.items.count == 30, "export carries all 30 items")
    Harness.check(exported.items.first!.answerState == .answered
        && exported.items[9].answerState == .answered
        && exported.items[10].answerState == .skipped
        && exported.items[19].answerState == .skipped
        && exported.items[29].answerState == .unanswered,
        "export preserves draft states and order")
    Harness.check((exported.items.first!.question.sourceRef != nil)
        == (input.questions.first!.sourceRef != nil),
        "source refs survive the round trip")

    // Second writer and replay guards on the finished session.
    do {
        let duplicate = try store.createSession(
            input: input, inputPath: "again", outputPath: outputPath)
        _ = duplicate
        Harness.check(false, "duplicate session accepted")
    } catch { Harness.check(true, "") }
    do {
        _ = try store.exportResult(of: finished, to: destination)
        Harness.check(false, "replayed export accepted")
    } catch let error as SessionError {
        Harness.check(error == .outputExists(outputPath), "replay refuses: \(error)")
    }

    // A stale result with the wrong session id never commits.
    let stale = SessionResult(
        schemaVersion: 1, sessionID: UUID(), status: .submitted,
        items: result.items)
    do {
        try validateSessionResult(stale, against: input)
        Harness.check(false, "stale session id passed binding")
    } catch { Harness.check(true, "") }
}

// MARK: - entry point

let tests: [() throws -> Void] = [
    testValidInputPasses,
    testRejectsUnsupportedSchemaVersion,
    testRejectsUnsupportedLocale,
    testRejectsEmptyQuestions,
    testRejectsTooManyQuestions,
    testRejectsDuplicateQuestionIDs,
    testRejectsEmptyIDsAndPrompts,
    testRejectsLimitExceededFields,
    testRejectsChoiceProblems,
    testQuestionTitle,
    testResultChoiceID,
    testLoadFromDisk,
    testResultBinding,
    testResultStatusMatchesItems,
    testErrorDescriptions,
    testStrictModelDecoding,
    testLoadInputEdgeCases,
    testStoreEnvironmentAndPaths,
    testStoreSummariesAndRecoveryEdges,
    testAtomicFilesAndExportFailures,
    testLockParsingEdges,
    testStoreLifecycle,
    testLegacySubmittedResultExport,
    testLocks,
    testTranscriptCleaner,
    testDeviceResolution,
    testAcceptanceFixturePipeline,
]

do {
    for test in tests {
        do { try test() } catch let error {
            Harness.failures += 1
            print("FAIL test threw: \(error)")
            Harness.checks += 1
        }
    }
    try Harness.summary("core tests")
} catch {
    exit(1)
}
