import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptInstrumentation
import RepoPromptMCPToolOutput
import RepoPromptProcess
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

@MainActor
struct AgentMCPStartWorktreeCoordinator {
    typealias TransitionObserver = @MainActor @Sendable (
        _ sessionID: UUID,
        _ bindings: [AgentSessionWorktreeBinding],
        _ startupContext: WorktreeStartupContext?,
        _ initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint]
    ) throws -> Void
    typealias PreBindingCommitObserver = @MainActor () async -> Void

    struct Request {
        enum Mode: Equatable {
            case none
            case existing(selector: String)
            case create
        }

        enum Target: Equatable {
            case newSession
            case existingSession
        }

        static let argumentKeys: Set<String> = [
            "worktree",
            "worktree_id",
            "worktree_create",
            "worktree_repo_root",
            "worktree_branch",
            "worktree_base_ref",
            "worktree_path",
            "worktree_label",
            "worktree_color",
            "allow_external_worktree_path",
            "inherit_worktree"
        ]

        let mode: Mode
        let repoRoot: String?
        let branch: String?
        let baseRef: String?
        let path: URL?
        let label: String?
        let color: String?
        let allowExternalPath: Bool
        let requestedParentInheritance: Bool?

        /// A start can populate a new child from its parent. A restart keeps the existing
        /// execution location unless the caller explicitly requests inheritance.
        func inheritsParentWorktreeBindings(for target: Target) -> Bool {
            !hasExplicitWorktreeArgs && (requestedParentInheritance ?? (target == .newSession))
        }

        var hasExplicitWorktreeArgs: Bool {
            switch mode {
            case .none:
                false
            case .existing, .create:
                true
            }
        }
    }

    private struct RepositoryContext {
        let repo: GitRepoDescriptor
        let visibleRoots: [WorkspaceRootRef]
        let logicalRoot: WorkspaceRootRef
    }

    private struct RepositoryCandidate {
        let repo: GitRepoDescriptor
        let logicalRoot: WorkspaceRootRef
    }

    let operationName: String
    let vcsService: VCSService
    let gitTargetResolver: GitRepoTargetResolver
    private let transitionObserver: TransitionObserver?
    private let preBindingCommitObserver: PreBindingCommitObserver?
    private let startupPhaseEventSink: any WorktreeStartupPhaseEventSink

    init(
        operationName: String,
        vcsService: VCSService,
        gitTargetResolver: GitRepoTargetResolver,
        transitionObserver: TransitionObserver? = nil,
        preBindingCommitObserver: PreBindingCommitObserver? = nil,
        startupPhaseEventSink: any WorktreeStartupPhaseEventSink
    ) {
        self.operationName = operationName
        self.vcsService = vcsService
        self.gitTargetResolver = gitTargetResolver
        self.transitionObserver = transitionObserver
        self.preBindingCommitObserver = preBindingCommitObserver
        self.startupPhaseEventSink = startupPhaseEventSink
    }

    func containsArguments(_ args: [String: Value]) -> Bool {
        Request.argumentKeys.contains { args[$0] != nil }
    }

    func parseRequest(args: [String: Value]) throws -> Request {
        let worktree = AgentMCPToolHelpers.normalizedString(args["worktree"])
        let worktreeID = AgentMCPToolHelpers.normalizedString(args["worktree_id"])
        let create = AgentMCPToolHelpers.parseBool(args["worktree_create"]) ?? false
        if worktree != nil, worktreeID != nil {
            throw MCPError.invalidParams("worktree and worktree_id are mutually exclusive for \(operationName).")
        }
        if create, worktree != nil || worktreeID != nil {
            throw MCPError.invalidParams("worktree_create is mutually exclusive with worktree and worktree_id for \(operationName).")
        }
        let repoRoot = AgentMCPToolHelpers.normalizedString(args["worktree_repo_root"])
        let branch = AgentMCPToolHelpers.normalizedString(args["worktree_branch"])
        let baseRef = AgentMCPToolHelpers.normalizedString(args["worktree_base_ref"])
        let label = AgentMCPToolHelpers.normalizedString(args["worktree_label"])
        let color = AgentMCPToolHelpers.normalizedString(args["worktree_color"])
        let allowExternalPath = AgentMCPToolHelpers.parseBool(args["allow_external_worktree_path"]) ?? false
        let requestedParentInheritance = try parseOptionalBool(
            args["inherit_worktree"],
            name: "inherit_worktree"
        )
        if let color, !GlobalSettingsStore.isValidWorktreeColorHex(color) {
            throw MCPError.invalidParams("worktree_color must be a valid #RRGGBB value.")
        }
        let path = try explicitWorktreePath(from: args["worktree_path"])
        let selector: String? = if let worktreeID {
            "@id:\(worktreeID)"
        } else {
            worktree
        }
        let mode: Request.Mode = if create {
            .create
        } else if let selector {
            .existing(selector: selector)
        } else {
            .none
        }
        if !create, path != nil {
            throw MCPError.invalidParams("worktree_path is only valid with worktree_create=true for \(operationName).")
        }
        if !create, branch != nil || baseRef != nil {
            throw MCPError.invalidParams("worktree_branch and worktree_base_ref are only valid with worktree_create=true for \(operationName).")
        }
        if !create, allowExternalPath {
            throw MCPError.invalidParams("allow_external_worktree_path is only valid with worktree_create=true for \(operationName).")
        }
        if case .none = mode,
           repoRoot != nil || label != nil || color != nil
        {
            throw MCPError.invalidParams("worktree_repo_root, worktree_label, and worktree_color require worktree, worktree_id, or worktree_create=true for \(operationName).")
        }
        return Request(
            mode: mode,
            repoRoot: repoRoot,
            branch: branch,
            baseRef: baseRef,
            path: path,
            label: label,
            color: color,
            allowExternalPath: allowExternalPath,
            requestedParentInheritance: requestedParentInheritance
        )
    }

    /// Resource and authority adapter for the original start target, independent of where it
    /// presents. Repository discovery, creation receipts and binding ordering stay here.
    struct PreparationTarget {
        let sessionID: UUID
        let files: WorkspaceFileContextStore
        let requireCurrent: @MainActor () async throws -> Void
        let roots: @MainActor () async throws -> (primary: String?, visible: [WorkspaceRootRef])
        let primaryRoot: @MainActor () async throws -> String?
        let bindings: @MainActor () -> [AgentSessionWorktreeBinding]
        let transition: @MainActor ([AgentSessionWorktreeBinding], WorktreeStartupContext?, [String: WorkspaceRootMaterializationHint]) async throws -> Void
        let materialize: @MainActor ([AgentSessionWorktreeBinding]) async -> Bool
    }

    func prepare(
        request: Request,
        target: AgentModeViewModel.MCPSessionTarget,
        targetWindow: WindowState,
        expectedWorkspaceID: UUID,
        startupContext: WorktreeStartupContext? = nil
    ) async throws {
        guard let targetSessionID = target.sessionID else {
            throw MCPError.internalError("\(operationName) target did not resolve a session ID for worktree binding.")
        }
        let agentModeVM = targetWindow.agentModeViewModel
        let files = targetWindow.promptManager.workspaceFileContextStore
        let authority = PreparationTarget(
            sessionID: targetSessionID, files: files,
            requireCurrent: { try agentModeVM.requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: expectedWorkspaceID) },
            roots: {
                guard let workspace = targetWindow.workspaceManager.workspace(withID: expectedWorkspaceID) else {
                    throw MCPError.invalidParams("The captured workspace is no longer available for \(operationName) worktree binding.")
                }
                return await (workspace.repoPaths.first, files.rootRefs(scope: .visibleWorkspace))
            },
            primaryRoot: { targetWindow.workspaceManager.workspace(withID: expectedWorkspaceID)?.repoPaths.first },
            bindings: { agentModeVM.worktreeBindings(forAgentSessionID: targetSessionID, tabID: target.tabID) },
            transition: { bindings, context, hints in
                _ = try await agentModeVM.transitionWorktreeBindings(
                    bindings, forSessionID: targetSessionID, intent: .initialSend,
                    creationHandle: target.creationHandle, startupContext: context,
                    initializationHintsByBindingID: hints
                )
            },
            materialize: { bindings in
                guard let projection = await targetWindow.mcpServer.materializeWorkspaceBindingProjection(
                    sessionID: targetSessionID, bindings: bindings
                ) else { return false }
                return !projection.isEmpty && projection.isFullyMaterialized
            }
        )
        try await prepare(request: request, authority: authority, startupContext: startupContext)
    }

    func prepare(request: Request, authority: PreparationTarget, startupContext: WorktreeStartupContext? = nil) async throws {
        let timing = MCPToolCallTiming.current
        timing?.begin(.agentRunStartWorktree)
        defer { timing?.end(.agentRunStartWorktree) }
        let targetSessionID = authority.sessionID
        try await authority.requireCurrent()
        if let startupContext {
            guard startupContext.agentSessionID == targetSessionID else {
                throw MCPError.internalError("\(operationName) startup context does not belong to the target Agent session.")
            }
            startupPhaseEventSink.record(WorktreeStartupPhaseEvent(
                phase: .worktreePreparationStarted,
                context: startupContext
            ))
        }
        try Task.checkCancellation()
        if request.hasExplicitWorktreeArgs {
            #if DEBUG
                var receiptCoordinatorDecision = startupContext.map { _ in
                    WorktreeStartupInstrumentation.ReceiptCoordinatorDecision()
                }
                var createdReceiptAttemptCorrelationID: UUID?
            #endif
            do {
                let context = try await resolveRepositoryContext(request: request, authority: authority)
                try await validateRuntimeRoot(context.logicalRoot, primaryRoot: authority.primaryRoot())
                let worktree: GitWorktreeDescriptor
                let initializationReceipt: GitWorktreeCreationReceipt?
                let initializationFallbackReason: WorkspaceRootSeedFallbackReason?
                let expectedOwnerBindingGeneration = await authority.files.nextSessionWorktreeOwnershipGeneration(ownerID: targetSessionID)
                try await authority.requireCurrent()
                switch request.mode {
                case .none:
                    throw MCPError.internalError("\(operationName) worktree preparation reached an unexpected empty worktree mode.")
                case let .existing(selector):
                    do {
                        // Repository selection is the authority boundary for the resulting logical-root binding.
                        // Searching sibling workspace repositories could bind a foreign worktree under that root.
                        worktree = try await gitTargetResolver.resolveWorktree(
                            selector: selector,
                            repo: context.repo,
                            allRepos: [context.repo],
                            authorizedRoots: context.visibleRoots
                        )
                        initializationReceipt = nil
                        initializationFallbackReason = nil
                        try await authority.requireCurrent()
                    } catch let error as GitRepoTargetResolverError {
                        throw MCPError.invalidParams(error.message)
                    }
                case .create:
                    let result = try await createWorktree(
                        request: request,
                        context: context,
                        sessionID: targetSessionID,
                        expectedOwnerBindingGeneration: expectedOwnerBindingGeneration,
                        startupContext: startupContext
                    )
                    worktree = result.descriptor
                    initializationReceipt = result.initializationReceipt
                    initializationFallbackReason = result.initializationFallbackReason
                    try await requirePreBindingCommitAuthority(
                        authority: authority, createdWorktree: result.descriptor, repository: context.repo
                    )
                    #if DEBUG
                        if let startupContext {
                            var decision = WorktreeStartupInstrumentation.ReceiptCoordinatorDecision()
                            decision.createResultReceiptCount = result.initializationReceipt == nil ? 0 : 1
                            decision.creationFallbackObserved = result.initializationFallbackReason
                            receiptCoordinatorDecision = decision
                            createdReceiptAttemptCorrelationID = startupContext.correlationID
                        }
                    #endif
                }
                try Task.checkCancellation()
                await preBindingCommitObserver?()
                try await requirePreBindingCommitAuthority(
                    authority: authority, createdWorktree: request.mode == .create ? worktree : nil,
                    repository: context.repo
                )
                let identity = try persistVisualIdentity(for: worktree, request: request)
                let rootPrefix = try repositoryRelativeRootPrefix(
                    logicalRoot: context.logicalRoot,
                    repositoryRoot: context.repo.rootURL
                )
                let binding = makeBinding(
                    worktree: worktree,
                    logicalRoot: context.logicalRoot,
                    repositoryRelativeRootPrefix: rootPrefix,
                    visualIdentity: identity,
                    replacing: authority.bindings().first {
                        standardizedPath($0.logicalRootPath) == standardizedPath(context.logicalRoot.standardizedFullPath)
                    }
                )
                #if DEBUG
                    if WorktreeStartupBenchmarkDiagnostics.currentPendingStart != nil {
                        guard let correlationID = startupContext?.correlationID else {
                            throw DebugWorktreeStartupBenchmarkError.invalidRecovery
                        }
                        let diagnostics = WorktreeStartupBenchmarkDiagnostics.shared
                        try diagnostics.recordRecoverableStartBinding(
                            correlationID: correlationID,
                            bindingID: binding.id,
                            physicalRootPath: binding.worktreeRootPath
                        )
                        try diagnostics.requireRecoverableStartNotAborted(correlationID: correlationID)
                    }
                #endif
                var desiredBindings = authority.bindings()
                    .filter { standardizedPath($0.logicalRootPath) != standardizedPath(context.logicalRoot.standardizedFullPath) }
                desiredBindings.append(binding)
                let initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint] = if let initializationReceipt,
                                                                                                    let startupContext
                {
                    [
                        binding.id: WorkspaceRootMaterializationHint(
                            bindingID: binding.id,
                            standardizedTargetPath: binding.worktreeRootPath,
                            creationReceipt: initializationReceipt,
                            correlationID: startupContext.correlationID
                        )
                    ]
                } else {
                    [:]
                }
                #if DEBUG
                    if let startupContext, var decision = receiptCoordinatorDecision {
                        decision.hintCount = initializationHintsByBindingID.count
                        decision.bindingCount = desiredBindings.count
                        if initializationHintsByBindingID[binding.id] != nil {
                            decision.hintKeyedByCreatedBinding = .match
                        } else if initializationReceipt != nil {
                            decision.hintKeyedByCreatedBinding = .mismatch
                        }
                        decision.creationFallbackObserved = initializationFallbackReason
                        receiptCoordinatorDecision = decision
                        WorktreeStartupInstrumentation.recordReceiptCoordinatorDecision(
                            correlationID: startupContext.correlationID,
                            decision: decision
                        )
                    }
                #endif
                try transitionObserver?(
                    targetSessionID,
                    desiredBindings,
                    startupContext,
                    initializationHintsByBindingID
                )
                #if DEBUG
                    if WorktreeStartupBenchmarkDiagnostics.currentPendingStart != nil,
                       let correlationID = startupContext?.correlationID
                    {
                        try WorktreeStartupBenchmarkDiagnostics.shared.requireRecoverableStartNotAborted(
                            correlationID: correlationID
                        )
                    }
                    let metricTag = startupContext.flatMap {
                        WorktreeStartupInstrumentation.benchmarkMetricTag(correlationID: $0.correlationID)
                    }
                    try await WorktreeStartupInstrumentation.currentBenchmarkMetricTagTaskLocal.withValue(metricTag) {
                        try await authority.transition(desiredBindings, startupContext, initializationHintsByBindingID)
                    }
                #else
                    try await authority.transition(desiredBindings, startupContext, initializationHintsByBindingID)
                #endif
                #if DEBUG
                    if WorktreeStartupBenchmarkDiagnostics.currentPendingStart != nil,
                       let correlationID = startupContext?.correlationID
                    {
                        try WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                            correlationID: correlationID,
                            phase: .ownershipCommitted
                        )
                        try WorktreeStartupBenchmarkDiagnostics.shared.requireRecoverableStartNotAborted(
                            correlationID: correlationID
                        )
                    }
                #endif
            } catch {
                #if DEBUG
                    if let correlationID = createdReceiptAttemptCorrelationID,
                       let receiptCoordinatorDecision
                    {
                        WorktreeStartupInstrumentation.recordReceiptCoordinatorDecision(
                            correlationID: correlationID,
                            decision: receiptCoordinatorDecision,
                            terminal: true
                        )
                    }
                #endif
                throw preparationError(error)
            }
        }

        try Task.checkCancellation()
        try await authority.requireCurrent()
        let bindings = authority.bindings()
        if !bindings.isEmpty {
            try await materializeRoots(bindings: bindings, authority: authority)
            try Task.checkCancellation()
            try await authority.requireCurrent()
        }
    }

    private func requirePreBindingCommitAuthority(
        authority: PreparationTarget, createdWorktree: GitWorktreeDescriptor?, repository: GitRepoDescriptor
    ) async throws {
        do {
            try await authority.requireCurrent()
        } catch {
            if let createdWorktree {
                try await removeUncommittedWorktree(createdWorktree, repository: repository)
            }
            throw error
        }
    }

    private func removeUncommittedWorktree(
        _ worktree: GitWorktreeDescriptor,
        repository: GitRepoDescriptor
    ) async throws {
        let runner = CLIProcessRunner(config: CLIProcessConfiguration(
            command: "git",
            processPurpose: .tool,
            workingDirectory: repository.rootPath,
            enableDebugLogging: false
        ))
        let result: CLIProcessRunner.Result
        do {
            result = try await runner.run(
                args: ["worktree", "remove", "--force", "--", worktree.path],
                stdin: nil,
                outputMode: .none,
                timeout: 30
            )
        } catch {
            await vcsService.invalidateCache(for: URL(fileURLWithPath: worktree.path))
            throw error
        }
        // The removal bypasses VCSService; drop the removed path's caches and all shared listings.
        await vcsService.invalidateCache(for: URL(fileURLWithPath: worktree.path))
        guard result.status == 0 else {
            let stderr = String(data: result.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = stderr ?? "git worktree remove failed"
            throw MCPError.internalError(
                "Workspace admission changed before \(operationName) could bind its new worktree, and the uncommitted worktree could not be removed: \(detail)"
            )
        }
    }

    func providerStartError(
        _ error: Error,
        targetSessionID: UUID?,
        agentModeVM: AgentModeViewModel
    ) -> Error {
        if error is CancellationError { return error }
        guard let targetSessionID else { return error }
        let bindings = agentModeVM.worktreeBindings(forAgentSessionID: targetSessionID)
        guard let binding = bindings.first else { return error }
        let label = binding.visualLabel ?? binding.worktreeName ?? binding.branch ?? binding.worktreeID
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return MCPError.invalidParams(
            "Agent provider start failed after binding worktree '\(label)' at \(binding.worktreeRootPath). The worktree was not removed; use manage_worktree list to inspect or recover it. Error: \(message)"
        )
    }

    private func parseOptionalBool(_ value: Value?, name: String) throws -> Bool? {
        guard let value else { return nil }
        switch value {
        case .null:
            return nil
        default:
            if let parsed = AgentMCPToolHelpers.parseBool(value) {
                return parsed
            }
            throw MCPError.invalidParams("\(name) must be a boolean.")
        }
    }

    private func materializeRoots(
        bindings: [AgentSessionWorktreeBinding], authority: PreparationTarget
    ) async throws {
        try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
        let store = authority.files
        let physicalRootPaths = Set(bindings.map {
            standardizedPath($0.worktreeRootPath)
        })
        let bindingFingerprint = AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings)
        let alreadyInstalled = await store.installedSessionWorktreeRoots(
            ownerID: authority.sessionID,
            bindingFingerprint: bindingFingerprint,
            physicalRootPaths: physicalRootPaths
        )
        if alreadyInstalled != nil {
            return
        }

        guard await authority.materialize(bindings) else {
            throw MCPError.invalidParams("Failed to materialize the bound worktree root for \(operationName).")
        }
    }

    private func resolveRepositoryContext(
        request: Request, authority: PreparationTarget
    ) async throws -> RepositoryContext {
        let (primaryRoot, visibleRoots) = try await authority.roots()
        try await authority.requireCurrent()
        let discoveryRoots = Self.repositoryDiscoveryRoots(primaryRoot: primaryRoot, visibleRoots: visibleRoots)
        var candidates: [RepositoryCandidate] = []
        var seen = Set<String>()
        for root in discoveryRoots {
            if let resolved = await vcsService.resolveRepo(from: URL(fileURLWithPath: root.standardizedFullPath)) {
                let descriptor = GitRepoDescriptor(rootURL: resolved.rootURL)
                if seen.insert(descriptor.rootPath.lowercased()).inserted {
                    candidates.append(RepositoryCandidate(repo: descriptor, logicalRoot: root))
                }
            }
        }
        guard let defaultCandidate = candidates.first else {
            throw MCPError.invalidParams("No Git repository found in loaded roots for \(operationName) worktree binding.")
        }
        let repos = candidates.map(\.repo)
        let repo: GitRepoDescriptor
        var explicitLogicalRoot: WorkspaceRootRef?
        if let rawRepoRoot = request.repoRoot {
            if !rawRepoRoot.hasPrefix("@") {
                explicitLogicalRoot = explicitLogicalRootRef(for: rawRepoRoot, visibleRoots: visibleRoots)
            }
            do {
                repo = try await gitTargetResolver.resolveRepoRootToken(
                    rawRepoRoot,
                    allRepos: repos,
                    visibleRoots: visibleRoots,
                    defaultRepo: defaultCandidate.repo
                )
            } catch let error as GitRepoTargetResolverError {
                throw MCPError.invalidParams(error.message)
            }
        } else {
            repo = defaultCandidate.repo
            explicitLogicalRoot = defaultCandidate.logicalRoot
        }
        let logicalRoot = try await logicalRoot(
            for: repo,
            explicitLogicalRoot: explicitLogicalRoot,
            visibleRoots: discoveryRoots
        )
        return RepositoryContext(
            repo: repo,
            visibleRoots: visibleRoots,
            logicalRoot: logicalRoot
        )
    }

    private func validateRuntimeRoot(
        _ logicalRoot: WorkspaceRootRef, primaryRoot: String?
    ) throws {
        guard let primaryRoot else {
            return
        }
        let primary = standardizedPath((primaryRoot as NSString).expandingTildeInPath)
        guard standardizedPath(logicalRoot.standardizedFullPath) == primary else {
            throw MCPError.invalidParams(
                "\(operationName) worktree binding currently supports the primary workspace root only. Requested root '\(logicalRoot.name)' at \(logicalRoot.standardizedFullPath), but the provider runtime cwd resolves from primary root \(primary)."
            )
        }
    }

    private func createWorktree(
        request: Request,
        context: RepositoryContext,
        sessionID: UUID,
        expectedOwnerBindingGeneration: UInt64,
        startupContext: WorktreeStartupContext?
    ) async throws -> WorkspaceGitWorktreeCreateResult {
        let existingWorktrees = try await vcsService.listGitWorktrees(at: context.repo.rootURL)
        let mainRootPath = existingWorktrees.first(where: \.isMain)?.path ?? context.repo.rootPath
        let plan = try GitWorktreeDefaultPathPlanner.plan(
            GitWorktreeDefaultPathPlanner.Request(
                mainWorktreeRoot: URL(fileURLWithPath: mainRootPath),
                existingWorktreeRoots: existingWorktrees.map { URL(fileURLWithPath: $0.path) },
                explicitPath: request.path,
                branch: request.branch,
                baseRef: request.baseRef,
                detach: false,
                force: false,
                allowExternalPath: request.allowExternalPath,
                purpose: .agentStart(sessionID: sessionID.uuidString)
            )
        )
        #if DEBUG
            var benchmarkMetricTag: WorktreeStartupInstrumentation.BenchmarkMetricTag?
            if let pending = WorktreeStartupBenchmarkDiagnostics.currentPendingStart {
                guard request.path == nil, !request.allowExternalPath else {
                    throw MCPError.invalidParams("Benchmark worktree starts require the default app-managed destination.")
                }
                guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: context.repo.rootURL) else {
                    throw MCPError.invalidParams("Benchmark repository identity could not be resolved.")
                }
                let preflight = try WorktreeStartupBenchmarkDiagnostics.shared.preflight(token: pending.token)
                let repository = GitWorktreeIdentity.repositoryIdentity(
                    commonGitDir: layout.commonDir,
                    mainWorktreeRoot: URL(fileURLWithPath: mainRootPath)
                )
                let destination = plan.path.standardizedFileURL.path
                let container = plan.appManagedContainer.standardizedFileURL.path
                guard destination.hasPrefix(container + "/") else {
                    throw MCPError.invalidParams("Benchmark worktree destination is not app-managed.")
                }
                let validated = DebugWorktreeStartupBenchmarkValidatedStart(
                    scope: preflight.expectedStart.rootIdentity.scope,
                    logicalRootID: context.logicalRoot.id,
                    standardizedLogicalRootPath: context.logicalRoot.standardizedFullPath,
                    repositoryID: repository.repositoryID,
                    repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: layout),
                    requestedBranch: request.branch,
                    requestedBaseRef: request.baseRef,
                    standardizedDestinationPath: destination,
                    standardizedAppManagedContainerPath: container,
                    destinationID: GitWorktreeIdentity.worktreeID(
                        repositoryID: repository.repositoryID,
                        gitDir: nil,
                        isMain: false,
                        path: plan.path
                    ),
                    agentSessionID: sessionID,
                    startAttemptID: pending.startAttemptID
                )
                let consumption = try WorktreeStartupBenchmarkDiagnostics.shared.consume(
                    token: pending.token,
                    validatedStart: validated
                )
                guard startupContext?.agentSessionID == sessionID,
                      startupContext?.correlationID == consumption.correlationID
                else {
                    throw MCPError.invalidParams("Benchmark start correlation did not match its Agent session.")
                }
                benchmarkMetricTag = consumption.metricTag
            }
        #endif
        let initializationContext: GitWorktreeInitializationContext? = if let startupContext,
                                                                          startupContext.flags.observeDiffSeededWorktreeStartup
        {
            try GitWorktreeInitializationContext(
                agentSessionID: sessionID,
                correlationID: startupContext.correlationID,
                logicalRootPath: context.logicalRoot.standardizedFullPath,
                expectedOwnerBindingGeneration: expectedOwnerBindingGeneration,
                repositoryRelativeRootPrefix: repositoryRelativeRootPrefix(
                    logicalRoot: context.logicalRoot,
                    repositoryRoot: context.repo.rootURL
                ),
                observeReceipt: true
            )
        } else {
            nil
        }
        let result: WorkspaceGitWorktreeCreateResult
        #if DEBUG
            result = try await WorktreeStartupInstrumentation.currentBenchmarkMetricTagTaskLocal.withValue(benchmarkMetricTag) {
                try await vcsService.createGitWorktreeWithResult(
                    request: plan.createRequest,
                    at: context.repo.rootURL,
                    initializationContext: initializationContext
                )
            }
            if WorktreeStartupBenchmarkDiagnostics.currentPendingStart != nil {
                guard let correlationID = startupContext?.correlationID else {
                    throw DebugWorktreeStartupBenchmarkError.invalidRecovery
                }
                let descriptor = result.descriptor
                guard let head = descriptor.head else {
                    throw DebugWorktreeStartupBenchmarkError.invalidRecovery
                }
                let diagnostics = WorktreeStartupBenchmarkDiagnostics.shared
                try diagnostics.recordRecoverableStartWorktree(
                    correlationID: correlationID,
                    worktreeID: descriptor.worktreeID,
                    repositoryID: descriptor.repository.repositoryID,
                    repositoryKey: descriptor.repository.repoKey,
                    branch: descriptor.branch,
                    head: head,
                    physicalPath: descriptor.path
                )
                try diagnostics.requireRecoverableStartNotAborted(correlationID: correlationID)
            }
        #else
            result = try await vcsService.createGitWorktreeWithResult(
                request: plan.createRequest,
                at: context.repo.rootURL,
                initializationContext: initializationContext
            )
        #endif
        return result
    }

    private func repositoryRelativeRootPrefix(
        logicalRoot: WorkspaceRootRef,
        repositoryRoot: URL
    ) throws -> GitRepositoryRelativeRootPrefix {
        let rootPath = StandardizedPath.absolute(logicalRoot.standardizedFullPath)
        let repositoryPath = StandardizedPath.absolute(repositoryRoot.path)
        guard rootPath == repositoryPath || rootPath.hasPrefix(repositoryPath + "/") else {
            throw MCPError.invalidParams("The logical root is outside the selected Git repository.")
        }
        let relative = rootPath == repositoryPath
            ? ""
            : String(rootPath.dropFirst(repositoryPath.count + 1))
        return try GitRepositoryRelativeRootPrefix(relative)
    }

    private func persistVisualIdentity(
        for worktree: GitWorktreeDescriptor,
        request: Request
    ) throws -> WorktreeVisualIdentity {
        let label = request.label ?? fallbackLabel(for: worktree)
        do {
            return try GlobalSettingsStore.shared.ensureWorktreeVisualIdentity(
                repositoryID: worktree.repository.repositoryID,
                worktreeID: worktree.worktreeID,
                label: label,
                colorHex: request.color
            )
        } catch let error as GlobalSettingsStore.WorktreeVisualIdentityError {
            throw MCPError.invalidParams("Invalid worktree visual identity: \(error)")
        }
    }

    private func makeBinding(
        worktree: GitWorktreeDescriptor,
        logicalRoot: WorkspaceRootRef,
        repositoryRelativeRootPrefix: GitRepositoryRelativeRootPrefix,
        visualIdentity: WorktreeVisualIdentity,
        replacing previous: AgentSessionWorktreeBinding?
    ) -> AgentSessionWorktreeBinding {
        let physicalRootPath = repositoryRelativeRootPrefix.value.isEmpty
            ? worktree.path
            : URL(fileURLWithPath: worktree.path, isDirectory: true)
            .appendingPathComponent(repositoryRelativeRootPrefix.value, isDirectory: true)
            .standardizedFileURL.path
        return AgentSessionWorktreeBinding(
            id: previous?.id ?? UUID().uuidString,
            repositoryID: worktree.repository.repositoryID,
            repoKey: worktree.repository.repoKey,
            logicalRootPath: logicalRoot.standardizedFullPath,
            logicalRootName: logicalRoot.name,
            worktreeID: worktree.worktreeID,
            worktreeRootPath: physicalRootPath,
            commonGitDir: worktree.repository.commonGitDir,
            isMainWorktree: worktree.isMain,
            worktreeName: worktree.name,
            branch: worktree.branch,
            head: worktree.head,
            visualLabel: visualIdentity.label,
            visualColorHex: visualIdentity.colorHex,
            boundAt: previous?.worktreeID == worktree.worktreeID ? previous?.boundAt ?? Date() : Date(),
            source: operationName
        )
    }

    private func preparationError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if error is MCPError { return error }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return MCPError.invalidParams("\(operationName) worktree preparation failed: \(message)")
    }

    private func logicalRoot(
        for repo: GitRepoDescriptor,
        explicitLogicalRoot: WorkspaceRootRef?,
        visibleRoots: [WorkspaceRootRef]
    ) async throws -> WorkspaceRootRef {
        if let explicitLogicalRoot {
            return explicitLogicalRoot
        }
        for root in visibleRoots {
            if let resolved = await vcsService.resolveRepo(from: URL(fileURLWithPath: root.standardizedFullPath)),
               GitRepoRootAuthorization.canonicalPath(resolved.rootURL.path) == GitRepoRootAuthorization.canonicalPath(repo.rootPath)
            {
                return root
            }
        }
        if let exact = visibleRoots.first(where: {
            standardizedPath($0.standardizedFullPath) == standardizedPath(repo.rootPath)
        }) {
            return exact
        }
        if let first = visibleRoots.first {
            return first
        }
        throw MCPError.invalidParams("No visible workspace root is available for \(operationName) worktree binding.")
    }

    private func explicitLogicalRootRef(
        for rawRepoRoot: String,
        visibleRoots: [WorkspaceRootRef]
    ) -> WorkspaceRootRef? {
        let canonical = standardizedPath((rawRepoRoot as NSString).expandingTildeInPath)
        let lowered = rawRepoRoot.lowercased()
        return visibleRoots.first { root in
            root.name.lowercased() == lowered
                || standardizedPath(root.standardizedFullPath) == canonical
                || standardizedPath(root.fullPath) == canonical
        }
    }

    /// Provider startup treats the declared workspace root as primary even when file-root load order differs.
    /// Preserve sibling order so only the implicit default changes.
    static func repositoryDiscoveryRoots(
        primaryRoot: String?,
        visibleRoots: [WorkspaceRootRef]
    ) -> [WorkspaceRootRef] {
        guard let primaryRoot else {
            return visibleRoots
        }
        let primaryPath = GitRepoRootAuthorization.canonicalPath(primaryRoot)
        guard let primaryIndex = visibleRoots.firstIndex(where: {
            GitRepoRootAuthorization.canonicalPath($0.standardizedFullPath) == primaryPath
        }) else {
            return visibleRoots
        }
        guard primaryIndex != visibleRoots.startIndex else {
            return visibleRoots
        }
        var ordered = visibleRoots
        let primary = ordered.remove(at: primaryIndex)
        ordered.insert(primary, at: ordered.startIndex)
        return ordered
    }

    private func explicitWorktreePath(from value: Value?) throws -> URL? {
        guard let raw = AgentMCPToolHelpers.normalizedString(value) else { return nil }
        let expanded = (raw as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        guard standardized.hasPrefix("/") else {
            throw MCPError.invalidParams("worktree_path must be absolute or use ~/ for \(operationName).")
        }
        return URL(fileURLWithPath: standardized)
    }

    private func fallbackLabel(for worktree: GitWorktreeDescriptor) -> String? {
        GitWorktreeDisplayLabelHumanizer.seededVisualIdentityLabel(
            sessionName: nil,
            worktreeName: worktree.name,
            branch: worktree.branch,
            isMain: worktree.isMain
        )
    }

    private func standardizedPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
