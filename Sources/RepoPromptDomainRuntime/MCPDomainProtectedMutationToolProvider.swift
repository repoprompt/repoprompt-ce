import Foundation
import MCP

package struct DomainProtectedMutationOperation: Hashable {
    package let toolName: String
    package let action: String
}

package enum DomainProtectedMutationState: String, Equatable {
    case unknown
    case applied
    case notApplied = "not_applied"
    case indeterminateAfterCommit = "indeterminate_after_commit"
}

package struct DomainProtectedMutationSettlement: Equatable {
    package let state: DomainProtectedMutationState
    package let operationID: String

    package init(state: DomainProtectedMutationState, operationID: String) {
        self.state = state
        self.operationID = operationID
    }
}

package enum MCPDomainProtectedMutationSettlementContext {
    @TaskLocal
    package static var observer: (@Sendable (DomainProtectedMutationSettlement) -> Void)?

    package static func report(_ state: DomainProtectedMutationState, operationID: String) {
        observer?(DomainProtectedMutationSettlement(state: state, operationID: operationID))
    }
}

package enum DomainProtectedMutationError: Error, Equatable, LocalizedError, CustomStringConvertible {
    /// The mutation crossed its durable commit boundary but settlement was interrupted.
    /// `underlyingErrorCategory` is a bounded, privacy-safe label derived from the underlying
    /// error (e.g. "cancelled", "policyError", "journalError",
    /// "unknown") and is safe to log and include in diagnostic output. It never contains
    /// user content.
    case partialSuccessAfterCommit(operationID: String, underlyingErrorCategory: String)

    package var settlement: DomainProtectedMutationSettlement {
        switch self {
        case let .partialSuccessAfterCommit(operationID, _):
            DomainProtectedMutationSettlement(
                state: .indeterminateAfterCommit,
                operationID: operationID
            )
        }
    }

    package var description: String {
        switch self {
        case let .partialSuccessAfterCommit(operationID, underlyingErrorCategory):
            "Protected mutation crossed its durable commit boundary but reply settlement was interrupted (\(underlyingErrorCategory)). Inspect state before retrying operation ID \(operationID)."
        }
    }

    package var errorDescription: String? {
        description
    }
}

package struct MCPDomainProtectedMutationToolProvider {
    private let policyStore: DomainMutationPolicyStore
    private let journal: DomainMutationJournal

    package init(
        policyStore: DomainMutationPolicyStore,
        journal: DomainMutationJournal
    ) {
        self.policyStore = policyStore
        self.journal = journal
    }

    package func protectedBinding(
        _ binding: MCPDomainToolBinding
    ) -> MCPDomainToolBinding {
        guard Self.isProtectedFamily(binding.definition.name) else {
            return binding
        }
        let definition = binding.definition
        let policyStore = policyStore
        let journal = journal
        return MCPDomainToolBinding(definition: definition) { arguments in
            guard let operation = Self.operation(
                toolName: definition.name,
                arguments: arguments
            ) else {
                return try await binding(arguments)
            }
            guard let securityContext = MCPDomainInvocationSecurityContext.current else {
                throw DomainMutationPolicyError.principalMissing
            }

            if Self.isDurableMutationFamily(operation.toolName) {
                return try await Self.executeDurableMutation(
                    operation: operation,
                    arguments: arguments,
                    securityContext: securityContext,
                    binding: binding,
                    policyStore: policyStore,
                    journal: journal
                )
            }

            let authorization = try await policyStore.authorize(
                context: securityContext,
                toolName: operation.toolName,
                action: operation.action,
                workspaceID: securityContext.workspaceID,
                canonicalRoots: Self.canonicalRoots(
                    operation: operation,
                    arguments: arguments,
                    securityContext: securityContext
                )
            )
            try Task.checkCancellation()
            try await policyStore.revalidate(authorization)
            return try await binding(arguments)
        }
    }

    package static func fileActionCancellationWarning(operationID: String) -> String {
        "Reply delivery was cancelled after the durable mutation. Inspect the filesystem and use operation ID \(operationID) only to correlate this result; do not blindly replay."
    }

    package static func isProtectedFamily(_ toolName: String) -> Bool {
        [
            "manage_selection", "prompt", "workspace_context", "bind_context", "manage_workspaces",
            "file_actions", "apply_edits", "manage_worktree"
        ].contains(toolName)
    }

    package static func operation(
        toolName: String,
        arguments: [String: Value]
    ) -> DomainProtectedMutationOperation? {
        guard isProtectedFamily(toolName) else { return nil }
        switch toolName {
        case "manage_selection":
            // Dispatch accepts case-insensitive operation names; admission must classify the same request.
            let action = arguments["op"]?.stringValue?.lowercased() ?? "get"
            return ["add", "remove", "set", "clear", "promote", "demote"].contains(action)
                ? .init(toolName: toolName, action: action)
                : nil
        case "prompt":
            return promptContextMutationOperation(
                toolName: toolName,
                arguments: arguments,
                allowedOperations: [.set, .append, .clear, .export, .selectPreset]
            )
        case "workspace_context":
            return promptContextMutationOperation(
                toolName: toolName,
                arguments: arguments,
                allowedOperations: [.export, .selectPreset]
            )
        case "bind_context":
            let action = arguments["op"]?.stringValue ?? "list"
            return action == "bind" ? .init(toolName: toolName, action: action) : nil
        case "manage_workspaces":
            let action = arguments["action"]?.stringValue ?? "list"
            return [
                "switch", "create", "hide", "unhide", "delete", "add_folder", "remove_folder",
                "select_tab", "create_tab", "close_tab"
            ].contains(action) ? .init(toolName: toolName, action: action) : nil
        case "file_actions":
            let action = arguments["action"]?.stringValue?.lowercased() ?? ""
            return action.isEmpty ? nil : .init(toolName: toolName, action: action)
        case "apply_edits":
            let action = if arguments["rewrite"] != nil {
                "rewrite"
            } else if arguments["edits"] != nil {
                "batch"
            } else {
                "replace"
            }
            return .init(toolName: toolName, action: action)
        case "manage_worktree":
            let action = arguments["op"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "list"
            let mutating = ["create", "bind", "select", "unbind", "apply", "continue", "abort"].contains(action)
            let persistsVisuals = ["list", "show"].contains(action)
                && arguments["persist_visuals"]?.boolValue == true
            return mutating || persistsVisuals ? .init(toolName: toolName, action: action) : nil
        default:
            return nil
        }
    }

    private static func promptContextMutationOperation(
        toolName: String,
        arguments: [String: Value],
        allowedOperations: [MCPPromptContextOperation]
    ) -> DomainProtectedMutationOperation? {
        let operation = MCPPromptContextOperation.parse(toolName: toolName, arguments: arguments)
        guard allowedOperations.contains(operation) else { return nil }
        return .init(toolName: toolName, action: operation.rawValue)
    }

    private static func executeDurableMutation(
        operation: DomainProtectedMutationOperation,
        arguments: [String: Value],
        securityContext: DomainToolInvocationSecurityContext,
        binding: MCPDomainToolBinding,
        policyStore: DomainMutationPolicyStore,
        journal: DomainMutationJournal
    ) async throws -> Value {
        let suppliedOperationID = arguments["operation_id"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Public operation_id is correlation-only. Journal ownership is keyed exclusively by
        // the server-created request identity so continue/abort/retry remain recoverable.
        let operationID = suppliedOperationID.flatMap { $0.isEmpty ? nil : $0 }
            ?? securityContext.invocationID.uuidString
        MCPDomainProtectedMutationSettlementContext.report(.unknown, operationID: operationID)

        // Authenticate the operation before invoking the physical backend. Exact root scope is
        // authorized again when that backend has translated and resolved the real target.
        let initialAuthorization: DomainMutationAuthorizationSnapshot
        let fingerprint: String
        do {
            try Task.checkCancellation()
            initialAuthorization = try await policyStore.authorize(
                context: securityContext,
                toolName: operation.toolName,
                action: operation.action,
                workspaceID: securityContext.workspaceID,
                canonicalRoots: Self.canonicalRoots(
                    operation: operation,
                    arguments: arguments,
                    securityContext: securityContext,
                    includeAuthoritativeRoots: false
                )
            )
            try Task.checkCancellation()
            fingerprint = try mutationFingerprint(
                operation: operation,
                arguments: arguments,
                workspaceID: securityContext.workspaceID,
                pathFence: nil
            )
        } catch {
            MCPDomainProtectedMutationSettlementContext.report(.notApplied, operationID: operationID)
            throw error
        }
        let key = "\(operation.toolName).\(operation.action):request:\(securityContext.mutationRequestKey)"
        let begin = try await journal.begin(
            key: key,
            operationID: operationID,
            toolName: operation.toolName,
            action: operation.action,
            fingerprint: fingerprint,
            ownerInvocationID: securityContext.invocationID,
            workspaceID: securityContext.workspaceID,
            workspaceRevision: securityContext.workspaceRevision,
            pathFence: nil
        )
        switch begin {
        case let .replay(result):
            MCPDomainProtectedMutationSettlementContext.report(.applied, operationID: operationID)
            return result
        case let .execute(ticket):
            let commitState = DomainMutationCommitState()
            let backendOwnsCommitFence = Self.backendOwnsCommitFence(operation)
            let admissionState = DomainMutationPhysicalAdmissionState(
                operation: operation,
                securityContext: securityContext,
                initialAuthorization: initialAuthorization,
                requiresPhysicalAdmission: requiresPhysicalAdmission(operation),
                policyStore: policyStore,
                journal: journal,
                ticket: ticket
            )
            let controller = DomainMutationCommitController(
                admitPhysicalTargets: { paths, mappings in
                    try await admissionState.admit(paths: paths, rootMappings: mappings)
                },
                physicalMutationGuard: {
                    if await commitState.hasBegunCommit() {
                        return try await admissionState.physicalMutationGuard()
                    }
                    // A backend that owns its commit fence evaluates admitted targets (and spawns
                    // its final command) before reaching that fence; expose the admitted path
                    // fence for revalidation without beginning the commit.
                    guard backendOwnsCommitFence else { return nil }
                    return try await admissionState.admittedPhysicalMutationGuard()
                },
                physicalMutationCapability: {
                    try await admissionState.physicalMutationCapability()
                },
                willCommit: {
                    try await commitState.beginIfNeeded {
                        try await admissionState.prepareCommit()
                    }
                }
            )
            do {
                var result = try await MCPDomainMutationCommitContext.controllerTaskLocal.withValue(controller) {
                    var backendArguments = arguments
                    if operation.toolName == "file_actions" { backendArguments["operation_id"] = .string(operationID) }
                    return try await binding(backendArguments)
                }
                let didBeginCommit = await commitState.hasBegunCommit()
                if Task.isCancelled, didBeginCommit {
                    if operation.toolName == "file_actions", case var .object(reply) = result,
                       reply["status"] == .string("ok"), reply["mutation_state"] == .string("applied") {
                        let warning = fileActionCancellationWarning(operationID: operationID)
                        let existing = reply["warning"]?.stringValue ?? ""
                        if !existing.contains(warning) {
                            reply["warning"] = .string(existing.isEmpty ? warning : existing + " " + warning)
                        }
                        result = .object(reply)
                    } else {
                        try await finishIndeterminateAfterCommitAndThrow(
                            journal: journal,
                            ticket: ticket,
                            operationID: operationID,
                            underlyingError: CancellationError()
                        )
                    }
                }
                try await detachedFinishApplied(journal: journal, ticket: ticket, result: result)
                MCPDomainProtectedMutationSettlementContext.report(.applied, operationID: operationID)
                return result
            } catch let error as DomainProtectedMutationError {
                throw error
            } catch let refusal as DomainMutationRefusedBeforeEffects {
                do {
                    try await Task.detached(priority: .utility) {
                        try await journal.finishRefusedBeforeEffects(ticket)
                    }.value
                    MCPDomainProtectedMutationSettlementContext.report(.notApplied, operationID: operationID)
                } catch {
                    // No effects occurred, but durable settlement could not be confirmed.
                    MCPDomainProtectedMutationSettlementContext.report(.unknown, operationID: operationID)
                    throw MCPError.internalError(
                        "No backend effects occurred, but durable refusal settlement could not be confirmed. Inspect operation ID \(operationID) before retrying."
                    )
                }
                if let reply = refusal.reply { return try reply() }
                throw refusal.underlying
            } catch {
                let didBeginCommit = await commitState.hasBegunCommit()
                if didBeginCommit {
                    try await finishIndeterminateAfterCommitAndThrow(
                        journal: journal,
                        ticket: ticket,
                        operationID: operationID,
                        underlyingError: error
                    )
                }
                do {
                    try await detachedFinishBeforeCommit(
                        journal: journal,
                        ticket: ticket,
                        cancelled: MCPToolExecutionCancelledError.matches(error)
                    )
                    MCPDomainProtectedMutationSettlementContext.report(.notApplied, operationID: operationID)
                } catch {
                    // Preserve the provider failure while leaving settlement unknown if the authority
                    // could not durably confirm its before-commit terminal state.
                }
                throw error
            }
        }
    }

    private static func isDurableMutationFamily(_ toolName: String) -> Bool {
        ["file_actions", "apply_edits", "manage_worktree", "prompt", "workspace_context"].contains(toolName)
    }

    private static func canonicalRoots(
        operation: DomainProtectedMutationOperation,
        arguments: [String: Value],
        securityContext: DomainToolInvocationSecurityContext,
        includeAuthoritativeRoots: Bool = true
    ) -> Set<String> {
        var roots = includeAuthoritativeRoots ? securityContext.authorizedCanonicalRoots : []
        func insertAbsoluteRoot(_ rawPath: String?) {
            guard let rawPath,
                  let canonical = DomainMutationPathFence.canonicalPath(rawPath)
            else { return }
            roots.insert(canonical)
        }
        if operation.toolName == "manage_workspaces",
           ["add_folder", "create"].contains(operation.action)
        {
            insertAbsoluteRoot(
                arguments["folder_path"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        // Physical worktree operations resolve selectors (including absolute bound-worktree
        // paths) in the backend. Authorize their canonical mapping at physical admission,
        // not the untrusted spelling here. Non-physical operations retain this scope check.
        if operation.toolName == "manage_worktree", !requiresPhysicalAdmission(operation) {
            insertAbsoluteRoot(
                arguments["repo_root"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return roots
    }

    /// Operations whose backend invokes `willCommit` from its own final pre-mutation fence, after
    /// deterministic preconditions, rather than before invoking the backend.
    private static func backendOwnsCommitFence(_ operation: DomainProtectedMutationOperation) -> Bool {
        operation.toolName == "manage_worktree" && operation.action == "create"
    }

    private static func requiresPhysicalAdmission(_ operation: DomainProtectedMutationOperation) -> Bool {
        switch operation.toolName {
        case "file_actions", "apply_edits":
            true
        case "prompt", "workspace_context":
            operation.action == "export"
        case "manage_worktree":
            ["create", "apply", "continue", "abort"].contains(operation.action)
        default:
            false
        }
    }

    private static func mutationFingerprint(
        operation: DomainProtectedMutationOperation,
        arguments: [String: Value],
        workspaceID: UUID?,
        pathFence: DomainMutationPathFenceSnapshot?
    ) throws -> String {
        struct Payload: Encodable {
            let toolName: String
            let action: String
            let arguments: [String: Value]
            let workspaceID: UUID?
            let pathFence: DomainMutationPathFenceSnapshot?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Payload(
            toolName: operation.toolName,
            action: operation.action,
            arguments: arguments,
            workspaceID: workspaceID,
            pathFence: pathFence
        ))
        return DomainContentDigest.sha256(data)
    }

    private static func detachedFinishApplied(
        journal: DomainMutationJournal,
        ticket: DomainMutationJournalTicket,
        result: Value
    ) async throws {
        try await Task.detached(priority: .utility) {
            try await journal.finishApplied(ticket, result: result)
        }.value
    }

    private static func detachedFinishBeforeCommit(
        journal: DomainMutationJournal,
        ticket: DomainMutationJournalTicket,
        cancelled: Bool
    ) async throws {
        try await Task.detached(priority: .utility) {
            try await journal.finishBeforeCommit(ticket, cancelled: cancelled)
        }.value
    }

    private static func detachedFinishIndeterminate(
        journal: DomainMutationJournal,
        ticket: DomainMutationJournalTicket
    ) async throws {
        try await Task.detached(priority: .utility) {
            try await journal.finishIndeterminateAfterCommit(ticket)
        }.value
    }

    /// Returns a bounded, privacy-safe category label for the underlying error.
    /// The label is safe to log; it never contains user content, file paths, or message text.
    private static func errorCategory(for error: Error?) -> String {
        guard let error else { return "cancelled" }
        if MCPToolExecutionCancelledError.matches(error) {
            return "cancelled"
        }
        switch error {
        case is DomainMutationPolicyError:
            return "policyError"
        case is DomainMutationJournalError:
            return "journalError"
        default:
            return "unknown"
        }
    }

    private static func finishIndeterminateAfterCommitAndThrow(
        journal: DomainMutationJournal,
        ticket: DomainMutationJournalTicket,
        operationID: String,
        underlyingError: Error? = nil
    ) async throws -> Never {
        try? await detachedFinishIndeterminate(journal: journal, ticket: ticket)
        MCPDomainProtectedMutationSettlementContext.report(
            .indeterminateAfterCommit,
            operationID: operationID
        )
        throw DomainProtectedMutationError.partialSuccessAfterCommit(
            operationID: operationID,
            underlyingErrorCategory: errorCategory(for: underlyingError)
        )
    }
}

private actor DomainMutationPhysicalAdmissionState {
    private let operation: DomainProtectedMutationOperation
    private let securityContext: DomainToolInvocationSecurityContext
    private let requiresPhysicalAdmission: Bool
    private let policyStore: DomainMutationPolicyStore
    private let journal: DomainMutationJournal
    private let ticket: DomainMutationJournalTicket
    private var authorization: DomainMutationAuthorizationSnapshot
    private var pathFence: DomainMutationPathFenceSnapshot?
    private var physicalCapability: DomainMutationPhysicalCapability?

    init(
        operation: DomainProtectedMutationOperation,
        securityContext: DomainToolInvocationSecurityContext,
        initialAuthorization: DomainMutationAuthorizationSnapshot,
        requiresPhysicalAdmission: Bool,
        policyStore: DomainMutationPolicyStore,
        journal: DomainMutationJournal,
        ticket: DomainMutationJournalTicket
    ) {
        self.operation = operation
        self.securityContext = securityContext
        self.requiresPhysicalAdmission = requiresPhysicalAdmission
        self.policyStore = policyStore
        self.journal = journal
        self.ticket = ticket
        authorization = initialAuthorization
    }

    func admit(
        paths: [String],
        rootMappings suppliedMappings: [DomainMutationPhysicalRootMapping]
    ) async throws {
        try Task.checkCancellation()
        guard !paths.isEmpty else { throw DomainMutationPathFenceError.scopeUnavailable }
        guard supportsPhysicalCapability(operation)
            || Self.supportsPathFenceOnly(operation)
            || !requiresPhysicalAdmission
        else {
            throw DomainMutationPhysicalCapabilityError.unsupportedOperation("\(operation.toolName).\(operation.action)")
        }
        var mappings = suppliedMappings
        if securityContext.principal.kind == .appProxy,
           securityContext.principal.assurance == .verifiedProcess
        {
            for path in paths where !Self.isCovered(path, by: mappings.map(\.physicalRoot)) {
                if let root = Self.nearestExistingAncestor(of: path) {
                    mappings.append(.init(canonicalRoot: root, physicalRoot: root))
                }
            }
        }
        let matchingMappings = mappings.filter { mapping in
            paths.contains { Self.isContained($0, by: mapping.physicalRoot) }
        }
        guard !matchingMappings.isEmpty else {
            throw DomainMutationPathFenceError.pathOutsideAuthorizedRoots(paths[0])
        }
        let canonicalRoots = Set(matchingMappings.map { Self.standardized($0.canonicalRoot) })
        let physicalRoots = Set(matchingMappings.map { Self.standardized($0.physicalRoot) })
        let authorization = try await policyStore.authorize(
            context: securityContext,
            toolName: operation.toolName,
            action: operation.action,
            workspaceID: securityContext.workspaceID,
            canonicalRoots: canonicalRoots
        )
        let fence = try await DomainMutationPathFence.admit(
            requestedPaths: paths.map(Self.standardized),
            authorizedRoots: physicalRoots
        )
        let combinedFence = Self.combinedPathFence(pathFence, fence)
        let capability: DomainMutationPhysicalCapability? = if supportsPhysicalCapability(operation) {
            try DomainMutationPhysicalCapability.open(snapshot: combinedFence)
        } else {
            nil
        }
        try await journal.attachPathFence(combinedFence, to: ticket)
        self.authorization = authorization
        pathFence = combinedFence
        physicalCapability = capability
    }

    func prepareCommit() async throws {
        try Task.checkCancellation()
        if requiresPhysicalAdmission, pathFence == nil {
            throw DomainMutationPathFenceError.scopeUnavailable
        }
        try await policyStore.revalidate(authorization)
        if let pathFence {
            try await DomainMutationPathFence.revalidate(pathFence)
        }
        try await journal.markCommitting(ticket)
    }

    /// The guard for already-admitted targets, or `nil` before any admission.
    func admittedPhysicalMutationGuard() throws -> DomainMutationPhysicalCommitGuard? {
        guard pathFence != nil else { return nil }
        return try physicalMutationGuard()
    }

    func physicalMutationGuard() throws -> DomainMutationPhysicalCommitGuard? {
        guard let pathFence else {
            if requiresPhysicalAdmission {
                throw DomainMutationPathFenceError.scopeUnavailable
            }
            return nil
        }
        guard physicalCapability != nil
            || !requiresPhysicalAdmission
            || Self.supportsPathFenceOnly(operation)
        else {
            throw DomainMutationPhysicalCapabilityError.scopeUnavailable
        }
        return DomainMutationPhysicalCommitGuard(snapshot: pathFence, capability: physicalCapability)
    }

    func physicalMutationCapability() throws -> DomainMutationPhysicalCapability? {
        guard let physicalCapability else {
            if requiresPhysicalAdmission, !Self.supportsPathFenceOnly(operation) {
                throw DomainMutationPhysicalCapabilityError.scopeUnavailable
            }
            return nil
        }
        return physicalCapability
    }

    private static func supportsPathFenceOnly(_ operation: DomainProtectedMutationOperation) -> Bool {
        operation.toolName == "manage_worktree"
    }

    private func supportsPhysicalCapability(_ operation: DomainProtectedMutationOperation) -> Bool {
        switch operation.toolName {
        case "file_actions":
            ["create", "move", "rename"].contains(operation.action) || (operation.action == "delete" && policyStore.identity.mode == .app)
        case "apply_edits":
            true
        case "prompt", "workspace_context":
            operation.action == "export"
        default:
            false
        }
    }

    private static func combinedPathFence(
        _ existing: DomainMutationPathFenceSnapshot?,
        _ incoming: DomainMutationPathFenceSnapshot
    ) -> DomainMutationPathFenceSnapshot {
        guard let existing else { return incoming }
        let roots = Array(Set(existing.authorizedRoots + incoming.authorizedRoots))
            .sorted { $0.originalPath < $1.originalPath }
        let entries = Array(Set(existing.entries + incoming.entries))
            .sorted { $0.requestedPath < $1.requestedPath }
        return DomainMutationPathFenceSnapshot(authorizedRoots: roots, entries: entries)
    }

    private static func nearestExistingAncestor(of path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var cursor = URL(fileURLWithPath: path).standardizedFileURL
        var isDirectory = ObjCBool(false)
        while !FileManager.default.fileExists(atPath: cursor.path, isDirectory: &isDirectory) {
            guard cursor.path != "/" else { return nil }
            cursor.deleteLastPathComponent()
        }
        return isDirectory.boolValue ? cursor.path : cursor.deletingLastPathComponent().path
    }

    private static func isCovered(_ path: String, by roots: [String]) -> Bool {
        roots.contains { isContained(path, by: $0) }
    }

    private static func isContained(_ path: String, by root: String) -> Bool {
        let path = standardized(path)
        let root = standardized(root)
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }
}
