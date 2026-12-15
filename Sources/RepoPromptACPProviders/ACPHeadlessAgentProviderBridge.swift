import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Shared one-shot ACP stream bridge for headless discovery/delegate providers.
///
/// Agent Mode owns the long-lived ACP runner; this bridge keeps the smaller
/// `HeadlessAgentProvider` lifecycle used by discovery/delegate-edit paths while
/// centralizing cancellation, controller registration, prompt forwarding, and
/// approval fallback handling for ACP-backed providers.
package final class ACPHeadlessAgentProviderBridge: HeadlessAgentProvider {
    package enum ApprovalPolicy {
        case declineUnsupported
        case acceptForSession
    }

    package typealias ProviderFactory = () async throws -> any ACPAgentProvider
    package typealias RequestFactory = (_ message: AgentMessage, _ runID: UUID) -> ACPRunRequest
    package typealias ControllerFactory = (
        _ provider: any ACPAgentProvider,
        _ request: ACPRunRequest,
        _ diagnosticSink: ACPAgentSessionController.DiagnosticSink?
    ) throws -> ACPAgentSessionController
    package typealias BeforePrompt = (_ controller: ACPAgentSessionController, _ request: ACPRunRequest) async throws -> Void

    private let providerName: String
    private let makeProvider: ProviderFactory
    private let makeRequest: RequestFactory
    private let makeController: ControllerFactory
    private let beforePrompt: BeforePrompt
    private let approvalPolicy: ApprovalPolicy
    private let openCodeLimitGrace: Duration?
    private let lifecycle = ACPHeadlessProviderLifecycle()

    package init(
        providerName: String,
        makeProvider: @escaping ProviderFactory,
        makeRequest: @escaping RequestFactory,
        makeController: @escaping ControllerFactory,
        beforePrompt: @escaping BeforePrompt = { _, _ in },
        approvalPolicy: ApprovalPolicy,
        openCodeLimitGrace: Duration? = nil
    ) {
        self.providerName = providerName
        self.makeProvider = makeProvider
        self.makeRequest = makeRequest
        self.makeController = makeController
        self.beforePrompt = beforePrompt
        self.approvalPolicy = approvalPolicy
        self.openCodeLimitGrace = openCodeLimitGrace
    }

    package func streamAgentMessage(
        _ message: AgentMessage,
        runID: UUID? = nil
    ) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let actualRunID = runID ?? UUID()
        let request = makeRequest(message, actualRunID)
        let provider = try await makeProvider()

        await lifecycle.waitForDisposalIfNeeded()

        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [lifecycle] termination in
                guard case .cancelled = termination else { return }
                Task { await lifecycle.dispose() }
            }

            let generation = lifecycle.startStreamTask { generation in
                Task { [self] in
                    await runACPStream(
                        message: message,
                        request: request,
                        provider: provider,
                        runID: actualRunID,
                        generation: generation,
                        continuation: continuation
                    )
                }
            }

            if generation == nil {
                continuation.finish(throwing: CancellationError())
            }
        }
    }

    package func dispose() async {
        await lifecycle.dispose()
    }

    private func runACPStream(
        message: AgentMessage,
        request: ACPRunRequest,
        provider: any ACPAgentProvider,
        runID: UUID,
        generation: UInt64,
        continuation: AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error>.Continuation
    ) async {
        defer { lifecycle.clearStreamTask(generation: generation) }

        do {
            let support = try await provider.support(for: request)
            guard support == .supported else {
                throw AIProviderError.invalidConfiguration(
                    detail: support.reason ?? "\(providerName) ACP is not available."
                )
            }
            try Task.checkCancellation()

            let controller = try makeController(provider, request, nil)
            let handleID = UUID()
            let registered = lifecycle.setActiveController(
                ACPHeadlessProviderLifecycle.ControllerHandle(id: handleID) {
                    await controller.cancelPrompt()
                    await controller.shutdown()
                },
                generation: generation
            )
            guard registered else {
                await controller.cancelPrompt()
                await controller.shutdown()
                continuation.finish(throwing: CancellationError())
                return
            }
            defer { lifecycle.clearActiveController(id: handleID, generation: generation) }

            if let openCodeLimitGrace {
                await controller.enableOpenCodeHeadlessPromptLimitHandling(grace: openCodeLimitGrace)
            }
            await controller.setExpectedMCPRunID(runID)
            let events = await controller.currentEventsStream()
            let forwardTask = Task {
                await Self.forwardEvents(
                    events,
                    controller: controller,
                    providerName: providerName,
                    approvalPolicy: approvalPolicy,
                    to: continuation
                )
            }

            do {
                _ = try await controller.bootstrap()
                try await beforePrompt(controller, request)
                if let antigravity = provider as? AntigravityACPAgentProvider, antigravity.operation != .agentMode {
                    // Normalize any advertised mode after model selection and before the prompt.
                    try await controller.applyAntigravityPermissionMode("default", yolo: false, allowPrivilegeIncrease: false)
                }
                try Task.checkCancellation()
                let maximumTextBytes = provider.providerID == .antigravity ? AntigravityACPAgentProvider.maximumPromptTextBytes : nil
                try await controller.prompt(message, request: request, maximumTextBytes: maximumTextBytes)
                await controller.shutdown()
                let terminalError = await forwardTask.value
                try Task.checkCancellation()
                // A tool report may arrive after the prompt RPC has completed.
                try await controller.checkAntigravityHeadlessToolUsage()
                if let terminalError {
                    continuation.finish(throwing: AIProviderError.invalidConfiguration(detail: terminalError))
                } else {
                    continuation.finish()
                }
            } catch {
                forwardTask.cancel()
                await controller.shutdown()
                try Task.checkCancellation()
                throw await controller.normalizeError(error)
            }
        } catch is CancellationError {
            continuation.finish(throwing: CancellationError())
        } catch is ACPAgentSessionController.PromptTextBudgetExceeded {
            continuation.finish(throwing: AIProviderError.invalidConfiguration(detail: "Antigravity prompt exceeds 192,000 UTF-8 bytes."))
        } catch {
            continuation.finish(throwing: provider.normalizeError(error))
        }
    }

    private static func forwardEvents(
        _ events: AsyncStream<NormalizedAgentRuntimeEvent>,
        controller: ACPAgentSessionController,
        providerName: String,
        approvalPolicy: ApprovalPolicy,
        to continuation: AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error>.Continuation
    ) async -> String? {
        var terminalError: String?
        for await event in events {
            switch event {
            case let .stream(result):
                continuation.yield(result)
            case let .terminal(state, errorText):
                if state == .failed {
                    terminalError = errorText ?? "\(providerName) ACP run failed."
                }
            case let .approvalRequested(request):
                switch approvalPolicy {
                case .acceptForSession:
                    await controller.respondToPermissionRequest(
                        id: request.requestID.displayValue,
                        decision: .acceptForSession
                    )
                case .declineUnsupported:
                    let reason = controller.providerID == .antigravity ? "" : request.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let message = reason.isEmpty
                        ? "\(providerName) requested tool approval, which is not supported in headless discovery runs."
                        : "\(providerName) requested tool approval during headless discovery: \(reason)"
                    await controller.respondToPermissionRequest(id: request.requestID.displayValue, decision: .decline)
                    await controller.cancelPrompt()
                    continuation.finish(throwing: AIProviderError.invalidConfiguration(detail: message))
                    return nil
                }
            case .approvalCancelled:
                break
            }
        }

        return terminalError
    }
}
