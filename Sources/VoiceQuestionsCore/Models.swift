import Foundation

/// Version of the exchange schema implemented by this build.
public let exchangeSchemaVersion: Int = 1

/// The only supported interview locale in schema version 1.
public let supportedLocale: String = "ru-RU"

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

/// KeyedDecodingContainer.allKeys contains only keys already known to its
/// CodingKeys type. Decode once with dynamic keys to enforce the documented
/// strict schema instead of silently accepting unknown fields.
private func rejectUnknownKeys<Keys: CodingKey & CaseIterable>(
    from decoder: Decoder, as type: Keys.Type
) throws {
    let container = try decoder.container(keyedBy: AnyCodingKey.self)
    let unknown = container.allKeys.map(\.stringValue).filter { Keys(stringValue: $0) == nil }
    guard unknown.isEmpty else {
        throw DecodingError.dataCorrupted(.init(
            codingPath: decoder.codingPath,
            debugDescription: "Unknown fields: \(unknown.sorted().joined(separator: ", "))"))
    }
}

// MARK: - Input models

/// A selectable option attached to a question.
public struct QuestionChoice: Codable, Equatable, Sendable {
    public var id: String
    public var label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id
        case label
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownKeys(from: decoder, as: CodingKeys.self)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.count == CodingKeys.allCases.count,
              let id = try container.decodeIfPresent(String.self, forKey: .id),
              let label = try container.decodeIfPresent(String.self, forKey: .label)
        else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "A choice requires exactly the keys id and label."))
        }
        self.id = id
        self.label = label
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(label, forKey: .label)
    }
}

/// One ordered question. `sourceRef` is an opaque string that the initiating agent
/// interprets; the app only carries it through.
public struct Question: Codable, Equatable, Sendable {
    public var id: String
    /// Optional short name for the question list; the list falls back to the prompt.
    public var title: String?
    public var prompt: String
    public var context: String?
    public var choices: [QuestionChoice]?
    public var sourceRef: String?

    public init(id: String, prompt: String, context: String? = nil,
                choices: [QuestionChoice]? = nil, sourceRef: String? = nil,
                title: String? = nil) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.context = context
        self.choices = choices
        self.sourceRef = sourceRef
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id
        case title
        case prompt
        case context
        case choices
        case sourceRef = "source_ref"
    }

    /// Strict decoding: unknown keys are rejected so an older agent cannot smuggle
    /// data this schema silently ignores.
    public init(from decoder: Decoder) throws {
        try rejectUnknownKeys(from: decoder, as: CodingKeys.self)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard Set(container.allKeys).isSubset(of: Set(CodingKeys.allCases)),
              let id = try container.decodeIfPresent(String.self, forKey: .id),
              let prompt = try container.decodeIfPresent(String.self, forKey: .prompt)
        else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "A question requires the keys id and prompt."))
        }
        self.id = id
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.prompt = prompt
        self.context = try container.decodeIfPresent(String.self, forKey: .context)
        self.choices = try container.decodeIfPresent([QuestionChoice].self, forKey: .choices)
        self.sourceRef = try container.decodeIfPresent(String.self, forKey: .sourceRef)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encode(prompt, forKey: .prompt)
        try container.encodeIfPresent(context, forKey: .context)
        try container.encodeIfPresent(choices, forKey: .choices)
        try container.encodeIfPresent(sourceRef, forKey: .sourceRef)
    }
}

/// Versioned session input prepared by the initiating agent.
public struct SessionInput: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sessionID: UUID
    public var locale: String
    public var questions: [Question]

    public init(schemaVersion: Int, sessionID: UUID, locale: String, questions: [Question]) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.locale = locale
        self.questions = questions
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion = "schema_version"
        case sessionID = "session_id"
        case locale
        case questions
    }

    /// Strict decoding: unknown top-level keys are rejected.
    public init(from decoder: Decoder) throws {
        try rejectUnknownKeys(from: decoder, as: CodingKeys.self)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.count == CodingKeys.allCases.count,
              let schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion),
              let sessionID = try container.decodeIfPresent(UUID.self, forKey: .sessionID),
              let locale = try container.decodeIfPresent(String.self, forKey: .locale),
              let questions = try container.decodeIfPresent([Question].self, forKey: .questions)
        else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: """
                    Session input requires exactly the keys schema_version, session_id, \
                    locale and questions.
                    """))
        }
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.locale = locale
        self.questions = questions
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(sessionID, forKey: .sessionID)
        try container.encode(locale, forKey: .locale)
        try container.encode(questions, forKey: .questions)
    }
}

// MARK: - Output models

/// The state of one answer as exported to the agent.
public enum AnswerState: String, Codable, Equatable, Sendable {
    case answered
    case skipped
    case unanswered
}

/// One ordered item of the final result.
public struct ResultItem: Codable, Equatable, Sendable {
    public var question: Question
    public var answerState: AnswerState
    public var answerText: String?
    /// The id of the offered choice the user selected, when the answer came from a
    /// choice button. `answerText` then equals that choice's label.
    public var choiceID: String?

    public init(question: Question, answerState: AnswerState, answerText: String?,
                choiceID: String? = nil) {
        self.question = question
        self.answerState = answerState
        self.answerText = answerText
        self.choiceID = choiceID
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case question
        case answerState = "answer_state"
        case answerText = "answer_text"
        case choiceID = "choice_id"
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownKeys(from: decoder, as: CodingKeys.self)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let question = try container.decodeIfPresent(Question.self, forKey: .question),
              let answerState = try container.decodeIfPresent(AnswerState.self, forKey: .answerState),
              container.contains(.answerText)
        else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "A result item requires question, answer_state, answer_text."))
        }
        // `answer_text` must be present but may be null; `decode(String?.self)`
        // returns nil for an explicit null while keeping the key required.
        self.answerText = try container.decode(String?.self, forKey: .answerText)
        self.choiceID = try container.decodeIfPresent(String.self, forKey: .choiceID)
        self.question = question
        self.answerState = answerState
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(question, forKey: .question)
        try container.encode(answerState, forKey: .answerState)
        try container.encode(answerText, forKey: .answerText)
        try container.encodeIfPresent(choiceID, forKey: .choiceID)
    }
}

/// The final result status. `submitted` means every question was answered or
/// cancelled (`skipped`); `partial` means at least one question stayed unanswered
/// and was sent as such.
public enum ResultStatus: String, Codable, Equatable, Sendable {
    case submitted
    case partial
}

/// The committed result. Bound to its session and the ordered source questions.
public struct SessionResult: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sessionID: UUID
    public var status: ResultStatus
    public var items: [ResultItem]

    public init(schemaVersion: Int, sessionID: UUID, status: ResultStatus, items: [ResultItem]) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.status = status
        self.items = items
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion = "schema_version"
        case sessionID = "session_id"
        case status
        case items
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(sessionID, forKey: .sessionID)
        try container.encode(status, forKey: .status)
        try container.encode(items, forKey: .items)
    }
}
