import Foundation
@testable import VoiceQuestionsCore

func testErrorDescriptions() {
    let id = sessionID.uuidString
    let sessionErrors: [(SessionError, String)] = [
        (.sessionNotFound(id), "No session"),
        (.sessionAlreadyExists(id), "already exists"),
        (.sessionBusy("app.lock", pid: 42), "42"),
        (.notTheWriter(id), "another writer"),
        (.outputExists("/tmp/out.json"), "already exists"),
        (.resultSessionMismatch(resultID: "one", inputID: "two"), "does not match"),
        (.resultShapeMismatch(detail: "wrong order"), "wrong order"),
        (.storeError("disk failed"), "disk failed"),
        (.appNotInstalled("/tmp/App.app"), "App.app"),
    ]
    for (error, fragment) in sessionErrors {
        Harness.check(error.description.contains(fragment), "SessionError description: \(error)")
    }

    let validationErrors: [(ValidationError, String)] = [
        (.emptyFile, "empty"),
        (.tooLarge(actualBytes: 20, limitBytes: 10), "20"),
        (.malformedJSON("bad json"), "bad json"),
        (.unsupportedSchemaVersion(9), "9"),
        (.unsupportedLocale("en-US"), "en-US"),
        (.noQuestions, "empty"),
        (.tooManyQuestions(actual: 8, limit: 5), "8"),
        (.duplicateQuestionID("q1"), "q1"),
        (.emptyQuestionID, "empty"),
        (.emptyPrompt, "empty"),
        (.limitExceeded(field: "prompt", actualBytes: 20, limitBytes: 10), "prompt"),
        (.invalidChoice(questionID: "q1", reason: "bad choice"), "bad choice"),
        (.tooManyChoices(questionID: "q1", actual: 4, limit: 3), "4"),
        (.duplicateChoiceID(questionID: "q1", choiceID: "a"), "a"),
    ]
    for (error, fragment) in validationErrors {
        Harness.check(error.description.localizedCaseInsensitiveContains(fragment),
                      "ValidationError description: \(error)")
    }
}

func expectDecodeFailure<T: Decodable>(_ type: T.Type, _ json: String, _ why: String) {
    do {
        _ = try JSONDecoder().decode(type, from: Data(json.utf8))
        Harness.check(false, "\(why): malformed model decoded")
    } catch {
        Harness.check(true, "")
    }
}

func testStrictModelDecoding() throws {
    expectDecodeFailure(QuestionChoice.self, #"{"id":"a"}"#, "choice missing label")
    expectDecodeFailure(QuestionChoice.self, #"{"id":"a","label":"A","extra":true}"#, "choice unknown key")
    expectDecodeFailure(Question.self, #"{"id":"q1"}"#, "question missing prompt")
    expectDecodeFailure(Question.self, #"{"id":"q1","prompt":"Q","extra":true}"#, "question unknown key")
    expectDecodeFailure(SessionInput.self, #"{"schema_version":1}"#, "input missing keys")
    expectDecodeFailure(SessionInput.self,
        #"{"schema_version":1,"session_id":"3b9e2668-7706-43c9-bf45-158457ec3456","locale":"ru-RU","questions":[],"extra":true}"#,
        "input unknown key")
    expectDecodeFailure(ResultItem.self,
        #"{"question":{"id":"q1","prompt":"Q"},"answer_state":"answered"}"#,
        "result item missing answer_text")
    expectDecodeFailure(ResultItem.self,
        #"{"question":{"id":"q1","prompt":"Q"},"answer_state":"answered","answer_text":null,"extra":0}"#,
        "result item unknown key")

    let original = ResultItem(
        question: makeQuestion(context: nil, choices: nil, sourceRef: nil),
        answerState: .answered, answerText: "synthetic")
    let decoded = try JSONDecoder().decode(ResultItem.self, from: JSONEncoder().encode(original))
    Harness.check(decoded == original, "result item JSON round trip")
}

func testLoadInputEdgeCases() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let url = temp.appendingPathComponent("questions.json")

    try Data().write(to: url)
    expectLoadError(.emptyFile, url, "empty file")

    let missing = temp.appendingPathComponent("missing.json")
    do {
        _ = try loadSessionInput(from: missing)
        Harness.check(false, "missing input file decoded")
    } catch let error as ValidationError {
        guard case .malformedJSON = error else {
            Harness.check(false, "missing file produced \(error)")
            return
        }
        Harness.check(true, "")
    }
}

func expectLoadError(_ expected: ValidationError, _ url: URL, _ why: String) {
    do {
        _ = try loadSessionInput(from: url, limits: limits)
        Harness.check(false, "\(why): expected \(expected)")
    } catch let error as ValidationError {
        Harness.check(error == expected, "\(why): expected \(expected), got \(error)")
    } catch {
        Harness.check(false, "\(why): unexpected \(error)")
    }
}

func testStoreEnvironmentAndPaths() {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }

    setenv("VOICE_QUESTIONS_STORE_DIR", temp.path, 1)
    Harness.check(SessionStore().root.path == temp.path, "environment override selects store root")
    setenv("VOICE_QUESTIONS_STORE_DIR", "", 1)
    Harness.check(SessionStore().root.path.contains("Library/Application Support/VoiceQuestions/sessions"),
                  "empty override uses default root")
    unsetenv("VOICE_QUESTIONS_STORE_DIR")
    Harness.check(SessionStore(root: temp) == SessionStore(root: temp), "explicit roots are comparable")

    let store = SessionStore(root: temp)
    Harness.check(store.appLock(sessionID).fileURL.lastPathComponent == "app.lock"
        && store.waitLock(sessionID).fileURL.lastPathComponent == "wait.lock",
        "app and wait locks have distinct paths")
    Harness.check(store.inputURL(sessionID).lastPathComponent == "input.json"
        && store.recordURL(sessionID).lastPathComponent == "session.json"
        && store.draftURL(sessionID).lastPathComponent == "draft.json"
        && store.resultURL(sessionID).lastPathComponent == "result.json",
        "session file paths are stable")
}

func makeStoreInput(_ id: UUID) -> SessionInput {
    SessionInput(schemaVersion: 1, sessionID: id, locale: "ru-RU", questions: [makeQuestion()])
}

func testStoreSummariesAndRecoveryEdges() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let store = SessionStore(root: temp)
    let first = UUID()
    let second = UUID()
    _ = try store.createSession(input: makeStoreInput(first), inputPath: "one", outputPath: "out-one")
    _ = try store.createSession(input: makeStoreInput(second), inputPath: "two", outputPath: "out-two")
    try Data("corrupt second draft".utf8).write(to: store.draftURL(second))
    let missingDraft = try store.loadDraft(UUID())
    Harness.check(missingDraft.entries.isEmpty, "missing draft loads as an empty draft")

    var draft = SessionDraft(sessionID: first)
    draft.entries = [
        "answered": DraftEntry(state: .answered, text: "A", updatedAtUnix: 1),
        "skipped": DraftEntry(state: .skipped, text: nil, updatedAtUnix: 1),
        "draft": DraftEntry(state: .draft, text: "D", updatedAtUnix: 1),
        "empty": DraftEntry(state: .unanswered, text: nil, updatedAtUnix: 1),
    ]
    try store.saveDraft(draft)
    Thread.sleep(forTimeInterval: 0.01)
    var firstRecord = try store.loadRecord(first)
    try store.updateRecord(firstRecord)

    let corrupt = UUID()
    try FileManager.default.createDirectory(
        at: store.sessionDirectory(corrupt), withIntermediateDirectories: true)
    try Data("broken".utf8).write(to: store.recordURL(corrupt))
    try FileManager.default.createDirectory(
        at: temp.appendingPathComponent("not-a-uuid"), withIntermediateDirectories: false)
    try Data("file".utf8).write(to: temp.appendingPathComponent("plain-file"))

    let summaries = try store.listSummaries()
    Harness.check(summaries.count == 2, "corrupt records are skipped in summaries")
    Harness.check(summaries.first?.id == first, "summaries are newest first")
    Harness.check(summaries.first?.answered == 1 && summaries.first?.skipped == 1
        && summaries.first?.drafts == 1, "summary counts all draft states")
    Harness.check(summaries.first { $0.id == second }?.answered == 0,
                  "corrupt draft contributes zero counts without dropping the session")
    Harness.check(Set(try store.existingSessionIDs()) == Set([first, second, corrupt]),
                  "directory scan keeps only UUID directories")

    store.removeWaitingSession(second)
    Harness.check(!store.sessionExists(second), "failed launch cleanup removes waiting session")
    firstRecord.state = .drafting
    try store.updateRecord(firstRecord)
    store.removeWaitingSession(first)
    Harness.check(store.sessionExists(first), "cleanup preserves drafting session")
    store.removeWaitingSession(UUID())
    Harness.check(true, "cleanup ignores unknown session")

    do {
        _ = try store.loadRecord(second)
        Harness.check(false, "missing record loaded")
    } catch let error as SessionError {
        Harness.check(error == .sessionNotFound(second.uuidString), "missing record error")
    }
    do {
        _ = try store.loadRecord(corrupt)
        Harness.check(false, "corrupt record loaded")
    } catch { Harness.check(true, "") }

    try Data("bad draft".utf8).write(to: store.draftURL(first))
    do {
        _ = try store.loadDraft(first)
        Harness.check(false, "corrupt draft loaded")
    } catch { Harness.check(true, "") }
    try Data("bad input".utf8).write(to: store.inputURL(first))
    do {
        _ = try store.loadInput(first)
        Harness.check(false, "corrupt input loaded")
    } catch { Harness.check(true, "") }
    Harness.check(try store.loadResult(first) == nil, "missing result is nil")
    try Data("bad result".utf8).write(to: store.resultURL(first))
    do {
        _ = try store.loadResult(first)
        Harness.check(false, "corrupt result loaded")
    } catch { Harness.check(true, "") }
}

func testAtomicFilesAndExportFailures() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let file = temp.appendingPathComponent("value.json")

    try AtomicFile.writeJSON(["value": 1], to: file, pretty: false, permissions: 0o640)
    Harness.check(try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: file))["value"] == 1,
                  "non-pretty JSON writes and decodes")
    try AtomicFile.write(Data("replacement".utf8), to: file)
    Harness.check(try String(contentsOf: file, encoding: .utf8) == "replacement",
                  "existing file is atomically replaced")
    let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    Harness.check(permissions == 0o600, "atomic writes default to user-only permissions")

    let nested = temp.appendingPathComponent("a/b", isDirectory: true)
    try AtomicFile.ensureDirectory(nested)
    try AtomicFile.ensureDirectory(nested)
    Harness.check((try FileManager.default.attributesOfItem(atPath: nested.path)[.posixPermissions] as? Int) == 0o700,
                  "created directories are user-only")

    let plainFile = temp.appendingPathComponent("plain")
    try Data("x".utf8).write(to: plainFile)
    do {
        try AtomicFile.ensureDirectory(plainFile)
        Harness.check(false, "file accepted as directory")
    } catch { Harness.check(true, "") }
    do {
        try AtomicFile.write(Data("x".utf8), to: plainFile.appendingPathComponent("child"))
        Harness.check(false, "write below a plain file succeeded")
    } catch { Harness.check(true, "") }

    let store = SessionStore(root: temp.appendingPathComponent("store"))
    let id = UUID()
    var record = try store.createSession(
        input: makeStoreInput(id), inputPath: "in", outputPath: "out")
    record.state = .complete
    record.resultStatus = .partial
    try store.updateRecord(record)
    do {
        _ = try store.exportResult(of: record, to: temp.appendingPathComponent("result.json"))
        Harness.check(false, "complete session without result exported")
    } catch { Harness.check(true, "") }
}

func testLockParsingEdges() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let lock = SessionLock(fileURL: temp.appendingPathComponent("test.lock"))
    Harness.check(lock.liveHolder() == nil, "missing lock has no holder")

    for invalid in [Data(), Data("not-a-pid\n".utf8), Data("-1\n".utf8), Data("0\n".utf8)] {
        try invalid.write(to: lock.fileURL)
        Harness.check(lock.liveHolder() == nil, "invalid pid lock has no live holder")
    }
    let own = Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
    try own.write(to: lock.fileURL)
    Harness.check(lock.liveHolder() == ProcessInfo.processInfo.processIdentifier,
                  "current pid is a live holder")
    Harness.check(lock.releaseIfMine(), "owned lock releases")
    Harness.check(!lock.releaseIfMine(), "missing lock is not owned")

    try lock.acquire()
    do {
        try lock.acquire()
        Harness.check(false, "live lock acquired twice")
    } catch { Harness.check(true, "") }
    Harness.check(lock.releaseIfMine(), "acquired lock releases")
}
