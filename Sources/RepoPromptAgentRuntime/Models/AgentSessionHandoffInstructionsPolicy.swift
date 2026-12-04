package enum AgentSessionHandoffInstructionsPolicy {
    package static let maximumCharacterCount = 20000

    package enum Validation: Equatable {
        case valid(count: Int)
        case tooLong(count: Int, maximum: Int)
    }

    package static func characterCount(of instructions: String) -> Int {
        instructions.count
    }

    package static func validation(of instructions: String) -> Validation {
        let count = characterCount(of: instructions)
        guard count <= maximumCharacterCount else {
            return .tooLong(count: count, maximum: maximumCharacterCount)
        }
        return .valid(count: count)
    }
}
