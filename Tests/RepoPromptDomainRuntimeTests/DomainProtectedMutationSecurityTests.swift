import Foundation
import MCP
import os
@testable import RepoPromptDomainRuntime
import XCTest

// Async autoclosure assertions require await inside the argument as well as at the call.
// swiftformat:disable hoistAwait
final class DomainProtectedMutationSecurityTests: XCTestCase {
    func testFinalRuntimeClassifiesAllProtectedMutationActions() {
        XCTAssertNil(operation("manage_selection", ["op": .string("get")]))
        XCTAssertEqual(operation("manage_selection", ["op": .string("set")])?.action, "set")
        XCTAssertNil(operation("prompt", ["op": .string("get")]))
        XCTAssertEqual(operation("prompt", ["op": .string("append")])?.action, "append")
        XCTAssertEqual(operation("prompt", ["op": .string("  ExPoRt  ")])?.action, "export")
        XCTAssertNil(operation("workspace_context", ["op": .string("snapshot")]))
        XCTAssertEqual(operation("workspace_context", ["op": .string("select_preset")])?.action, "select_preset")
        XCTAssertEqual(operation("workspace_context", ["op": .string("  ExPoRt  ")])?.action, "export")
        XCTAssertEqual(operation("bind_context", ["op": .string("bind")])?.action, "bind")
        XCTAssertEqual(operation("manage_workspaces", ["action": .string("create")])?.action, "create")
        XCTAssertEqual(operation("file_actions", ["action": .string("create")])?.action, "create")
        XCTAssertEqual(operation("apply_edits", ["path": .string("file.swift")])?.action, "replace")
        XCTAssertEqual(operation("manage_worktree", ["op": .string("create")])?.action, "create")
    }

    func testPromptContextClassifierPreservesToolDefaultsMalformedAndUnknownOperations() {
        let cases: [(label: String, toolName: String, arguments: [String: Value], expected: MCPPromptContextOperation)] = [
            ("prompt missing", "prompt", [:], .get),
            ("prompt malformed", "prompt", ["op": .bool(true)], .get),
            ("prompt normalized", "prompt", ["op": .string("  SeT  ")], .set),
            ("prompt unknown", "prompt", ["op": .string("  Future_Op  ")], .unknown(rawValue: "future_op")),
            ("workspace missing", "workspace_context", [:], .snapshot),
            ("workspace malformed", "workspace_context", ["op": .bool(true)], .snapshot),
            ("workspace normalized", "workspace_context", ["op": .string("  LIST_PRESETS  ")], .listPresets),
            ("workspace unknown", "workspace_context", ["op": .string("  Future_Op  ")], .unknown(rawValue: "future_op"))
        ]

        for testCase in cases {
            XCTAssertEqual(
                MCPPromptContextOperation.parse(
                    toolName: testCase.toolName,
                    arguments: testCase.arguments
                ),
                testCase.expected,
                testCase.label
            )
        }

        XCTAssertNil(operation("prompt", [:]))
        XCTAssertNil(operation("prompt", ["op": .bool(true)]))
        XCTAssertNil(operation("prompt", ["op": .string("future_op")]))
        XCTAssertNil(operation("workspace_context", [:]))
        XCTAssertNil(operation("workspace_context", ["op": .bool(true)]))
        XCTAssertNil(operation("workspace_context", ["op": .string("future_op")]))
    }

    func testProtectedBindingDefaultsToDenyAndNeverCallsBackendWithoutPrincipal() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "manage_selection", calls: calls)

        do {
            _ = try await binding(["op": .string("set")])
            XCTFail("Expected missing-principal denial")
        } catch let error as DomainMutationPolicyError {
            XCTAssertEqual(error, .principalMissing)
        }
        let deniedCallCount = await calls.value
        XCTAssertEqual(deniedCallCount, 0)

        let readResult = try await binding(["op": .string("get")])
        XCTAssertEqual(readResult.stringValue, "ok")
        let readCallCount = await calls.value
        XCTAssertEqual(readCallCount, 1)
    }

    func testVerifiedAppProxyPreservesCompatibilityWhileUnverifiedPrincipalIsDenied() async throws {
        let fixture = try RuntimeFixture(mode: .app)
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "prompt", calls: calls)

        let unverified = fixture.context(
            kind: .appProxy,
            assurance: .displayNameOnly,
            ephemeralGrantedToolNames: []
        )
        do {
            _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(unverified) {
                try await binding(["op": .string("set")])
            }
            XCTFail("Expected unverified-principal denial")
        } catch let error as DomainMutationPolicyError {
            XCTAssertEqual(error, .principalUnverified)
        }

        let verified = fixture.context(
            kind: .appProxy,
            assurance: .verifiedProcess,
            ephemeralGrantedToolNames: []
        )
        let result = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(verified) {
            try await binding(["op": .string("set")])
        }
        XCTAssertEqual(result.stringValue, "ok")
        let appCallCount = await calls.value
        XCTAssertEqual(appCallCount, 1)
    }

    func testAppProxyWhoseExecutableWasDeletedIsDeniedWithReconnectRemedy() async throws {
        let fixture = try RuntimeFixture(mode: .app)
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "prompt", calls: calls)
        // An app update deleted the bundle this still-running helper was launched from.
        let replacedHelper = fixture.context(
            kind: .appProxy,
            assurance: .displayNameOnly,
            observedProcessID: 4242,
            verificationFailure: .executableMissing,
            ephemeralGrantedToolNames: []
        )
        do {
            _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(replacedHelper) {
                try await binding(["op": .string("set")])
            }
            XCTFail("Expected replaced-helper denial")
        } catch let error as DomainMutationPolicyError {
            XCTAssertEqual(error, .peerExecutableMissing(processID: 4242))
            // MCP tool failures reach the client as the interpolated error.
            let rendered = "\(error)"
            XCTAssertTrue(rendered.contains("pid 4242"), rendered)
            XCTAssertTrue(rendered.contains("Reconnect the MCP server"), rendered)
        }
        let callCount = await calls.value
        XCTAssertEqual(callCount, 0)
    }

    func testRunScopedGrantIsRevalidatedBeforeBackendExecution() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "bind_context", calls: calls)
        let denied = fixture.context(
            kind: .runScoped,
            assurance: .verifiedProcess,
            ephemeralGrantedToolNames: []
        )
        do {
            _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(denied) {
                try await binding(["op": .string("bind")])
            }
            XCTFail("Expected missing-grant denial")
        } catch let error as DomainMutationPolicyError {
            XCTAssertEqual(error, .grantMissing)
        }

        let allowed = fixture.context(
            kind: .runScoped,
            assurance: .verifiedProcess,
            ephemeralGrantedToolNames: ["bind_context"]
        )
        _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(allowed) {
            try await binding(["op": .string("bind")])
        }
        let runCallCount = await calls.value
        XCTAssertEqual(runCallCount, 1)
    }

    func testWorktreePhysicalAdmissionAuthorizesResolvedCanonicalScopeNotRawSelector() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-worktree-scope-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let canonicalRoot = container.appendingPathComponent("canonical", isDirectory: true)
        let physicalRoot = container.appendingPathComponent("bound-worktree", isDirectory: true)
        let foreignRoot = container.appendingPathComponent("foreign", isDirectory: true)
        for root in [canonicalRoot, physicalRoot, foreignRoot] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        // The raw repo_root is outside the workspace. Only the backend's resolved mapping
        // can establish that it belongs to the canonical repository authorized for this run.
        for action in ["create", "apply", "continue", "abort"] {
            for scenario in ["mapped", "foreign", "no-grant", "no-admission"] {
                let fixture = try RuntimeFixture(
                    mode: .app,
                    storage: container.appendingPathComponent("policy-\(action)-\(scenario)", isDirectory: true)
                )
                let calls = CallCounter()
                let binding = MCPDomainToolBinding(
                    definition: MCPDomainToolDefinition(
                        name: "manage_worktree",
                        description: "fixture",
                        inputSchema: .object(["type": .string("object")]),
                        annotations: .init(readOnlyHint: false, destructiveHint: true)
                    ),
                    operation: { _ in
                        if scenario != "no-admission" {
                            try await MCPDomainMutationCommitContext.admitPhysicalTargets(
                                [physicalRoot.path],
                                rootMappings: [.init(
                                    canonicalRoot: scenario == "foreign" ? foreignRoot.path : canonicalRoot.path,
                                    physicalRoot: physicalRoot.path
                                )]
                            )
                        }
                        try await MCPDomainMutationCommitContext.willCommit()
                        await calls.increment()
                        return .string("applied")
                    }
                )
                let protectedBinding = fixture.runtime.protectedMutationProvider.protectedBinding(binding)
                let context = fixture.context(
                    kind: .runScoped,
                    assurance: .verifiedProcess,
                    authorizedCanonicalRoots: [canonicalRoot.path],
                    ephemeralGrantedToolNames: scenario == "no-grant" ? [] : ["manage_worktree"]
                )
                do {
                    _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                        try await protectedBinding(["op": .string(action), "repo_root": .string(physicalRoot.path)])
                    }
                    XCTAssertEqual(scenario, "mapped", action)
                } catch {
                    if scenario == "no-admission" {
                        XCTAssertEqual(error as? DomainMutationPathFenceError, .scopeUnavailable, action)
                    } else {
                        XCTAssertNotEqual(scenario, "mapped", action)
                        XCTAssertEqual(error as? DomainMutationPolicyError, .grantMissing, "\(action): \(scenario)")
                    }
                }
                let callCount = await calls.value
                XCTAssertEqual(callCount, scenario == "mapped" ? 1 : 0, "\(action): \(scenario)")
            }
        }
    }

    func testOnlyBackendFencedWorktreeCreateSeesAdmittedGuardBeforeCommit() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-worktree-guard-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let canonicalRoot = container.appendingPathComponent("canonical", isDirectory: true)
        let physicalRoot = container.appendingPathComponent("bound-worktree", isDirectory: true)
        for root in [canonicalRoot, physicalRoot] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        // Creation commits at its backend's final fence, but must evaluate admitted targets (clone
        // eligibility, the spawn of `git worktree add`) under their path fence before that point.
        for action in ["create", "apply"] {
            let fixture = try RuntimeFixture(
                mode: .app,
                storage: container.appendingPathComponent("policy-\(action)", isDirectory: true)
            )
            let observations = GuardObservations()
            let binding = Self.worktreeBinding { _ in
                let beforeAdmission = try await MCPDomainMutationCommitContext.physicalMutationGuard()
                await observations.record("beforeAdmission", beforeAdmission != nil)
                try await MCPDomainMutationCommitContext.admitPhysicalTargets(
                    [physicalRoot.path],
                    rootMappings: [.init(canonicalRoot: canonicalRoot.path, physicalRoot: physicalRoot.path)]
                )
                let admitted = try await MCPDomainMutationCommitContext.physicalMutationGuard()
                await observations.record("admittedBeforeCommit", admitted != nil)
                try await MCPDomainMutationCommitContext.willCommit()
                let committed = try await MCPDomainMutationCommitContext.physicalMutationGuard()
                await observations.record("afterCommit", committed != nil)
                return .string("applied")
            }
            let protectedBinding = fixture.runtime.protectedMutationProvider.protectedBinding(binding)
            let context = fixture.context(
                kind: .runScoped,
                assurance: .verifiedProcess,
                authorizedCanonicalRoots: [canonicalRoot.path],
                ephemeralGrantedToolNames: ["manage_worktree"]
            )
            _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                try await protectedBinding(["op": .string(action)])
            }
            let seen = await observations.values
            XCTAssertEqual(
                seen,
                ["beforeAdmission": false, "admittedBeforeCommit": action == "create", "afterCommit": true],
                action
            )
        }
    }

    func testRefusalReceiptFailurePreservesUnknownSettlementAndReportsOperationID() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-refusal-receipt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let canonicalRoot = container.appendingPathComponent("canonical", isDirectory: true)
        let physicalRoot = container.appendingPathComponent("bound-worktree", isDirectory: true)
        for root in [canonicalRoot, physicalRoot] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let storage = container.appendingPathComponent("runtime", isDirectory: true)
        let fixture = try RuntimeFixture(mode: .app, storage: storage)
        let journalURL = storage
            .appendingPathComponent(DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: "m4-test"))
            .appendingPathComponent("settings/protected-mutation-journal.json")
        let committedJournalURL = journalURL.appendingPathExtension("committing")
        let binding = Self.worktreeBinding { _ in
            try await MCPDomainMutationCommitContext.admitPhysicalTargets(
                [physicalRoot.path],
                rootMappings: [.init(canonicalRoot: canonicalRoot.path, physicalRoot: physicalRoot.path)]
            )
            try await MCPDomainMutationCommitContext.willCommit()
            // Preserve the actual committing receipt, then make durable settlement fail via
            // real filesystem I/O rather than pretending the refusal was durably recorded.
            try FileManager.default.moveItem(at: journalURL, to: committedJournalURL)
            try FileManager.default.createDirectory(at: journalURL, withIntermediateDirectories: false)
            throw DomainMutationRefusedBeforeEffects(BackendRefusal())
        }
        let protectedBinding = fixture.runtime.protectedMutationProvider.protectedBinding(binding)
        let context = fixture.context(
            kind: .runScoped, assurance: .verifiedProcess,
            authorizedCanonicalRoots: [canonicalRoot.path], ephemeralGrantedToolNames: ["manage_worktree"]
        )
        let operationID = "refused-receipt-write-failure"
        let settlementState = OSAllocatedUnfairLock<DomainProtectedMutationState?>(initialState: nil)
        do {
            _ = try await MCPDomainProtectedMutationSettlementContext.$observer.withValue({ settlement in
                settlementState.withLock { $0 = settlement.state }
            }) {
                try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                    try await protectedBinding([
                        "op": .string("create"), "branch": .string("taken"), "operation_id": .string(operationID)
                    ])
                }
            }
            XCTFail("An unconfirmed refusal receipt must not report completion")
        } catch let error as MCPError {
            guard case let .internalError(rawMessage) = error else {
                return XCTFail("Expected a receipt settlement error, got \(error)")
            }
            let message = try XCTUnwrap(rawMessage)
            XCTAssertTrue(message.contains("No backend effects occurred"), message)
            XCTAssertTrue(message.contains("durable refusal settlement could not be confirmed"), message)
            XCTAssertTrue(message.contains(operationID), message)
            XCTAssertFalse(message.contains(container.path), message)
        }
        XCTAssertEqual(settlementState.withLock { $0 }, .unknown)
        let data = try Data(contentsOf: committedJournalURL)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(document["records"] as? [String: [String: Any]])
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.values.first?["status"] as? String, "committing")
    }

    func testBackendFencedWorktreeCreateSettlesPreFenceRefusalAsNotApplied() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-worktree-refusal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let canonicalRoot = container.appendingPathComponent("canonical", isDirectory: true)
        let physicalRoot = container.appendingPathComponent("bound-worktree", isDirectory: true)
        for root in [canonicalRoot, physicalRoot] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        // A deterministic backend refusal before the fence is the backend's own error and not
        // applied; the same refusal after the fence remains indeterminate.
        for (refuseAfterFence, provenNoEffects) in [(false, false), (true, false), (true, true)] {
            let fixture = try RuntimeFixture(
                mode: .app,
                storage: container.appendingPathComponent("policy-\(refuseAfterFence)-\(provenNoEffects)", isDirectory: true)
            )
            let binding = Self.worktreeBinding { _ in
                try await MCPDomainMutationCommitContext.admitPhysicalTargets(
                    [physicalRoot.path],
                    rootMappings: [.init(canonicalRoot: canonicalRoot.path, physicalRoot: physicalRoot.path)]
                )
                if refuseAfterFence {
                    try await MCPDomainMutationCommitContext.willCommit()
                }
                if provenNoEffects { throw DomainMutationRefusedBeforeEffects(BackendRefusal()) }
                throw BackendRefusal()
            }
            let protectedBinding = fixture.runtime.protectedMutationProvider.protectedBinding(binding)
            let context = fixture.context(
                kind: .runScoped,
                assurance: .verifiedProcess,
                authorizedCanonicalRoots: [canonicalRoot.path],
                ephemeralGrantedToolNames: ["manage_worktree"]
            )
            let settlementState = OSAllocatedUnfairLock<DomainProtectedMutationState?>(initialState: nil)
            await XCTAssertThrowsErrorAsync(
                try await MCPDomainProtectedMutationSettlementContext.$observer.withValue({ settlement in
                    settlementState.withLock { $0 = settlement.state }
                }) {
                    try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                        try await protectedBinding(["op": .string("create"), "branch": .string("taken")])
                    }
                }
            ) { error in
                if refuseAfterFence, !provenNoEffects {
                    guard case .partialSuccessAfterCommit = error as? DomainProtectedMutationError else {
                        return XCTFail("Expected partialSuccessAfterCommit, got \(error)")
                    }
                } else {
                    XCTAssertEqual(error as? BackendRefusal, BackendRefusal())
                }
            }
            XCTAssertEqual(
                settlementState.withLock { $0 },
                refuseAfterFence && !provenNoEffects ? .indeterminateAfterCommit : .notApplied
            )
            let journal = try await fixture.runtime.mutationJournal.snapshot()
            XCTAssertEqual(
                journal.recordSnapshots.map(\.status),
                [refuseAfterFence && !provenNoEffects ? .indeterminateAfterCommit : .failedBeforeCommit]
            )
        }
    }

    func testUnsupportedProtectedPhysicalMutationFinishesBeforeCommitWithoutCreatingParent() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let fileManager = FileManager.default
        let container = fileManager.temporaryDirectory
            .appendingPathComponent("m4-physical-denial-" + UUID().uuidString, isDirectory: true)
        let root = container.appendingPathComponent("authorized-root", isDirectory: true)
        let materializationRoot = root.appendingPathComponent("new", isDirectory: true)
        let parent = materializationRoot.appendingPathComponent("parent", isDirectory: true)
        let target = parent.appendingPathComponent("file.txt")
        defer { try? fileManager.removeItem(at: container) }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)

        let calls = CallCounter()
        let binding = MCPDomainToolBinding(
            definition: MCPDomainToolDefinition(
                name: "file_actions",
                description: "fixture",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: false, destructiveHint: true)
            ),
            operation: { _ in
                try await MCPDomainMutationCommitContext.admitPhysicalTargets(
                    [target.path],
                    rootMappings: [
                        DomainMutationPhysicalRootMapping(
                            canonicalRoot: root.path,
                            physicalRoot: root.path
                        )
                    ]
                )
                try await MCPDomainMutationCommitContext.willCommit()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                await calls.increment()
                return .string("unexpected")
            }
        )
        let protectedBinding = fixture.runtime.protectedMutationProvider.protectedBinding(binding)
        let context = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            authorizedCanonicalRoots: [root.path],
            ephemeralGrantedToolNames: ["file_actions"]
        )

        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                try await protectedBinding([
                    "action": .string("delete"),
                    "path": .string(target.path)
                ])
            }
        ) { error in
            XCTAssertEqual(
                error as? DomainMutationPhysicalCapabilityError,
                .unsupportedOperation("file_actions.delete")
            )
        }

        XCTAssertFalse(fileManager.fileExists(atPath: materializationRoot.path))
        XCTAssertFalse(fileManager.fileExists(atPath: parent.path))
        let callCount = await calls.value
        XCTAssertEqual(callCount, 0)
        let journal = try await fixture.runtime.mutationJournal.snapshot()
        let record = try XCTUnwrap(journal.recordSnapshots.first)
        XCTAssertEqual(record.toolName, "file_actions")
        XCTAssertEqual(record.action, "delete")
        XCTAssertEqual(record.status, .failedBeforeCommit)
    }

    func testProtectedCanonicalExportRejectsExistingDestinationBeforeCommit() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let fileManager = FileManager.default
        let container = fileManager.temporaryDirectory
            .appendingPathComponent("m4-canonical-export-collision-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("authorized-root", isDirectory: true)
        let destination = root.appendingPathComponent("export.md")
        let existing = Data("existing export bytes\n".utf8)
        defer { try? fileManager.removeItem(at: container) }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try existing.write(to: destination)

        let snapshot = DomainCanonicalWorkspaceSnapshot(
            identity: DomainContextIdentity(workspaceID: UUID(), contextID: UUID()),
            roots: [root],
            prompt: "prompt",
            selection: []
        )
        let snapshotBox = CanonicalWorkspaceSnapshotBox(snapshot)
        let service = MCPDomainCanonicalWorkspaceService(
            adapter: DomainCanonicalWorkspaceAdapter(
                toolSnapshot: { _ in snapshotBox.value },
                readSnapshot: { _ in snapshotBox.value },
                mutate: { _, _ in snapshotBox.value },
                resolvePath: { rawPath, roots, _ in
                    guard let root = roots.first else {
                        throw DomainMutationPhysicalCapabilityError.scopeUnavailable
                    }
                    return root.appendingPathComponent(rawPath).standardizedFileURL
                }
            )
        )
        let serviceBox = CanonicalWorkspaceServiceBox(service)
        let binding = try MCPDomainToolBinding(
            definition: XCTUnwrap(
                MCPDomainCanonicalToolDefinitions.definition(named: "workspace_context")
            ),
            operation: { arguments in
                let request = try DomainPhysicalToolRequest(arguments: arguments)
                let readRequest = DomainPhysicalReadRequest(
                    request: request,
                    context: DomainReadInvocationContext(handle: nil, connectionID: nil),
                    sideEffects: MCPDomainReadSideEffectEmitter(submit: { _, _, _, _, _ in })
                )
                _ = try await serviceBox.value.renderWorkspaceContext(readRequest)
                return .null
            }
        )
        let protectedBinding = fixture.runtime.protectedMutationProvider.protectedBinding(binding)
        let context = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            authorizedCanonicalRoots: [root.path],
            ephemeralGrantedToolNames: ["workspace_context"]
        )

        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                try await protectedBinding([
                    "op": .string("export"),
                    "path": .string("export.md")
                ])
            }
        ) { error in
            XCTAssertEqual(
                error as? DomainMutationPhysicalCapabilityError,
                .destinationExists(destination.path)
            )
        }

        XCTAssertEqual(try Data(contentsOf: destination), existing)
        let journal = try await fixture.runtime.mutationJournal.snapshot()
        let record = try XCTUnwrap(journal.recordSnapshots.first)
        XCTAssertEqual(record.toolName, "workspace_context")
        XCTAssertEqual(record.action, "export")
        XCTAssertEqual(record.status, .failedBeforeCommit)
    }

    func testExactRunScopedOperationGrantAllowsNamedActionAndDeniesSiblingAction() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "prompt", calls: calls)
        let exactOperation = fixture.context(
            kind: .runScoped,
            assurance: .verifiedProcess,
            ephemeralGrantedToolNames: [],
            ephemeralGrantedOperations: ["prompt.set"]
        )

        _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(exactOperation) {
            try await binding(["op": .string("set")])
        }
        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(exactOperation) {
                try await binding(["op": .string("append")])
            }
        ) { error in
            XCTAssertEqual(error as? DomainMutationPolicyError, .grantMissing)
        }
        let callCount = await calls.value
        XCTAssertEqual(callCount, 1)
    }

    func testVersionedGrantReloadsAcrossRunningPolicyStoresAndRevocationIsImmediate() async throws {
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-policy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storage) }
        let first = try RuntimeFixture(mode: .standalone, storage: storage)
        let administrator = Self.ttyAdministrator()
        let grant = DomainHeadlessMutationGrant(
            principalKey: "client:test",
            allowedOperations: ["manage_selection.set"],
            expiresAt: Date().addingTimeInterval(3600)
        )
        let added = try await first.runtime.mutationPolicyStore.addGrant(
            grant,
            expectedRevision: 0,
            administrator: administrator
        )
        XCTAssertEqual(added.version, DomainMutationPolicyDocument.schemaVersion)
        XCTAssertEqual(added.revision, 1)

        let second = try RuntimeFixture(mode: .standalone, storage: storage)
        let loaded = await second.runtime.mutationPolicyStore.snapshot()
        XCTAssertEqual(loaded.0.revision, 1)
        let calls = CallCounter()
        let binding = second.protectedBinding(toolName: "manage_selection", calls: calls)
        let principal = second.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            stableKey: "client:test",
            ephemeralGrantedToolNames: []
        )
        _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(principal) {
            try await binding(["op": .string("set")])
        }
        let grantedCallCount = await calls.value
        XCTAssertEqual(grantedCallCount, 1)

        // Model the TTY policy CLI as a distinct process/store while the broker above remains live.
        let administratorProcess = try RuntimeFixture(mode: .standalone, storage: storage)
        let revoked = try await administratorProcess.runtime.mutationPolicyStore.revokeGrant(
            id: grant.id,
            expectedRevision: 1,
            administrator: administrator
        )
        XCTAssertEqual(revoked.revision, 2)
        do {
            _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(principal) {
                try await binding(["op": .string("set")])
            }
            XCTFail("Expected revoked-grant denial")
        } catch let error as DomainMutationPolicyError {
            XCTAssertEqual(error, .grantRevoked)
        }
        let revokedCallCount = await calls.value
        XCTAssertEqual(revokedCallCount, 1)

        let replacement = DomainHeadlessMutationGrant(
            principalKey: "client:test",
            allowedOperations: ["manage_selection.set"],
            expiresAt: Date().addingTimeInterval(3600)
        )
        _ = try await administratorProcess.runtime.mutationPolicyStore.addGrant(
            replacement,
            expectedRevision: 2,
            administrator: administrator
        )
        _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(principal) {
            try await binding(["op": .string("set")])
        }
        let replacementCallCount = await calls.value
        XCTAssertEqual(replacementCallCount, 2)

        let restartedRuntime = try RuntimeFixture(mode: .standalone, storage: storage)
        let restarted = await restartedRuntime.runtime.mutationPolicyStore.snapshot()
        XCTAssertEqual(restarted.0.revision, 3)
        XCTAssertNotNil(restarted.0.headlessGrants.first?.revokedAt)
    }

    func testPersistentGrantUsesVerifiedFingerprintNotSpoofableDisplayIdentity() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let administrator = Self.ttyAdministrator()
        let grant = DomainHeadlessMutationGrant(
            principalKey: "verified:fingerprint:one",
            allowedOperations: ["manage_selection.set"],
            expiresAt: Date().addingTimeInterval(3600)
        )
        _ = try await fixture.runtime.mutationPolicyStore.addGrant(
            grant,
            expectedRevision: 0,
            administrator: administrator
        )
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "manage_selection", calls: calls)
        let spoofed = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            stableKey: "same-display-name",
            verifiedIdentityFingerprint: "verified:fingerprint:other",
            ephemeralGrantedToolNames: []
        )
        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(spoofed) {
                try await binding(["op": .string("set")])
            }
        ) { error in
            XCTAssertEqual(error as? DomainMutationPolicyError, .grantMissing)
        }

        let verified = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            stableKey: "same-display-name",
            verifiedIdentityFingerprint: "verified:fingerprint:one",
            ephemeralGrantedToolNames: []
        )
        _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(verified) {
            try await binding(["op": .string("set")])
        }
        let callCount = await calls.value
        XCTAssertEqual(callCount, 1)
    }

    func testWorkspaceRootMutationRequiresCanonicalScopeAndAuthoritativeRouting() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "manage_workspaces", calls: calls)
        let allowedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-allowed-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL.path
        let inside = URL(fileURLWithPath: allowedRoot).appendingPathComponent("child").path
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-outside-\(UUID().uuidString)", isDirectory: true).path
        let allowed = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            authorizedCanonicalRoots: [allowedRoot],
            ephemeralGrantedToolNames: ["manage_workspaces"]
        )
        _ = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(allowed) {
            try await binding(["action": .string("add_folder"), "folder_path": .string(inside)])
        }
        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(allowed) {
                try await binding(["action": .string("add_folder"), "folder_path": .string(outside)])
            }
        ) { error in
            XCTAssertEqual(error as? DomainMutationPolicyError, .grantMissing)
        }

        // An unresolved run-scoped binding fails closed without assuming publication is pending.
        let unavailableBinding = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            authorizedCanonicalRoots: [allowedRoot],
            hasAuthoritativeRoutingContext: false,
            ephemeralGrantedToolNames: ["manage_workspaces"]
        )
        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(unavailableBinding) {
                try await binding(["action": .string("add_folder"), "folder_path": .string(inside)])
            }
        ) { error in
            XCTAssertEqual(error as? DomainMutationPolicyError, .routingBindingUnavailable)
        }
        let callCount = await calls.value
        XCTAssertEqual(callCount, 1)
    }

    func testGrantRootContainmentResolvesSymlinksBeforeAuthorization() async throws {
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-symlink-grant-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storage) }
        let grantedRoot = storage.appendingPathComponent("granted", isDirectory: true)
        let outsideRoot = storage.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: grantedRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)

        let fixture = try RuntimeFixture(mode: .standalone, storage: storage)
        let grant = DomainHeadlessMutationGrant(
            principalKey: "client:test",
            allowedOperations: ["manage_selection.set"],
            canonicalRoots: [grantedRoot.path],
            expiresAt: Date().addingTimeInterval(3600)
        )
        let added = try await fixture.runtime.mutationPolicyStore.addGrant(
            grant,
            expectedRevision: 0,
            administrator: Self.ttyAdministrator()
        )
        XCTAssertEqual(added.headlessGrants.first?.canonicalRoots, [grantedRoot.path])

        try FileManager.default.removeItem(at: grantedRoot)
        try FileManager.default.createSymbolicLink(at: grantedRoot, withDestinationURL: outsideRoot)
        let requestedPath = grantedRoot.appendingPathComponent("secret.txt").path
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "manage_selection", calls: calls)
        let context = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            authorizedCanonicalRoots: [requestedPath],
            ephemeralGrantedToolNames: []
        )

        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                try await binding(["op": .string("set")])
            }
        ) { error in
            XCTAssertEqual(error as? DomainMutationPolicyError, .grantMissing)
        }
        let callCount = await calls.value
        XCTAssertEqual(callCount, 0)
    }

    func testPolicyAdministrationRequiresLocalTTYPrincipalAndRejectsStaleRevision() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let grant = DomainHeadlessMutationGrant(
            principalKey: "client:test",
            allowedOperations: ["prompt.set"],
            expiresAt: Date().addingTimeInterval(3600)
        )
        let nonAdministrator = DomainClientPrincipal(
            principalID: UUID(),
            stableKey: "client",
            displayName: "client",
            kind: .runScoped,
            assurance: .verifiedProcess,
            processID: 42,
            runID: nil,
            provider: nil
        )
        do {
            _ = try await fixture.runtime.mutationPolicyStore.addGrant(
                grant,
                expectedRevision: 0,
                administrator: nonAdministrator
            )
            XCTFail("Expected TTY-only administration denial")
        } catch let error as DomainMutationPolicyError {
            XCTAssertEqual(error, .administratorTTYRequired)
        }

        _ = try await fixture.runtime.mutationPolicyStore.addGrant(
            grant,
            expectedRevision: 0,
            administrator: Self.ttyAdministrator()
        )
        do {
            _ = try await fixture.runtime.mutationPolicyStore.revokeGrant(
                id: grant.id,
                expectedRevision: 0,
                administrator: Self.ttyAdministrator()
            )
            XCTFail("Expected revision conflict")
        } catch let error as DomainMutationPolicyError {
            XCTAssertEqual(error, .policyRevisionConflict(expected: 0, actual: 1))
        }
    }

    func testMissingRunScopedBindingAndNonRunScopedRoutingFailClosed() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        let calls = CallCounter()
        let binding = fixture.protectedBinding(toolName: "bind_context", calls: calls)

        // Missing routing is not evidence of an in-flight publish, including in headless mode.
        let runScopedUnavailable = fixture.context(
            kind: .runScoped,
            assurance: .verifiedProcess,
            hasAuthoritativeRoutingContext: false,
            ephemeralGrantedToolNames: ["bind_context"]
        )
        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(runScopedUnavailable) {
                try await binding(["op": .string("bind")])
            }
        ) { error in
            XCTAssertEqual(error as? DomainMutationPolicyError, .routingBindingUnavailable)
            let rendered = error.localizedDescription
            XCTAssertTrue(rendered.contains("unavailable"), rendered)
            XCTAssertFalse(rendered.contains("has not been published yet"), rendered)
            XCTAssertFalse(rendered.contains("Retry after"), rendered)
        }

        // Non-run-scoped connections retain their existing fail-closed denial.
        let appProxyNoRouting = fixture.context(
            kind: .appProxy,
            assurance: .verifiedProcess,
            hasAuthoritativeRoutingContext: false,
            ephemeralGrantedToolNames: []
        )
        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(appProxyNoRouting) {
                try await binding(["op": .string("bind")])
            }
        ) { error in
            XCTAssertEqual(error as? DomainMutationPolicyError, .routingContextUnavailable)
        }

        let callCount = await calls.value
        XCTAssertEqual(callCount, 0)
    }

    func testConfirmedFileActionReplySettlesAsAppliedAfterCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try RuntimeFixture(mode: .app, storage: root)
        for supplied: String? in [" confirmed ", "  ", nil] {
            let target = root.appendingPathComponent(UUID().uuidString)
            let context = fixture.context(kind: .runScoped, assurance: .hostLaunchToken, authorizedCanonicalRoots: [root.path], ephemeralGrantedToolNames: ["file_actions"])
            let expectedID = supplied == " confirmed " ? "confirmed" : context.invocationID.uuidString
            let binding = MCPDomainToolBinding(definition: try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "file_actions"))) { args in
                XCTAssertEqual(args["operation_id"], .string(expectedID))
                try await MCPDomainMutationCommitContext.admitPhysicalTargets([target.path], rootMappings: [.init(canonicalRoot: root.path, physicalRoot: root.path)])
                let captured = try await MCPDomainMutationCommitContext.physicalMutationCapability()
                let capability = try XCTUnwrap(captured)
                try await MCPDomainMutationCommitContext.willCommit()
                try capability.writeFile(at: target.path, data: Data("applied".utf8), overwrite: false, expectedContentDigest: nil, requireExisting: false)
                withUnsafeCurrentTask { $0?.cancel() }
                return .object(["status": .string("ok"), "operation_id": .string(expectedID), "mutation_state": .string("applied")])
            }
            var arguments = ["action": Value.string("create")]
            arguments["operation_id"] = supplied.map(Value.string)
            let request = arguments
            let wrapped = fixture.runtime.protectedMutationProvider.protectedBinding(binding)
            let result = try await Task {
                try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) { try await wrapped(request) }
            }.value
            let replay = try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) { try await wrapped(request) }
            XCTAssertEqual(replay, result)
            XCTAssertEqual(result.objectValue?["operation_id"], .string(expectedID))
            XCTAssertTrue(result.objectValue?["warning"]?.stringValue?.contains(expectedID) == true)
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "applied")
            XCTAssertEqual(result.objectValue?["mutation_state"], .string("applied"))
            XCTAssertTrue(result.objectValue?["warning"]?.stringValue?.contains("do not blindly replay") == true)
            let journal = try await fixture.runtime.mutationJournal.snapshot()
            XCTAssertEqual(journal.recordSnapshots.first { $0.operationID == expectedID }?.status, .applied)
        }
    }

    func testPartialSuccessAfterCommitCarriesUnderlyingErrorCategory() async throws {
        let fixture = try RuntimeFixture(mode: .standalone)
        // manage_worktree.select is a durable mutation that does not require physical admission,
        // so willCommit() succeeds and the binding can fail post-commit to exercise the category.
        let context = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            authorizedCanonicalRoots: [],
            ephemeralGrantedToolNames: ["manage_worktree"]
        )
        let binding = MCPDomainToolBinding(
            definition: MCPDomainToolDefinition(
                name: "manage_worktree",
                description: "fixture",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: false, destructiveHint: true)
            ),
            operation: { _ in
                try await MCPDomainMutationCommitContext.willCommit()
                // Fail after commit has begun; settlement must be indeterminate and carry
                // a bounded error category derived from the underlying error type.
                throw DomainMutationPolicyError.routingBindingUnavailable
            }
        )
        let protectedBinding = fixture.runtime.protectedMutationProvider.protectedBinding(binding)

        let settlementState = OSAllocatedUnfairLock<DomainProtectedMutationState?>(initialState: nil)
        await XCTAssertThrowsErrorAsync(
            try await MCPDomainProtectedMutationSettlementContext.$observer.withValue({ settlement in
                settlementState.withLock { $0 = settlement.state }
            }) {
                try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                    try await protectedBinding(["op": .string("select"), "name": .string("main")])
                }
            }
        ) { error in
            guard let mutationError = error as? DomainProtectedMutationError,
                  case let .partialSuccessAfterCommit(_, category) = mutationError
            else {
                XCTFail("Expected partialSuccessAfterCommit, got \(error)")
                return
            }
            XCTAssertEqual(category, "policyError")
            let rendered = "\(mutationError)"
            XCTAssertTrue(rendered.contains("policyError"), rendered)
            XCTAssertTrue(rendered.contains("Inspect state"), rendered)
            XCTAssertEqual(rendered, error.localizedDescription)
            XCTAssertEqual("\(error)", rendered)
        }
        XCTAssertEqual(settlementState.withLock { $0 }, .indeterminateAfterCommit)

        let journal = try await fixture.runtime.mutationJournal.snapshot()
        let record = try XCTUnwrap(journal.recordSnapshots.first)
        XCTAssertEqual(record.toolName, "manage_worktree")
        XCTAssertEqual(record.status, .indeterminateAfterCommit)
    }

    func testJournalErrorCategoryInPartialSuccessAfterCommit() async throws {
        // A post-commit journal error retains a bounded category without leaking error internals.
        let fixture = try RuntimeFixture(mode: .standalone)
        let context = fixture.context(
            kind: .runScoped,
            assurance: .hostLaunchToken,
            authorizedCanonicalRoots: [],
            ephemeralGrantedToolNames: ["manage_worktree"]
        )
        var capturedCategory: String?
        let binding = MCPDomainToolBinding(
            definition: MCPDomainToolDefinition(
                name: "manage_worktree",
                description: "fixture",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: false, destructiveHint: true)
            ),
            operation: { _ in
                try await MCPDomainMutationCommitContext.willCommit()
                throw DomainMutationJournalError.writerConflict
            }
        )
        let protectedBinding = fixture.runtime.protectedMutationProvider.protectedBinding(binding)
        await XCTAssertThrowsErrorAsync(
            try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(context) {
                try await protectedBinding(["op": .string("select"), "name": .string("main")])
            }
        ) { error in
            if let mutationError = error as? DomainProtectedMutationError,
               case let .partialSuccessAfterCommit(_, category) = mutationError
            {
                capturedCategory = category
            }
        }
        // Journal errors map to "journalError" category.
        XCTAssertEqual(capturedCategory, "journalError")
    }

    private static func worktreeBinding(
        _ operation: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> MCPDomainToolBinding {
        MCPDomainToolBinding(
            definition: MCPDomainToolDefinition(
                name: "manage_worktree",
                description: "fixture",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: false, destructiveHint: true)
            ),
            operation: operation
        )
    }

    private func operation(_ toolName: String, _ arguments: [String: Value]) -> DomainProtectedMutationOperation? {
        MCPDomainProtectedMutationToolProvider.operation(
            toolName: toolName,
            arguments: arguments
        )
    }

    private static func ttyAdministrator() -> DomainClientPrincipal {
        DomainClientPrincipal(
            principalID: UUID(),
            stableKey: nil,
            displayName: "local tty",
            kind: .ttyAdministrator,
            assurance: .localTTY,
            processID: 42,
            runID: nil,
            provider: nil
        )
    }
}

private struct BackendRefusal: Error, Equatable {}

private actor GuardObservations {
    private(set) var values: [String: Bool] = [:]

    func record(_ key: String, _ value: Bool) {
        values[key] = value
    }
}

private final class RuntimeFixture: @unchecked Sendable {
    let runtime: MCPDomainRuntime
    private let storage: URL

    init(mode: DomainRuntimeMode, storage: URL? = nil) throws {
        let storage = storage ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("m4-runtime-\(UUID().uuidString)", isDirectory: true)
        self.storage = storage
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        runtime = MCPDomainRuntime(
            configuration: .init(
                mode: mode,
                profileIdentifier: "m4-test",
                storageDirectory: storage,
                eventDirectory: storage.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storage.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ),
            runtimeID: UUID(),
            lifecycleGeneration: 7,
            processID: 42
        )
    }

    func protectedBinding(toolName: String, calls: CallCounter) -> MCPDomainToolBinding {
        let binding = MCPDomainToolBinding(
            definition: MCPDomainToolDefinition(
                name: toolName,
                description: "fixture",
                inputSchema: .object(["type": .string("object")]),
                annotations: .init(readOnlyHint: false, destructiveHint: true)
            ),
            operation: { _ in
                try await MCPDomainMutationCommitContext.willCommit()
                await calls.increment()
                return .string("ok")
            }
        )
        return runtime.protectedMutationProvider.protectedBinding(binding)
    }

    func context(
        kind: DomainClientPrincipalKind,
        assurance: DomainClientPrincipalAssurance,
        stableKey: String? = "client:test",
        verifiedIdentityFingerprint: String? = nil,
        observedProcessID: Int32? = nil,
        verificationFailure: DomainClientPrincipalVerificationFailure? = nil,
        authorizedCanonicalRoots: Set<String> = [],
        hasAuthoritativeRoutingContext: Bool = true,
        ephemeralGrantedToolNames: Set<String>,
        ephemeralGrantedOperations: Set<String> = []
    ) -> DomainToolInvocationSecurityContext {
        DomainToolInvocationSecurityContext(
            principal: DomainClientPrincipal(
                principalID: UUID(),
                stableKey: stableKey,
                displayName: "test client",
                kind: kind,
                assurance: assurance,
                processID: assurance == .displayNameOnly ? observedProcessID : 42,
                runID: UUID(),
                provider: "test",
                verifiedIdentityFingerprint: assurance == .displayNameOnly
                    ? nil
                    : (verifiedIdentityFingerprint ?? stableKey),
                verificationFailure: verificationFailure
            ),
            connectionID: UUID(),
            connectionGeneration: 1,
            invocationID: UUID(),
            runtimeID: runtime.identity.runtimeID,
            runtimeGeneration: runtime.identity.lifecycleGeneration,
            authorizedCanonicalRoots: authorizedCanonicalRoots,
            hasAuthoritativeRoutingContext: hasAuthoritativeRoutingContext,
            ephemeralGrantedToolNames: ephemeralGrantedToolNames,
            ephemeralGrantedOperations: ephemeralGrantedOperations
        )
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: @autoclosure () async throws -> some Any,
    _ verify: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw")
    } catch {
        verify(error)
    }
}

private final class CanonicalWorkspaceSnapshotBox: @unchecked Sendable {
    let value: DomainCanonicalWorkspaceSnapshot

    init(_ value: DomainCanonicalWorkspaceSnapshot) {
        self.value = value
    }
}

private final class CanonicalWorkspaceServiceBox: @unchecked Sendable {
    let value: MCPDomainCanonicalWorkspaceService

    init(_ value: MCPDomainCanonicalWorkspaceService) {
        self.value = value
    }
}

private actor CallCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}
