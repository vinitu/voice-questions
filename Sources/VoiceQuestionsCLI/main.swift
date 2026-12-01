import AppKit
import Darwin
import Foundation
import VoiceQuestionsCore

// Exit codes are documented in the README:
// 0   success
// 64  EX_USAGE        bad arguments
// 65  EX_DATAERR      invalid session input
// 66  EX_NOINPUT      missing input file or unknown session
// 69  EX_UNAVAILABLE  the app bundle is missing or failed to launch
// 70  EX_SOFTWARE     unexpected internal error
// 73  EX_CANTCREAT    session exists, another writer holds it, or output exists
// 74  EX_IOERR        a write failed
// 75  EX_TEMPFAIL     the wait timed out; the session stays resumable
// 130 cancelled by signal; the session stays resumable

let defaultTimeoutSeconds = 3600.0

let usage = """
Usage: voice-questions <command> [options]

Commands:
  run --input <questions.json> --output <answers.json> [--timeout <seconds>]
      Validate the question batch, create the session, open the app and wait
      for the user to submit the reviewed answers. On success the result is
      written atomically to the output path. The original output path is kept
      with the session, so a timed-out wait can be resumed later.
  resume <session-id> [--timeout <seconds>]
      Find an existing session by id and wait on its original output
      destination. Reopen an unfinished session when no interview is active.
  status <session-id>
      Print one machine-readable line describing the session state.
  --help, -h        Show this help.
  --version         Print the version.

Exit codes:
  0 success; 64 bad arguments; 65 invalid input; 66 unknown session or missing
  input file; 69 app missing or failed to launch; 70 internal error;
  73 session or output already exists, or another writer holds the session;
  74 write failure; 75 wait timed out; 130 cancelled by signal.

A cancelled or timed-out wait leaves the session and its draft resumable.
The output file is written exactly once, only after explicit submission.
"""

// MARK: - argument helpers

func exitWithUsage(_ message: String) -> Never {
    let text = "\(message)\n\n\(usage)\n"
    FileHandle.standardError.write(Data(text.utf8))
    exit(EX_USAGE)
}

func expandPath(_ path: String) -> String {
    let expanded = (path as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") {
        return (expanded as NSString).standardizingPath
    }
    let cwd = FileManager.default.currentDirectoryPath as NSString
    return cwd.appendingPathComponent(expanded) as String
}

func parseID(_ raw: String?, for command: String) -> UUID {
    guard let raw, let id = UUID(uuidString: raw) else {
        exitWithUsage("\(command) needs a valid session id.")
    }
    return id
}

func parseTimeout(_ raw: String?) -> Double {
    guard let raw else { return defaultTimeoutSeconds }
    guard let seconds = Double(raw), seconds > 0 else {
        exitWithUsage("--timeout must be a positive number of seconds, got '\(raw)'.")
    }
    return seconds
}

func flagValue(_ name: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
        return nil
    }
    return arguments[index + 1]
}

func parseRunArguments(_ arguments: [String]) -> (input: String, output: String, timeout: Double) {
    var input: String?
    var output: String?
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--input" {
            guard index + 1 < arguments.count else { exitWithUsage("--input needs a path argument.") }
            input = arguments[index + 1]
            index += 2
        } else if argument == "--output" {
            guard index + 1 < arguments.count else { exitWithUsage("--output needs a path argument.") }
            output = arguments[index + 1]
            index += 2
        } else if argument == "--timeout" {
            guard index + 1 < arguments.count else { exitWithUsage("--timeout needs a seconds argument.") }
            _ = parseTimeout(arguments[index + 1])
            index += 2
        } else {
            exitWithUsage("Unknown argument '\(argument)' for run.")
        }
    }
    guard let resolvedInput = input else { exitWithUsage("run needs --input <questions.json>.") }
    guard let resolvedOutput = output else { exitWithUsage("run needs --output <answers.json>.") }
    return (resolvedInput, resolvedOutput, parseTimeout(flagValue("--timeout", in: arguments)))
}

// MARK: - cancellation

/// Set by the signal handler (async-signal-safe single store) and checked by
/// the wait loop. `usleep` returns early on the interrupt, so cancellation is
/// seen within milliseconds.
nonisolated(unsafe) var cancelRequested: Int32 = 0

private func handleSignal(_ sig: Int32) {
    cancelRequested = 1
}

func installSignalHandlers() {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, handleSignal)
    }
}

// MARK: - waiting

enum WaitOutcome {
    case submitted(record: SessionRecord)
    case cancelled
}

/// Polls the session until it is complete, the wait is cancelled, or the
/// countdown expires. The session and its draft survive every non-success exit.
func waitForSession(_ id: UUID, store: SessionStore, timeout: Double) -> WaitResult {
    installSignalHandlers()
    let deadline = Date().addingTimeInterval(timeout)

    while true {
        if cancelRequested != 0 { return .cancelled }
        do {
            let record = try store.loadRecord(id)
            if record.state == .complete {
                guard try store.loadResult(id) != nil else {
                    exitWithFailure(.writeFailure)
                }
                return .completed(record)
            }
        } catch let error as SessionError {
            if case .sessionNotFound = error {
                exitWithFailure(.unknownSession(id.uuidString))
            }
            exitWithFailure(.internalError(error))
        } catch {
            exitWithFailure(.internalError(error))
        }
        if Date() >= deadline { return .timedOut }
        usleep(500_000)
    }
}

enum WaitResult {
    case completed(SessionRecord)
    case cancelled
    case timedOut
}

// MARK: - failures

enum Failure {
    case invalidInput(ValidationError)
    case missingInput(String)
    case unknownSession(String)
    case sessionExists(String)
    case outputExists(String)
    case busy(String, pid: pid_t)
    case writeFailure
    case appUnavailable(String)
    case timedOut(String)
    case internalMessage(String)
    case internalError(Error)
}

func exitWithFailure(_ failure: Failure) -> Never {
    let code: Int32
    let message: String
    switch failure {
    case .invalidInput(let error):
        code = EX_DATAERR
        message = String(describing: error)
    case .missingInput(let path):
        code = EX_NOINPUT
        message = "Input file not found: \(path)"
    case .unknownSession(let id):
        code = EX_NOINPUT
        message = "No session with id '\(id)'. Use voice-questions run to create one."
    case .sessionExists(let id):
        code = EX_CANTCREAT
        message = "Session '\(id)' already exists. Use resume or status instead of run."
    case .outputExists(let path):
        code = EX_CANTCREAT
        message = "Output '\(path)' already exists; a result is only written once. "
            + "Pick a different --output or delete the file deliberately."
    case .busy(let id, let pid):
        code = EX_CANTCREAT
        message = "Session '\(id)' is already held by the process \(pid)."
    case .writeFailure:
        code = EX_IOERR
        message = "Writing or reading the session store failed."
    case .appUnavailable(let detail):
        code = EX_UNAVAILABLE
        message = detail
    case .timedOut(let id):
        code = EX_TEMPFAIL
        message = """
        Timed out before the session '\(id)' was submitted. \
        The draft is kept; resume with: voice-questions resume \(id)
        """
    case .internalMessage(let detail):
        code = EX_SOFTWARE
        message = detail
    case .internalError(let error):
        code = EX_SOFTWARE
        message = "Unexpected error: \(error)"
    }
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(code)
}

// MARK: - launching the app

/// Locates the signed app bundle for launching. `$VOICE_QUESTIONS_APP_BUNDLE`
/// wins, then a bundle next to the repository (`dist/`), then per-user and
/// system application installations.
func locateAppBundle() -> URL? {
    if let override = ProcessInfo.processInfo.environment["VOICE_QUESTIONS_APP_BUNDLE"],
       !override.isEmpty {
        let url = URL(fileURLWithPath: expandPath(override))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    let candidates = [
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("dist/Voice Questions.app"),
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Voice Questions.app"),
        URL(fileURLWithPath: "/Applications/Voice Questions.app"),
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
}

func launchApp(for sessionID: UUID) async throws {
    guard let bundle = locateAppBundle() else {
        throw SessionError.appNotInstalled(
            "no Voice Questions.app in dist/, ~/Applications, /Applications "
                + "or $VOICE_QUESTIONS_APP_BUNDLE")
    }
    let binary = bundle.appendingPathComponent("Contents/MacOS/VoiceQuestions")
    guard FileManager.default.fileExists(atPath: binary.path) else {
        throw SessionError.appNotInstalled(bundle.path)
    }

    // One window: another app instance already serving any session wins.
    let store = SessionStore()
    for summary in try store.listSummaries() {
        let holder = store.appLock(summary.id).liveHolder()
        if holder != nil, summary.state != .complete {
            throw SessionError.appNotInstalled(
                "interview window already open (session \(summary.id.uuidString.prefix(8)), pid \(holder!))")
        }
    }

    guard let bundleIdentifier = Bundle(url: bundle)?.bundleIdentifier else {
        throw SessionError.appNotInstalled("missing bundle identifier in \(bundle.path)")
    }
    if let existing = NSWorkspace.shared.runningApplications.first(where: {
        $0.bundleIdentifier == bundleIdentifier && !$0.isTerminated
    }) {
        // A successful submission releases the session lock before the app
        // process exits. Give that short termination window a chance to finish
        // so an immediately following run does not reject a completed app.
        let terminationDeadline = Date().addingTimeInterval(3)
        func isExistingProcessRunning() -> Bool {
            if kill(existing.processIdentifier, 0) == 0 { return true }
            return errno != ESRCH
        }
        while isExistingProcessRunning() && Date() < terminationDeadline {
            if cancelRequested != 0 { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if cancelRequested != 0 { return }
        guard !isExistingProcessRunning() else {
            throw SessionError.appNotInstalled(
                "Voice Questions is already open without an active interview (pid \(existing.processIdentifier)); close its window and retry")
        }
    }

    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = ["--session", sessionID.uuidString]
    if let storeDirectory = ProcessInfo.processInfo.environment["VOICE_QUESTIONS_STORE_DIR"] {
        configuration.environment = ["VOICE_QUESTIONS_STORE_DIR": storeDirectory]
    }

    let application: NSRunningApplication
    do {
        application = try await NSWorkspace.shared.openApplication(
            at: bundle, configuration: configuration)
    } catch {
        throw SessionError.appNotInstalled("cannot open \(bundle.path): \(error)")
    }

    // LaunchServices may report a successful process launch before the app has
    // parsed --session or claimed the session. Do not start the long wait until
    // that attachment is visible in the shared store.
    let deadline = Date().addingTimeInterval(30)
    while Date() < deadline {
        if cancelRequested != 0 { return }
        if store.appLock(sessionID).liveHolder() != nil {
            return
        }
        if let record = try? store.loadRecord(sessionID), record.state == .complete {
            return
        }
        if application.isTerminated {
            throw SessionError.appNotInstalled(
                "Voice Questions quit before attaching to session \(sessionID.uuidString)")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    if cancelRequested != 0 { return }
    throw SessionError.appNotInstalled(
        "Voice Questions launched but did not attach to session \(sessionID.uuidString)")
}

// MARK: - completion printing

func printCompletion(_ result: SessionResult) {
    let answered = result.items.filter { $0.answerState == .answered }.count
    let skipped = result.items.filter { $0.answerState == .skipped }.count
    let unanswered = result.items.filter { $0.answerState == .unanswered }.count
    print("Session \(result.sessionID.uuidString) \(result.status.rawValue): "
        + "answered \(answered), skipped \(skipped), unanswered \(unanswered)")
}

// MARK: - commands

func finishWaiting(_ waitResult: WaitResult, record: SessionRecord,
                   store: SessionStore, waitLock: SessionLock) -> Never {
    switch waitResult {
    case .completed(let completedRecord):
        waitLock.releaseIfMine()
        let destination = URL(fileURLWithPath: completedRecord.outputPath)
        do {
            let result = try store.exportResult(of: completedRecord, to: destination)
            printCompletion(result)
            exit(0)
        } catch let error as SessionError {
            if case .outputExists(let path) = error {
                exitWithFailure(.outputExists(path))
            }
            exitWithFailure(.internalError(error))
        } catch {
            exitWithFailure(.internalError(error))
        }
    case .cancelled:
        waitLock.releaseIfMine()
        let text = """
        Cancelled before the session '\(record.sessionID.uuidString)' was submitted. \
        The draft is kept; check it with: voice-questions status \(record.sessionID.uuidString)
        """
        FileHandle.standardError.write(Data(text.utf8))
        exit(130)
    case .timedOut:
        waitLock.releaseIfMine()
        exitWithFailure(.timedOut(record.sessionID.uuidString))
    }
}

func runCommand(_ arguments: [String]) async -> Never {
    let (inputArgument, outputArgument, timeout) = parseRunArguments(arguments)
    let inputURL = URL(fileURLWithPath: expandPath(inputArgument))
    let outputURL = URL(fileURLWithPath: expandPath(outputArgument))
    let store = SessionStore()

    guard FileManager.default.fileExists(atPath: inputURL.path) else {
        exitWithFailure(.missingInput(inputURL.path))
    }
    if FileManager.default.fileExists(atPath: outputURL.path) {
        exitWithFailure(.outputExists(outputURL.path))
    }

    let input: SessionInput
    do {
        input = try loadSessionInput(from: inputURL)
    } catch let error as ValidationError {
        exitWithFailure(.invalidInput(error))
    } catch {
        exitWithFailure(.invalidInput(.malformedJSON(String(describing: error))))
    }

    let record: SessionRecord
    do {
        record = try store.createSession(
            input: input, inputPath: inputURL.path, outputPath: outputURL.path)
    } catch let error as SessionError {
        switch error {
        case .sessionAlreadyExists:
            exitWithFailure(.sessionExists(input.sessionID.uuidString))
        default:
            exitWithFailure(.internalError(error))
        }
    } catch {
        exitWithFailure(.internalError(error))
    }

    let waitLock = store.waitLock(input.sessionID)
    do {
        try waitLock.acquire()
    } catch let error as SessionError {
        if case .sessionBusy(_, let pid) = error {
            exitWithFailure(.busy(input.sessionID.uuidString, pid: pid))
        }
        exitWithFailure(.internalError(error))
    } catch {
        exitWithFailure(.internalError(error))
    }

    installSignalHandlers()
    do {
        try await launchApp(for: input.sessionID)
    } catch let error as SessionError {
        if cancelRequested != 0 {
            finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
        }
        waitLock.releaseIfMine()
        store.removeWaitingSession(input.sessionID)
        exitWithFailure(.appUnavailable(String(describing: error)))
    } catch {
        if cancelRequested != 0 {
            finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
        }
        waitLock.releaseIfMine()
        store.removeWaitingSession(input.sessionID)
        exitWithFailure(.internalError(error))
    }
    if cancelRequested != 0 {
        finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
    }

    print("Session \(input.sessionID.uuidString) created for \(input.questions.count) "
        + "questions; waiting for the app to submit (timeout \(Int(timeout))s).")

    finishWaiting(
        waitForSession(input.sessionID, store: store, timeout: timeout),
        record: record, store: store, waitLock: waitLock)
}

func resumeCommand(_ arguments: [String]) async -> Never {
    var rawID: String?
    var rawTimeout: String?
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--timeout" {
            guard index + 1 < arguments.count else {
                exitWithUsage("--timeout needs a seconds argument.")
            }
            guard rawTimeout == nil else { exitWithUsage("--timeout may be given once.") }
            rawTimeout = arguments[index + 1]
            _ = parseTimeout(rawTimeout)
            index += 2
        } else if argument.hasPrefix("-") {
            exitWithUsage("Unknown option '\(argument)' for resume.")
        } else {
            guard rawID == nil else { exitWithUsage("resume needs exactly one session id.") }
            rawID = argument
            index += 1
        }
    }
    let id = parseID(rawID, for: "resume")
    let timeout = parseTimeout(rawTimeout)
    let store = SessionStore()

    let record: SessionRecord
    do {
        record = try store.loadRecord(id)
    } catch let error as SessionError {
        if case .sessionNotFound = error {
            exitWithFailure(.unknownSession(id.uuidString))
        }
        exitWithFailure(.internalError(error))
    } catch {
        exitWithFailure(.internalError(error))
    }

    let waitLock = store.waitLock(id)
    do {
        try waitLock.acquire()
    } catch let error as SessionError {
        if case .sessionBusy(_, let pid) = error {
            exitWithFailure(.busy(id.uuidString, pid: pid))
        }
        exitWithFailure(.internalError(error))
    } catch {
        exitWithFailure(.internalError(error))
    }

    installSignalHandlers()
    if record.state != .complete, store.appLock(id).liveHolder() == nil {
        do {
            try await launchApp(for: id)
        } catch let error as SessionError {
            if cancelRequested != 0 {
                finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
            }
            waitLock.releaseIfMine()
            exitWithFailure(.appUnavailable(String(describing: error)))
        } catch {
            if cancelRequested != 0 {
                finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
            }
            waitLock.releaseIfMine()
            exitWithFailure(.internalError(error))
        }
    }
    if cancelRequested != 0 {
        finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
    }

    print("Waiting again for session \(id.uuidString) "
        + "(destination \(record.outputPath), timeout \(Int(timeout))s).")
    finishWaiting(
        waitForSession(id, store: store, timeout: timeout),
        record: record, store: store, waitLock: waitLock)
}

func statusCommand(_ arguments: [String]) -> Never {
    for argument in arguments {
        if argument.hasPrefix("-") {
            exitWithUsage("Unknown option '\(argument)' for status.")
        }
    }
    guard arguments.count == 1 else {
        exitWithUsage("status needs exactly one session id.")
    }
    let id = parseID(arguments.first, for: "status")
    let store = SessionStore()

    let record: SessionRecord
    do {
        record = try store.loadRecord(id)
    } catch let error as SessionError {
        if case .sessionNotFound = error {
            exitWithFailure(.unknownSession(id.uuidString))
        }
        exitWithFailure(.internalError(error))
    } catch {
        exitWithFailure(.internalError(error))
    }

    var state: String
    var pid: pid_t?
    if record.state == .complete {
        state = record.resultStatus?.rawValue ?? "submitted"
    } else if let holder = store.appLock(id).liveHolder() {
        state = "drafting"
        pid = holder
    } else {
        state = "waiting"
    }

    let payload: [String: Any?] = [
        "session_id": id.uuidString,
        "state": state,
        "result_status": record.resultStatus?.rawValue,
        "output_path": record.outputPath,
        "holder_pid": pid == nil ? nil : Int(pid!),
    ]
    guard let data = try? JSONSerialization.data(
        withJSONObject: payload, options: [.sortedKeys]) else {
        exitWithFailure(.internalMessage("status encoding failed"))
    }
    print(String(data: data, encoding: .utf8) ?? "\(state)")
    exit(0)
}

// MARK: - dispatch

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case nil, "--help", "-h":
    print(usage)
case "--version":
    print("voice-questions 0.4.0")
case "run":
    await runCommand(Array(arguments.dropFirst()))
case "resume":
    await resumeCommand(Array(arguments.dropFirst()))
case "status":
    statusCommand(Array(arguments.dropFirst()))
default:
    exitWithUsage("Unknown arguments.")
}
