import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared

@MainActor
final class MCPAgentSessionControlToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .agentSessionControl

    private let runtime: MCPAppToolBinder
    private let dependencies: MCPAppPhysicalCapabilityAdapters.Execution

    init(runtime: MCPAppToolBinder, execution: MCPAppPhysicalCapabilityAdapters.Execution) {
        self.runtime = runtime
        dependencies = execution
    }

    func buildTools() -> [Tool] {
        [
            runtime.canonicalTool(name: MCPWindowToolName.agentSelf, freshnessPolicy: .none) { [dependencies] _, args in
                try await dependencies.executeAgentSelf(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.selfNoop, freshnessPolicy: .none) { [dependencies] invocation, args in
                _ = try await dependencies.requireAgentModeConnection(invocation.context, MCPWindowToolName.selfNoop)
                return try await dependencies.executeAgentSelf(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.selfConfigureWake, freshnessPolicy: .none) { [dependencies] invocation, args in
                _ = try await dependencies.requireAgentModeConnection(invocation.context, MCPWindowToolName.selfConfigureWake)
                return try await dependencies.executeAgentSelf(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.shareThoughts, freshnessPolicy: .none) { [dependencies] invocation, args in
                try await Self.executeShareThoughts(args: args, invocationContext: invocation.context, dependencies: dependencies)
            },
            runtime.canonicalTool(name: MCPWindowToolName.setStatus, freshnessPolicy: .none) { [dependencies] invocation, args in
                try await Self.executeSetStatus(args: args, invocationContext: invocation.context, dependencies: dependencies)
            },
            runtime.canonicalTool(name: MCPWindowToolName.waitForNextInstruction, freshnessPolicy: .none) { [dependencies] invocation, args in
                try await Self.executeWaitForNextInstruction(args: args, invocationContext: invocation.context, dependencies: dependencies)
            }
        ]
    }

    private static func executeShareThoughts(
        args: [String: Value],
        invocationContext: ToolInvocationContext,
        dependencies: MCPAppPhysicalCapabilityAdapters.Execution
    ) async throws -> Value {
        guard let thoughts = args["thoughts"]?.stringValue else {
            throw MCPError.invalidParams("thoughts is required")
        }
        let title = args["title"]?.stringValue

        let connectionID = try await dependencies.requireAgentModeConnection(invocationContext, MCPWindowToolName.shareThoughts)
        let targetWindow = try dependencies.requireTargetWindow()
        let target = try await dependencies.resolveAgentModeTabID(args, connectionID, .shareThoughts)

        // Invariant: background tool updates are tab-scoped and must not steal tab focus.
        try await MainActor.run {
            try targetWindow.agentModeViewModel.shareThoughts(
                thoughts,
                title: title,
                target: target
            )
        }

        return .object([
            "ok": .bool(true),
            "context_id": .string(target.tabID.uuidString)
        ])
    }

    private static func executeSetStatus(
        args: [String: Value],
        invocationContext: ToolInvocationContext,
        dependencies: MCPAppPhysicalCapabilityAdapters.Execution
    ) async throws -> Value {
        let connectionID = try await dependencies.requireAgentModeConnection(invocationContext, MCPWindowToolName.setStatus)
        let trimmedSessionName = args["session_name"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionNameToApply = (trimmedSessionName?.isEmpty == false) ? trimmedSessionName : nil

        let targetWindow = try dependencies.requireTargetWindow()
        let target = try await dependencies.resolveAgentModeTabID(args, connectionID, .setStatus)

        // Invariant: background status updates are tab-scoped and must not steal tab focus.
        try await MainActor.run {
            if let sessionNameToApply {
                try targetWindow.agentModeViewModel.renameSession(
                    target: target,
                    to: sessionNameToApply
                )
            }
        }

        var result: [String: Value] = [
            "ok": .bool(true),
            "context_id": .string(target.tabID.uuidString),
            "session_name_applied": .bool(sessionNameToApply != nil)
        ]
        if let sessionNameToApply {
            result["session_name"] = .string(sessionNameToApply)
        }
        return .object(result)
    }

    static func resolvedInstructionWaitTimeoutSeconds(_ value: Value?) throws -> TimeInterval {
        let timeout = value?.intValue.map(TimeInterval.init) ?? MCPTimeoutPolicy.nextUserInstructionDefaultWaitSeconds
        guard timeout > 0 else {
            throw MCPError.invalidParams("timeout_seconds must be a positive integer.")
        }
        return timeout
    }

    private static func executeWaitForNextInstruction(
        args: [String: Value],
        invocationContext: ToolInvocationContext,
        dependencies: MCPAppPhysicalCapabilityAdapters.Execution
    ) async throws -> Value {
        let prompt = args["prompt"]?.stringValue
        let timeout = try resolvedInstructionWaitTimeoutSeconds(args["timeout_seconds"])

        let targetWindow = try dependencies.requireTargetWindow()
        let connectionID = invocationContext.connectionID
        let target = try await dependencies.resolveAgentModeTabID(args, connectionID, .waitForInstruction)

        // Invariant: waiting state is stored on the target session; do not switch tabs here.
        let response = try await targetWindow.agentModeViewModel.waitForNextUserInstruction(
            target: target,
            prompt: prompt,
            timeoutSeconds: timeout
        )

        var result: [String: Value] = [
            "timed_out": .bool(response.timedOut),
            "elapsed_seconds": .int(response.elapsedSeconds)
        ]
        if let text = response.text {
            result["instruction"] = .string(text)
        } else {
            result["instruction"] = .null
        }

        return .object(result)
    }
}
