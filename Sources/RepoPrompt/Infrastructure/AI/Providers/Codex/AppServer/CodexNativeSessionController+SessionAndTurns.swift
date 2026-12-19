import Foundation
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext

extension CodexNativeSessionController {
    func requestThreadBinding(
        resumeThreadID: String?,
        existing: SessionRef?,
        baseInstructions: String,
        developerInstructions: String? = nil,
        model: String?,
        serviceTier: String?,
        configOverrides: [String: Any],
        timeout: TimeInterval?
    ) async throws -> [String: Any] {
        if let resumeThreadID {
            var params: [String: Any] = ["threadId": resumeThreadID]
            params["developerInstructions"] = developerInstructions
            if usesBoundedThreadSnapshots {
                params["excludeTurns"] = true
                params["initialTurnsPage"] = Self.snapshotTurnPageParams
            }
            if let rolloutPath = existing?.rolloutPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rolloutPath.isEmpty
            {
                params["path"] = rolloutPath
            }
            if let model {
                params["model"] = model
            }
            Self.addServiceTier(serviceTier, to: &params)
            if let executionDirectory = workspacePaths.executionDirectory {
                params["cwd"] = executionDirectory
            }
            if !configOverrides.isEmpty {
                params["config"] = configOverrides
            }
            // baseInstructions is intentionally omitted on thread/resume: the app-server
            // preserves original instructions across resume (confirmed by Codex protocol
            // tests: resume_switches_models_preserves_base_instructions). Resending them
            // wastes ~5-6k tokens on every reconnect for no benefit.
            let deadline = ProcessInfo.processInfo.systemUptime + (timeout ?? options.requestTimeout ?? 5)
            await prepareUserTurnPermissions()
            var result = try await requestWithCompatibleAppServerRequestValueStyle(
                method: "thread/resume",
                timeout: timeout
            ) { requestValueStyle in
                var requestParams = params
                let permissions = currentRequestPermissions()
                requestParams["approvalPolicy"] = permissions.approvalPolicy.appServerRequestValue(style: requestValueStyle)
                requestParams["sandbox"] = permissions.sandboxMode.appServerRequestValue(style: requestValueStyle)
                requestParams["approvalsReviewer"] = permissions.approvalReviewer.appServerRequestValue
                return requestParams
            }
            try Task.checkCancellation()
            try Self.validateThreadSnapshotResponse(result, expectedThreadID: resumeThreadID, requiresPage: false)
            // The protocol permits an absent/null initial page even when one was requested.
            // Fetch one bounded metadata page, never retry resume with full history.
            if usesBoundedThreadSnapshots,
               result["initialTurnsPage"] == nil || result["initialTurnsPage"] is NSNull
            {
                var pageParams = Self.snapshotTurnPageParams
                pageParams["threadId"] = resumeThreadID
                result["initialTurnsPage"] = try await performRequest(
                    method: "thread/turns/list", params: pageParams,
                    timeout: Self.remainingControlPlaneTimeout(deadline: deadline, method: "thread/turns/list")
                )
            }
            try Task.checkCancellation()
            if usesBoundedThreadSnapshots {
                _ = try Self.remainingControlPlaneTimeout(deadline: deadline, method: "thread/resume")
            }
            try Self.validateThreadSnapshotResponse(result, expectedThreadID: resumeThreadID, requiresPage: usesBoundedThreadSnapshots)
            return result
        }

        var params: [String: Any] = [:]
        if options.exactResponseUsageEnabled {
            params["experimentalRawEvents"] = true
        }
        if let model {
            params["model"] = model
        }
        Self.addServiceTier(serviceTier, to: &params)
        if let executionDirectory = workspacePaths.executionDirectory {
            params["cwd"] = executionDirectory
        }
        if !configOverrides.isEmpty {
            params["config"] = configOverrides
        }
        if let developerInstructions {
            params["developerInstructions"] = developerInstructions
        } else if !baseInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["baseInstructions"] = baseInstructions
        }
        await prepareUserTurnPermissions()
        return try await requestWithCompatibleAppServerRequestValueStyle(
            method: "thread/start",
            timeout: timeout
        ) { requestValueStyle in
            var requestParams = params
            let permissions = currentRequestPermissions()
            requestParams["approvalPolicy"] = permissions.approvalPolicy.appServerRequestValue(style: requestValueStyle)
            requestParams["sandbox"] = permissions.sandboxMode.appServerRequestValue(style: requestValueStyle)
            requestParams["approvalsReviewer"] = permissions.approvalReviewer.appServerRequestValue
            return requestParams
        }
    }

    func startOrResume(existing: SessionRef?, baseInstructions: String) async throws -> SessionRef {
        try await startOrResume(
            existing: existing,
            baseInstructions: baseInstructions,
            model: nil,
            reasoningEffort: nil,
            serviceTier: nil
        )
    }

    func startOrResume(
        existing: SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?
    ) async throws -> SessionRef {
        try await startOrResume(
            existing: existing,
            baseInstructions: baseInstructions,
            model: model,
            reasoningEffort: reasoningEffort,
            serviceTier: nil
        )
    }

    func startOrResume(
        existing: SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> SessionRef {
        try await startOrResume(
            existing: existing,
            baseInstructions: baseInstructions,
            developerInstructions: nil,
            model: model,
            reasoningEffort: reasoningEffort,
            serviceTier: serviceTier
        )
    }

    func startOrResume(
        existing: SessionRef?,
        baseInstructions: String,
        developerInstructions: String?,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> SessionRef {
        let resumeThreadID: String? = try existing.map { sessionRef in
            let threadID = sessionRef.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !threadID.isEmpty else {
                throw CodexSessionControllerError.invalidResumeReferenceMissingThreadID
            }
            return threadID
        }
        try prepareForStartOrResume()
        // Snapshot before provisioning or transport awaits. A delayed PID registration and its
        // eventual clear must stay with this policy even if this controller receives a successor.
        let routingOrigin = withEventsStateLock { routingCleanupReceipt }
        let pidRegistrar = routingOrigin.map { CodexAppServerClient.ExpectedAgentPIDRegistrar.serverNetworkManager(registration: $0) }
        func routingOriginIsCurrent() -> Bool {
            withEventsStateLock {
                shutdownTask == nil && routingCleanupReceipt == routingOrigin && routingOrigin?.isConsumed != true
            }
        }
        do {
            ensureEventsStreamReady()
            try await eventHandlingMutex.withLock {
                beginBindingSession()
            }
            await client.updateDefaultRequestTimeout(options.requestTimeout)
            // Resolve one authoritative runtime from the captured app-server environment before
            // provisioning. The same client-held runtime is reused at process launch, including when
            // the bundled package is unavailable and a valid override exists only in the login shell.
            #if DEBUG
                let runtimeResolutionStartMS = perfRecorder.timestampMSIfEnabled()
            #endif
            let runtime: CodexRuntimeAuthority.Runtime
            do {
                runtime = try await client.prepareRuntimeForLaunch()
                usesBoundedThreadSnapshots = Self.supportsBoundedThreadSnapshots(runtime.version)
                #if DEBUG
                    await recordLifecyclePhase(
                        .runtimeResolution,
                        outcome: .succeeded,
                        startMS: runtimeResolutionStartMS,
                        includeTransportGeneration: false
                    )
                #endif
            } catch {
                #if DEBUG
                    await recordLifecyclePhase(
                        .runtimeResolution,
                        outcome: Self.lifecycleOutcome(for: error),
                        startMS: runtimeResolutionStartMS,
                        includeTransportGeneration: false
                    )
                #endif
                throw error
            }
            let isBundledRuntime = if case .bundled = runtime.source { true } else { false }
            let threadInstructions = Self.resolveThreadInstructions(
                existing: existing,
                offeredDeveloperInstructions: developerInstructions,
                isBundledRuntime: isBundledRuntime,
                runtimeVersion: runtime.version
            )
            let instructionMode = threadInstructions.mode
            let requestedDeveloperInstructions = threadInstructions.developerInstructions
            // Fail closed before any process launch or thread request: a child that expects
            // RepoPrompt MCP tools must not start without them. The gate runs only for tool-expecting
            // children; those with no expected client name skip provisioning. A throw here lands in the
            // catch below — binding cancelled, expected-PID registration cleared, typed error rethrown —
            // before `client.startIfNeeded()` or any thread/start or thread/resume request.
            if let expectedMCPClientName {
                #if DEBUG
                    let provisioningStartMS = perfRecorder.timestampMSIfEnabled()
                #endif
                do {
                    try await options.repoPromptMCPProvisioner(runtime)
                    // A cancellation racing provisioning must not reach PID registration or process start.
                    try Task.checkCancellation()
                    #if DEBUG
                        await recordLifecyclePhase(
                            .provisioning,
                            outcome: .succeeded,
                            startMS: provisioningStartMS,
                            includeTransportGeneration: false
                        )
                    #endif
                } catch {
                    #if DEBUG
                        await recordLifecyclePhase(
                            .provisioning,
                            outcome: Self.lifecycleOutcome(for: error),
                            startMS: provisioningStartMS,
                            includeTransportGeneration: false
                        )
                    #endif
                    throw error
                }
                guard routingOriginIsCurrent() else { throw CancellationError() }
                await client.setExpectedAgentPIDRegistration(
                    .init(clientName: expectedMCPClientName, runID: runID, registrar: pidRegistrar)
                )
                guard routingOriginIsCurrent() else { throw CancellationError() }
            }
            await client.updateProcessLaunchDirectory(workspacePaths.processLaunchDirectory)
            try await updateClientProcessLaunchPolicy()
            // Re-check: the pre-launch setup above has suspension points after the first check.
            try Task.checkCancellation()
            guard routingOriginIsCurrent() else { throw CancellationError() }
            #if DEBUG
                let spawnInitializeStartMS = perfRecorder.timestampMSIfEnabled()
            #endif
            do {
                try await client.startIfNeeded()
                #if DEBUG
                    await recordLifecyclePhase(
                        .spawnInitialize,
                        outcome: .succeeded,
                        startMS: spawnInitializeStartMS,
                        includeTransportGeneration: true
                    )
                #endif
            } catch {
                #if DEBUG
                    await recordLifecyclePhase(
                        .spawnInitialize,
                        outcome: Self.lifecycleOutcome(for: error),
                        startMS: spawnInitializeStartMS,
                        includeTransportGeneration: true
                    )
                #endif
                throw error
            }
            // Armed scopes must reject effective collisions before thread creation initializes MCP.
            // Ordinary starts retain their existing configuration path without an extra RPC.
            if computerUseRequiresUserReview {
                try await inspectComputerUseEffectiveConfiguration()
            }
            await ensureInboundStreamsStarted()

            let skillExtraRoots = options.skillExtraRootsProvider().map(\.standardizedFileURL.path)
            if !skillExtraRoots.isEmpty {
                _ = try await performRequest(
                    method: "skills/extraRoots/set",
                    params: ["extraRoots": skillExtraRoots],
                    timeout: options.requestTimeout
                )
            }

            if let resumeThreadID {
                let desiredMemoryMode: ThreadMemoryMode? = await MainActor.run {
                    guard let memoriesEnabledProvider = options.memoriesEnabledProvider else { return nil }
                    return memoriesEnabledProvider() ? .enabled : .disabled
                }
                if let desiredMemoryMode {
                    try await setThreadMemoryMode(
                        desiredMemoryMode,
                        threadID: resumeThreadID,
                        timeout: options.requestTimeout
                    )
                }
            }

            let configOverrides = try await runtimeConfigOverrides()
            let resolvedDeveloperInstructions = try await developerInstructionsPreservingConfigured(
                requestedDeveloperInstructions
            )
            let result: [String: Any]
            #if DEBUG
                let threadPhase: AgentPerfCodexLifecyclePhase = resumeThreadID == nil
                    ? .threadStart
                    : .threadResume
                let threadRequestStartMS = perfRecorder.timestampMSIfEnabled()
            #endif

            do {
                result = try await requestThreadBinding(
                    resumeThreadID: resumeThreadID,
                    existing: existing,
                    baseInstructions: baseInstructions,
                    developerInstructions: resolvedDeveloperInstructions,
                    model: model,
                    serviceTier: serviceTier,
                    configOverrides: configOverrides,
                    timeout: options.requestTimeout
                )
                #if DEBUG
                    await recordLifecyclePhase(
                        threadPhase,
                        outcome: .succeeded,
                        startMS: threadRequestStartMS,
                        includeTransportGeneration: true
                    )
                #endif
            } catch {
                #if DEBUG
                    await recordLifecyclePhase(
                        threadPhase,
                        outcome: Self.lifecycleOutcome(for: error),
                        startMS: threadRequestStartMS,
                        includeTransportGeneration: true
                    )
                #endif
                throw error
            }

            var sessionRef = try await eventHandlingMutex.withLock {
                try ensureBindingCanComplete()
                let sessionRef = applyThreadResponse(result, fallbackEffort: reasoningEffort)
                await finishBindingAndDrainBufferedInbound()
                return sessionRef
            }
            sessionRef.instructionMode = instructionMode
            try markStartOrResumeSucceeded()
            threadBindingContext = ThreadBindingContext(
                existing: existing,
                baseInstructions: baseInstructions,
                developerInstructions: resolvedDeveloperInstructions,
                instructionMode: instructionMode,
                model: model,
                reasoningEffort: reasoningEffort,
                serviceTier: serviceTier
            )
            return sessionRef
        } catch {
            try? await eventHandlingMutex.withLockIgnoringCancellation {
                cancelBindingSession()
            }
            markStartOrResumeFailed()
            if expectedMCPClientName != nil {
                await client.clearExpectedAgentPIDRegistration()
            }
            throw error
        }
    }

    func setThreadMemoryMode(
        _ mode: ThreadMemoryMode,
        threadID: String,
        timeout: TimeInterval?
    ) async throws {
        _ = try await performRequest(
            method: "thread/memoryMode/set",
            params: [
                "threadId": threadID,
                "mode": mode.rawValue
            ],
            timeout: timeout
        )
    }

    func readThreadSnapshot(
        includeTurns: Bool,
        timeout: TimeInterval?
    ) async throws -> ThreadSnapshot {
        try await readThreadSnapshot(includeTurns: includeTurns, nativeToolTurnID: nil, timeout: timeout)
    }

    /// Only the watchdog with an existing local tool span requests current-turn item evidence.
    /// Older runtimes retain their existing rich read; modern runtimes never load prior items.
    func readNativeToolProbeSnapshot(
        expectedTurnID: String,
        timeout: TimeInterval?
    ) async throws -> ThreadSnapshot {
        guard let turnID = Self.nonEmptyString(expectedTurnID) else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        return try await readThreadSnapshot(includeTurns: true, nativeToolTurnID: turnID, timeout: timeout)
    }

    func readThreadSnapshot(
        includeTurns: Bool,
        nativeToolTurnID: String?,
        timeout: TimeInterval?
    ) async throws -> ThreadSnapshot {
        guard let threadID,
              !threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        let bounded = usesBoundedThreadSnapshots && includeTurns
        let deadline = (timeout ?? options.requestTimeout).map { ProcessInfo.processInfo.systemUptime + $0 }
        var result = try await performRequest(
            method: "thread/read",
            params: [
                "threadId": threadID,
                "includeTurns": includeTurns && !bounded
            ],
            timeout: timeout
        )
        try Self.validateThreadSnapshotResponse(result, expectedThreadID: threadID, requiresPage: false)
        let thread = result["thread"] as? [String: Any] ?? [:]
        let hydrateCurrentTurn = bounded && nativeToolTurnID != nil
            && Self.parseThreadRuntimeStatus(from: thread["status"]).isActive
        if bounded {
            try Task.checkCancellation()
            let remaining = deadline.map { $0 - ProcessInfo.processInfo.systemUptime }
            if let remaining, remaining <= 0 {
                throw CodexAppServerClient.ClientError.requestFailed(.init(
                    method: "thread/turns/list", code: nil,
                    message: "Request timed out while reading thread snapshot", data: nil
                ))
            }
            // Replace the metadata page, rather than adding another legacy rollout scan.
            // Idle threads stay metadata-only: their latest completed turn may itself be huge.
            var params = Self.snapshotTurnPageParams
            if hydrateCurrentTurn {
                params["limit"] = 1
                params["itemsView"] = "full"
            }
            params["threadId"] = threadID
            result["initialTurnsPage"] = try await performRequest(
                method: "thread/turns/list", params: params, timeout: remaining
            )
            try Self.validateThreadSnapshotResponse(result, expectedThreadID: threadID, requiresPage: true)
        }
        try Task.checkCancellation()
        return Self.parseThreadSnapshot(
            from: result, fallbackEffort: nil,
            authoritativeToolTurnID: hydrateCurrentTurn ? nativeToolTurnID : nil
        )
    }

    func outstandingBlockingNativeToolCallNames() async -> [String] {
        guard let path = threadPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty
        else {
            return []
        }
        return await Task.detached(priority: .utility) {
            CodexRolloutSignals.persistedOutstandingBlockingNativeToolCallNames(fromRolloutPath: path)
        }.value
    }

    func setThreadName(_ name: String, threadID explicitThreadID: String?) async throws {
        let validatedName = AgentSession.validatedName(name)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        let resolvedThreadID = try resolvedThreadID(explicitThreadID)
        _ = try await client.request(
            method: "thread/name/set",
            params: [
                "threadId": resolvedThreadID,
                "name": validatedName
            ],
            timeout: options.requestTimeout
        )
    }

    func getThreadGoal() async throws -> ThreadGoal? {
        try await updateClientProcessFeaturePolicy()
        try await client.startIfNeeded()
        let result = try await client.request(
            method: "thread/goal/get",
            params: [
                "threadId": resolvedThreadID(nil)
            ],
            timeout: options.requestTimeout
        )
        guard let rawGoal = result["goal"], !(rawGoal is NSNull) else {
            return nil
        }
        return try Self.parseThreadGoal(from: rawGoal)
    }

    func setThreadGoalObjective(_ objective: String) async throws -> ThreadGoal {
        try await updateClientProcessFeaturePolicy()
        try await client.startIfNeeded()
        let trimmedObjective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedObjective.isEmpty else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        let result = try await client.request(
            method: "thread/goal/set",
            params: [
                "threadId": resolvedThreadID(nil),
                "objective": trimmedObjective,
                "status": ThreadGoalStatus.active.rawValue
            ],
            timeout: options.requestTimeout
        )
        return try Self.parseThreadGoalResponse(from: result)
    }

    func setThreadGoalStatus(_ status: ThreadGoalStatus) async throws -> ThreadGoal {
        try await updateClientProcessFeaturePolicy()
        try await client.startIfNeeded()
        let result = try await client.request(
            method: "thread/goal/set",
            params: [
                "threadId": resolvedThreadID(nil),
                "status": status.rawValue
            ],
            timeout: options.requestTimeout
        )
        return try Self.parseThreadGoalResponse(from: result)
    }

    func clearThreadGoal() async throws -> Bool {
        try await updateClientProcessFeaturePolicy()
        try await client.startIfNeeded()
        let result = try await client.request(
            method: "thread/goal/clear",
            params: [
                "threadId": resolvedThreadID(nil)
            ],
            timeout: options.requestTimeout
        )
        guard let cleared = result["cleared"] as? Bool else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        return cleared
    }

    func resolvedThreadID(_ explicitThreadID: String?) throws -> String {
        let trimmedExplicitThreadID = explicitThreadID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedActiveThreadID = threadID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedThreadID = (trimmedExplicitThreadID?.isEmpty == false ? trimmedExplicitThreadID : nil)
            ?? (trimmedActiveThreadID?.isEmpty == false ? trimmedActiveThreadID : nil)
        guard let resolvedThreadID else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        return resolvedThreadID
    }

    func prepareUserTurnPermissions() async {
        await options.userConfiguredPermissionReader?.prepareRequestPermissions()
    }

    func startUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexTurnStartReceipt {
        await prepareUserTurnPermissions()
        return try await startUserTurnWithPreparedPermissions(
            text: text, attachments: attachments, model: model,
            reasoningEffort: reasoningEffort, serviceTier: serviceTier
        )
    }

    @MainActor func startUserTurnWithPreparedPermissions(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?,
        retryText: () throws -> String? = { nil }
    ) async throws -> CodexTurnStartReceipt {
        guard let threadID else { throw CodexAppServerClient.ClientError.invalidResponse }
        let input = try Self.turnInput(text: text, attachments: attachments)

        var params: [String: Any] = [
            "threadId": threadID,
            "input": input
        ]
        if let model {
            params["model"] = model
        }
        if let reasoningEffort {
            params["effort"] = reasoningEffort
        }
        Self.addServiceTier(serviceTier, to: &params)
        if let executionDirectory = workspacePaths.executionDirectory {
            params["cwd"] = executionDirectory
        }
        #if DEBUG
            print("[CodexNativeSessionController] turn/start request model=\(String(describing: params["model"] ?? "default")) effort=\(String(describing: params["effort"] ?? "default")) serviceTier=\(String(describing: params["serviceTier"] ?? "missing")) threadID=\(threadID)")
        #endif
        #if DEBUG
            let turnAcceptanceStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        do {
            // turn/start can block for extended model reasoning — no timeout.
            let result = try await requestWithCompatibleAppServerRequestValueStyle(
                method: "turn/start",
                timeout: nil,
                useDefaultTimeout: false,
                prepareRetry: { retryParams in
                    guard self.threadID == threadID else { throw CancellationError() }
                    if let replacement = try retryText() {
                        retryParams["input"] = try Self.turnInput(text: replacement, attachments: attachments)
                    }
                }
            ) { requestValueStyle in
                var requestParams = params
                let permissions = currentRequestPermissions()
                requestParams["approvalPolicy"] = permissions.approvalPolicy.appServerRequestValue(style: requestValueStyle)
                requestParams["approvalsReviewer"] = permissions.approvalReviewer.appServerRequestValue
                requestParams["sandboxPolicy"] = Self.appServerTurnSandboxPolicyPayload(
                    mode: permissions.sandboxMode,
                    executionDirectory: workspacePaths.executionDirectory
                )
                // app-server v2 turn/start does not accept a config override bag.
                // Thread-level config changes take effect on thread/start or thread/resume.
                return requestParams
            }
            guard let turn = result["turn"] as? [String: Any],
                  let submissionID = Self.nonEmptyString(turn["id"] as? String)
            else {
                throw CodexAppServerClient.ClientError.invalidResponse
            }
            #if DEBUG
                await recordLifecyclePhase(
                    .turnAcceptance,
                    outcome: .succeeded,
                    startMS: turnAcceptanceStartMS,
                    includeTransportGeneration: true
                )
            #endif
            return CodexTurnStartReceipt(provisionalSubmissionID: submissionID)
        } catch {
            #if DEBUG
                await recordLifecyclePhase(
                    .turnAcceptance,
                    outcome: Self.lifecycleOutcome(for: error),
                    startMS: turnAcceptanceStartMS,
                    includeTransportGeneration: true
                )
            #endif
            throw error
        }
    }

    func steerUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        expectedTurnID: String
    ) async throws -> CodexTurnSteerReceipt {
        guard let threadID else { throw CodexAppServerClient.ClientError.invalidResponse }
        guard let expectedTurnID = Self.nonEmptyString(expectedTurnID) else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        let input = try Self.turnInput(text: text, attachments: attachments)
        do {
            let result = try await performRequest(
                method: "turn/steer",
                params: [
                    "threadId": threadID,
                    "input": input,
                    "expectedTurnId": expectedTurnID
                ],
                timeout: options.requestTimeout
            )
            guard let acceptedTurnID = Self.nonEmptyString(
                (result["turnId"] as? String)
                    ?? ((result["turn"] as? [String: Any])?["id"] as? String)
            ) else {
                throw CodexAppServerClient.ClientError.invalidResponse
            }
            // An accepted steer with a different turn ID still delivered the input;
            // callers reconcile identity from the receipt instead of retrying.
            return CodexTurnSteerReceipt(acceptedTurnID: acceptedTurnID)
        } catch let error as CodexAppServerClient.ClientError {
            throw Self.mapSteerRequestError(error, expectedTurnID: expectedTurnID)
        }
    }

    func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
        expectedCurrentTurnID: String,
        acceptedDispatchTurnID: String
    ) async -> Bool {
        guard let expectedCurrentTurnID = Self.nonEmptyString(expectedCurrentTurnID),
              let acceptedDispatchTurnID = Self.nonEmptyString(acceptedDispatchTurnID),
              expectedCurrentTurnID != acceptedDispatchTurnID
        else {
            return false
        }
        do {
            return try await eventHandlingMutex.withLock {
                if authoritativeLifecycleTurnID == acceptedDispatchTurnID {
                    return true
                }
                guard authoritativeLifecycleTurnID == expectedCurrentTurnID else {
                    return false
                }
                let lineage = LifecycleAuthorityReconciliationLineage(
                    expectedCurrentTurnID: expectedCurrentTurnID,
                    acceptedDispatchTurnID: acceptedDispatchTurnID
                )
                pendingLifecycleAuthorityReconciliation = lineage
                if let observation = lifecycleAuthorityObservations.last(where: {
                    $0.lineage == lineage
                }) {
                    applyLifecycleAuthorityReconciliation(observation)
                }
                return true
            }
        } catch {
            return false
        }
    }

    enum TurnInterruptOrigin {
        case standalone
        case answering(CodexServerRequestReceipt, threadID: String)
    }

    func interruptUserTurn(expectedTurnID: String) async throws -> CodexTurnInterruptReceipt {
        try await interruptUserTurn(expectedTurnID: expectedTurnID, origin: .standalone)
    }

    func interruptUserTurn(expectedThreadID: String, expectedTurnID: String, answering receipt: CodexServerRequestReceipt) async throws -> CodexTurnInterruptReceipt {
        try await interruptUserTurn(expectedTurnID: expectedTurnID, origin: .answering(receipt, threadID: expectedThreadID))
    }

    func interruptUserTurn(expectedTurnID: String, origin: TurnInterruptOrigin) async throws -> CodexTurnInterruptReceipt {
        guard let threadID else { throw CodexAppServerClient.ClientError.invalidResponse }
        guard let expectedTurnID = Self.nonEmptyString(expectedTurnID) else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        guard authoritativeLifecycleTurnID == expectedTurnID else {
            throw CodexTurnInterruptError.reconciliationFailed(
                expectedTurnID: expectedTurnID,
                authoritativeTurnID: authoritativeLifecycleTurnID
            )
        }
        do {
            let params = ["threadId": threadID, "turnId": expectedTurnID]
            switch origin {
            case .standalone:
                _ = try await performRequest(method: "turn/interrupt", params: params, timeout: options.requestTimeout)
            case let .answering(receipt, expectedThreadID):
                guard threadID == expectedThreadID else { throw CodexAppServerClient.ClientError.invalidResponse }
                // This reply's follow-up must not use whichever wire exists after suspension.
                _ = try await client.request(
                    method: "turn/interrupt",
                    params: params,
                    timeout: options.requestTimeout,
                    answering: receipt
                )
            }
            return CodexTurnInterruptReceipt(interruptedTurnID: expectedTurnID)
        } catch let error as CodexAppServerClient.ClientError {
            throw Self.mapSteerRequestError(error, expectedTurnID: expectedTurnID)
        }
    }

    func reconcileAndInterruptCurrentTurn() async throws -> CodexTurnInterruptReceipt {
        if let authoritativeLifecycleTurnID {
            return try await interruptUserTurn(expectedTurnID: authoritativeLifecycleTurnID)
        }
        let timeout = min(options.requestTimeout ?? 5, 5)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        guard let expectedThreadID = Self.nonEmptyString(threadID) else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        let observedTurnIDs: [String]
        if usesBoundedThreadSnapshots {
            observedTurnIDs = try await readActiveTurnIDsForInterrupt(threadID: expectedThreadID, deadline: deadline)
        } else {
            let snapshot = try await readThreadSnapshot(includeTurns: true, timeout: timeout)
            observedTurnIDs = Array(Set(snapshot.activeTurnIDs + [snapshot.currentTurnID].compactMap(\.self))).sorted()
        }
        guard observedTurnIDs.count == 1, let reconciledTurnID = observedTurnIDs.first else {
            throw CodexTurnInterruptError.noUniqueActiveTurn(
                authoritativeTurnID: authoritativeLifecycleTurnID,
                observedTurnIDs: observedTurnIDs
            )
        }
        guard threadID == expectedThreadID else { throw CodexAppServerClient.ClientError.invalidResponse }
        if let authoritativeLifecycleTurnID, authoritativeLifecycleTurnID != reconciledTurnID {
            throw CodexTurnInterruptError.reconciliationFailed(
                expectedTurnID: reconciledTurnID, authoritativeTurnID: authoritativeLifecycleTurnID
            )
        }
        _ = try await performRequest(
            method: "turn/interrupt",
            params: ["threadId": expectedThreadID, "turnId": reconciledTurnID],
            timeout: Self.remainingControlPlaneTimeout(deadline: deadline, method: "turn/interrupt")
        )
        return CodexTurnInterruptReceipt(interruptedTurnID: reconciledTurnID)
    }

    /// Only Stop needs exhaustive turn uniqueness. Do not retain prior turns or load their items.
    func readActiveTurnIDsForInterrupt(threadID expectedThreadID: String, deadline: TimeInterval) async throws -> [String] {
        let metadata = try await performRequest(
            method: "thread/read", params: ["threadId": expectedThreadID, "includeTurns": false],
            timeout: Self.remainingControlPlaneTimeout(deadline: deadline, method: "thread/read")
        )
        try Self.validateThreadSnapshotResponse(metadata, expectedThreadID: expectedThreadID, requiresPage: false)
        var activeTurnIDs: Set<String> = []
        var cursor: String?
        var requestedCursors: Set<String> = []
        repeat {
            guard threadID == expectedThreadID else { throw CodexAppServerClient.ClientError.invalidResponse }
            var params = Self.snapshotTurnPageParams
            params["threadId"] = expectedThreadID
            if let cursor {
                guard requestedCursors.insert(cursor).inserted else { throw CodexAppServerClient.ClientError.invalidResponse }
                params["cursor"] = cursor
            }
            let page = try await performRequest(
                method: "thread/turns/list", params: params,
                timeout: Self.remainingControlPlaneTimeout(deadline: deadline, method: "thread/turns/list")
            )
            try Task.checkCancellation()
            guard threadID == expectedThreadID else { throw CodexAppServerClient.ClientError.invalidResponse }
            let turns = try Self.validatedTurnMetadataPage(page)
            for turn in turns {
                guard let status = turn["status"] as? String, let turnID = turn["id"] as? String else {
                    throw CodexAppServerClient.ClientError.invalidResponse
                }
                if Self.isThreadSnapshotTurnActive(status) {
                    activeTurnIDs.insert(turnID)
                } else if Self.parseTerminalTurnStatus(from: status) == nil {
                    // An unknown status must not establish that an omitted active turn is absent.
                    throw CodexAppServerClient.ClientError.invalidResponse
                }
            }
            if activeTurnIDs.count > 1 {
                return activeTurnIDs.sorted()
            }
            cursor = page["nextCursor"] as? String
        } while cursor != nil
        return activeTurnIDs.sorted()
    }

    static func remainingControlPlaneTimeout(deadline: TimeInterval, method: String) throws -> TimeInterval {
        try Task.checkCancellation()
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining.isFinite, remaining > 0 else {
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: method, code: nil, message: "Request timed out after exhausting the shared reconciliation deadline", data: nil
            ))
        }
        return remaining
    }

    func compactThread() async throws {
        let threadID = try resolvedThreadID(nil)
        _ = try await client.request(
            method: "thread/compact/start",
            params: [
                "threadId": threadID
            ],
            timeout: options.requestTimeout
        )
    }

    func cancelCurrentTurn() async {
        do {
            _ = try await reconcileAndInterruptCurrentTurn()
        } catch {
            await emit(.error("Codex native interrupt failed: \(error.localizedDescription)"))
        }
    }

    enum InterruptActiveTurnRefreshResult: Equatable {
        case refreshed(String?)
        case failed
    }

    static func resolvedInterruptTurnID(
        cachedTurnID: String?,
        refreshResult: InterruptActiveTurnRefreshResult
    ) -> String? {
        let candidateTurnID: String? = switch refreshResult {
        case let .refreshed(refreshedTurnID):
            refreshedTurnID
        case .failed:
            cachedTurnID
        }
        guard let turnID = candidateTurnID?.trimmingCharacters(in: .whitespacesAndNewlines), !turnID.isEmpty else {
            return nil
        }
        return turnID
    }

    func refreshActiveTurnForInterruptIfPossible() async -> InterruptActiveTurnRefreshResult {
        guard threadID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return .failed
        }
        let timeout = min(options.requestTimeout ?? 5, 5)
        do {
            let snapshot = try await readThreadSnapshot(includeTurns: true, timeout: timeout)
            guard snapshot.hasCompleteTurnMetadata else { return .refreshed(nil) }
            reconcileActiveTurnRoutingState(from: snapshot)
            return .refreshed(snapshot.currentTurnID)
        } catch {
            Self.logCodexDebug("[CodexNativeController] interrupt active-turn refresh failed: \(error.localizedDescription)")
            return .failed
        }
    }

    func reconcileActiveTurnRoutingState(from snapshot: ThreadSnapshot) {
        threadID = snapshot.conversationID
        threadPath = snapshot.rolloutPath
        routingCurrentTurnID = snapshot.currentTurnID
        activeTurnIDs = Set(snapshot.activeTurnIDs)
        activeTurnOrder = snapshot.activeTurnIDs
        activeTurnIDsWithObservedActivity = Set(snapshot.activeTurnIDs)
    }

    static func activeTurnMismatchActualTurnID(fromErrorDescription description: String) -> String? {
        let expectedMarker = "expected active turn id `"
        let foundMarker = "` but found `"
        guard let expectedRange = description.range(of: expectedMarker) else { return nil }
        let searchStart = expectedRange.upperBound
        guard let foundRange = description[searchStart...].range(of: foundMarker) else { return nil }
        let actualStart = foundRange.upperBound
        guard let actualEnd = description[actualStart...].firstIndex(of: "`") else { return nil }
        let actual = description[actualStart ..< actualEnd].trimmingCharacters(in: .whitespacesAndNewlines)
        return actual.isEmpty ? nil : actual
    }

    static func turnInput(
        text: String,
        attachments: [AgentFileAttachment]
    ) throws -> [[String: Any]] {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var input: [[String: Any]] = []
        for attachment in attachments where attachment.kind == .image {
            switch attachment.source {
            case let .localFile(path):
                guard let path = nonEmptyString(path) else { continue }
                input.append([
                    "type": "localImage",
                    "path": path
                ])
            case let .url(rawURL):
                guard let rawURL = nonEmptyString(rawURL) else { continue }
                input.append([
                    "type": "image",
                    "url": rawURL
                ])
            }
        }
        if !trimmedText.isEmpty {
            input.append([
                "type": "text",
                "text": trimmedText,
                "text_elements": []
            ])
        }
        guard !input.isEmpty else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        return input
    }

    static func nonEmptyString(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    static func mapSteerRequestError(
        _ error: CodexAppServerClient.ClientError,
        expectedTurnID: String
    ) -> Error {
        guard case let .requestFailed(failure) = error else { return error }
        if let turnKind = structuredNonSteerableTurnKind(from: failure.data) {
            return CodexTurnSteerError.activeTurnNotSteerable(
                turnKind: turnKind,
                failure: failure
            )
        }
        if structuredNoActiveTurn(from: failure.data) {
            return CodexTurnSteerError.noActiveTurn(failure)
        }
        if let actualTurnID = structuredActualTurnID(from: failure.data) {
            return CodexTurnSteerError.expectedTurnMismatch(
                expectedTurnID: expectedTurnID,
                actualTurnID: actualTurnID,
                failure: failure
            )
        }

        let normalizedMessage = failure.message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if normalizedMessage == "no active turn to steer" {
            return CodexTurnSteerError.noActiveTurn(failure)
        }
        if normalizedMessage == "cannot steer a review turn" {
            return CodexTurnSteerError.activeTurnNotSteerable(
                turnKind: "review",
                failure: failure
            )
        }
        if normalizedMessage == "cannot steer a compact turn" {
            return CodexTurnSteerError.activeTurnNotSteerable(
                turnKind: "compact",
                failure: failure
            )
        }
        if let actualTurnID = activeTurnMismatchActualTurnID(fromErrorDescription: failure.message) {
            return CodexTurnSteerError.expectedTurnMismatch(
                expectedTurnID: expectedTurnID,
                actualTurnID: actualTurnID,
                failure: failure
            )
        }
        return error
    }

    static func structuredNonSteerableTurnKind(from data: CodexJSONValue?) -> String? {
        guard case let .object(root) = data else { return nil }
        if case let .string(kind) = root["turnKind"] {
            return nonEmptyString(kind)
        }
        if case let .object(info) = root["codexErrorInfo"],
           case let .object(nonSteerable) = info["activeTurnNotSteerable"],
           case let .string(kind) = nonSteerable["turnKind"]
        {
            return nonEmptyString(kind)
        }
        if case let .object(nonSteerable) = root["activeTurnNotSteerable"],
           case let .string(kind) = nonSteerable["turnKind"]
        {
            return nonEmptyString(kind)
        }
        return nil
    }

    static func structuredNoActiveTurn(from data: CodexJSONValue?) -> Bool {
        guard case let .object(root) = data else { return false }
        if root["noActiveTurn"] != nil {
            return true
        }
        if case let .string(type) = root["type"] {
            return type == "noActiveTurn"
        }
        if case let .string(code) = root["code"] {
            return code == "noActiveTurn"
        }
        return false
    }

    static func structuredActualTurnID(from data: CodexJSONValue?) -> String? {
        guard case let .object(root) = data else { return nil }
        for key in ["actualTurnId", "actualTurnID", "activeTurnId", "activeTurnID"] {
            if case let .string(value) = root[key],
               let value = nonEmptyString(value)
            {
                return value
            }
        }
        if case let .object(mismatch) = root["expectedTurnMismatch"] {
            for key in ["actualTurnId", "actualTurnID", "activeTurnId", "activeTurnID"] {
                if case let .string(value) = mismatch[key],
                   let value = nonEmptyString(value)
                {
                    return value
                }
            }
        }
        return nil
    }

    func revokeComputerUseAutoApproval() {
        withEventsStateLock { computerUseAutoApprovalRevoked = true }
    }

    func routingProcessRegistration() async -> MCPRunRoutingProcessRegistration? {
        let origin = withEventsStateLock {
            shutdownTask == nil && lifecycleState != .shuttingDown && lifecycleState != .terminated ? routingCleanupReceipt : nil
        }
        guard let origin, !origin.isConsumed,
              let generation = await client.healthyTransportGeneration(),
              let pid = await client.activeExpectedAgentPID(for: origin.runID),
              await client.healthyTransportGeneration() == generation,
              withEventsStateLock({ shutdownTask == nil && lifecycleState != .shuttingDown && lifecycleState != .terminated && routingCleanupReceipt == origin && !origin.isConsumed })
        else { return nil }
        return .init(receipt: origin, pid: pid)
    }

    #if DEBUG
        func test_waitForRoutingCleanup() async {
            let tail = withEventsStateLock { routingCleanupTail }
            await tail?.value
        }
    #endif

    func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
        withEventsStateLock {
            guard shutdownTask == nil, lifecycleState != .shuttingDown, lifecycleState != .terminated,
                  receipt.runID == runID, receipt.routeID == windowID,
                  receipt.routeOwner != nil, !receipt.isConsumed,
                  receipt.managerIdentity == ObjectIdentifier(ServerNetworkManager.shared) else { return false }
            if let origin = routingCleanupReceipt {
                guard origin.routeOwner === receipt.routeOwner else { return false }
                if origin == receipt { return true }
            }
            let previous = routingCleanupReceipt
            let predecessor = routingCleanupTail
            routingCleanupReceipt = receipt
            if let previous {
                // Keep only the current registration on a reused controller. Older registrations
                // are consumed by an exact-origin task, never by querying today's run policy.
                routingCleanupTail = Task {
                    await predecessor?.value
                    await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: previous)
                }
            }
            return true
        }
    }

    func shutdown() async {
        let claim = withEventsStateLock { () -> (task: Task<Void, Never>, isOwner: Bool) in
            if let shutdownTask { return (shutdownTask, false) }
            computerUseAutoApprovalRevoked = true
            if lifecycleState != .terminated {
                lifecycleState = .shuttingDown
            }
            let task = Task { [self] in await performShutdown() }
            shutdownTask = task
            return (task, true)
        }
        #if DEBUG
            test_shutdownObserver?(.joined(isOwner: claim.isOwner))
        #endif
        // A cancelled retirement caller must still join the original cleanup, not start another.
        await claim.task.value
    }

    func performShutdown() async {
        // Close delivery before waiting for in-flight handlers; they may still attempt to emit.
        finishEventsStreamIfNeeded()
        // Do not nest these mutexes: recovery can acquire installation from an event handler.
        // Closing lifecycle admission above prevents a later installation after this drain.
        try? await inboundStreamInstallationMutex.withLockIgnoringCancellation {
            retireAllInboundStreamTasks()
        }
        #if DEBUG
            test_shutdownObserver?(.waitingForEventDrain)
        #endif
        // Cancelling a stream task alone does not stop its in-flight handler.
        try? await eventHandlingMutex.withLockIgnoringCancellation {
            assistantEmittedTextByTurnID.removeAll(keepingCapacity: false)
            completedCanonicalItemScopes.removeAll(keepingCapacity: false)
            completedCanonicalItemScopeOrder.removeAll(keepingCapacity: false)
            canonicalAssistantCompletionTurnIDs.removeAll(keepingCapacity: false)
            canonicalAssistantCompletionTurnOrder.removeAll(keepingCapacity: false)
            canonicalContextCompactionTurnIDs.removeAll(keepingCapacity: false)
            canonicalContextCompactionTurnOrder.removeAll(keepingCapacity: false)
            deprecatedContextCompactionTurnIDs.removeAll(keepingCapacity: false)
            deprecatedContextCompactionTurnOrder.removeAll(keepingCapacity: false)
            pendingTurnFailuresByScope.removeAll(keepingCapacity: false)
            pendingTurnFailureScopeOrder.removeAll(keepingCapacity: false)
            fileChangeStateByItemID.removeAll(keepingCapacity: false)
            terminalFileChangeItemIDs.removeAll(keepingCapacity: false)
            commandExecutionMirrorStateByItemID.removeAll(keepingCapacity: false)
        }
        #if DEBUG
            test_shutdownObserver?(.eventStateCleared)
        #endif
        if expectedMCPClientName != nil {
            await client.clearExpectedAgentPIDRegistration()
        }
        if clientShutdownBehavior == .stopOnShutdown {
            #if DEBUG
                let shutdownStartMS = perfRecorder.timestampMSIfEnabled()
            #endif
            await client.stop()
            #if DEBUG
                await recordLifecyclePhase(
                    .shutdown,
                    outcome: .succeeded,
                    startMS: shutdownStartMS,
                    includeTransportGeneration: true
                )
            #endif
        }
        let routingCleanup = withEventsStateLock { () -> (Task<Void, Never>?, MCPRunRoutingCleanupReceipt?) in
            let captured = (routingCleanupTail, routingCleanupReceipt)
            routingCleanupTail = nil
            routingCleanupReceipt = nil
            return captured
        }
        await routingCleanup.0?.value
        if let receipt = routingCleanup.1 {
            await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
        }
        #if DEBUG
            test_shutdownObserver?(.finished)
        #endif
    }

    func restoreThreadSnapshot(_ snapshot: ThreadSnapshot) {
        threadID = snapshot.conversationID
        threadPath = snapshot.rolloutPath
        activeSessionReference = snapshot.sessionRef
        routingCurrentTurnID = snapshot.currentTurnID
        activeTurnIDs = Set(snapshot.activeTurnIDs)
        activeTurnOrder = snapshot.activeTurnIDs
        activeTurnIDsWithObservedActivity = Set(snapshot.activeTurnIDs)
        assistantEmittedTextByTurnID.removeAll(keepingCapacity: true)
        completedCanonicalItemScopes.removeAll(keepingCapacity: true)
        completedCanonicalItemScopeOrder.removeAll(keepingCapacity: true)
        canonicalAssistantCompletionTurnIDs.removeAll(keepingCapacity: true)
        canonicalAssistantCompletionTurnOrder.removeAll(keepingCapacity: true)
        canonicalContextCompactionTurnIDs.removeAll(keepingCapacity: true)
        canonicalContextCompactionTurnOrder.removeAll(keepingCapacity: true)
        deprecatedContextCompactionTurnIDs.removeAll(keepingCapacity: true)
        deprecatedContextCompactionTurnOrder.removeAll(keepingCapacity: true)
        pendingTurnFailuresByScope.removeAll(keepingCapacity: true)
        pendingTurnFailureScopeOrder.removeAll(keepingCapacity: true)
        fileChangeStateByItemID.removeAll(keepingCapacity: true)
        terminalFileChangeItemIDs.removeAll(keepingCapacity: true)
        commandExecutionMirrorStateByItemID.removeAll(keepingCapacity: true)
    }

    func applyThreadResponse(_ result: [String: Any], fallbackEffort: String?) -> SessionRef {
        let snapshot = Self.parseThreadSnapshot(from: result, fallbackEffort: fallbackEffort)
        return applyThreadSnapshot(snapshot)
    }

    func applyThreadSnapshot(_ snapshot: ThreadSnapshot) -> SessionRef {
        restoreThreadSnapshot(snapshot)
        recordAppliedThreadSnapshot(snapshot)
        return snapshot.sessionRef
    }

    func recordAppliedThreadSnapshot(_ snapshot: ThreadSnapshot) {
        #if DEBUG
            ensureRawEventLogFileReadyIfNeeded()
            writeRawEventLogRecord(kind: "session.threadReady", payload: [
                "conversationID": snapshot.conversationID,
                "rolloutPath": snapshot.rolloutPath ?? NSNull(),
                "activeTurnIDs": snapshot.activeTurnIDs,
                "currentTurnID": snapshot.currentTurnID ?? NSNull()
            ] as [String: Any])
        #endif
    }

    static func validateThreadSnapshotResponse(
        _ result: [String: Any],
        expectedThreadID: String,
        requiresPage: Bool
    ) throws {
        guard let thread = result["thread"] as? [String: Any],
              thread["id"] as? String == expectedThreadID
        else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        if requiresPage {
            guard let page = result["initialTurnsPage"] as? [String: Any] else {
                throw CodexAppServerClient.ClientError.invalidResponse
            }
            _ = try validatedTurnMetadataPage(page)
        }
    }

    static func validatedTurnMetadataPage(_ page: [String: Any]) throws -> [[String: Any]] {
        guard let turns = page["data"] as? [[String: Any]],
              turns.count <= snapshotTurnLimit,
              turns.allSatisfy({ nonEmptyString($0["id"] as? String) != nil && nonEmptyString($0["status"] as? String) != nil }),
              page["nextCursor"] == nil || page["nextCursor"] is NSNull || nonEmptyString(page["nextCursor"] as? String) != nil
        else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        return turns
    }

    static func parseThreadSnapshot(
        from result: [String: Any],
        fallbackEffort: String?,
        authoritativeToolTurnID: String? = nil
    ) -> ThreadSnapshot {
        let thread = result["thread"] as? [String: Any] ?? [:]
        let conversationID = firstString(in: thread, keys: ["id", "threadId", "thread_id", "threadID"]) ?? ""
        let rolloutPath = firstString(in: thread, keys: ["path"])
        let model = result["model"] as? String
        let reasoningEffort = result["reasoningEffort"] as? String ?? fallbackEffort
        let runtimeStatus = parseThreadRuntimeStatus(from: thread["status"])
        let page = result["initialTurnsPage"] as? [String: Any]
        // Our bounded requests are newest-first; the legacy parser expects chronological order.
        let turns: [[String: Any]] = if let data = page?["data"] as? [[String: Any]] {
            Array(data.reversed())
        } else {
            thread["turns"] as? [[String: Any]] ?? []
        }
        let hasCompleteTurnMetadata = page?["nextCursor"] == nil || page?["nextCursor"] is NSNull
        var activeTurnIDs: [String] = []
        var latestTerminalTurnID: String?
        var latestTurnStatus: TurnStatus?
        var latestTurnFailure: TurnFailure?
        var activeToolItems: [ThreadSnapshot.ToolItemObservation] = []
        var authoritativeActiveTurnIDs: Set<String> = []
        for turn in turns {
            let statusRaw = firstString(in: turn, keys: ["status"])
            let turnID = firstString(in: turn, keys: ["id", "turnId", "turn_id", "turnID"])
            if isThreadSnapshotTurnActive(statusRaw), let turnID {
                if !activeTurnIDs.contains(turnID) {
                    activeTurnIDs.append(turnID)
                }
                let itemsView = firstString(in: turn, keys: ["itemsView", "items_view"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if let items = turn["items"] as? [[String: Any]],
                   itemsView == "full" || (page == nil && itemsView == nil),
                   page == nil || items.allSatisfy({ nonEmptyString($0["id"] as? String) != nil && nonEmptyString($0["type"] as? String) != nil })
                {
                    authoritativeActiveTurnIDs.insert(turnID)
                }
                if let items = turn["items"] as? [[String: Any]] {
                    activeToolItems.append(contentsOf: items.compactMap {
                        parseThreadSnapshotToolItem($0, turnID: turnID)
                    })
                }
            }
            if let parsedStatus = parseTerminalTurnStatus(from: statusRaw) {
                latestTerminalTurnID = turnID
                latestTurnStatus = parsedStatus
                latestTurnFailure = parsedStatus == .failed ? parseTurnFailure(from: turn) : nil
            }
        }
        // Ordinary bounded pages request no items and carry no item authority. Only the
        // watchdog's full latest-turn page may corroborate the exact captured active turn.
        // Older-turn truncation does not truncate that turn's full command set, which is
        // essential for the coordinator's process-ID ambiguity check.
        let hasExactCurrentTurnItems = authoritativeToolTurnID.map {
            runtimeStatus.isActive && turns.count == 1 && activeTurnIDs == [$0]
        } ?? false
        let hasAuthoritativeActiveTurnItems = (page == nil || hasExactCurrentTurnItems)
            && !activeTurnIDs.isEmpty
            && activeTurnIDs.allSatisfy(authoritativeActiveTurnIDs.contains)
        return ThreadSnapshot(
            conversationID: conversationID,
            rolloutPath: rolloutPath,
            model: model,
            reasoningEffort: reasoningEffort,
            runtimeStatus: runtimeStatus,
            currentTurnID: activeTurnIDs.last,
            activeTurnIDs: activeTurnIDs,
            hasCompleteTurnMetadata: hasCompleteTurnMetadata,
            latestTerminalTurnID: latestTerminalTurnID,
            latestTurnStatus: latestTurnStatus,
            latestTurnFailure: latestTurnFailure,
            activeToolItems: activeToolItems,
            hasAuthoritativeActiveTurnItems: hasAuthoritativeActiveTurnItems
        )
    }

    static func parseThreadSnapshotToolItem(
        _ item: [String: Any],
        turnID: String
    ) -> ThreadSnapshot.ToolItemObservation? {
        let normalizedType = firstString(in: item, keys: ["type"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        let kind: ThreadSnapshot.ToolItemObservation.Kind
        switch normalizedType {
        case "commandexecution":
            kind = .commandExecution
        case "mcptoolcall":
            kind = .mcpToolCall
        case "dynamictoolcall":
            kind = .dynamicToolCall
        case "filechange":
            kind = .fileChange
        default:
            return nil
        }
        guard let itemID = firstString(in: item, keys: ["id", "itemId", "item_id"]),
              !itemID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        let normalizedStatus = firstString(in: item, keys: ["status"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        let status: ThreadSnapshot.ToolItemObservation.Status = switch normalizedStatus {
        case "inprogress", "running", "pending":
            .inProgress
        case "completed", "failed", "declined", "interrupted", "cancelled", "canceled":
            .terminal
        default:
            .unknown
        }
        return .init(
            turnID: turnID,
            itemID: itemID,
            invocationID: CodexRolloutSignals.stableInvocationID(from: itemID),
            kind: kind,
            toolName: firstString(in: item, keys: ["tool", "name"]),
            processID: firstString(in: item, keys: ["processId", "process_id"]),
            status: status
        )
    }

    func updateClientProcessFeaturePolicy() async throws {
        try await updateClientProcessLaunchPolicy()
    }

    func updateClientProcessLaunchPolicy() async throws {
        if !computerUseScopePrepared {
            // Admission is immutable for this controller. Readiness must never downgrade its
            // approval policy to a permissive ordinary-turn preference.
            computerUseRequiresUserReview = await MainActor.run { options.computerUseEnabledProvider() }
            if computerUseRequiresUserReview {
                guard !Self.hasReservedComputerUseEntry(options.mcpServerEntriesProvider()) else {
                    throw CodexAppServerClient.ClientError.executableUnavailable(CodexComputerUseWorkflow.collisionMessage)
                }
                guard let path = options.computerUseClientPathProvider() else {
                    throw CodexAppServerClient.ClientError.executableUnavailable(CodexComputerUseWorkflow.unavailableMessage)
                }
                computerUseAcceptedClientPath = path
            }
            computerUseScopePrepared = true
        }
        let featurePolicy = await currentFeaturePolicy()
        await client.updateProcessLaunchPolicy(
            featurePolicy: featurePolicy,
            modelReasoningSummary: options.processModelReasoningSummary
        )
    }

    func currentFeaturePolicy() async -> CodexOverrides.FeaturePolicy {
        await MainActor.run {
            .resolved(
                goalsEnabled: options.goalSupportEnabledProvider(),
                memoriesEnabled: options.memoriesEnabledProvider?() ?? false,
                computerUseEnabled: computerUseRequiresUserReview && computerUseAcceptedClientPath != nil,
                capabilities: computerUseRequiresUserReview ? .computerUse : options.capabilitiesProvider()
            )
        }
    }

    /// Appends the effective configured `developer_instructions` to RepoPrompt's note. A failed read
    /// keeps the note alone rather than failing the bind.
    static let configReadTimeout: TimeInterval = 5

    func developerInstructionsPreservingConfigured(_ note: String?) async throws -> String? {
        guard let note else { return nil }
        var params: [String: Any] = ["includeLayers": false]
        if let executionDirectory = workspacePaths.executionDirectory { params["cwd"] = executionDirectory }
        do {
            let config = try await performRequest(
                method: "config/read",
                params: params,
                timeout: min(options.requestTimeout ?? Self.configReadTimeout, Self.configReadTimeout)
            )
            return Self.composeDeveloperInstructions(
                note: note,
                configured: Self.configuredDeveloperInstructions(fromConfigRead: config)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            Self.logger.notice("Codex config/read failed (\(String(describing: type(of: error)), privacy: .public)); sending the RepoPrompt developer note without configured developer instructions")
            return note
        }
    }

    func inspectComputerUseEffectiveConfiguration() async throws {
        guard computerUseRequiresUserReview else { return }
        var params: [String: Any] = ["includeLayers": false]
        if let executionDirectory = workspacePaths.executionDirectory { params["cwd"] = executionDirectory }
        let config = try await performRequest(method: "config/read", params: params, timeout: options.requestTimeout)
        effectiveComputerUseServerNames = try Self.reservedComputerUseServerNames(config)
        if computerUseRequiresUserReview { try Self.validateComputerUseConfiguration(config) }
    }

    func runtimeConfigOverrides() async throws -> [String: Any] {
        let overrides = await options.configOverridesProvider()
        try Task.checkCancellation()
        return try Self.computerUseRuntimeConfigOverrides(
            overrides,
            computerUseEnabled: computerUseRequiresUserReview,
            acceptedClientPath: computerUseAcceptedClientPath,
            effectiveServerNames: effectiveComputerUseServerNames
        )
    }

    func currentRequestPermissions() -> CodexAgentToolPreferences.RequestPermissions {
        if let permissions = options.userConfiguredPermissionReader?.cachedRequestPermissions() {
            return (
                computerUseRequiresUserReview ? .onRequest : permissions.approvalPolicy,
                permissions.sandboxMode,
                computerUseRequiresUserReview ? .user : permissions.approvalReviewer
            )
        }
        return (effectiveApprovalPolicy, options.sandboxModeProvider(), effectiveApprovalReviewer)
    }

    var effectiveApprovalPolicy: CodexAgentToolPreferences.ApprovalPolicy {
        computerUseRequiresUserReview ? .onRequest : options.approvalPolicyProvider()
    }

    var effectiveApprovalReviewer: CodexAgentToolPreferences.ApprovalReviewer {
        computerUseRequiresUserReview ? .user : options.approvalReviewerProvider()
    }

    static func parseThreadGoalResponse(from result: [String: Any]) throws -> ThreadGoal {
        guard let rawGoal = result["goal"] else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        return try parseThreadGoal(from: rawGoal)
    }

    static func parseThreadGoal(from raw: Any?) throws -> ThreadGoal {
        guard let goal = raw as? [String: Any] else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        let threadID = stringScalarValue(from: goal["threadId"])
            ?? stringScalarValue(from: goal["thread_id"])
            ?? stringScalarValue(from: goal["threadID"])
            ?? stringScalarValue(from: goal["id"])
        let objective = stringScalarValue(from: goal["objective"])
        guard let threadID, let objective else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        return try ThreadGoal(
            threadID: threadID,
            objective: objective,
            status: parseThreadGoalStatus(goal["status"]),
            tokenBudget: int64Value(goal["tokenBudget"]) ?? int64Value(goal["token_budget"]),
            tokensUsed: int64Value(goal["tokensUsed"]) ?? int64Value(goal["tokens_used"]) ?? 0,
            timeUsedSeconds: int64Value(goal["timeUsedSeconds"]) ?? int64Value(goal["time_used_seconds"]) ?? 0,
            createdAt: int64Value(goal["createdAt"]) ?? int64Value(goal["created_at"]) ?? 0,
            updatedAt: int64Value(goal["updatedAt"]) ?? int64Value(goal["updated_at"]) ?? 0
        )
    }

    static func parseThreadGoalStatus(_ raw: Any?) throws -> ThreadGoalStatus {
        guard let normalized = stringScalarValue(from: raw)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        switch normalized {
        case "active":
            return .active
        case "paused":
            return .paused
        case "blocked":
            return .blocked
        case "usagelimited":
            return .usageLimited
        case "budgetlimited":
            return .budgetLimited
        case "complete", "completed":
            return .complete
        default:
            throw CodexAppServerClient.ClientError.invalidResponse
        }
    }

    static func parseThreadRuntimeStatus(from raw: Any?) -> ThreadSnapshot.RuntimeStatus {
        if let rawStatus = raw as? [String: Any] {
            let type = firstString(in: rawStatus, keys: ["type"])?.lowercased()
            switch type {
            case "active":
                let activeFlags = (rawStatus["activeFlags"] as? [Any] ?? [])
                    .compactMap { stringScalarValue(from: $0) }
                return .active(activeFlags: activeFlags)
            case "idle":
                return .idle
            case "systemerror", "system_error":
                return .systemError
            case "notloaded", "not_loaded":
                return .notLoaded
            default:
                break
            }
        }

        let normalized = stringScalarValue(from: raw)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "active":
            return .active(activeFlags: [])
        case "idle":
            return .idle
        case "systemerror", "system_error":
            return .systemError
        case "notloaded", "not_loaded":
            return .notLoaded
        default:
            return .notLoaded
        }
    }

    static func isThreadSnapshotTurnActive(_ rawStatus: String?) -> Bool {
        guard let normalized = rawStatus?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        else {
            return false
        }
        return normalized == "inprogress" || normalized == "in_progress"
    }

    static func parseTerminalTurnStatus(from rawStatus: String?) -> TurnStatus? {
        guard let normalized = rawStatus?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        else {
            return nil
        }
        switch normalized {
        case "completed":
            return .completed
        case "interrupted":
            return .interrupted
        case "failed":
            return .failed
        default:
            return nil
        }
    }
}
