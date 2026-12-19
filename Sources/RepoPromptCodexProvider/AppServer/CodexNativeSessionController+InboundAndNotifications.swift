import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation

package extension CodexNativeSessionController {
    func ensureInboundStreamsStarted() async {
        try? await ensureInboundStreamsStartedForRecovery()
    }

    func ensureInboundStreamsStartedForRecovery() async throws {
        try await inboundStreamInstallationMutex.withLock {
            try await startNotificationStreamIfNeeded()
            try await startServerRequestStreamIfNeeded()
        }
    }

    func shouldInstallInboundStreamTask() throws -> Bool {
        switch withEventsStateLock({ lifecycleState }) {
        case .binding, .active:
            return true
        case .fresh:
            return false
        case .shuttingDown, .terminated:
            // Recovery must not interpret a retired controller's refusal as successful setup.
            throw CodexSessionControllerError.invalidLifecycleState("shutting down or terminated")
        }
    }

    func startNotificationStreamIfNeeded() async throws {
        try await installInboundStreamIfNeeded(
            kind: .notifications,
            acquireSubscription: { [client] in
                let subscription = try await client.subscribeNotificationsWithTransportGeneration()
                return (subscription.stream, subscription.transportGeneration)
            },
            handleElement: { controller, notification in
                await controller.handleOrBufferNotification(notification)
            }
        )
    }

    func startServerRequestStreamIfNeeded() async throws {
        try await installInboundStreamIfNeeded(
            kind: .serverRequests,
            acquireSubscription: { [client] in
                let subscription = try await client.subscribeServerRequestsWithTransportGeneration()
                return (subscription.stream, subscription.transportGeneration)
            },
            handleElement: { controller, request in
                await controller.handleOrBufferServerRequest(request)
            }
        )
    }

    func installInboundStreamIfNeeded<Element>(
        kind: InboundStreamKind,
        acquireSubscription: () async throws -> (stream: AsyncStream<Element>, transportGeneration: UInt64),
        handleElement: @escaping (CodexNativeSessionController, Element) async -> Void
    ) async throws {
        guard try shouldInstallInboundStreamTask() else { return }
        guard let healthyGeneration = await client.healthyTransportGeneration() else {
            retireInboundStreamTask(kind: kind)
            throw CodexAppServerClient.ClientError.processNotRunning
        }
        if reconcileInboundStreamTask(kind: kind, healthyGeneration: healthyGeneration) {
            return
        }

        let subscription = try await acquireSubscription()
        try Task.checkCancellation()
        guard await client.healthyTransportGeneration() == subscription.transportGeneration else {
            throw CodexAppServerClient.ClientError.processNotRunning
        }
        guard try shouldInstallInboundStreamTask() else { return }
        let token = UUID()
        let startGate = CodexInboundStreamTaskStartGate()
        let task = Task { [weak self] in
            await startGate.wait()
            for await element in subscription.stream {
                guard let self else { return }
                do {
                    try await eventHandlingMutex.withLock {
                        await handleElement(self, element)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    return
                }
            }
            guard let self else { return }
            await handleInboundStreamDidExit(
                kind: kind,
                source: kind.sourceDescription,
                ownershipToken: token,
                transportGeneration: subscription.transportGeneration
            )
        }
        installInboundStreamTask(
            .init(
                token: token,
                transportGeneration: subscription.transportGeneration,
                task: task
            ),
            kind: kind
        )
        await startGate.open()
    }

    internal func currentInboundStreamTask(kind: InboundStreamKind) -> InboundStreamTaskRecord? {
        inboundStreamTaskLock.lock()
        defer { inboundStreamTaskLock.unlock() }
        switch kind {
        case .notifications:
            return notificationTask
        case .serverRequests:
            return serverRequestTask
        }
    }

    func reconcileInboundStreamTask(
        kind: InboundStreamKind,
        healthyGeneration: UInt64
    ) -> Bool {
        let existing = currentInboundStreamTask(kind: kind)
        guard let existing else { return false }
        guard existing.transportGeneration != healthyGeneration else { return true }
        retireInboundStreamTask(kind: kind, ownershipToken: existing.token)
        return false
    }

    func retireInboundStreamTask(
        kind: InboundStreamKind,
        ownershipToken: UUID? = nil
    ) {
        let retired = inboundStreamTaskLock.withLock { () -> InboundStreamTaskRecord? in
            switch kind {
            case .notifications:
                guard ownershipToken == nil || notificationTask?.token == ownershipToken else { return nil }
                let record = notificationTask
                notificationTask = nil
                return record
            case .serverRequests:
                guard ownershipToken == nil || serverRequestTask?.token == ownershipToken else { return nil }
                let record = serverRequestTask
                serverRequestTask = nil
                return record
            }
        }
        retired?.task.cancel()
    }

    internal func installInboundStreamTask(
        _ record: InboundStreamTaskRecord,
        kind: InboundStreamKind
    ) {
        inboundStreamTaskLock.lock()
        switch kind {
        case .notifications:
            notificationTask = record
        case .serverRequests:
            serverRequestTask = record
        }
        inboundStreamTaskLock.unlock()
    }

    func retireInboundStreamTasks(transportGeneration: UInt64?) {
        guard let transportGeneration else { return }
        recordRetiredHookTrustGeneration(transportGeneration)

        inboundStreamTaskLock.lock()
        let notification = notificationTask?.transportGeneration == transportGeneration
            ? notificationTask
            : nil
        let serverRequests = serverRequestTask?.transportGeneration == transportGeneration
            ? serverRequestTask
            : nil
        if notification != nil { notificationTask = nil }
        if serverRequests != nil { serverRequestTask = nil }
        inboundStreamTaskLock.unlock()
        notification?.task.cancel()
        serverRequests?.task.cancel()
    }

    func retireAllInboundStreamTasks() {
        inboundStreamTaskLock.lock()
        let notification = notificationTask
        let serverRequests = serverRequestTask
        notificationTask = nil
        serverRequestTask = nil
        inboundStreamTaskLock.unlock()
        notification?.task.cancel()
        serverRequests?.task.cancel()
    }

    func beginBindingSession() {
        isBindingSession = true
        bufferedInbound.removeAll(keepingCapacity: true)
        commandExecutionMirrorStateByItemID.removeAll(keepingCapacity: true)
    }

    func cancelBindingSession() {
        isBindingSession = false
        bufferedInbound.removeAll(keepingCapacity: false)
        commandExecutionMirrorStateByItemID.removeAll(keepingCapacity: true)
    }

    func finishBindingAndDrainBufferedInbound() async {
        let pending = bufferedInbound
        bufferedInbound.removeAll(keepingCapacity: false)
        isBindingSession = false
        for inbound in pending {
            switch inbound {
            case let .notification(notification):
                await handleNotification(notification)
            case let .serverRequest(request):
                await handleServerRequest(request)
            }
        }
    }

    func handleOrBufferNotification(_ notification: CodexAppServerClient.Notification) async {
        if isBindingSession {
            appendBufferedInbound(.notification(notification))
            return
        }
        await handleNotification(notification)
    }

    func handleOrBufferServerRequest(_ request: CodexAppServerClient.ServerRequest) async {
        if isBindingSession {
            appendBufferedInbound(.serverRequest(request))
            return
        }
        await handleServerRequest(request)
    }

    func appendBufferedInbound(_ inbound: BufferedInbound) {
        if bufferedInbound.count >= maxBufferedInbound {
            bufferedInbound.removeFirst()
            logCodexDebug("[CodexNativeController] dropping oldest pre-bind inbound event due to buffer cap")
        }
        bufferedInbound.append(inbound)
    }

    func handleInboundStreamDidExit(
        kind: InboundStreamKind,
        source: String,
        ownershipToken: UUID,
        transportGeneration: UInt64?
    ) async {
        let stillOwnsSlot = inboundStreamTaskLock.withLock {
            switch kind {
            case .notifications:
                let ownsSlot = notificationTask?.token == ownershipToken
                if ownsSlot { notificationTask = nil }
                return ownsSlot
            case .serverRequests:
                let ownsSlot = serverRequestTask?.token == ownershipToken
                if ownsSlot { serverRequestTask = nil }
                return ownsSlot
            }
        }
        if shouldSuppressHookTrustStreamEnd(transportGeneration: transportGeneration) {
            let generationDescription = transportGeneration.map(String.init) ?? "unknown"
            logCodexDebug(
                "[CodexNativeController] suppressing planned hook-trust transport retirement "
                    + "source=\(source) generation=\(generationDescription)"
            )
            return
        }
        guard stillOwnsSlot else {
            logCodexDebug(
                "[CodexNativeController] ignoring superseded inbound stream ending "
                    + "source=\(source)"
            )
            return
        }
        do {
            try await eventHandlingMutex.withLock {
                await handleTransportStreamEnded(source: source)
            }
        } catch is CancellationError {
            return
        } catch {
            return
        }
    }

    /// Called when a transport subscription stream (notifications or serverRequests) ends.
    ///
    /// Emits a transport-closed error event and finishes the `events` stream so the
    /// downstream coordinator's `for await` loop can exit and handle terminal failure.
    /// Skipped during intentional `shutdown()`, and guaranteed to fire at most once
    /// via `didHandleTransportEnd`.
    ///
    /// Related:
    /// - CodexAppServerClient.terminateTransport (finishes subscriber continuations)
    /// - CodexAgentModeCoordinator.ensureCodexNativeSession (consumes events stream)
    /// - ClaudeNativeProcessSessionController.handleStdoutEOF (reference termination)
    static func turnScope(threadID: String?, turnID: String?) -> TurnScope? {
        guard let threadID = nonEmptyString(threadID),
              let turnID = nonEmptyString(turnID)
        else {
            return nil
        }
        return .init(threadID: threadID, turnID: turnID)
    }

    func isActiveTurnScope(_ scope: TurnScope) -> Bool {
        guard scope.threadID == threadID else { return false }
        return activeTurnIDs.contains(scope.turnID)
            || routingCurrentTurnID == scope.turnID
            || authoritativeLifecycleTurnID == scope.turnID
    }

    func cachePendingTurnFailure(_ failure: TurnFailure, for scope: TurnScope) {
        if pendingTurnFailuresByScope[scope] == nil {
            pendingTurnFailureScopeOrder.append(scope)
        }
        pendingTurnFailuresByScope[scope] = failure
        if pendingTurnFailureScopeOrder.count > Self.maxPendingTurnFailures {
            let overflow = pendingTurnFailureScopeOrder.count - Self.maxPendingTurnFailures
            for expiredScope in pendingTurnFailureScopeOrder.prefix(overflow) {
                pendingTurnFailuresByScope.removeValue(forKey: expiredScope)
            }
            pendingTurnFailureScopeOrder.removeFirst(overflow)
        }
    }

    func takePendingTurnFailure(for scope: TurnScope) -> TurnFailure? {
        pendingTurnFailureScopeOrder.removeAll(where: { $0 == scope })
        return pendingTurnFailuresByScope.removeValue(forKey: scope)
    }

    func pendingTurnFailureScope(preferredTurnID: String? = nil) -> TurnScope? {
        let candidateTurnIDs = [
            preferredTurnID,
            authoritativeLifecycleTurnID,
            routingCurrentTurnID,
            activeTurnIDs.count == 1 ? activeTurnIDs.first : nil
        ]
        for candidateTurnID in candidateTurnIDs {
            guard let scope = Self.turnScope(
                threadID: threadID,
                turnID: candidateTurnID
            ) else {
                continue
            }
            if pendingTurnFailuresByScope[scope] != nil {
                return scope
            }
        }
        guard let threadID = Self.nonEmptyString(threadID) else { return nil }
        let matchingScopes = pendingTurnFailureScopeOrder.filter {
            $0.threadID == threadID && pendingTurnFailuresByScope[$0] != nil
        }
        return matchingScopes.count == 1 ? matchingScopes[0] : nil
    }

    func handleTransportStreamEnded(source: String) async {
        let shouldHandle = withEventsStateLock { () -> Bool in
            if lifecycleState == .shuttingDown {
                return false
            }
            guard lifecycleState != .terminated else { return false }
            guard !didHandleTransportEnd else { return false }
            didHandleTransportEnd = true
            lifecycleState = .terminated
            return true
        }
        guard shouldHandle else { return }

        logCodexDebug("[CodexNativeController] transport stream ended source=\(source), emitting error + finishing events")
        if let scope = pendingTurnFailureScope(),
           let failure = takePendingTurnFailure(for: scope)
        {
            await emit(.turnCompleted(
                turnID: scope.turnID,
                status: .failed,
                failure: failure
            ))
        }
        pendingTurnFailuresByScope.removeAll(keepingCapacity: false)
        pendingTurnFailureScopeOrder.removeAll(keepingCapacity: false)
        // The error message must contain "transport closed" for coordinator reconnect logic.
        await emit(.error("Codex transport closed unexpectedly."))
        finishEventsStreamIfNeeded()
    }

    func registerActiveTurn(_ turnID: String, makeCurrent: Bool = true) {
        let trimmed = turnID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeTurnIDs.insert(trimmed)
        activeTurnOrder.removeAll(where: { $0 == trimmed })
        activeTurnOrder.append(trimmed)
        if makeCurrent {
            routingCurrentTurnID = trimmed
        }
    }

    /// Lightweight pre-registration: ensures the turn ID is known to the routing filter
    /// without mutating `activeTurnOrder` or `routingCurrentTurnID`. This prevents cascade drops
    /// when a lifecycle event (`turn/started`) was missed upstream.
    ///
    /// Related:
    /// - shouldDropNotificationForRouting (uses activeTurnIDs for drop decisions)
    /// - Investigation Gap 4: routing drop cascade prevention
    func observeTurnIDForRouting(_ turnID: String) {
        let trimmed = turnID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Only insert into activeTurnIDs — don't touch activeTurnOrder or routingCurrentTurnID
        // to minimize side effects from pre-registration.
        activeTurnIDs.insert(trimmed)
    }

    func unregisterActiveTurn(_ turnID: String) {
        let trimmed = turnID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeTurnIDs.remove(trimmed)
        activeTurnOrder.removeAll(where: { $0 == trimmed })
        activeTurnIDsWithObservedActivity.remove(trimmed)
        assistantEmittedTextByTurnID.removeValue(forKey: trimmed)
        if routingCurrentTurnID == trimmed {
            routingCurrentTurnID = activeTurnOrder.last(where: { activeTurnIDsWithObservedActivity.contains($0) })
        }
    }

    func markTurnActivity(_ turnID: String, makeCurrent: Bool) {
        registerActiveTurn(turnID, makeCurrent: makeCurrent)
        activeTurnIDsWithObservedActivity.insert(turnID)
    }

    func recordLifecycleAuthorityObservation(
        turnID: String,
        kind: LifecycleAuthorityObservationKind
    ) {
        guard let authoritativeLifecycleTurnID,
              authoritativeLifecycleTurnID != turnID
        else {
            return
        }
        let lineage = LifecycleAuthorityReconciliationLineage(
            expectedCurrentTurnID: authoritativeLifecycleTurnID,
            acceptedDispatchTurnID: turnID
        )
        let observation = LifecycleAuthorityObservation(lineage: lineage, kind: kind)
        lifecycleAuthorityObservations.removeAll(where: { $0 == observation })
        lifecycleAuthorityObservations.append(observation)
        if lifecycleAuthorityObservations.count > 8 {
            lifecycleAuthorityObservations.removeFirst(lifecycleAuthorityObservations.count - 8)
        }
        if pendingLifecycleAuthorityReconciliation == lineage {
            applyLifecycleAuthorityReconciliation(observation)
        }
    }

    func applyLifecycleAuthorityReconciliation(
        _ observation: LifecycleAuthorityObservation
    ) {
        let lineage = observation.lineage
        guard pendingLifecycleAuthorityReconciliation == lineage,
              authoritativeLifecycleTurnID == lineage.expectedCurrentTurnID
        else {
            return
        }
        switch observation.kind {
        case .started:
            let expectedWasRoutingCurrent = routingCurrentTurnID == lineage.expectedCurrentTurnID
            unregisterActiveTurn(lineage.expectedCurrentTurnID)
            registerActiveTurn(
                lineage.acceptedDispatchTurnID,
                makeCurrent: expectedWasRoutingCurrent
            )
            authoritativeLifecycleTurnID = lineage.acceptedDispatchTurnID
        case .completed:
            unregisterActiveTurn(lineage.expectedCurrentTurnID)
            unregisterActiveTurn(lineage.acceptedDispatchTurnID)
            authoritativeLifecycleTurnID = nil
        }
        pendingLifecycleAuthorityReconciliation = nil
        lifecycleAuthorityObservations.removeAll(where: { $0.lineage == lineage })
    }

    func handleNotification(_ notification: CodexAppServerClient.Notification) async {
        guard let threadID else { return }
        let params = decodeParams(notification.params)
        #if DEBUG
            writeRawEventLogRecord(kind: "notification.received", method: notification.method, payload: params)
        #endif
        if Self.removedSyntheticNotificationMethods.contains(notification.method) {
            return
        }

        // Pre-register observed turn IDs before the routing drop decision to prevent
        // cascade drops when a lifecycle event (turn/started) was missed due to decode
        // failures. Only pre-register for turn/item-scoped methods when the thread matches.
        if Self.isTurnOrItemScopedNotificationMethod(notification.method) {
            let notifiedThreadID = Self.notificationThreadID(from: params)
            let threadMatches = notifiedThreadID == nil || notifiedThreadID == threadID
            if notifiedThreadID == nil {
                logCodexDebug(
                    "[CodexNativeController] turn/item notification missing thread identifier method=\(notification.method)"
                )
            }
            if threadMatches, let observedTurnID = Self.notificationTurnID(from: params) {
                observeTurnIDForRouting(observedTurnID)
            }
        }

        if Self.shouldDropNotificationForRouting(
            method: notification.method,
            params: params,
            activeThreadID: threadID,
            currentTurnID: routingCurrentTurnID,
            activeTurnIDs: activeTurnIDs,
            debugLoggingEnabled: options.host.isDebugLoggingEnabled
        ) {
            #if DEBUG
                writeRawEventLogRecord(kind: "notification.dropped", method: notification.method, payload: params)
            #endif
            return
        }
        let notifiedTurnID = Self.notificationTurnID(from: params)
        if let notifiedTurnID,
           Self.shouldPromoteCurrentTurn(
               method: notification.method,
               notifiedTurnID: notifiedTurnID,
               currentTurnID: routingCurrentTurnID
           )
        {
            markTurnActivity(notifiedTurnID, makeCurrent: true)
        }
        // Preserve semantic/unknown activity before item/tool deduplication or malformed-payload
        // early returns. Reuse the existing scoped non-rendering liveness channel; no history or
        // extra event registry. The coordinator applies its current controller/turn acceptance.
        // A validated MCP item is represented by the typed tool event below, not an opaque
        // warning as well. This is semantic coverage, not a quiet/neutral method exception:
        // the ordinary coordinator still records toolActivity for that event.
        let representedMCPToolEvent: ToolLifecycleEvent? = {
            guard let item = Self.canonicalItem(from: params),
                  Self.canonicalItemScope(from: params, item: item) != nil,
                  item["id"] is String,
                  ["mcptoolcall", "mcp_tool_call"].contains(normalizedTypeString(from: item)),
                  item["arguments"] is [String: Any] || item["arguments"] is NSNull else { return nil }
            let status = item["status"] as? String
            if notification.method == "item/started" {
                guard status == "inProgress" else { return nil }
            } else if notification.method == "item/completed" {
                guard (status == "completed" && (item["result"] as? [String: Any])?["content"] is [Any])
                    || (status == "failed" && (item["result"] is [String: Any] || item["error"] is [String: Any])) else { return nil }
            } else { return nil }
            return parseCanonicalMCPToolLifecycleEvent(method: notification.method, item: item)
        }()
        // Ordinary decoding owns positively recognized metadata. Unknown/malformed packets
        // still fall through to negative evidence; a method namespace is never sufficient.
        let livenessActivity = Self.parseLivenessActivity(method: notification.method, params: params)
        if let representedMCPToolEvent, case let .result(_, _, _, _, isError, _) = representedMCPToolEvent, isError != false {
            // A failed or indeterminate mirror remains evidence even if its successful item
            // was already rendered and the unchanged lifecycle deduplication drops this update.
            await emitUnrepresentedActivity(method: notification.method, params: params)
        } else if representedMCPToolEvent == nil, livenessActivity?.kind != .protocolMetadata,
                  hasUnrepresentedActivity(method: notification.method, params: params)
        {
            await emitUnrepresentedActivity(method: notification.method, params: params)
        }
        switch notification.method {
        case "turn/started", "codex/event/turn_started":
            emittedToolEventDedupKeys.removeAll(keepingCapacity: true)
            let turnID: String?
            if let turn = params["turn"] as? [String: Any] {
                turnID = (turn["id"] as? String) ?? (turn["turn_id"] as? String)
                if let turnID {
                    registerActiveTurn(turnID, makeCurrent: false)
                    if authoritativeLifecycleTurnID == nil || authoritativeLifecycleTurnID == turnID {
                        authoritativeLifecycleTurnID = turnID
                    } else {
                        recordLifecycleAuthorityObservation(turnID: turnID, kind: .started)
                    }
                }
            } else {
                turnID = notifiedTurnID
                if let notifiedTurnID {
                    registerActiveTurn(notifiedTurnID, makeCurrent: false)
                    if authoritativeLifecycleTurnID == nil || authoritativeLifecycleTurnID == notifiedTurnID {
                        authoritativeLifecycleTurnID = notifiedTurnID
                    } else {
                        recordLifecycleAuthorityObservation(turnID: notifiedTurnID, kind: .started)
                    }
                }
            }
            await emit(.turnStarted(turnID: turnID))
        case "turn/completed", "codex/event/turn_completed":
            emittedToolEventDedupKeys.removeAll(keepingCapacity: true)
            let turnPayload = params["turn"] as? [String: Any]
            let status = mapTurnStatus((turnPayload?["status"] as? String) ?? "completed")
            let parsedTurnID =
                (turnPayload?["id"] as? String)
                    ?? (turnPayload?["turn_id"] as? String)
                    ?? notifiedTurnID
            let turnID = parsedTurnID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let wasActive = turnID.map { activeTurnIDs.contains($0) } ?? false
            let trackingWasUncertain = activeTurnIDs.isEmpty || routingCurrentTurnID == nil
            let matchesCurrentTurn = turnID != nil && turnID == routingCurrentTurnID
            let nilCompletionHasSingleActiveTurn = turnID == nil
                && activeTurnIDs.count <= 1
                && authoritativeLifecycleTurnID != nil
            let acceptedCompletion = wasActive
                || matchesCurrentTurn
                || trackingWasUncertain
                || nilCompletionHasSingleActiveTurn
            let resolvedTurnID = turnID
                ?? (nilCompletionHasSingleActiveTurn ? authoritativeLifecycleTurnID : nil)
            let completionScope = Self.turnScope(
                threadID: threadID,
                turnID: resolvedTurnID
            )
            let cachedFailure: TurnFailure? = if acceptedCompletion, let completionScope {
                takePendingTurnFailure(for: completionScope)
            } else {
                nil
            }
            let authoritativeFailure = turnPayload.flatMap(Self.parseTurnFailure)
            let selectedFailure: TurnFailure? = if acceptedCompletion, status == .failed {
                .init(
                    message: authoritativeFailure?.message
                        ?? cachedFailure?.message
                        ?? "Codex turn failed.",
                    codexErrorInfo: authoritativeFailure?.codexErrorInfo,
                    additionalDetails: authoritativeFailure?.additionalDetails
                )
            } else {
                nil
            }
            if acceptedCompletion, status != .failed, cachedFailure != nil {
                logCodexDebug(
                    "[CodexNativeController] discarding contradictory cached error turnID=\(resolvedTurnID ?? "nil") status=\(status)"
                )
            }
            if let turnID {
                recordLifecycleAuthorityObservation(turnID: turnID, kind: .completed)
                unregisterActiveTurn(turnID)
                if authoritativeLifecycleTurnID == turnID {
                    authoritativeLifecycleTurnID = nil
                }
            } else if nilCompletionHasSingleActiveTurn,
                      let authoritativeLifecycleTurnID
            {
                unregisterActiveTurn(authoritativeLifecycleTurnID)
                self.authoritativeLifecycleTurnID = nil
            } else if authoritativeLifecycleTurnID == nil,
                      let routingCurrentTurnID
            {
                unregisterActiveTurn(routingCurrentTurnID)
            }
            if acceptedCompletion {
                await emit(.turnCompleted(
                    turnID: turnID,
                    status: status,
                    failure: selectedFailure
                ))
            } else {
                logCodexDebug(
                    "[CodexNativeController] ignoring turnCompleted for non-active turnID=\(turnID ?? "nil") currentTurnID=\(routingCurrentTurnID ?? "nil") activeTurnIDs=\(Array(activeTurnIDs).joined(separator: ","))"
                )
            }
        case "codex/event/task_complete":
            // The app-server currently mirrors task completion through canonical
            // `turn/completed` notifications as well. Treat `task_complete` as a
            // non-authoritative lifecycle hint here so one backend turn yields one
            // local completion event and we do not stale-finalize follow-up turns.
            break
        case "thread/compacted":
            let compactionTurnID = notifiedTurnID ?? routingCurrentTurnID ?? authoritativeLifecycleTurnID
            if markContextCompactionEmitted(turnID: compactionTurnID, canonical: false) {
                await emit(.contextCompacted(turnID: compactionTurnID))
            }
        case "item/agentMessage/delta":
            guard let delta = params["delta"] as? String,
                  params["itemId"] == nil || params["itemId"] is String,
                  let scope = Self.canonicalItemScope(from: params)
            else {
                await emitUnrepresentedActivity(method: notification.method, params: params)
                break
            }
            guard !completedCanonicalItemScopes.contains(scope) else { break }
            var state = assistantEmittedTextByTurnID[scope.turnID]
                ?? AssistantEmittedTextState(itemID: scope.itemID, text: "")
            if state.itemID != scope.itemID {
                state = AssistantEmittedTextState(itemID: scope.itemID, text: delta)
            } else {
                state.text.append(delta)
            }
            assistantEmittedTextByTurnID[scope.turnID] = state
            await emit(.canonicalAssistantDelta(text: delta, scope: scope))
        case "codex/event/agent_message":
            let legacyTurnID = Self.notificationTurnID(from: params)
            let legacyItemID = Self.notificationItemID(
                from: params,
                includeTopLevelIDFallback: false
            )
            if let legacyTurnID, let legacyItemID,
               completedCanonicalItemScopes.contains(.init(
                   turnID: legacyTurnID,
                   itemID: legacyItemID
               ))
            {
                break
            }
            if legacyItemID == nil,
               let legacyTurnID,
               canonicalAssistantCompletionTurnIDs.contains(legacyTurnID)
            {
                break
            }
            if let message = Self.assistantMessageText(from: params), !message.isEmpty {
                if let turnID = legacyTurnID {
                    let itemID = legacyItemID
                    var state = assistantEmittedTextByTurnID[turnID]
                        ?? AssistantEmittedTextState(itemID: itemID, text: "")
                    if let previousItemID = state.itemID,
                       let itemID,
                       previousItemID != itemID
                    {
                        state = AssistantEmittedTextState(itemID: itemID, text: "")
                    } else {
                        state.itemID = state.itemID ?? itemID
                    }
                    let emittedText = state.text
                    let emittedUTF8 = emittedText.utf8
                    let completeUTF8 = message.utf8
                    if completeUTF8.elementsEqual(emittedUTF8) {
                        break
                    }
                    if !emittedText.isEmpty {
                        guard completeUTF8.starts(with: emittedUTF8) else {
                            // A non-prefix complete message cannot prove which bytes are new.
                            // Preserve already-emitted output and diagnose without logging content.
                            Self.logger.warning(
                                "assistant complete-message mismatch turnID=\(turnID, privacy: .public) itemScoped=\(state.itemID != nil) emittedUTF8Length=\(emittedUTF8.count) completeUTF8Length=\(completeUTF8.count) action=ignored_non_prefix"
                            )
                            break
                        }
                        let suffix = String(decoding: completeUTF8.dropFirst(emittedUTF8.count), as: UTF8.self)
                        state.text = message
                        assistantEmittedTextByTurnID[turnID] = state
                        if !suffix.isEmpty {
                            if let itemID {
                                await emit(.canonicalAssistantDelta(
                                    text: suffix,
                                    scope: .init(turnID: turnID, itemID: itemID)
                                ))
                            } else {
                                await emit(.assistantDelta(suffix))
                            }
                        }
                        break
                    }
                    state.text = message
                    assistantEmittedTextByTurnID[turnID] = state
                }
                if let legacyTurnID, let legacyItemID {
                    await emit(.canonicalAssistantDelta(
                        text: message,
                        scope: .init(turnID: legacyTurnID, itemID: legacyItemID)
                    ))
                } else {
                    await emit(.assistantDelta(message))
                }
            }
        case "item/reasoning/summaryTextDelta":
            guard let delta = params["delta"] as? String,
                  params["itemId"] == nil || params["itemId"] is String,
                  let scope = Self.canonicalItemScope(from: params)
            else {
                await emitUnrepresentedActivity(method: notification.method, params: params)
                break
            }
            guard !completedCanonicalItemScopes.contains(scope) else { break }
            let summaryIndex = intValue(params["summaryIndex"]) ?? intValue(params["summary_index"])
            let groupID = makeReasoningGroupID(kind: "summary", itemID: scope.itemID, index: summaryIndex)
            await emit(.reasoningDelta(.init(
                text: delta,
                kind: .summary,
                itemID: scope.itemID,
                groupID: groupID,
                index: summaryIndex,
                scope: scope
            )))
        case "item/reasoning/textDelta":
            guard let delta = params["delta"] as? String,
                  params["itemId"] == nil || params["itemId"] is String,
                  let scope = Self.canonicalItemScope(from: params)
            else {
                await emitUnrepresentedActivity(method: notification.method, params: params)
                break
            }
            guard !completedCanonicalItemScopes.contains(scope) else { break }
            let contentIndex = intValue(params["contentIndex"]) ?? intValue(params["content_index"])
            let groupID = makeReasoningGroupID(kind: "text", itemID: scope.itemID, index: contentIndex)
            await emit(.reasoningDelta(.init(
                text: delta,
                kind: .text,
                itemID: scope.itemID,
                groupID: groupID,
                index: contentIndex,
                scope: scope
            )))
        case let method where Self.isItemLifecycleNotificationMethod(method):
            let item = Self.canonicalItem(from: params)
            let typeRaw = item.map { normalizedTypeString(from: $0) } ?? ""
            let scope = item.flatMap { Self.canonicalItemScope(from: params, item: $0) }

            if method == "item/completed", let item, let scope {
                switch typeRaw {
                case "agentmessage", "agent_message":
                    guard markCanonicalItemCompleted(scope) else { return }
                    markCanonicalAssistantCompletion(turnID: scope.turnID)
                    let text = stringValue(from: item, keys: ["text", "message"]) ?? ""
                    await emit(.assistantCompleted(.init(scope: scope, text: text)))
                    return
                case "reasoning":
                    guard markCanonicalItemCompleted(scope) else { return }
                    await emit(.reasoningCompleted(.init(
                        scope: scope,
                        summary: Self.stringArray(from: item["summary"]),
                        content: Self.stringArray(from: item["content"])
                    )))
                    return
                case "contextcompaction", "context_compaction":
                    guard markCanonicalItemCompleted(scope) else { return }
                    if markContextCompactionEmitted(turnID: scope.turnID, canonical: true) {
                        await emit(.contextCompacted(turnID: scope.turnID))
                    }
                    return
                default:
                    break
                }
            }

            let isCommandExecution = typeRaw == "commandexecution"
                || typeRaw == "command_execution"
            if method == "item/completed", isCommandExecution, let scope {
                guard markCanonicalItemCompleted(scope) else { return }
            }

            if typeRaw == "mcptoolcall" || typeRaw == "mcp_tool_call" {
                guard let scope else { return }
                if method == "item/completed" {
                    guard markCanonicalItemCompleted(scope) else { return }
                } else if completedCanonicalItemScopes.contains(scope) {
                    return
                }
                if let toolEvent = representedMCPToolEvent ?? parseCanonicalMCPToolLifecycleEvent(
                    method: method,
                    item: item ?? [:]
                ) {
                    let mcpIdentity = (item?["id"] as? String).map {
                        MCPToolIdentity(callID: $0, threadID: Self.notificationThreadID(from: params), turnID: scope.turnID)
                    }
                    await emitToolLifecycleEvent(toolEvent, method: method, mcpIdentity: mcpIdentity)
                }
                return
            }

            if let toolEvent = parseToolLifecycleEvent(method: method, params: params) {
                await emitToolLifecycleEvent(toolEvent, method: method)
            }
        case "item/fileChange/outputDelta":
            if let patchUpdate = parseFileChangeOutputDeltaEvent(params: params),
               case let .result(name, invocationID, argsJSON, resultJSON, isError, dedupKey) = patchUpdate
            {
                let emitted = markToolEventEmitted(key: "result:\(dedupKey)")
                logCodexDebug("[CodexNativeController] fileChangeOutputDelta invocationID=\(invocationID?.uuidString ?? "nil") emitted=\(emitted) result=\(Self.debugPreview(resultJSON))")
                guard emitted else {
                    await emitUnrepresentedActivity(method: notification.method, params: params)
                    break
                }
                await emit(.toolResult(
                    name: name,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: resultJSON,
                    isError: isError
                ))
            } else {
                await emitUnrepresentedActivity(method: notification.method, params: params)
            }
        case "codex/event/exec_command_begin":
            if let beginEvent = parseExecCommandBeginEvent(params: params) {
                guard shouldAcceptCommandExecutionEvent(
                    itemID: beginEvent.dedupKey,
                    family: .raw
                ) else {
                    break
                }
                let emitted = markToolEventEmitted(key: "call:\(beginEvent.dedupKey)")
                logCodexDebug("[CodexNativeController] execCommandBegin callID=\(beginEvent.dedupKey) invocationID=\(beginEvent.invocationID?.uuidString ?? "nil") processID=\(beginEvent.processID ?? "nil") emitted=\(emitted)")
                if emitted {
                    await emit(.toolCall(name: "bash", invocationID: beginEvent.invocationID, argsJSON: beginEvent.argsJSON))
                }
                if beginEvent.invocationID != nil || beginEvent.processID != nil {
                    await emit(.commandExecutionRunning(.init(
                        invocationID: beginEvent.invocationID,
                        processID: beginEvent.processID,
                        appendedOutput: nil
                    )))
                }
            }
        case "codex/event/exec_command_output_delta":
            let itemID = commandExecutionItemID(from: params)
            guard shouldAcceptCommandExecutionEvent(itemID: itemID, family: .raw) else {
                break
            }
            if let update = parseExecCommandOutputDeltaUpdate(params: params) {
                logCodexDebug("[CodexNativeController] runningUpdate method=\(notification.method) invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
                await emit(.commandExecutionRunning(update))
            }
        case "codex/event/exec_command_end":
            if let completion = parseExecCommandEndEvent(params: params) {
                guard shouldAcceptCommandExecutionEvent(
                    itemID: completion.dedupKey,
                    family: .raw
                ) else {
                    break
                }
                let emitted = markToolEventEmitted(key: "result:\(completion.dedupKey)")
                logCodexDebug("[CodexNativeController] execCommandEnd callID=\(completion.dedupKey) invocationID=\(completion.invocationID?.uuidString ?? "nil") processID=\(completion.processID ?? "nil") emitted=\(emitted)")
                guard emitted else { break }
                await emit(.toolResult(
                    name: "bash",
                    invocationID: completion.invocationID,
                    argsJSON: completion.argsJSON,
                    resultJSON: completion.resultJSON,
                    isError: completion.isError
                ))
            }
        case "item/commandExecution/outputDelta":
            let itemID = commandExecutionItemID(from: params)
            guard shouldAcceptCommandExecutionEvent(itemID: itemID, family: .normalized) else {
                await emitUnrepresentedActivity(method: notification.method, params: params)
                break
            }
            if let update = parseCommandExecutionRunningUpdateFromNotification(
                params: params,
                outputKeys: ["delta"]
            ) {
                logCodexDebug("[CodexNativeController] runningUpdate method=\(notification.method) invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
                await emit(.commandExecutionRunning(update))
            } else {
                await emitUnrepresentedActivity(method: notification.method, params: params)
            }
        case "item/commandExecution/terminalInteraction":
            let itemID = commandExecutionItemID(from: params)
            if let scope = Self.canonicalItemScope(from: params),
               completedCanonicalItemScopes.contains(scope)
            {
                break
            }
            guard shouldAcceptCommandExecutionEvent(itemID: itemID, family: .normalized) else {
                break
            }
            if let update = parseCommandExecutionRunningUpdateFromNotification(
                params: params,
                outputKeys: []
            ) {
                logCodexDebug("[CodexNativeController] runningUpdate method=\(notification.method) invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
                await emit(.commandExecutionRunning(update))
            }
        case "codex/event/terminal_interaction":
            let itemID = commandExecutionItemID(from: params)
            guard shouldAcceptCommandExecutionEvent(itemID: itemID, family: .raw) else {
                break
            }
            if let update = parseCommandExecutionRunningUpdateFromNotification(
                params: params,
                outputKeys: ["output", "delta", "text", "message", "content", "stdout", "stderr"]
            ) {
                logCodexDebug("[CodexNativeController] runningUpdate method=\(notification.method) invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
                await emit(.commandExecutionRunning(update))
            }
        case "codex/event/mcp_tool_call_begin", "codex/event/mcp_tool_call_end":
            let legacyMCPItemID = (params["msg"] as? [String: Any]).flatMap {
                stringValue(from: $0, keys: ["call_id", "callId", "id"])
            }
            if let turnID = notifiedTurnID,
               let legacyMCPItemID,
               completedCanonicalItemScopes.contains(.init(turnID: turnID, itemID: legacyMCPItemID))
            {
                break
            }
            let mcpIdentity = legacyMCPItemID.map { MCPToolIdentity(callID: $0, threadID: Self.notificationThreadID(from: params), turnID: notifiedTurnID) }
            if let toolEvent = parseRawMCPToolLifecycleEvent(method: notification.method, params: params) {
                switch toolEvent {
                case let .call(name, invocationID, argsJSON, dedupKey):
                    let emitted = markToolEventEmitted(key: "call:\(dedupKey)")
                    guard emitted else { break }
                    await emit(.toolCall(name: name, invocationID: invocationID, argsJSON: argsJSON, mcpIdentity: mcpIdentity))
                case let .result(name, invocationID, argsJSON, resultJSON, isError, dedupKey):
                    let emitted = markToolEventEmitted(key: "result:\(dedupKey)")
                    guard emitted else { break }
                    await emit(.toolResult(
                        name: name,
                        invocationID: invocationID,
                        argsJSON: argsJSON,
                        resultJSON: resultJSON,
                        isError: isError,
                        mcpIdentity: mcpIdentity
                    ))
                    if CodexRolloutSignals.normalizedExternalToolName(name) != "bash",
                       let runningUpdate = CodexRolloutSignals.commandExecutionRunningUpdate(
                           fromToolName: name,
                           argsJSON: argsJSON,
                           resultJSON: resultJSON,
                           isError: isError
                       )
                    {
                        await emit(.commandExecutionRunning(runningUpdate))
                    }
                }
            }
        case "rawResponse/completed":
            if options.exactResponseUsageEnabled,
               let threadID = Self.notificationThreadID(from: params),
               let turnID = Self.notificationTurnID(from: params)
            {
                await emit(.responseUsage(
                    threadID: threadID, turnID: turnID,
                    responseID: Self.nonEmptyString(params["responseId"] as? String),
                    usage: Self.parseResponseUsage(from: params)
                ))
            }
        case "thread/tokenUsage/updated":
            if let usage = parseTokenUsage(from: params) {
                await emit(.tokenUsage(usage))
            }
        case "error":
            if let errorNotification = Self.parseErrorNotification(from: params) {
                if let scope = Self.turnScope(
                    threadID: errorNotification.threadID,
                    turnID: errorNotification.turnID
                ) {
                    guard isActiveTurnScope(scope) else {
                        logCodexDebug(
                            "[CodexNativeController] ignoring stale scoped error threadID=\(scope.threadID) turnID=\(scope.turnID)"
                        )
                        break
                    }
                    if errorNotification.willRetry == false {
                        cachePendingTurnFailure(
                            .init(message: errorNotification.message),
                            for: scope
                        )
                        break
                    }
                }
                await emit(.errorNotification(errorNotification))
            }
        default:
            if let livenessActivity {
                await emit(.livenessActivity(livenessActivity))
            }
        }
    }

    func emitUnrepresentedActivity(method: String, params: [String: Any]) async {
        await emit(.livenessActivity(.init(
            kind: .warning, method: method,
            threadID: Self.notificationThreadID(from: params), turnID: Self.notificationTurnID(from: params),
            itemID: Self.notificationItemID(from: params), activeFlags: [], message: nil
        )))
    }

    func hasUnrepresentedActivity(method: String, params: [String: Any]) -> Bool {
        if Self.isItemLifecycleNotificationMethod(method) {
            guard let item = Self.canonicalItem(from: params),
                  Self.canonicalItemScope(from: params, item: item) != nil
            else { return true }
            let type = normalizedTypeString(from: item)
            if type == "usermessage" || type == "user_message" {
                // Canonical prompt echo; accepted task input is latched by the host before send.
                return !(item["content"] is [Any])
            }
            switch type {
            case "agentmessage", "agent_message":
                // Required on both lifecycle phases. Rendering fallbacks cannot prove silence.
                return !(item["text"] is String)
            case "reasoning":
                // Absent arrays default to empty; present arrays must contain only strings.
                return ["summary", "content"].contains { key in
                    item[key] != nil && !(item[key] is [String])
                }
            default: break
            }
            return !["agentmessage", "agent_message", "reasoning"].contains(type)
        }
        switch method {
        case "turn/completed", "codex/event/turn_completed":
            let turn = params["turn"] as? [String: Any]
            return turn?["status"] as? String != "completed"
        case "codex/event/agent_message":
            let message = (params["msg"] as? [String: Any])?["message"]
            return Self.notificationItemID(from: params, includeTopLevelIDFallback: false) == nil
                || !(message is String || params["message"] is String)
        case "rawResponseItem/completed":
            return hasUnrepresentedRawResponseItem(params)
        case "rawResponse/completed":
            guard Self.turnScope(threadID: Self.notificationThreadID(from: params), turnID: Self.notificationTurnID(from: params)) != nil,
                  Self.firstString(in: params, keys: ["responseId"]) != nil,
                  params["usageMetadata"] == nil || params["usageMetadata"] is NSNull || params["usageMetadata"] is [String: Any]
            else { return true }
            if params["usage"] is NSNull { return false }
            guard let usage = params["usage"] as? [String: Any] else { return true }
            return Self.parseTokenUsagePayload(from: ["tokenUsage": ["last": usage]]) == nil
        case "item/reasoning/summaryPartAdded":
            return Self.canonicalItemScope(from: params) == nil || (intValue(params["summaryIndex"]) ?? -1) < 0
        case "thread/tokenUsage/updated":
            return Self.turnScope(threadID: Self.notificationThreadID(from: params), turnID: Self.notificationTurnID(from: params)) == nil
                || Self.parseTokenUsagePayload(from: params) == nil
        case "account/rateLimits/updated":
            return !(params["rateLimits"] is [String: Any])
        case "account/updated":
            return !(params["authMode"] is NSNull || params["authMode"] is String)
                || !(params["planType"] is NSNull || params["planType"] is String)
        case "item/commandExecution/outputDelta", "item/fileChange/outputDelta":
            // Their handlers preserve uncertainty on parse/dedup failure using the actual result.
            // In particular, never invoke the stateful file-change parser a second time here.
            return false
        case "item/mcpToolCall/progress", "item/plan/delta", "turn/diff/updated":
            return Self.parseLivenessActivity(method: method, params: params) == nil
        case "codex/event/mcp_tool_call_begin", "codex/event/mcp_tool_call_end":
            // Valid successful events reach typed activity. Preserve malformed or failed evidence
            // here as well, before completed-scope and tool-result deduplication can discard it.
            guard let event = parseRawMCPToolLifecycleEvent(method: method, params: params) else { return true }
            if case let .result(_, _, _, _, isError, _) = event { return isError != false }
            return false
        case "turn/started", "codex/event/turn_started",
             "codex/event/task_complete", "item/agentMessage/delta",
             "item/reasoning/summaryTextDelta", "item/reasoning/textDelta",
             "thread/status/changed", "deprecationNotice":
            return false
        default:
            return true
        }
    }

    func hasUnrepresentedRawResponseItem(_ params: [String: Any]) -> Bool {
        guard let item = Self.canonicalItem(from: params),
              let scope = Self.canonicalItemScope(from: params, item: item),
              Self.turnScope(threadID: Self.notificationThreadID(from: params), turnID: scope.turnID) != nil
        else { return true }
        switch item["type"] as? String {
        case "message":
            guard let content = item["content"] as? [[String: Any]] else { return true }
            switch item["role"] as? String {
            case "user":
                // Harness-owned v0.160.1 wire annotation (outside exported schema), not text or
                // version inference. Missing/new/mixed/misaligned kinds stay ordinary and visible.
                guard let metadata = item["internal_chat_message_metadata_passthrough"] as? [String: Any],
                      let kinds = metadata["content_item_kinds"] as? [String],
                      let kind = kinds.first, kinds.count == content.count,
                      ["user.text", "user.image", "user.audio"].contains(kind),
                      kinds.allSatisfy({ $0 == kind })
                else { return true }
                return !content.allSatisfy { part in
                    switch (kind, part["type"] as? String) {
                    case ("user.text", "input_text"), ("user.text", "output_text"):
                        part["text"] is String
                    case ("user.image", "input_image"):
                        Self.nonEmptyString(part["image_url"] as? String) != nil
                            || Self.nonEmptyString(part["file_id"] as? String) != nil
                    case ("user.audio", "input_audio"):
                        Self.nonEmptyString(part["audio_url"] as? String) != nil
                    default: false
                    }
                }
            case "assistant":
                // Core emits canonical completion before recording this raw model-output mirror.
                // Its exact existing scope, not its text, proves the final replacement is represented.
                return !completedCanonicalItemScopes.contains(scope) || !content.allSatisfy {
                    ["input_text", "output_text"].contains($0["type"] as? String ?? "") && $0["text"] is String
                }
            default: return true
            }
        case "reasoning":
            guard completedCanonicalItemScopes.contains(scope),
                  let summary = item["summary"] as? [[String: Any]],
                  summary.allSatisfy({ $0["type"] as? String == "summary_text" && $0["text"] is String })
            else { return true }
            if let content = item["content"], !(content is NSNull) {
                guard let parts = content as? [[String: Any]], parts.allSatisfy({
                    ["reasoning_text", "text"].contains($0["type"] as? String ?? "") && $0["text"] is String
                }) else { return true }
            }
            if let encrypted = item["encrypted_content"], !(encrypted is NSNull), !(encrypted is String) { return true }
            return false
        default: return true
        }
    }

    static func parseErrorNotification(from params: [String: Any]) -> ErrorNotification? {
        let errorObject = firstJSONObject(in: params, keys: ["error"]) ?? params
        let detailsObject = firstJSONObject(in: errorObject, keys: ["details", "detail"])
            ?? firstJSONObject(in: params, keys: ["details"])
        guard let message = firstString(
            in: errorObject,
            keys: ["message", "errorMessage", "error_message", "detail", "description"]
        ) ?? detailsObject.flatMap({
            firstString(in: $0, keys: ["message", "errorMessage", "error_message", "detail", "description"])
        }) ?? firstString(
            in: params,
            keys: ["message", "errorMessage", "error_message", "detail", "description"]
        ) else {
            return nil
        }
        let willRetry = boolScalarValue(from: errorObject["willRetry"])
            ?? boolScalarValue(from: errorObject["will_retry"])
            ?? detailsObject.flatMap { boolScalarValue(from: $0["willRetry"]) }
            ?? detailsObject.flatMap { boolScalarValue(from: $0["will_retry"]) }
            ?? boolScalarValue(from: params["willRetry"])
            ?? boolScalarValue(from: params["will_retry"])
        let threadID = notificationThreadID(from: params)
            ?? firstString(in: errorObject, keys: ["threadId", "thread_id", "threadID", "conversationId", "conversation_id"])
            ?? detailsObject.flatMap {
                firstString(in: $0, keys: ["threadId", "thread_id", "threadID", "conversationId", "conversation_id"])
            }
        let turnID = notificationTurnID(from: params)
            ?? firstString(in: errorObject, keys: ["turnId", "turn_id", "turnID"])
            ?? detailsObject.flatMap { firstString(in: $0, keys: ["turnId", "turn_id", "turnID"]) }
        let itemID = notificationItemID(from: params)
            ?? firstString(in: errorObject, keys: ["itemId", "item_id", "itemID", "callId", "call_id"])
            ?? detailsObject.flatMap { firstString(in: $0, keys: ["itemId", "item_id", "itemID", "callId", "call_id"]) }
        func diagnostic(_ camelKey: String, _ snakeKey: String) -> String? {
            diagnosticText(from: errorObject[camelKey])
                ?? diagnosticText(from: errorObject[snakeKey])
                ?? detailsObject.flatMap { diagnosticText(from: $0[camelKey]) ?? diagnosticText(from: $0[snakeKey]) }
                ?? diagnosticText(from: params[camelKey])
                ?? diagnosticText(from: params[snakeKey])
        }
        return ErrorNotification(
            message: message,
            willRetry: willRetry,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID,
            additionalDetails: diagnostic("additionalDetails", "additional_details"),
            codexErrorInfo: diagnostic("codexErrorInfo", "codex_error_info")
        )
    }

    static func diagnosticText(from value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let value = value as? String {
            return nonEmptyString(value)
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return String(describing: value)
    }

    static func parseTurnFailure(from turn: [String: Any]) -> TurnFailure? {
        guard let error = turn["error"] as? [String: Any],
              let message = firstString(
                  in: error,
                  keys: ["message", "errorMessage", "error_message"]
              ).flatMap(nonEmptyString)
        else {
            return nil
        }
        return .init(
            message: message,
            codexErrorInfo: diagnosticText(
                from: error["codexErrorInfo"] ?? error["codex_error_info"]
            ),
            additionalDetails: diagnosticText(
                from: error["additionalDetails"] ?? error["additional_details"]
            )
        )
    }

    static func parseLivenessActivity(method: String, params: [String: Any]) -> LivenessActivity? {
        guard let kind = livenessActivityKind(for: method, params: params) else { return nil }
        return LivenessActivity(
            kind: kind,
            method: method,
            threadID: notificationThreadID(from: params),
            turnID: notificationTurnID(from: params),
            itemID: kind == .protocolMetadata ? nil : notificationItemID(from: params),
            activeFlags: kind == .protocolMetadata ? [] : notificationActiveFlags(from: params),
            message: kind == .protocolMetadata ? nil : firstString(
                in: params,
                keys: ["message", "warning", "text", "reason", "description", "detail"]
            )
        )
    }

    static func livenessActivityKind(for method: String, params: [String: Any]) -> LivenessActivity.Kind? {
        switch method {
        case "turn/moderationMetadata":
            // Pinned v0.159.0: this variant carries arbitrary JSON, not a ResponseItem.
            // Null is valid; missing metadata or scope is not a decoded notification.
            turnScope(threadID: params["threadId"] as? String, turnID: params["turnId"] as? String) != nil
                && params["metadata"] != nil ? .protocolMetadata : nil
        case "thread/name/updated":
            nonEmptyString(params["threadId"] as? String) != nil
                && (params["threadName"] == nil || params["threadName"] is NSNull || params["threadName"] is String) ? .protocolMetadata : nil
        case "thread/settings/updated":
            nonEmptyString(params["threadId"] as? String) != nil
                && isThreadSettingsMetadata(params["threadSettings"]) ? .protocolMetadata : nil
        case "thread/status/changed":
            .threadStatusChanged
        case "turn/plan/updated":
            .turnPlanUpdated
        case "turn/diff/updated":
            .turnDiffUpdated
        case "item/plan/delta":
            .itemPlanDelta
        case "item/mcpToolCall/progress":
            .mcpToolProgress
        case "command/exec/outputDelta", "process/outputDelta":
            .commandOrProcessOutput
        case "process/exited":
            .processExited
        case "hook/started", "hook/completed":
            .hookLifecycle
        case "warning":
            .warning
        case "deprecationNotice":
            .deprecationNotice
        case "serverRequest/resolved":
            .serverRequestResolved
        default:
            nil
        }
    }

    /// Decode the required snapshot structure, not settings policy or model-output content.
    /// Optional/future settings are not applied here. Incomplete envelopes retain uncertainty.
    static func isThreadSettingsMetadata(_ value: Any?) -> Bool {
        guard let settings = value as? [String: Any],
              ["cwd", "model", "modelProvider", "approvalsReviewer"].allSatisfy({ nonEmptyString(settings[$0] as? String) != nil }),
              let approvalPolicy = settings["approvalPolicy"],
              nonEmptyString(approvalPolicy as? String) != nil || (approvalPolicy as? [String: Any])?.isEmpty == false,
              let sandbox = settings["sandboxPolicy"] as? [String: Any], nonEmptyString(sandbox["type"] as? String) != nil,
              let collaboration = settings["collaborationMode"] as? [String: Any], nonEmptyString(collaboration["mode"] as? String) != nil,
              let collaborationSettings = collaboration["settings"] as? [String: Any], nonEmptyString(collaborationSettings["model"] as? String) != nil
        else { return false }
        let optionalStrings = ["serviceTier", "effort", "summary", "personality"]
        guard optionalStrings.allSatisfy({ settings[$0] == nil || settings[$0] is NSNull || settings[$0] is String }),
              settings["multiAgentMode"] == nil || settings["multiAgentMode"] is String,
              settings["disabledPluginIds"] == nil || settings["disabledPluginIds"] is [String],
              settings["activePermissionProfile"] == nil || settings["activePermissionProfile"] is NSNull || settings["activePermissionProfile"] is [String: Any]
        else { return false }
        return true
    }

    static func notificationActiveFlags(from params: [String: Any]) -> [String] {
        for candidate in notificationEnvelopeDictionaries(from: params) {
            if let status = candidate["status"] {
                let parsed = parseThreadRuntimeStatus(from: status)
                if case let .active(activeFlags) = parsed, !activeFlags.isEmpty {
                    return activeFlags
                }
            }
            if let thread = candidate["thread"] as? [String: Any], let status = thread["status"] {
                let parsed = parseThreadRuntimeStatus(from: status)
                if case let .active(activeFlags) = parsed, !activeFlags.isEmpty {
                    return activeFlags
                }
            }
            let flags = ((candidate["activeFlags"] ?? candidate["active_flags"]) as? [Any] ?? [])
                .compactMap { stringScalarValue(from: $0) }
            if !flags.isEmpty {
                return flags
            }
        }
        return []
    }

    static func notificationEnvelopeDictionaries(from params: [String: Any]) -> [[String: Any]] {
        var result: [[String: Any]] = [params]
        let envelopeKeys = ["payload", "event", "request", "error", "msg"]
        for key in envelopeKeys {
            if let object = params[key] as? [String: Any] {
                result.append(object)
                for nestedKey in envelopeKeys where nestedKey != key {
                    if let nested = object[nestedKey] as? [String: Any] {
                        result.append(nested)
                    }
                }
            }
        }
        return result
    }

    static func shouldPromoteCurrentTurn(
        method: String,
        notifiedTurnID: String,
        currentTurnID: String?
    ) -> Bool {
        guard isTurnActivityNotificationMethod(method) else {
            return false
        }
        return currentTurnID != notifiedTurnID
    }

    static func isTurnActivityNotificationMethod(_ method: String) -> Bool {
        if isTurnLifecycleNotificationMethod(method) {
            return false
        }
        if method == "codex/event/task_started" {
            return true
        }
        if method == "codex/event/task_complete" {
            return false
        }
        if method.hasPrefix("item/") || method.hasPrefix("codex/event/item_") {
            return true
        }
        if method.hasPrefix("codex/event/agent_message")
            || method.hasPrefix("codex/event/reasoning_")
            || method.hasPrefix("codex/event/agent_reasoning")
        {
            return true
        }
        let lowerMethod = method.lowercased()
        if lowerMethod.contains("exec_command") {
            return true
        }
        return false
    }

    static func shouldDropNotificationForRouting(
        method: String,
        params: [String: Any],
        activeThreadID: String,
        currentTurnID: String?,
        activeTurnIDs: Set<String>,
        debugLoggingEnabled: Bool = false
    ) -> Bool {
        let isTurnOrItemScoped = isTurnOrItemScopedNotificationMethod(method)
        let isTurnLifecycleMethod = isTurnLifecycleNotificationMethod(method)
        let isStreamingItemRelated = isStreamingItemRelatedNotification(method: method, params: params)
        let hasStrongStreamingCorrelation = isStreamingItemRelated
            && hasStrongStreamingItemCorrelation(method: method, params: params)
        let notifiedThreadID = notificationThreadID(from: params)
        if let notifiedThreadID, notifiedThreadID != activeThreadID {
            Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] dropNotification method=\(method) reason=thread-mismatch activeThreadID=\(activeThreadID) notifiedThreadID=\(notifiedThreadID)")
            return true
        }
        if isTurnOrItemScoped, isTurnLifecycleMethod {
            return false
        }

        let notifiedTurnID = notificationTurnID(from: params)
        if isTurnOrItemScoped,
           !isTurnLifecycleMethod,
           let notifiedTurnID
        {
            if !activeTurnIDs.isEmpty {
                if !activeTurnIDs.contains(notifiedTurnID) {
                    if hasStrongStreamingCorrelation {
                        Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] allowNotification method=\(method) reason=turn-not-active-streaming-item activeTurnIDs=\(Array(activeTurnIDs).joined(separator: ",")) notifiedTurnID=\(notifiedTurnID)")
                    } else if isStreamingItemRelated {
                        Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] dropNotification method=\(method) reason=turn-not-active-streaming-item-weak-correlation activeTurnIDs=\(Array(activeTurnIDs).joined(separator: ",")) notifiedTurnID=\(notifiedTurnID)")
                        return true
                    } else {
                        Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] dropNotification method=\(method) reason=turn-not-active activeTurnIDs=\(Array(activeTurnIDs).joined(separator: ",")) notifiedTurnID=\(notifiedTurnID)")
                        return true
                    }
                }
            } else if let currentTurnID,
                      notifiedTurnID != currentTurnID
            {
                if hasStrongStreamingCorrelation {
                    Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] allowNotification method=\(method) reason=turn-mismatch-streaming-item activeTurnID=\(currentTurnID) notifiedTurnID=\(notifiedTurnID)")
                } else if isStreamingItemRelated {
                    Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] dropNotification method=\(method) reason=turn-mismatch-streaming-item-weak-correlation activeTurnID=\(currentTurnID) notifiedTurnID=\(notifiedTurnID)")
                    return true
                } else {
                    Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] dropNotification method=\(method) reason=turn-mismatch activeTurnID=\(currentTurnID) notifiedTurnID=\(notifiedTurnID)")
                    return true
                }
            }
        }

        if notifiedThreadID == nil,
           notifiedTurnID == nil,
           activeTurnIDs.isEmpty,
           currentTurnID == nil,
           isTurnOrItemScoped
        {
            if hasStrongStreamingCorrelation {
                Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] allowNotification method=\(method) reason=unscoped-streaming-item-without-active-turn activeThreadID=\(activeThreadID)")
            } else if isStreamingItemRelated {
                Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] dropNotification method=\(method) reason=unscoped-streaming-item-weak-correlation activeThreadID=\(activeThreadID)")
                return true
            } else {
                Self.logCodexDebug(if: debugLoggingEnabled, "[CodexNativeController] dropNotification method=\(method) reason=unscoped-without-active-turn activeThreadID=\(activeThreadID)")
                return true
            }
        }

        return false
    }

    static func isTurnOrItemScopedNotificationMethod(_ method: String) -> Bool {
        method == "turn/started"
            || method == "turn/completed"
            || method == "codex/event/task_started"
            || method == "codex/event/task_complete"
            || method.hasPrefix("item/")
            || method.hasPrefix("codex/event/item_")
            || method.hasPrefix("codex/event/turn_")
    }

    static func isTurnLifecycleNotificationMethod(_ method: String) -> Bool {
        method == "turn/started"
            || method == "turn/completed"
            || method == "codex/event/turn_started"
            || method == "codex/event/turn_completed"
            || method == "codex/event/task_started"
            || method == "codex/event/task_complete"
    }
}
