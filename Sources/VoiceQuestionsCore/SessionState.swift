import Foundation

/// Errors shared by the CLI and the app. Mapping to CLI exit codes is documented
/// in the README; every case stays distinguishable.
public enum SessionError: Error, Equatable, Sendable, CustomStringConvertible {
    case sessionNotFound(String)
    case sessionAlreadyExists(String)
    case sessionBusy(String, pid: pid_t)
    case notTheWriter(String)
    case outputExists(String)
    case resultSessionMismatch(resultID: String, inputID: String)
    case resultShapeMismatch(detail: String)
    case storeError(String)
    case appNotInstalled(String)

    public var description: String {
        switch self {
        case .sessionNotFound(let id):
            return "No session with id '\(id)' exists in the local store."
        case .sessionAlreadyExists(let id):
            return "Session '\(id)' already exists; a session id is used once."
        case .sessionBusy(let id, let pid):
            return "Session '\(id)' is already held by the running process \(pid)."
        case .notTheWriter(let id):
            return "Session '\(id)' is held by another writer, refusing to write."
        case .outputExists(let path):
            return "Output file '\(path)' already exists; the result is only written once."
        case .resultSessionMismatch(let resultID, let inputID):
            return "Result session_id '\(resultID)' does not match session '\(inputID)'."
        case .resultShapeMismatch(let detail):
            return "The result does not match the source batch: \(detail)"
        case .storeError(let detail):
            return "Persistent session storage failed: \(detail)"
        case .appNotInstalled(let path):
            return "The Voice Questions app was not found at '\(path)'."
        }
    }
}

/// Persistent lifecycle of a session as stored in `session.json`.
public enum SessionState: String, Codable, Equatable, Sendable {
    /// Created by the launcher, the app has not taken over yet.
    case waiting
    /// The app holds the session and may be drafting.
    case drafting
    /// The user submitted the batch; the result is committed in the session dir.
    case complete
}

/// The committed result status if the session is complete.
public typealias CommittedStatus = ResultStatus

/// The on-disk session state next to `input.json`.
public struct SessionRecord: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sessionID: UUID
    public var state: SessionState
    /// The committed result status when `state == .complete`.
    public var resultStatus: CommittedStatus?
    /// Absolute destination the initiating agent asked for.
    public var outputPath: String
    /// Absolute path of the original input file, kept for provenance.
    public var inputPath: String
    public var createdAtUnix: Double
    public var updatedAtUnix: Double

    public init(sessionID: UUID, state: SessionState, resultStatus: CommittedStatus?,
                outputPath: String, inputPath: String, createdAtUnix: Double, updatedAtUnix: Double) {
        self.schemaVersion = exchangeSchemaVersion
        self.sessionID = sessionID
        self.state = state
        self.resultStatus = resultStatus
        self.outputPath = outputPath
        self.inputPath = inputPath
        self.createdAtUnix = createdAtUnix
        self.updatedAtUnix = updatedAtUnix
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sessionID = "session_id"
        case state
        case resultStatus = "result_status"
        case outputPath = "output_path"
        case inputPath = "input_path"
        case createdAtUnix = "created_at_unix"
        case updatedAtUnix = "updated_at_unix"
    }
}

/// Per-question draft state persisted while the interview is running.
public enum DraftEntryState: String, Codable, Equatable, Sendable {
    case unanswered
    case draft
    case answered
    case skipped
}

public struct DraftEntry: Codable, Equatable, Sendable {
    public var state: DraftEntryState
    public var text: String?
    public var updatedAtUnix: Double
    /// File name (inside the session directory) of the latest local audio
    /// recording for playback and draft recovery; removed on submit/discard.
    public var audioFile: String?
    /// The offered choice the answer was taken from, when it came from a choice button.
    public var choiceID: String?

    public init(state: DraftEntryState, text: String?, updatedAtUnix: Double,
                audioFile: String? = nil, choiceID: String? = nil) {
        self.state = state
        self.text = text
        self.updatedAtUnix = updatedAtUnix
        self.audioFile = audioFile
        self.choiceID = choiceID
    }

    private enum CodingKeys: String, CodingKey {
        case state
        case text
        case updatedAtUnix = "updated_at_unix"
        case audioFile = "audio_file"
        case choiceID = "choice_id"
    }
}

/// The autosaved draft, keyed by question id. Kept in the session directory and
/// separate from the final output path.
public struct SessionDraft: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sessionID: UUID
    public var entries: [String: DraftEntry]
    /// Input device uid chosen in the toolbar; kept across resumes while the
    /// device is still available. nil = system default.
    public var inputDeviceUID: String?

    public init(sessionID: UUID, entries: [String: DraftEntry] = [:],
                inputDeviceUID: String? = nil) {
        self.schemaVersion = exchangeSchemaVersion
        self.sessionID = sessionID
        self.entries = entries
        self.inputDeviceUID = inputDeviceUID
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sessionID = "session_id"
        case entries
        case inputDeviceUID = "input_device_uid"
    }
}

/// Locks guard against a second writer. A lock file holds the owning pid; the
/// holder is considered alive if that pid still exists.
public struct SessionLock: Sendable {
    let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Returns the pid of a live holder, if any.
    public func liveHolder() -> pid_t? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let pid = parsePID(data)
        guard let pid, processIsAlive(pid) else { return nil }
        return pid
    }

    /// Takes the lock if it is free or held by a dead pid. Throws when a live
    /// holder exists.
    public func acquire() throws {
        if let pid = liveHolder() {
            throw SessionError.sessionBusy(fileURL.lastPathComponent, pid: pid)
        }
        let payload = Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
        try AtomicFile.write(payload, to: fileURL)
    }

    /// Releases the lock only when this process owns it. Returns false when the
    /// lock was taken elsewhere.
    @discardableResult
    public func releaseIfMine() -> Bool {
        guard let data = try? Data(contentsOf: fileURL),
              parsePID(data) == ProcessInfo.processInfo.processIdentifier else {
            return false
        }
        try? FileManager.default.removeItem(at: fileURL)
        return true
    }
}

func parsePID(_ data: Data) -> pid_t? {
    guard let text = String(data: data, encoding: .utf8),
          let line = text.split(separator: "\n").first,
          let pid = pid_t(line.trimmingCharacters(in: .whitespaces))
    else { return nil }
    return pid > 0 ? pid : nil
}

func processIsAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0
}
