import Foundation
import RepoPromptAgentRuntime
import RepoPromptMCPServer

@MainActor
extension AgentRunQuietLedger {
    /// App-side adapter converting `CodexNativeSessionController.MCPToolIdentity` and
    /// `ToolInvocationContext` correlation into `RepoPromptAgentRuntime` primitives.
    @discardableResult
    mutating func observeCodexNative(
        owner: AgentRunOwnership,
        runID: UUID?,
        currentThreadID: String?,
        currentTurnID: String?,
        identity: CodexNativeSessionController.MCPToolIdentity?,
        nativeID: UUID?,
        isResult: Bool,
        isError: Bool
    ) -> Bool {
        observeCodexNativeCorrelation(
            owner: owner,
            runID: runID,
            currentThreadID: currentThreadID,
            currentTurnID: currentTurnID,
            identityThreadID: identity?.threadID,
            identityTurnID: identity?.turnID,
            rawCallID: identity.flatMap { ToolInvocationContext.correlationString(.string($0.callID)) },
            nativeID: nativeID,
            isResult: isResult,
            isError: isError
        )
    }

    @discardableResult
    mutating func observeCodexHost(
        owner: AgentRunOwnership,
        runID: UUID?,
        currentThreadID: String?,
        currentTurnID: String?,
        context: ToolInvocationContext?,
        hostID: UUID,
        isResult: Bool,
        isError: Bool
    ) -> Bool {
        observeCodexHostCorrelation(
            owner: owner,
            runID: runID,
            currentThreadID: currentThreadID,
            currentTurnID: currentTurnID,
            contextInvocationID: context?.invocationID,
            metadataInvocationID: context?.metadata.invocationID,
            codexThreadID: context?.codexThreadID,
            codexCallID: context?.codexCallID,
            hostID: hostID,
            isResult: isResult,
            isError: isError
        )
    }
}
