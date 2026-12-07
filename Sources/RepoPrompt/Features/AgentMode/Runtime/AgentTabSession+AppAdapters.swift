import Foundation

/// App-side typed adapters over `AgentTabSession`'s module-boundary storage slots.
@MainActor
extension AgentTabSession {
    var selectedModel: AgentModel {
        get { AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel }
        set { selectedModelRaw = newValue.rawValue }
    }

    var codexController: (any CodexSessionControlling)? {
        get { codexControllerStorage as? (any CodexSessionControlling) }
        set { codexControllerStorage = newValue }
    }
}
