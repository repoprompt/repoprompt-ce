import Foundation

/// Backend-private projection of the public Decisions choice contract.
package struct OpenAIDecisionsWireRequest: Encodable, Equatable {
    package struct Question: Encodable, Equatable {
        package struct Choice: Encodable, Equatable {
            package let value: String
            package let description: String?

            package init(
                value: String,
                description: String?
            ) {
                self.value = value
                self.description = description
            }
        }

        package let type: String = "choice"
        package let name: String
        package let instructions: String

        package init(
            name: String,
            instructions: String,
            choices: [Choice]
        ) {
            self.name = name
            self.instructions = instructions
            self.choices = choices
        }

        package let choices: [Choice]
    }

    package let model: String

    package init(
        model: String,
        input: String,
        questions: [Question]
    ) {
        self.model = model
        self.input = input
        self.questions = questions
    }

    package let input: String
    package let questions: [Question]
}

package struct OpenAIDecisionsWireResponse: Decodable, Equatable {
    package struct Probability: Codable, Equatable {
        package let value: String
        package let probability: Double

        package init(
            value: String,
            probability: Double
        ) {
            self.value = value
            self.probability = probability
        }
    }

    package enum Answer: Decodable, Equatable {
        case choice(name: String?, choice: String, probabilities: [Probability], confidence: Double)
        case refusal(name: String?)

        private enum CodingKeys: String, CodingKey { case type, name, choice, probabilities, confidence }

        package init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .type) {
            case "choice":
                self = try .choice(
                    name: container.decodeIfPresent(String.self, forKey: .name),
                    choice: container.decode(String.self, forKey: .choice),
                    probabilities: container.decode([Probability].self, forKey: .probabilities),
                    confidence: container.decode(Double.self, forKey: .confidence)
                )
            case "refusal":
                self = try .refusal(name: container.decodeIfPresent(String.self, forKey: .name))
            default:
                throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unsupported Decisions answer type")
            }
        }

        package func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .choice(name, choice, probabilities, confidence):
                try container.encode("choice", forKey: .type)
                try container.encodeIfPresent(name, forKey: .name)
                try container.encode(choice, forKey: .choice)
                try container.encode(probabilities, forKey: .probabilities)
                try container.encode(confidence, forKey: .confidence)
            case let .refusal(name):
                try container.encode("refusal", forKey: .type)
                try container.encodeIfPresent(name, forKey: .name)
            }
        }
    }

    package struct Usage: Decodable, Equatable {
        package struct InputDetails: Decodable, Equatable {
            package let cachedTokens: Int
            package let cacheWriteTokens: Int
            package enum CodingKeys: String, CodingKey {
                case cachedTokens = "cached_tokens"
                case cacheWriteTokens = "cache_write_tokens"
            }

            package init(
                cachedTokens: Int,
                cacheWriteTokens: Int
            ) {
                self.cachedTokens = cachedTokens
                self.cacheWriteTokens = cacheWriteTokens
            }
        }

        package struct OutputDetails: Decodable, Equatable {
            package let reasoningTokens: Int
            package enum CodingKeys: String, CodingKey { case reasoningTokens = "reasoning_tokens" }

            package init(
                reasoningTokens: Int
            ) {
                self.reasoningTokens = reasoningTokens
            }
        }

        package let inputTokens: Int
        package let inputTokensDetails: InputDetails
        package let outputTokens: Int
        package let outputTokensDetails: OutputDetails
        package let totalTokens: Int
        package enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case inputTokensDetails = "input_tokens_details"
            case outputTokens = "output_tokens"
            case outputTokensDetails = "output_tokens_details"
            case totalTokens = "total_tokens"
        }

        package init(
            inputTokens: Int,
            inputTokensDetails: InputDetails,
            outputTokens: Int,
            outputTokensDetails: OutputDetails,
            totalTokens: Int
        ) {
            self.inputTokens = inputTokens
            self.inputTokensDetails = inputTokensDetails
            self.outputTokens = outputTokens
            self.outputTokensDetails = outputTokensDetails
            self.totalTokens = totalTokens
        }
    }

    package init(
        model: String,
        answers: [Answer],
        usage: Usage
    ) {
        self.model = model
        self.answers = answers
        self.usage = usage
    }

    package let model: String
    package let answers: [Answer]
    package let usage: Usage
}

/// Only the structured error code is retained; message text is deliberately discarded.
package struct OpenAIDecisionsWireError: Decodable, Equatable {
    package struct Detail: Decodable, Equatable {
        package let type: String?
        package let code: String?

        package init(
            type: String?,
            code: String?
        ) {
            self.type = type
            self.code = code
        }
    }

    package init(
        error: Detail
    ) {
        self.error = error
    }

    package let error: Detail
}
