import Foundation

/// Writes that must never leave a partial file behind. Every persisted file in a
/// session is written through `AtomicFile`: the payload goes to a temporary file
/// in the same directory, then a rename over the destination completes the
/// commit. Permissions are restricted to the current user in every case.
public enum AtomicFile {
    /// Writes `data` to `url`, replacing any previous content atomically. The
    /// file ends up readable only by the current user.
    public static func write(_ data: Data, to url: URL, permissions: Int = 0o600) throws {
        let directory = url.deletingLastPathComponent()
        let temporaryURL = directory.appendingPathComponent(
            ".\(url.lastPathComponent).tmp.\(ProcessInfo.processInfo.processIdentifier)")

        try? FileManager.default.removeItem(at: temporaryURL)
        guard FileManager.default.createFile(
            atPath: temporaryURL.path, contents: data,
            attributes: [.posixPermissions: permissions])
        else {
            throw SessionError.storeError(
                "cannot create temporary file at '\(temporaryURL.path)'")
        }
        do {
            // Set the mode before the atomic rename so a permission error can
            // never be reported after the destination has already changed.
            try FileManager.default.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: temporaryURL.path)
            if FileManager.default.fileExists(atPath: url.path) {
                // replaceItemAt may preserve the destination's old permissions.
                // Tighten them before replacement instead of changing them
                // after the atomic commit.
                try FileManager.default.setAttributes(
                    [.posixPermissions: permissions], ofItemAtPath: url.path)
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw SessionError.storeError("cannot commit '\(url.path)': \(error)")
        }
    }

    /// Encodes a `Codable` value and writes it atomically.
    public static func writeJSON<T: Encodable>(
        _ value: T, to url: URL, pretty: Bool = true, permissions: Int = 0o600
    ) throws {
        let encoder = JSONEncoder()
        if pretty { encoder.outputFormatting = [.prettyPrinted] }
        let data = try encoder.encode(value)
        try write(data, to: url, permissions: permissions)
    }

    /// Guarantees a directory exists; permissions are tightened to user-only
    /// only when this call creates the directory. Pre-existing directories
    /// (like /tmp as an output parent) are left as they are.
    public static func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return
        }
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}

/// Root of the on-disk session store:
/// `~/Library/Application Support/VoiceQuestions/sessions/<uuid>/`.
///
/// The directory sits in the user's own Library, outside repositories and synced
/// folders by macOS convention. Everything below it is user-only (0700 dirs,
/// 0600 files).
public struct SessionStore: Sendable, Equatable {
    public let root: URL

    /// The default root is `~/Library/Application Support/VoiceQuestions/sessions`.
    /// `$VOICE_QUESTIONS_STORE_DIR` overrides it exactly (the variable names the
    /// directory that holds per-session folders); an escape hatch for hermetic
    /// integration tests, not for regular use (the default keeps sessions in
    /// user-only storage outside repositories and synced folders).
    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else if let override = ProcessInfo.processInfo
            .environment["VOICE_QUESTIONS_STORE_DIR"], !override.isEmpty {
            self.root = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
            self.root = support.appendingPathComponent("VoiceQuestions/sessions")
        }
    }

    public func sessionDirectory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    // MARK: Session files

    public func inputURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("input.json")
    }

    public func recordURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("session.json")
    }

    public func draftURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("draft.json")
    }

    public func resultURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("result.json")
    }

    public func appLock(_ id: UUID) -> SessionLock {
        SessionLock(fileURL: sessionDirectory(id).appendingPathComponent("app.lock"))
    }

    public func waitLock(_ id: UUID) -> SessionLock {
        SessionLock(fileURL: sessionDirectory(id).appendingPathComponent("wait.lock"))
    }

    // MARK: Existing sessions

    public func sessionExists(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: recordURL(id).path)
    }

    /// Row for the launcher picker: persistent state plus a draft glance.
    public struct SessionSummary: Equatable, Sendable {
        public let id: UUID
        public let state: SessionState
        public let resultStatus: ResultStatus?
        public let answered: Int
        public let skipped: Int
        public let drafts: Int
        public let updatedAtUnix: Double
    }

    public func listSummaries() throws -> [SessionSummary] {
        var rows: [SessionSummary] = []
        for id in try existingSessionIDs() {
            guard let record = try? loadRecord(id) else { continue }
            let draft = try? loadDraft(id)
            let entries: [String: DraftEntry] = draft?.entries ?? [:]
            rows.append(SessionSummary(
                id: id, state: record.state, resultStatus: record.resultStatus,
                answered: entries.values.filter { $0.state == .answered }.count,
                skipped: entries.values.filter { $0.state == .skipped }.count,
                drafts: entries.values.filter { $0.state == .draft }.count,
                updatedAtUnix: record.updatedAtUnix))
        }
        return rows.sorted { $0.updatedAtUnix > $1.updatedAtUnix }
    }

    public func existingSessionIDs() throws -> [UUID] {
        let contents = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey])
        return contents.filter(\.hasDirectoryPath).compactMap {
            UUID(uuidString: $0.lastPathComponent)
        }
    }

    // MARK: Lifecycle

    /// Creates the session from validated input and keeps the original output
    /// destination in the state. Throws when the session id was already used.
    public func createSession(
        input: SessionInput, inputPath: String, outputPath: String
    ) throws -> SessionRecord {
        guard !sessionExists(input.sessionID) else {
            throw SessionError.sessionAlreadyExists(input.sessionID.uuidString)
        }
        let directory = sessionDirectory(input.sessionID)
        try AtomicFile.ensureDirectory(directory)

        let now = Date().timeIntervalSince1970
        let record = SessionRecord(
            sessionID: input.sessionID, state: .waiting, resultStatus: nil,
            outputPath: outputPath, inputPath: inputPath,
            createdAtUnix: now, updatedAtUnix: now)

        try AtomicFile.writeJSON(input, to: inputURL(input.sessionID))
        try AtomicFile.writeJSON(record, to: recordURL(input.sessionID))
        try AtomicFile.writeJSON(SessionDraft(sessionID: input.sessionID), to: draftURL(input.sessionID))
        return record
    }

    public func loadRecord(_ id: UUID) throws -> SessionRecord {
        let url = recordURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SessionError.sessionNotFound(id.uuidString)
        }
        do {
            return try JSONDecoder().decode(SessionRecord.self, from: Data(contentsOf: url))
        } catch {
            throw SessionError.storeError("corrupt session state at '\(url.path)': \(error)")
        }
    }

    public func loadInput(_ id: UUID) throws -> SessionInput {
        do {
            return try JSONDecoder().decode(
                SessionInput.self, from: Data(contentsOf: inputURL(id)))
        } catch {
            throw SessionError.storeError("corrupt input at '\(inputURL(id).path)': \(error)")
        }
    }

    public func loadDraft(_ id: UUID) throws -> SessionDraft {
        let url = draftURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return SessionDraft(sessionID: id)
        }
        do {
            return try JSONDecoder().decode(SessionDraft.self, from: Data(contentsOf: url))
        } catch {
            throw SessionError.storeError("corrupt draft at '\(url.path)': \(error)")
        }
    }

    public func loadResult(_ id: UUID) throws -> SessionResult? {
        let url = resultURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(SessionResult.self, from: Data(contentsOf: url))
        } catch {
            throw SessionError.storeError("corrupt result at '\(url.path)': \(error)")
        }
    }

    /// Removes a session that has never been opened by the app and holds no
    /// user content (no accepted answers, no draft). Used when the launcher
    /// fails to open the app so a retry does not hit a dead session id.
    public func removeWaitingSession(_ id: UUID) {
        guard let record = try? loadRecord(id), record.state == .waiting else { return }
        try? FileManager.default.removeItem(at: sessionDirectory(id))
    }

    public func updateRecord(_ record: SessionRecord) throws {
        var updated = record
        updated.updatedAtUnix = Date().timeIntervalSince1970
        try AtomicFile.writeJSON(updated, to: recordURL(updated.sessionID))
    }

    /// The app persists its draft; separate from any final output.
    public func saveDraft(_ draft: SessionDraft) throws {
        try AtomicFile.writeJSON(draft, to: draftURL(draft.sessionID))
    }

    /// Commits the final result of a completed interview. The caller must have
    /// validated the result against the session input; this persists it atomically
    /// and marks the record complete. The output destination is written by the
    /// waiting CLI, never here.
    public func commitResult(_ result: SessionResult) throws {
        guard schemaAndIDMatch(result) else {
            throw SessionError.resultSessionMismatch(
                resultID: result.sessionID.uuidString, inputID: result.sessionID.uuidString)
        }
        var record = try loadRecord(result.sessionID)
        guard record.state != .complete else {
            throw SessionError.notTheWriter(result.sessionID.uuidString)
        }
        try AtomicFile.writeJSON(result, to: resultURL(result.sessionID))
        record.state = .complete
        record.resultStatus = result.status
        try updateRecord(record)
    }

    func schemaAndIDMatch(_ result: SessionResult) -> Bool {
        guard result.schemaVersion == exchangeSchemaVersion,
              sessionExists(result.sessionID) else { return false }
        return true
    }

    /// Copies the committed result to the destination the agent asked for,
    /// atomically, after verifying the binding to the session input.
    public func exportResult(of record: SessionRecord, to destination: URL) throws -> SessionResult {
        let result = try loadResult(record.sessionID)
        guard let result else {
            throw SessionError.storeError("session is marked complete but has no result file")
        }
        let input = try loadInput(record.sessionID)
        // Older app builds emitted `submitted` for a batch that could still
        // contain unanswered items. Preserve export compatibility for those
        // already completed sessions; new commits remain strict.
        try validateSessionResult(
            result, against: input, allowLegacySubmittedUnanswered: true)

        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw SessionError.outputExists(destination.path)
        }
        try AtomicFile.ensureDirectory(destination.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        try AtomicFile.write(try encoder.encode(result), to: destination)
        return result
    }
}
