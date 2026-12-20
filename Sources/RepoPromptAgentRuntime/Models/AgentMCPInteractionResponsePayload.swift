import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

// swiftformat:disable:next redundantSendable
package struct AgentMCPInteractionResponsePayload: Equatable, Sendable {
    // swiftformat:disable:next redundantSendable
    package enum ResponseArgument: Equatable, Sendable {
        case missing
        case scalar(String)
        case nonScalar
    }

    // swiftformat:disable:next redundantSendable
    package enum AnswerValueShape: Equatable, Sendable {
        case scalarString
        case stringArray
        case structuredObject
    }

    package let suppliedArgumentNames: Set<String>
    package let text: String?
    package let skip: Bool
    package let explicitSkip: Bool
    package let responseArgument: ResponseArgument
    package let amendment: String?
    package let answerValueShapesByQuestionID: [String: AnswerValueShape]
    package let hasNormalizedAnswerFieldNames: Bool
    package let answersByQuestionID: [String: [String]]
    package let askUserAnswersByQuestionID: [String: AgentAskUserAnswer]
    package let hasStructuredAnswerObjects: Bool
    package let elicitationActionRaw: String?
    package let elicitationContent: [String: AgentJSONValue]
    package let elicitationMeta: [String: AgentJSONValue]

    package init(
        suppliedArgumentNames: Set<String> = [],
        text: String?,
        skip: Bool,
        explicitSkip: Bool = false,
        responseArgument: ResponseArgument,
        amendment: String?,
        answerValueShapesByQuestionID: [String: AnswerValueShape] = [:],
        hasNormalizedAnswerFieldNames: Bool = false,
        answersByQuestionID: [String: [String]],
        askUserAnswersByQuestionID: [String: AgentAskUserAnswer] = [:],
        hasStructuredAnswerObjects: Bool = false,
        elicitationActionRaw: String? = nil,
        elicitationContent: [String: AgentJSONValue] = [:],
        elicitationMeta: [String: AgentJSONValue] = [:]
    ) {
        self.suppliedArgumentNames = suppliedArgumentNames
        self.text = text
        self.skip = skip
        self.explicitSkip = explicitSkip
        self.responseArgument = responseArgument
        self.amendment = amendment
        self.answerValueShapesByQuestionID = answerValueShapesByQuestionID
        self.hasNormalizedAnswerFieldNames = hasNormalizedAnswerFieldNames
        self.answersByQuestionID = answersByQuestionID
        self.askUserAnswersByQuestionID = askUserAnswersByQuestionID
        self.hasStructuredAnswerObjects = hasStructuredAnswerObjects
        self.elicitationActionRaw = elicitationActionRaw
        self.elicitationContent = elicitationContent
        self.elicitationMeta = elicitationMeta
    }

    package func containsArgument(_ name: String) -> Bool {
        suppliedArgumentNames.contains(name)
    }
}
