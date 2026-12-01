import Foundation

/// Input limits in schema version 1. Every boundary is a named constant and is
/// covered by tests so the launcher fails fast before opening the app.
public struct InputLimits: Sendable, Equatable {
    public let maxInputBytes: Int
    public let minQuestions: Int
    public let maxQuestions: Int
    public let maxIDBytes: Int
    public let maxTitleBytes: Int
    public let maxPromptBytes: Int
    public let maxContextBytes: Int
    public let maxChoicesPerQuestion: Int
    public let maxChoiceIDBytes: Int
    public let maxChoiceLabelBytes: Int
    public let maxSourceRefBytes: Int

    public init(
        maxInputBytes: Int = 512_000,
        minQuestions: Int = 1,
        maxQuestions: Int = 200,
        maxIDBytes: Int = 2_000,
        maxTitleBytes: Int = 200,
        maxPromptBytes: Int = 10_000,
        maxContextBytes: Int = 10_000,
        maxChoicesPerQuestion: Int = 30,
        maxChoiceIDBytes: Int = 500,
        maxChoiceLabelBytes: Int = 2_000,
        maxSourceRefBytes: Int = 2_000
    ) {
        self.maxInputBytes = maxInputBytes
        self.minQuestions = minQuestions
        self.maxQuestions = maxQuestions
        self.maxIDBytes = maxIDBytes
        self.maxTitleBytes = maxTitleBytes
        self.maxPromptBytes = maxPromptBytes
        self.maxContextBytes = maxContextBytes
        self.maxChoicesPerQuestion = maxChoicesPerQuestion
        self.maxChoiceIDBytes = maxChoiceIDBytes
        self.maxChoiceLabelBytes = maxChoiceLabelBytes
        self.maxSourceRefBytes = maxSourceRefBytes
    }

    public static let standard = InputLimits()
}

/// A structured validation failure. The launcher maps these to distinct CLI
/// outcomes, so every case stays distinguishable.
public enum ValidationError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyFile
    case tooLarge(actualBytes: Int, limitBytes: Int)
    case malformedJSON(String)
    case unsupportedSchemaVersion(Int)
    case unsupportedLocale(String)
    case noQuestions
    case tooManyQuestions(actual: Int, limit: Int)
    case duplicateQuestionID(String)
    case emptyQuestionID
    case emptyPrompt
    case emptyTitle(questionID: String)
    case limitExceeded(field: String, actualBytes: Int, limitBytes: Int)
    case invalidChoice(questionID: String, reason: String)
    case tooManyChoices(questionID: String, actual: Int, limit: Int)
    case duplicateChoiceID(questionID: String, choiceID: String)

    public var description: String {
        switch self {
        case .emptyFile:
            return "Input file is empty."
        case .tooLarge(let actualBytes, let limitBytes):
            return "Input file is \(actualBytes) bytes, the limit is \(limitBytes)."
        case .malformedJSON(let detail):
            return "Input is not valid JSON: \(detail)"
        case .unsupportedSchemaVersion(let version):
            return "Unsupported schema_version \(version); this build supports version 1."
        case .unsupportedLocale(let locale):
            return "Unsupported locale \(locale); this build supports \(supportedLocale)."
        case .noQuestions:
            return "The questions array is empty."
        case .tooManyQuestions(let actual, let limit):
            return "The batch holds \(actual) questions, the limit is \(limit)."
        case .duplicateQuestionID(let id):
            return "Question id '\(id)' appears twice; all ids must be unique."
        case .emptyQuestionID:
            return "A question has an empty id."
        case .emptyPrompt:
            return "A question has an empty prompt."
        case .emptyTitle(let questionID):
            return "Question '\(questionID)' has an empty title; omit the field instead."
        case .limitExceeded(let field, let actualBytes, let limitBytes):
            return "Field \(field) is \(actualBytes) bytes, the limit is \(limitBytes)."
        case .invalidChoice(let questionID, let reason):
            return "Question '\(questionID)' has an invalid choice: \(reason)"
        case .tooManyChoices(let questionID, let actual, let limit):
            return "Question '\(questionID)' lists \(actual) choices, the limit is \(limit)."
        case .duplicateChoiceID(let questionID, let choiceID):
            return "Question '\(questionID)' repeats choice id '\(choiceID)'."
        }
    }
}

/// Checks the decoded input against schema version 1 rules and limits.
public func validateSessionInput(_ input: SessionInput, limits: InputLimits = .standard) throws {
    guard input.schemaVersion == exchangeSchemaVersion else {
        throw ValidationError.unsupportedSchemaVersion(input.schemaVersion)
    }
    guard input.locale.caseInsensitiveCompare(supportedLocale) == .orderedSame else {
        throw ValidationError.unsupportedLocale(input.locale)
    }
    guard !input.questions.isEmpty else {
        throw ValidationError.noQuestions
    }
    guard input.questions.count <= limits.maxQuestions else {
        throw ValidationError.tooManyQuestions(
            actual: input.questions.count, limit: limits.maxQuestions)
    }

    var seenIDs = Set<String>()
    for question in input.questions {
        let idBytes = question.id.utf8.count
        guard !question.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.emptyQuestionID
        }
        guard idBytes <= limits.maxIDBytes else {
            throw ValidationError.limitExceeded(
                field: "id", actualBytes: idBytes, limitBytes: limits.maxIDBytes)
        }
        guard !seenIDs.contains(question.id) else {
            throw ValidationError.duplicateQuestionID(question.id)
        }
        seenIDs.insert(question.id)

        if let title = question.title {
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.emptyTitle(questionID: question.id)
            }
            let titleBytes = title.utf8.count
            guard titleBytes <= limits.maxTitleBytes else {
                throw ValidationError.limitExceeded(
                    field: "title", actualBytes: titleBytes, limitBytes: limits.maxTitleBytes)
            }
        }

        let promptBytes = question.prompt.utf8.count
        guard !question.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.emptyPrompt
        }
        guard promptBytes <= limits.maxPromptBytes else {
            throw ValidationError.limitExceeded(
                field: "prompt", actualBytes: promptBytes, limitBytes: limits.maxPromptBytes)
        }

        if let context = question.context {
            let contextBytes = context.utf8.count
            guard contextBytes <= limits.maxContextBytes else {
                throw ValidationError.limitExceeded(
                    field: "context", actualBytes: contextBytes, limitBytes: limits.maxContextBytes)
            }
        }

        if let choices = question.choices {
            guard choices.count <= limits.maxChoicesPerQuestion else {
                throw ValidationError.tooManyChoices(
                    questionID: question.id,
                    actual: choices.count,
                    limit: limits.maxChoicesPerQuestion)
            }
            var seenChoiceIDs = Set<String>()
            for choice in choices {
                let choiceIDBytes = choice.id.utf8.count
                let labelBytes = choice.label.utf8.count
                guard !choice.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      choiceIDBytes <= limits.maxChoiceIDBytes
                else {
                    throw ValidationError.invalidChoice(
                        questionID: question.id, reason: "an id is empty or too long")
                }
                guard !choice.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      labelBytes <= limits.maxChoiceLabelBytes
                else {
                    throw ValidationError.invalidChoice(
                        questionID: question.id, reason: "a label is empty or too long")
                }
                guard !seenChoiceIDs.contains(choice.id) else {
                    throw ValidationError.duplicateChoiceID(
                        questionID: question.id, choiceID: choice.id)
                }
                seenChoiceIDs.insert(choice.id)
            }
        }

        if let sourceRef = question.sourceRef {
            let sourceRefBytes = sourceRef.utf8.count
            guard sourceRefBytes <= limits.maxSourceRefBytes else {
                throw ValidationError.limitExceeded(
                    field: "source_ref",
                    actualBytes: sourceRefBytes,
                    limitBytes: limits.maxSourceRefBytes)
            }
        }
    }
}

/// Loads and validates input JSON from disk. Size limits are checked before and
/// after decoding so the launcher never needs to accept an unbounded file into
/// memory to reject it.
public func loadSessionInput(from url: URL, limits: InputLimits = .standard) throws -> SessionInput {
    do {
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            throw ValidationError.emptyFile
        }
        guard data.count <= limits.maxInputBytes else {
            throw ValidationError.tooLarge(actualBytes: data.count, limitBytes: limits.maxInputBytes)
        }
        let input: SessionInput
        do {
            input = try JSONDecoder().decode(SessionInput.self, from: data)
        } catch let error as DecodingError {
            throw ValidationError.malformedJSON(String(describing: error))
        }
        try validateSessionInput(input, limits: limits)
        return input
    } catch let error as ValidationError {
        throw error
    } catch {
        throw ValidationError.malformedJSON(String(describing: error))
    }
}

/// Checks that a result belongs to its session and preserves the source order.
public func validateSessionResult(
    _ result: SessionResult, against input: SessionInput,
    allowLegacySubmittedUnanswered: Bool = false
) throws {
    guard result.schemaVersion == exchangeSchemaVersion else {
        throw ValidationError.unsupportedSchemaVersion(result.schemaVersion)
    }
    guard result.sessionID == input.sessionID else {
        throw SessionError.resultSessionMismatch(
            resultID: result.sessionID.uuidString, inputID: input.sessionID.uuidString)
    }
    guard result.items.count == input.questions.count else {
        throw SessionError.resultShapeMismatch(
            detail: "the result holds \(result.items.count) items, the input has "
                + "\(input.questions.count) questions")
    }
    for (item, question) in zip(result.items, input.questions) {
        guard item.question.id == question.id else {
            throw SessionError.resultShapeMismatch(
                detail: "the result item for '\(question.id)' carries "
                    + "the question id '\(item.question.id)'")
        }
        if item.answerState == .answered {
            guard let text = item.answerText,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw SessionError.resultShapeMismatch(
                    detail: "the answered item '\(question.id)' has no answer text")
            }
        } else if item.answerText != nil {
            throw SessionError.resultShapeMismatch(
                detail: "the \(item.answerState.rawValue) item '\(question.id)' carries text")
        }
        if let choiceID = item.choiceID {
            guard item.answerState == .answered,
                  let choice = question.choices?.first(where: { $0.id == choiceID }),
                  item.answerText == choice.label
            else {
                throw SessionError.resultShapeMismatch(
                    detail: "the item '\(question.id)' names choice '\(choiceID)' that does not "
                        + "match an offered choice and the answer text")
            }
        }
    }

    let hasUnanswered = result.items.contains { $0.answerState == .unanswered }
    switch result.status {
    case .submitted where hasUnanswered && !allowLegacySubmittedUnanswered:
        throw SessionError.resultShapeMismatch(
            detail: "a submitted result cannot contain unanswered items")
    case .partial where !hasUnanswered:
        throw SessionError.resultShapeMismatch(
            detail: "a partial result must contain at least one unanswered item")
    default:
        break
    }
}
