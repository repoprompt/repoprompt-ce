import Foundation
import OSLog
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol

enum RemoteIrohPhoneReadiness: Equatable {
    case offline
    case syncing
    case legacyActive
    case connected
}

struct RemoteIrohGatewayDiagnostics: Equatable {
    var state = "stopped"
    var endpointID: String?
    struct Peer: Equatable {
        let readiness: RemoteIrohPhoneReadiness
        let path: RemoteIrohPathKind
        let lastSyncedActivityAt: Date?
    }

    var peers: [String: Peer] = [:]
    var phoneReadiness: RemoteIrohPhoneReadiness {
        if peers.values.contains(where: { $0.readiness == .connected }) { return .connected }
        if peers.values.contains(where: { $0.readiness == .syncing }) { return .syncing }
        return peers.isEmpty ? .offline : .legacyActive
    }

    func connectionSummary(deviceID: String?) -> RemoteConnectionSummary {
        let readiness: RemoteIrohPhoneReadiness
        let lastConnectedAt: Date?
        if let deviceID {
            let peer = peers[deviceID]
            readiness = peer?.readiness ?? .offline
            lastConnectedAt = peer?.lastSyncedActivityAt
        } else {
            readiness = phoneReadiness
            lastConnectedAt = peers.values.compactMap(\.lastSyncedActivityAt).max()
        }
        let state: RemoteConnectionSummary.State = switch readiness {
        case .offline: .disconnected
        case .syncing, .legacyActive: .connecting
        case .connected: .connected
        }
        return .init(state: state, transport: "iroh", lastConnectedAt: lastConnectedAt)
    }

    var lastTransitionAt: Date?
    var lastError: String?
}

/// Production framed-QUIC adapter. Rust owns Iroh/QUIC and reports the
/// cryptographically authenticated peer endpoint for every request; Swift
/// performs pairing, credential/binding checks, routing, and Codable framing.
@MainActor
final class RemoteIrohGatewayAdapter {
    private static let syncLogger = Logger(subsystem: "com.pvncher.repoprompt.ce", category: "RemoteSync")
    private static let unpairLogger = Logger(subsystem: "com.pvncher.repoprompt.ce", category: "RemoteUnpair")

    typealias StateChanged = (RemoteIrohGatewayDiagnostics) -> Void
    typealias RequestCallback = () -> Void

    struct SyncState {
        let sessionID: UUID?
        private(set) var ticket: UUID?
        private(set) var lastActivityAt: Date?
        private(set) var hasConfirmedSync = false

        init(sessionID: UUID?) {
            self.sessionID = sessionID
        }

        mutating func issueTicket() -> UUID? {
            guard sessionID != nil, !hasConfirmedSync else { return nil }
            if let ticket {
                return ticket
            }
            let ticket = UUID()
            self.ticket = ticket
            return ticket
        }

        mutating func confirm(_ ticket: UUID, at date: Date = Date()) -> Bool {
            guard ticket == self.ticket else { return false }
            hasConfirmedSync = true
            recordActivity(at: date)
            return true
        }

        mutating func recordActivity(at date: Date = Date()) {
            lastActivityAt = date
        }

        func permits(_ request: RemoteGatewayRequest) -> Bool {
            guard request.requiresConfirmedSync, !hasConfirmedSync else { return true }
            if case .workspaceVoice = request { return false }
            return sessionID == nil
        }

        func readiness(at date: Date = Date()) -> RemoteIrohPhoneReadiness {
            guard let lastActivityAt, date.timeIntervalSince(lastActivityAt) < 25 else {
                return .offline
            }
            if hasConfirmedSync {
                return .connected
            }
            return sessionID == nil ? .legacyActive : .syncing
        }
    }

    private struct Session {
        let deviceID: String
        let authorizationHeader: String
        var sync: SyncState
        var path: RemoteIrohPathKind

        func context(endpointID: String) -> RemoteGatewayRequestContext {
            .init(endpointID: endpointID, deviceID: deviceID, authorizationHeader: authorizationHeader)
        }
    }

    private let router: RemoteGatewayRequestRouter
    private let authenticationUnavailable: () -> Bool
    private let stateChanged: StateChanged
    private let requestReceived: RequestCallback
    private let successfulResponseSent: RequestCallback
    private let decoder = JSONDecoder()
    private var endpoint: RemoteNetworkEndpoint?
    private var acceptTask: Task<Void, Never>?
    private var sessions: [String: Session] = [:]
    private var diagnostics = RemoteIrohGatewayDiagnostics()
    private var serverAddress: RemoteIrohEndpointAddress?
    private var desktopInstanceID: String?
    private var activeGeneration: UInt64?

    init(
        router: RemoteGatewayRequestRouter,
        authenticationUnavailable: @escaping () -> Bool = { false },
        stateChanged: @escaping StateChanged = { _ in },
        requestReceived: @escaping RequestCallback = {},
        successfulResponseSent: @escaping RequestCallback = {}
    ) {
        self.router = router
        self.authenticationUnavailable = authenticationUnavailable
        self.stateChanged = stateChanged
        self.requestReceived = requestReceived
        self.successfulResponseSent = successfulResponseSent
    }

    var currentAddress: RemoteIrohEndpointAddress? {
        (try? endpoint?.currentAddress()) ?? serverAddress
    }

    func refreshLiveness() {
        publishSessionCount()
    }

    func start(
        secret: Data,
        desktopInstanceID: String,
        relayEnabled: Bool = true,
        generation: UInt64
    ) async throws -> RemoteIrohEndpointAddress {
        guard endpoint == nil else {
            guard let serverAddress else { throw RemoteIrohGatewayAdapterError.notRunning }
            return serverAddress
        }
        activeGeneration = generation
        update { $0.state = "starting" }
        var candidate: RemoteNetworkEndpoint?
        do {
            let endpoint = try await RemoteNetworkEndpoint.start(
                secret: secret,
                relayEnabled: relayEnabled,
                generation: generation
            )
            candidate = endpoint
            let address = try await endpoint.address(waitForRelay: relayEnabled)
            guard activeGeneration == generation else { throw CancellationError() }
            guard !address.endpointID.isEmpty else {
                throw RemoteIrohGatewayAdapterError.invalidEndpoint
            }
            self.endpoint = endpoint
            self.desktopInstanceID = desktopInstanceID
            serverAddress = address
            update {
                $0.state = "running"
                $0.endpointID = address.endpointID
                $0.lastError = nil
            }
            startAcceptLoop(endpoint)
            return address
        } catch {
            if let candidate {
                try? await candidate.shutdown()
            }
            if activeGeneration == generation {
                activeGeneration = nil
                update {
                    $0.state = "failed"
                    $0.lastError = error.localizedDescription
                }
            }
            throw error
        }
    }

    func stop() {
        acceptTask?.cancel()
        acceptTask = nil
        sessions.removeAll()
        let stopping = endpoint
        endpoint = nil
        serverAddress = nil
        desktopInstanceID = nil
        activeGeneration = nil
        update {
            $0.state = "stopped"
            $0.peers = [:]
        }
        if let stopping {
            Task { try? await stopping.shutdown() }
        }
    }

    func retainSessions(for deviceIDs: Set<String>) {
        sessions = sessions.filter { deviceIDs.contains($0.value.deviceID) }
        publishSessionCount()
    }

    private func startAcceptLoop(_ endpoint: RemoteNetworkEndpoint) {
        acceptTask?.cancel()
        acceptTask = endpoint.listen(
            onAccept: { [weak self] in
                guard let self, diagnostics.state == "degraded" else { return }
                update {
                    $0.state = "running"
                    $0.lastError = nil
                }
            },
            onFailure: { [weak self] error in
                self?.update {
                    $0.state = "degraded"
                    $0.lastError = error.localizedDescription
                }
            },
            handle: { [weak self] request in
                guard let self else {
                    request.close()
                    return
                }
                await handle(request)
            }
        )
    }

    private func handle(_ request: RemoteNetworkRequest) async {
        guard request.generation == activeGeneration else {
            request.close()
            return
        }
        let peerEndpointID = request.peerEndpointID
        requestReceived()
        let path = request.path
        update {
            $0.lastError = nil
        }

        var messageID: UUID?
        var pairing: SentryTelemetryBootstrap.PairingContext?
        var pairingTrace: SentryTelemetryBootstrap.TraceSpan?
        var pairingResponseSent = false
        defer {
            if let pairingTrace {
                SentryTelemetryBootstrap.finishRemotePairing(pairingTrace, attemptID: pairing?.attemptID, delivered: pairingResponseSent)
            }
        }
        do {
            let frame = try request.frame()
            messageID = frame.messageID
            if let step = SentryTelemetryBootstrap.PairingContext.Step(frame.kind) {
                let context = SentryTelemetryBootstrap.PairingContext(step: step, path: path)
                pairing = context
                pairingTrace = SentryTelemetryBootstrap.beginRemotePairing(context)
            }
            let isUnpairRequest = isUnpairRPC(frame)
            let originalContext: RemoteGatewayRequestContext? = if !isUnpairRequest,
                                                                   frame.kind == .rpcRequest || frame.kind == .eventSubscribe
            {
                try authenticatedSession(peerEndpointID, sessionID: frame.sessionID).context(endpointID: peerEndpointID)
            } else {
                nil
            }
            let response = try await response(
                to: frame,
                peerEndpointID: peerEndpointID,
                path: path,
                pairing: &pairing
            )
            pairing?.failure = .encodeResponse
            guard request.generation == activeGeneration else {
                request.close()
                return
            }
            if let originalContext {
                guard router.isAuthorized(originalContext) else {
                    throw RemoteIrohGatewayAdapterError.unauthorizedPeer
                }
                _ = try authenticatedSession(peerEndpointID, sessionID: frame.sessionID)
            }
            if isUnpairRequest {
                Self.unpairLogger.info("Sending framed Iroh Unpair response after durable revocation")
            }
            pairing?.failure = .sendResponse
            try await request.respond(response)
            if let pairing {
                pairingResponseSent = true
                SentryTelemetryBootstrap.recordRemotePairingResponse(pairing)
            }
            if isUnpairRequest {
                Self.unpairLogger.info("Framed Iroh Unpair response delivery completed")
            }
            if request.generation == activeGeneration, originalContext != nil,
               response.kind != .streamError,
               var session = try? authenticatedSession(peerEndpointID, sessionID: frame.sessionID)
            {
                session.path = path
                session.sync.recordActivity()
                sessions[peerEndpointID] = session
                publishSessionCount()
                successfulResponseSent()
            }
        } catch {
            guard request.generation == activeGeneration else {
                request.close()
                return
            }
            if let pairing, !(error is CancellationError) {
                let failure: SentryTelemetryBootstrap.PairingFailure = if case let RemoteIrohGatewayAdapterError.remote(response) = error {
                    .init(code: response.code)
                } else {
                    pairing.failure
                }
                SentryTelemetryBootstrap.recordRemotePairingFailure(failure, context: pairing)
            }
            let frame = makeStreamError(error, messageID: messageID)
            do {
                try await request.respond(frame)
            } catch {
                request.close()
            }
            update { $0.lastError = error.localizedDescription }
        }
    }

    private func isUnpairRPC(_ frame: RemoteWireFrame) -> Bool {
        guard frame.kind == .rpcRequest,
              let rpc = try? frame.decodedPayload(
                  as: RemoteRPCRequest.self,
                  expectedKind: .rpcRequest
              )
        else { return false }
        return rpc.operation == .unpair
    }

    private func response(
        to frame: RemoteWireFrame,
        peerEndpointID: String,
        path: RemoteIrohPathKind,
        pairing: inout SentryTelemetryBootstrap.PairingContext?
    ) async throws -> RemoteWireFrame {
        guard frame.wireVersion == RemoteWireProtocol.currentVersion else {
            pairing?.failure = .unsupportedWireVersion
            throw RemoteIrohGatewayAdapterError.unsupportedWireVersion
        }

        switch frame.kind {
        case .pairingHello, .pairingPrepare:
            pairing?.failure = .decodeRequest
            let hello = try frame.decodedPayload(as: RemotePairingHello.self, expectedKind: frame.kind)
            guard (frame.kind == .pairingPrepare) == (hello.request.attemptID != nil) else {
                throw RemoteIrohGatewayAdapterError.malformedPayload
            }
            pairing?.attemptID = hello.request.attemptID ?? frame.messageID
            pairing?.failure = .rejected
            let routed = await router.route(
                .pairIroh(hello.request, authenticatedPeerEndpointID: peerEndpointID),
                context: .init(endpointID: peerEndpointID, deviceID: "", authorizationHeader: nil)
            )
            let payload = try successfulJSON(from: routed)
            return RemoteWireFrame(kind: .helloAccepted, messageID: frame.messageID, payload: payload)

        case .pairingConfirm:
            pairing?.failure = .decodeRequest
            let confirmation = try frame.decodedPayload(
                as: RemotePairingConfirmation.self,
                expectedKind: .pairingConfirm
            )
            pairing?.attemptID = confirmation.attemptID
            do {
                try router.confirmIroh(confirmation, peerEndpointID: peerEndpointID)
            } catch {
                throw RemoteIrohGatewayAdapterError.remote(RemoteGatewayRequestRouter.pairingError(error))
            }
            pairing?.failure = .encodeResponse
            return try RemoteWireFrame(
                kind: .pairingConfirmed, messageID: frame.messageID, encoding: confirmation.attemptID
            )

        case .syncConfirm:
            var session = try authenticatedSession(peerEndpointID, sessionID: frame.sessionID)
            let ticket = try frame.decodedPayload(as: UUID.self, expectedKind: .syncConfirm)
            guard session.sync.confirm(ticket) else {
                throw RemoteIrohGatewayAdapterError.syncRequired
            }
            session.path = path
            sessions[peerEndpointID] = session
            publishSessionCount()
            return try RemoteWireFrame(kind: .syncConfirmed, messageID: frame.messageID, encoding: ticket)

        case .authenticatedHello:
            try checkCredentialStorage()
            let hello = try frame.decodedPayload(
                as: RemoteAuthenticatedHello.self,
                expectedKind: .authenticatedHello
            )
            guard RemoteProtocol.supports(hello.protocolVersion) else {
                throw RemoteIrohGatewayAdapterError.remote(.init(
                    code: "unsupported_protocol_version",
                    message: "This version of RepoPrompt Remote is not supported by the Mac."
                ))
            }
            guard hello.expectedServerEndpointID == serverAddress?.endpointID,
                  hello.desktopInstanceID == desktopInstanceID
            else {
                throw RemoteIrohGatewayAdapterError.serverEndpointMismatch
            }
            let context = RemoteGatewayRequestContext(
                endpointID: peerEndpointID, deviceID: hello.deviceID,
                authorizationHeader: "Bearer \(hello.credential)"
            )
            guard router.isAuthorized(context) else {
                throw RemoteIrohGatewayAdapterError.unauthorizedPeer
            }
            let sessionID = hello.supportsSyncConfirmation == true ? UUID() : nil
            var sync = SyncState(sessionID: sessionID)
            sync.recordActivity()
            sessions[peerEndpointID] = Session(
                deviceID: hello.deviceID,
                authorizationHeader: "Bearer \(hello.credential)",
                sync: sync, path: path
            )
            publishSessionCount()
            let accepted = RemoteHelloAccepted(
                desktopInstanceID: desktopInstanceID ?? "",
                serverEndpointID: serverAddress?.endpointID ?? "",
                clientEndpointID: peerEndpointID,
                deviceID: hello.deviceID,
                sessionID: sessionID,
                serverAddress: currentAddress
            )
            return try RemoteWireFrame(kind: .helloAccepted, messageID: frame.messageID, encoding: accepted)

        case .rpcRequest:
            let session = try authenticatedSession(peerEndpointID, sessionID: frame.sessionID)
            let rpc = try frame.decodedPayload(as: RemoteRPCRequest.self, expectedKind: .rpcRequest)
            let request = try gatewayRequest(for: rpc)
            if !session.sync.permits(request) {
                throw RemoteIrohGatewayAdapterError.syncRequired
            }
            if case .unpair = request {
                Self.unpairLogger.info("Iroh Unpair RPC received over authenticated peer path")
            }
            let routingStarted = ContinuousClock.now
            let routed = await router.route(
                request,
                context: .init(
                    endpointID: peerEndpointID, deviceID: session.deviceID,
                    authorizationHeader: session.authorizationHeader
                )
            )
            if case .unpair = request {
                if (200 ..< 300).contains(routed.status) {
                    Self.unpairLogger.info("Iroh Unpair RPC produced a successful revocation response")
                } else {
                    Self.unpairLogger.error("Iroh Unpair RPC failed with status \(routed.status, privacy: .public)")
                }
            }
            var ticket: UUID?
            if rpc.operation == .snapshot, case .json = routed.content {
                var current = try authenticatedSession(peerEndpointID, sessionID: frame.sessionID)
                ticket = current.sync.issueTicket()
                sessions[peerEndpointID] = current
            }
            let rpcResponse = rpcResponse(
                from: routed,
                syncTicket: ticket,
                compressSnapshot: rpc.operation == .snapshot && rpc.acceptsCompressedSnapshot == true
            )
            let reply = try RemoteWireFrame(
                kind: .rpcResponse,
                messageID: frame.messageID,
                encoding: rpcResponse
            )
            if rpc.operation == .snapshot {
                let elapsed = routingStarted.duration(to: .now)
                Self.syncLogger.info("Snapshot ready after \(elapsed, privacy: .public), payload \(reply.payload.count, privacy: .public) bytes")
            }
            return reply

        case .eventSubscribe:
            let session = try authenticatedSession(peerEndpointID, sessionID: frame.sessionID)
            let subscription = try frame.decodedPayload(
                as: RemoteEventSubscriptionRequest.self,
                expectedKind: .eventSubscribe
            )
            guard subscription.desktopInstanceID == desktopInstanceID else {
                throw RemoteIrohGatewayAdapterError.serverEndpointMismatch
            }
            let routed = await router.route(
                .events(after: subscription.after),
                context: .init(
                    endpointID: peerEndpointID, deviceID: session.deviceID,
                    authorizationHeader: session.authorizationHeader
                )
            )
            switch routed.content {
            case let .events(events):
                if events.isEmpty {
                    return try RemoteWireFrame(
                        kind: .heartbeat,
                        messageID: frame.messageID,
                        encoding: RemoteHeartbeat()
                    )
                }
                return try boundedEventFrame(events, messageID: frame.messageID)
            case let .error(error):
                return try RemoteWireFrame(kind: .streamError, messageID: frame.messageID, encoding: error)
            case .json:
                throw RemoteIrohGatewayAdapterError.invalidRouterResponse
            }

        case .helloAccepted, .pairingConfirmed, .syncConfirmed, .rpcResponse, .event, .heartbeat, .streamError:
            throw RemoteIrohGatewayAdapterError.unexpectedClientFrame
        }
    }

    private func boundedEventFrame(
        _ events: [RemoteEvent],
        messageID: UUID?
    ) throws -> RemoteWireFrame {
        var selected: [RemoteEvent] = []
        for event in events.prefix(64) {
            let candidate = try RemoteWireFrame(
                kind: .event,
                messageID: messageID,
                encoding: selected + [event]
            )
            do {
                try candidate.validateEncodedLimit(direction: .serverEvent)
                selected.append(event)
            } catch RemoteWireContractError.frameTooLarge {
                break
            }
        }
        guard !selected.isEmpty else {
            return try RemoteWireFrame(
                kind: .streamError,
                messageID: messageID,
                encoding: RemoteErrorResponse(
                    code: "snapshot_required",
                    message: "The next event exceeds the replay limit. Refresh the snapshot.",
                    retryable: true
                )
            )
        }
        return try RemoteWireFrame(kind: .event, messageID: messageID, encoding: selected)
    }

    private func checkCredentialStorage() throws {
        if authenticationUnavailable() {
            throw RemoteIrohGatewayAdapterError.remote(.init(
                code: "pairing_storage_unavailable",
                message: "Open Remote settings on the Mac to recover its pairing storage.",
                retryable: true
            ))
        }
    }

    private func authenticatedSession(_ peerEndpointID: String, sessionID: UUID?) throws -> Session {
        try checkCredentialStorage()
        guard let session = sessions[peerEndpointID], sessionID == session.sync.sessionID else {
            throw RemoteIrohGatewayAdapterError.sessionRequired
        }
        let context = RemoteGatewayRequestContext(
            endpointID: peerEndpointID, deviceID: session.deviceID,
            authorizationHeader: session.authorizationHeader
        )
        guard router.isAuthorized(context) else {
            sessions.removeValue(forKey: peerEndpointID)
            publishSessionCount()
            throw RemoteIrohGatewayAdapterError.unauthorizedPeer
        }
        return session
    }

    private func gatewayRequest(for rpc: RemoteRPCRequest) throws -> RemoteGatewayRequest {
        switch rpc.operation {
        case .unpair: return .unpair
        case .snapshot: return .snapshot
        case .diagnostics: return .diagnostics
        case .workspaces: return .workspaces
        case .sessions: return .sessions
        case .agents: return .agents
        case .workflows: return .workflows
        case .history:
            let request = try decodePayload(RemoteHistoryRPCRequest.self, from: rpc.payload)
            return .history(request)
        case .transcript:
            let request = try decodePayload(RemoteTranscriptRPCRequest.self, from: rpc.payload)
            return .transcript(.init(
                sessionID: request.sessionID,
                paging: Self.transcriptPaging(for: request),
                limit: request.limit,
                includeDetails: request.includeDetails
            ))
        case .imageAttachment:
            return try .imageAttachment(decodePayload(RemoteImageAttachmentRequest.self, from: rpc.payload))
        case .workspaceVoice:
            return try .workspaceVoice(decodePayload(RemoteWorkspaceVoiceRequest.self, from: rpc.payload))
        case .workspacePresentation:
            return try .workspacePresentation(decodePayload(RemoteWorkspacePresentation.self, from: rpc.payload))
        case .command:
            return try .command(
                decodePayload(RemoteCommandRequest.self, from: rpc.payload),
                endpoint: .commands
            )
        case .contextBuilder:
            return try .command(
                decodePayload(RemoteCommandRequest.self, from: rpc.payload),
                endpoint: .contextBuilder
            )
        }
    }

    static func transcriptPaging(for request: RemoteTranscriptRPCRequest) -> RemoteTranscriptPageRequest {
        if let itemID = request.itemID {
            return .exactItem(itemID)
        }
        if request.pagingMode == .legacyForward {
            return .legacyForward(afterSequenceIndex: request.afterSequenceIndex)
        }
        if request.pagingMode == .recentBackward || request.before != nil {
            return .recentBackward(before: request.before)
        }
        // The first Iroh Remote build omitted pagingMode and sent a nil before
        // cursor for its initial recent-first page. Preserve that wire behavior.
        return .recentBackward(before: nil)
    }

    private func decodePayload<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do { return try decoder.decode(type, from: data) }
        catch { throw RemoteIrohGatewayAdapterError.malformedPayload }
    }

    private func successfulJSON(from response: RemoteGatewayResponse) throws -> Data {
        guard (200 ..< 300).contains(response.status) else {
            if case let .error(error) = response.content {
                throw RemoteIrohGatewayAdapterError.remote(error)
            }
            throw RemoteIrohGatewayAdapterError.invalidRouterResponse
        }
        guard case let .json(data) = response.content else {
            throw RemoteIrohGatewayAdapterError.invalidRouterResponse
        }
        return data
    }

    private func rpcResponse(
        from response: RemoteGatewayResponse,
        syncTicket: UUID?,
        compressSnapshot: Bool
    ) -> RemoteRPCResponse {
        switch response.content {
        case let .json(data):
            RemoteRPCResponse(result: data, syncTicket: syncTicket, compressSnapshot: compressSnapshot)
        case let .error(error):
            RemoteRPCResponse(error: error)
        case .events:
            RemoteRPCResponse(error: .init(code: "invalid_response", message: "Invalid RPC response."))
        }
    }

    private func makeStreamError(_ error: Error, messageID: UUID?) -> RemoteWireFrame {
        let response: RemoteErrorResponse = switch error {
        case let RemoteIrohGatewayAdapterError.remote(remote): remote
        case RemoteNetworkError.responseTooLarge:
            RemoteErrorResponse(code: "response_too_large", message: error.localizedDescription)
        case RemoteIrohGatewayAdapterError.sessionRequired:
            RemoteErrorResponse(code: "session_required", message: error.localizedDescription, retryable: true)
        case RemoteIrohGatewayAdapterError.syncRequired:
            RemoteErrorResponse(code: "sync_required", message: error.localizedDescription, retryable: true)
        case RemoteIrohGatewayAdapterError.unauthorizedPeer:
            RemoteErrorResponse(code: "unauthorized", message: error.localizedDescription)
        case RemoteIrohGatewayAdapterError.serverEndpointMismatch:
            RemoteErrorResponse(code: "endpoint_mismatch", message: error.localizedDescription)
        default:
            RemoteErrorResponse(code: "transport_error", message: error.localizedDescription)
        }
        return (try? RemoteWireFrame(kind: .streamError, messageID: messageID, encoding: response))
            ?? RemoteWireFrame(kind: .streamError, messageID: messageID)
    }

    private func update(_ mutation: (inout RemoteIrohGatewayDiagnostics) -> Void) {
        mutation(&diagnostics)
        diagnostics.lastTransitionAt = Date()
        stateChanged(diagnostics)
    }

    private func publishSessionCount() {
        let now = Date()
        var peers: [String: RemoteIrohGatewayDiagnostics.Peer] = [:]
        for session in sessions.values {
            let readiness = session.sync.readiness(at: now)
            guard readiness != .offline else { continue }
            peers[session.deviceID] = .init(
                readiness: readiness, path: session.path,
                lastSyncedActivityAt: session.sync.hasConfirmedSync ? session.sync.lastActivityAt : nil
            )
        }
        guard diagnostics.peers != peers else { return }
        update { $0.peers = peers }
    }
}

enum RemoteIrohGatewayAdapterError: LocalizedError {
    case notRunning
    case invalidEndpoint
    case unsupportedWireVersion
    case serverEndpointMismatch
    case unauthorizedPeer
    case sessionRequired
    case syncRequired
    case unexpectedClientFrame
    case invalidRouterResponse
    case malformedPayload
    case remote(RemoteErrorResponse)

    var errorDescription: String? {
        switch self {
        case .notRunning: "The Iroh endpoint is not running."
        case .invalidEndpoint: "The Iroh endpoint did not provide a valid identity."
        case .unsupportedWireVersion: "The Iroh wire version is unsupported."
        case .serverEndpointMismatch: "The authenticated server endpoint did not match the pairing record."
        case .sessionRequired: "The Mac session ended. Reconnect and sync again."
        case .syncRequired: "Confirm the first snapshot before using this session."
        case .unauthorizedPeer: "The authenticated Iroh peer is not paired."
        case .unexpectedClientFrame: "The client sent an unexpected Iroh frame."
        case .invalidRouterResponse: "The application router returned an invalid response."
        case .malformedPayload: "The Iroh request payload is malformed."
        case let .remote(error): error.message
        }
    }
}
