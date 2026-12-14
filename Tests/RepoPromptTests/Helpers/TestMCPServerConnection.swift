import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared

/// Configurable in-memory `MCPServerConnection` actor shared across direct-admission,
/// catalog-repair, and connection-removal tests.
actor TestMCPServerConnection: MCPServerConnection {
    nonisolated let capabilityToken: String?

    private let onFirstStop: (@MainActor @Sendable () async -> Void)?
    private let onTerminate: (@MainActor @Sendable () async -> Void)?
    private let onProgress: (@Sendable (String?) -> Void)?
    private let onResponseDeliverySnapshot: (@Sendable () async -> MCPResponseDeliverySnapshot?)?

    private var toolListChangedCount = 0
    private var messages: [String] = []
    private var controls: [String] = []
    private(set) var stopCount = 0

    init(
        capabilityToken: String? = nil,
        onFirstStop: (@MainActor @Sendable () async -> Void)? = nil,
        onTerminate: (@MainActor @Sendable () async -> Void)? = nil,
        onProgress: (@Sendable (String?) -> Void)? = nil,
        onResponseDeliverySnapshot: (@Sendable () async -> MCPResponseDeliverySnapshot?)? = nil
    ) {
        self.capabilityToken = capabilityToken
        self.onFirstStop = onFirstStop
        self.onTerminate = onTerminate
        self.onProgress = onProgress
        self.onResponseDeliverySnapshot = onResponseDeliverySnapshot
    }

    nonisolated var isFilesystemBacked: Bool {
        false
    }

    nonisolated var connectionFolderURL: URL? {
        nil
    }

    func notificationCount() -> Int {
        toolListChangedCount
    }

    func progressMessages() -> [String] {
        messages
    }

    func controlMessages() -> [String] {
        controls
    }

    func start(approvalHandler _: @escaping @Sendable (MCP.Client.Info) async -> Bool) async throws {}

    func stop() async {
        stopCount += 1
        if stopCount == 1 {
            await onFirstStop?()
        }
    }

    func abortForExecutionWatchdog(context _: MCPExecutionWatchdogTerminalContext) async {}

    func notifyToolListChanged() async {
        toolListChangedCount += 1
    }

    func connectionState() -> ConnectionStateSnapshot {
        .ready
    }

    func isViableForRetention() -> Bool {
        true
    }

    func secondsSinceLastActivity() async -> TimeInterval {
        0
    }

    func transportIngressSnapshot() async -> MCPTransportIngressSnapshot? {
        nil
    }

    func responseDeliverySnapshot() async -> MCPResponseDeliverySnapshot? {
        await onResponseDeliverySnapshot?()
    }

    func terminate(reason _: TerminationReason, message _: String?) async {
        await onTerminate?()
    }

    func sendMCPProgress(token _: ProgressToken, progress _: Double, message: String?) async {
        if let message {
            messages.append(message)
        }
        onProgress?(message)
    }

    func sendProgress(
        tool: String,
        kind _: RepoPromptProgressKind,
        stage: String,
        message: String
    ) async {
        controls.append("\(tool) [\(stage)]: \(message)")
    }
}
