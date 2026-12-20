import Foundation
import MCP
@testable import RepoPromptDomainRuntime
import XCTest

/// Catalog gating for the agent-only `session_admin` tool, and the guarantee that the external MCP
/// surface is unchanged by it.
final class SessionAdminToolCatalogPolicyTests: XCTestCase {
    private let toolName = MCPWindowToolName.sessionAdmin

    func testMutationScopeIsLocalOnlyForExclusivelyWindowBoundChanges() {
        typealias Impact = MCPDomainToolRegistryMutationImpact
        XCTAssertNil(Impact.none.scopedWindowIDs)
        XCTAssertNil(Impact(affectedScopes: [.window(id: 2)], sharedDefinitionsChanged: true).scopedWindowIDs)
        XCTAssertNil(Impact(affectedScopes: [.application], sharedDefinitionsChanged: false).scopedWindowIDs)
        XCTAssertNil(Impact(affectedScopes: [.application, .window(id: 2)], sharedDefinitionsChanged: false).scopedWindowIDs)
        XCTAssertEqual(Impact(affectedScopes: [.window(id: 2)], sharedDefinitionsChanged: false).scopedWindowIDs, [2])
        XCTAssertEqual(Impact(affectedScopes: [.window(id: 1), .window(id: 2)], sharedDefinitionsChanged: false).scopedWindowIDs, [1, 2])
    }

    func testCleanupSubagentsHasDistinctNormalizedOperationIdentity() throws {
        let toolName = MCPWindowToolName.agentManage
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
        let properties = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
        XCTAssertTrue(properties["op"]?.objectValue?["enum"]?.arrayValue?.contains(.string("cleanup_subagents")) == true)
        XCTAssertEqual(properties["action"]?.objectValue?["enum"], .array([.string("delete"), .string("archive")]))
        XCTAssertTrue(definition.description.contains("- `cleanup_subagents`: Delete or archive your inactive direct MCP subagents. Requires action; limit 1–256 (100)."))
        XCTAssertEqual(
            MCPDomainToolCatalog.operationIdentity(for: toolName, input: .value(" CLEANUP_SUBAGENTS ")).normalizedOperation,
            "cleanup_subagents"
        )
        XCTAssertEqual(
            MCPDomainToolCatalog.operationIdentity(for: toolName, input: .value("cleanup_sessions")).normalizedOperation,
            "cleanup_sessions"
        )
    }

    func testCleanupSubagentsAdvertisementRequiresAnActiveSupportingRoute() async throws {
        let runtime = try await makeRuntime()
        let name = MCPWindowToolName.agentManage
        _ = try await runtime.toolRegistry.register(
            registrationID: MCPDomainToolRegistrationID(), scope: .window(id: 1), bindings: [binding(toolName: name)]
        )
        let policy = MCPDomainClientPolicySnapshot(
            restrictedToolNames: [], additionalToolNames: [], role: .direct, allowsAgentExternalControlTools: false
        )
        let restricted = MCPRouteToolSupport.restricted(
            supportedToolNames: [name], projections: [name: .init(operations: ["list_agents", "list_workflows"], allowedParameters: ["op", "roles_only"])]
        )
        for (active, support, offersCleanup) in [(true, MCPRouteToolSupport.unrestricted, true), (false, .unrestricted, false), (true, restricted, false)] {
            let catalog = await runtime.domainHost.advertisedCatalog(.init(
                isGloballyEnabled: true, disabledToolNames: [], policy: policy, routeToolSupport: support, hasActiveAgentRoute: active
            ))
            let definition = try XCTUnwrap(catalog.definitions.first { $0.name == name })
            let fields = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
            let operations = try XCTUnwrap(fields["op"]?.objectValue?["enum"]?.arrayValue)
            XCTAssertEqual(operations.contains(.string("cleanup_subagents")), offersCleanup)
            XCTAssertEqual(fields["action"] != nil, offersCleanup)
            XCTAssertEqual(definition.description.contains("cleanup_subagents"), offersCleanup)
            XCTAssertEqual(operations.contains(.string("cleanup_sessions")), support == .unrestricted)
            XCTAssertTrue(operations.contains(.string("list_workflows")))
        }
    }

    // MARK: - Canonical entry

    func testCanonicalEntryFollowsAgentSessionLinkWithItsOwnCapability() throws {
        XCTAssertEqual(toolName, "session_admin")
        let entry = try XCTUnwrap(MCPDomainToolCatalog.entry(named: toolName))
        XCTAssertEqual(entry.scope, .window)
        XCTAssertEqual(entry.capability, .agentSessionAdmin)
        XCTAssertEqual(entry.admissionClass, .control)
        let names = MCPDomainToolCatalog.orderedToolNames
        let linkIndex = try XCTUnwrap(names.firstIndex(of: MCPWindowToolName.agentSessionLink))
        XCTAssertEqual(names[linkIndex + 1], toolName)
        XCTAssertEqual(MCPDomainCanonicalToolDefinitions.definitions.count(where: { $0.name == toolName }), 1)
        XCTAssertEqual(MCPDomainCanonicalToolDefinitions.definitions.map(\.name), names)
    }

    func testSetStatusAdvertisesRenameThroughoutTheSession() {
        XCTAssertEqual(
            MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.setStatus)?.description,
            "Rename the current agent session/tab at any time."
        )
    }

    func testSchemaAdvertisesOnlyImplementedCatalogOperations() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
        let schema = try XCTUnwrap(definition.inputSchema.objectValue)
        XCTAssertEqual(schema["additionalProperties"], .bool(false))
        XCTAssertEqual(schema["required"], .array([.string("op")]))
        let properties = try XCTUnwrap(schema["properties"]?.objectValue)
        XCTAssertEqual(
            properties["op"]?.objectValue?["enum"],
            .array(MCPDomainSessionAdminToolDefinition.advertisedOperations.map { .string($0) })
        )
        XCTAssertEqual(
            Set(MCPDomainSessionAdminToolDefinition.advertisedOperations),
            MCPDomainSessionAdminToolDefinition.implementedOperations,
            "Reserved identities must not be advertised before their handlers ship"
        )
        for operation in [
            "confirmation_status",
            "open_workspace",
            "attenuate",
            "link",
            "unlink",
            "reparent",
            "adopt",
            "fork",
            "set_model",
            "set_effort",
            "worktree_create",
            "worktree_bind",
            "worktree_unbind",
            "worktree_release",
            "worktree_inventory",
            "merge_preview",
            "merge_apply"
        ] {
            XCTAssertTrue(MCPDomainSessionAdminToolDefinition.implementedOperations.contains(operation), operation)
        }
        for operation in MCPDomainSessionAdminToolDefinition.operations {
            XCTAssertEqual(
                MCPDomainToolCatalog.operationIdentity(for: toolName, input: .value(" \(operation.uppercased()) ")).normalizedOperation,
                operation
            )
        }
        XCTAssertEqual(
            MCPDomainToolCatalog.operationIdentity(for: toolName, input: .value("delete_session")).normalizedOperation,
            MCPDomainToolOperationIdentity.unknownOperation,
            "session deletion is human-only and has no operation"
        )
        for required in ["request_scope", "scope_status", "release_scope", "confirmation_status", "human-only"] {
            XCTAssertTrue(definition.description.contains(required), required)
        }
        XCTAssertTrue(definition.description.contains(#"`session_id` `"self"`/your UUID, no scope"#))
        XCTAssertEqual(
            properties["session_id"]?.objectValue?["description"],
            .string(#"[target ops] One target session UUID; rename accepts "self"."#)
        )
        XCTAssertTrue(definition.description.contains("Scoped reversible calls return an `undo_token`"))
        XCTAssertTrue(MCPDomainSessionAdminToolDefinition.implementedOperations.isSubset(of: Set(MCPDomainSessionAdminToolDefinition.operations)))
        // Every catalog op that is an authority action has exactly one scope identity.
        for op in MCPDomainSessionAdminToolDefinition.operations where !["confirmation_status", "undo", "open_workspace"].contains(op) {
            XCTAssertNotNil(DomainAgentSessionTargetOperation(rawValue: "session_admin.\(op)"), op)
        }
        XCTAssertNil(DomainAgentSessionTargetOperation(rawValue: "session_admin.open_workspace"))
    }

    func testCleanupCapabilityAndInventoryGuidanceIsAdvertisedConcisely() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
        for text in ["request `observe` together with mutation capabilities", "use `inventory`", "covers only that workspace", "not scope membership"] {
            XCTAssertTrue(definition.description.contains(text), text)
        }
        let properties = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
        let capabilities = try XCTUnwrap(properties["capabilities"]?.objectValue?["description"]?.stringValue)
        for text in ["observe for inventory", "organize and restructure", "Nothing is added after approval"] {
            XCTAssertTrue(capabilities.contains(text), text)
        }
        // Bound the added guidance independently of later lanes' implemented-operation text.
        let guidance = try XCTUnwrap(definition.description.components(separatedBy: "\n\n").first {
            $0.hasPrefix("For cleanup/organizing")
        })
        XCTAssertTrue(guidance.contains("without covering authority"))
        XCTAssertLessThan(guidance.utf8.count, 250)
        XCTAssertLessThan(capabilities.utf8.count, 300)
    }

    /// `max_depth` is measured from a tree root, so the authority rejects it on every other kind.
    /// The advertised schema must say so, and must keep saying so only while that rule holds.
    func testMaxDepthIsAdvertisedAsTreeOnlyMatchingAuthorityValidation() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
        let guardrails = try XCTUnwrap(
            definition.inputSchema.objectValue?["properties"]?.objectValue?["guardrails"]?.objectValue?["properties"]?.objectValue
        )
        let maxDepth = try XCTUnwrap(guardrails["max_depth"]?.objectValue)
        XCTAssertEqual(maxDepth["type"], .string("integer"))
        XCTAssertEqual(maxDepth["minimum"], .int(0))
        let text = try XCTUnwrap(maxDepth["description"]?.stringValue)
        XCTAssertTrue(text.contains("kind=tree only"), text)
        XCTAssertTrue(text.contains("guardrails_malformed"), text)

        let depthOnly = DomainDelegationScopeGuardrails(maxDepth: 2)
        let now = Date(timeIntervalSince1970: 0)
        XCTAssertNil(DomainDelegationScopeAuthority.validate(
            kind: .tree(rootSessionID: UUID()), capabilities: [.observe], guardrails: depthOnly, now: now
        ))
        for kind: DomainDelegationScopeKind in [.workspace(workspaceID: UUID()), .allSessions] {
            XCTAssertEqual(
                DomainDelegationScopeAuthority.validate(kind: kind, capabilities: [.observe], guardrails: depthOnly, now: now),
                .guardrailsMalformed,
                "\(kind)"
            )
        }
    }

    // MARK: - Policy classification

    func testNoProfileGrantsTheToolStatically() {
        XCTAssertTrue(MCPClientToolPolicyCatalog.policyGatedCapabilities.contains(.agentSessionAdmin))
        XCTAssertTrue(MCPClientToolPolicyCatalog.policyGatedToolNames.contains(toolName))
        for profile in MCPClientToolPolicyProfile.allCases {
            let classification = MCPClientToolPolicyCatalog.classification(for: profile)
            XCTAssertFalse(classification.grantedCapabilities.contains(.agentSessionAdmin), profile.rawValue)
            XCTAssertFalse(MCPClientToolPolicyCatalog.resolvedToolNames(for: profile).contains(toolName), profile.rawValue)
        }
    }

    func testExploreAndDiscoveryNeverReachTheTool() {
        XCTAssertTrue(MCPClientToolPolicyCatalog.discoveryRestrictedCapabilities.contains(.agentSessionAdmin))
        XCTAssertTrue(MCPClientToolPolicyCatalog.hiddenToolNames(for: .explore).contains(toolName))
        XCTAssertTrue(MCPDomainHost.executionRoleGatedCapabilities.contains(.agentSessionAdmin))
        XCTAssertTrue(MCPClientToolPolicyCatalog.shouldAdvertise(toolName: toolName, role: .engineer, allowsAgentExternalControlTools: false))
    }

    // MARK: - External surface is unchanged

    /// The administrative-principal / plain external connection catalog, pinned. Definitions of these
    /// tools are additionally byte-guarded by the generated canonical snapshot.
    func testExternalDirectAndDiscoveryCatalogsAreUnchangedAndExcludeSessionAdmin() {
        XCTAssertEqual(MCPClientToolPolicyCatalog.resolvedToolNames(for: .direct), [
            "app_settings", "bind_context", "manage_workspaces", "manage_selection", "file_actions",
            "get_code_structure", "get_file_tree", "read_file", "file_search", "workspace_context", "prompt",
            "apply_edits", "oracle_utils", "ask_oracle", "oracle_send", "git", "manage_worktree",
            "context_builder", "agent_run", "agent_manage", "history"
        ])
        XCTAssertEqual(MCPClientToolPolicyCatalog.resolvedToolNames(for: .discovery), [
            "manage_selection", "get_code_structure", "get_file_tree", "read_file", "file_search",
            "workspace_context", "prompt", "git", "ask_user", "history"
        ])
    }

    func testAdministrativePrincipalHostAdvertisementAndCallGateExcludeSessionAdmin() async throws {
        let runtime = try await makeRuntime()
        _ = try await runtime.toolRegistry.register(
            registrationID: MCPDomainToolRegistrationID(),
            scope: .window(id: 1),
            bindings: MCPDomainToolCatalog.windowToolNames.map { try binding(toolName: $0) }
        )
        // External connections carry no run-scoped route, so no live grant is ever added; the
        // orchestrator flag and an exact link fact must not smuggle one in either.
        let administrative = MCPDomainClientPolicySnapshot(
            restrictedToolNames: [], additionalToolNames: [MCPWindowToolName.askOracle],
            role: .direct, allowsAgentExternalControlTools: false
        )
        let advertised = await runtime.domainHost.advertisedCatalog(.init(
            isGloballyEnabled: true, disabledToolNames: [], policy: administrative
        ))
        XCTAssertFalse(advertised.definitions.map(\.name).contains(toolName))
        XCTAssertEqual(advertised.hiddenReasonsByToolName[toolName], .missingAdditionalToolGrant)
        do {
            try await runtime.domainHost.evaluateEarlyCallPolicy(toolName: toolName, policy: administrative)
            XCTFail("an administrative principal must not reach session_admin by name")
        } catch let denial as MCPDomainCallPolicyDenial {
            XCTAssertEqual(denial, .missingAdditionalGrant(toolName: toolName))
        }

        for policy in [
            MCPDomainClientPolicySnapshot(restrictedToolNames: [], additionalToolNames: [], role: .engineer, allowsAgentExternalControlTools: true),
            MCPDomainClientPolicySnapshot(restrictedToolNames: [], additionalToolNames: [], role: .direct, allowsAgentExternalControlTools: false, hasExactAgentSessionLinkGrant: true)
        ] {
            do {
                try await runtime.domainHost.evaluateEarlyCallPolicy(toolName: toolName, policy: policy)
                XCTFail("only the live session_admin grant may admit the tool")
            } catch let denial as MCPDomainCallPolicyDenial {
                XCTAssertEqual(denial, .missingAdditionalGrant(toolName: toolName))
            }
        }
    }

    // MARK: - Live grant

    func testLiveGrantAdvertisesToEngineerButNotExplore() async throws {
        let runtime = try await makeRuntime()
        _ = try await runtime.toolRegistry.register(
            registrationID: MCPDomainToolRegistrationID(),
            scope: .window(id: 1),
            bindings: [binding(toolName: toolName)]
        )
        let engineer = MCPDomainClientPolicySnapshot(
            restrictedToolNames: [], additionalToolNames: [toolName], role: .engineer, allowsAgentExternalControlTools: false
        )
        let visible = await runtime.domainHost.advertisedCatalog(.init(isGloballyEnabled: true, disabledToolNames: [], policy: engineer))
        XCTAssertEqual(visible.definitions.map(\.name), [toolName])
        try await runtime.domainHost.evaluateEarlyCallPolicy(toolName: toolName, policy: engineer)
        let decision = try await runtime.domainHost.evaluatePreAdmissionCallPolicy(toolName: toolName, policy: engineer)
        XCTAssertEqual(decision.admissionClass, .control)

        let explore = MCPDomainClientPolicySnapshot(
            restrictedToolNames: [], additionalToolNames: [toolName], role: .explore, allowsAgentExternalControlTools: false
        )
        let hidden = await runtime.domainHost.advertisedCatalog(.init(isGloballyEnabled: true, disabledToolNames: [], policy: explore))
        XCTAssertEqual(hidden.hiddenReasonsByToolName[toolName], .roleAdvertisementPolicy)
        do {
            _ = try await runtime.domainHost.evaluatePreAdmissionCallPolicy(toolName: toolName, policy: explore)
            XCTFail("explore runs must not call session_admin by name")
        } catch let denial as MCPDomainCallPolicyDenial {
            XCTAssertEqual(denial, .roleUnavailable(toolName: toolName))
        }

        let disabled = await runtime.domainHost.advertisedCatalog(.init(isGloballyEnabled: true, disabledToolNames: [toolName], policy: engineer))
        XCTAssertEqual(disabled.hiddenReasonsByToolName[toolName], .disabled)
    }

    func testRouteProjectionRetainsOnlySurvivingFieldTagsAndCapabilityDetails() throws {
        let support = MCPRouteToolSupport.restricted(
            supportedToolNames: ["context_builder", "agent_manage"],
            projections: ["agent_manage": .init(operations: ["create_session"])],
            contextBuilderCapabilities: .init(responseTypes: [.review, .plan], supportsExport: false)
        )
        XCTAssertTrue(support.supports(.contextBuilder([.review, .plan])))
        XCTAssertFalse(support.supports(.contextBuilder([.plan], export: true)))
        XCTAssertFalse(support.supports(.contextBuilder([.question])))
        XCTAssertFalse(support.supports(.agentManage(["list_agents"])))
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "agent_manage"))
        let fields = try XCTUnwrap(support.project(definition).inputSchema.objectValue?["properties"]?.objectValue)
        XCTAssertTrue(fields["model_parameters"]?.objectValue?["description"]?.stringValue?.hasPrefix("[create_session]") == true)
        XCTAssertNil(fields["roles_only"])
    }

    func testFullOperationAndParameterProjectionPreservesCanonicalDescriptions() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "file_actions"))
        let fields = try XCTUnwrap(definition.inputSchema.objectValue?["properties"]?.objectValue)
        let operations = try XCTUnwrap(fields["action"]?.objectValue?["enum"]?.arrayValue).compactMap(\.stringValue)
        func project(_ operations: Set<String>) -> MCPDomainToolDefinition {
            MCPRouteToolSupport.restricted(supportedToolNames: ["file_actions"], projections: [
                "file_actions": .init(operations: operations, allowedParameters: Set(fields.keys))
            ]).project(definition)
        }
        let full = project(Set(operations))
        XCTAssertEqual(full.description, definition.description)
        XCTAssertEqual(full.inputSchema, definition.inputSchema)
        let narrowed = project(["create"])
        XCTAssertEqual(narrowed.description, "Available operations: create.")
        XCTAssertEqual(narrowed.inputSchema.objectValue?["properties"]?.objectValue?["action"]?.objectValue?["description"], .string(narrowed.description))
    }

    func testProjectionReflectsOmittedOperationAndParameterOnlyRestrictions() throws {
        let prompt = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "prompt"))
        for operation in ["get", "export"] {
            let support = MCPRouteToolSupport.restricted(
                supportedToolNames: ["prompt"],
                projections: ["prompt": .init(operations: [operation], allowedParameters: ["op", "path"])]
            )
            let schema = support.project(prompt).inputSchema
            let required = schema.objectValue?["required"]?.arrayValue ?? []
            XCTAssertEqual(required.contains(.string("op")), operation != "get")
            XCTAssertEqual(support.supports(toolName: "prompt", operation: nil), operation == "get")
        }
        let read = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "read_file"))
        let support = MCPRouteToolSupport.restricted(
            supportedToolNames: ["read_file"],
            projections: ["read_file": .init(allowedParameters: ["path"])]
        )
        let projected = support.project(read)
        XCTAssertEqual(projected.inputSchema.objectValue?["properties"]?.objectValue?.count, 1)
        XCTAssertEqual(projected.inputSchema.objectValue?["required"], .array([.string("path")]))
        XCTAssertFalse(projected.description.contains("start_line"))
    }

    func testRouteSupportPrecedenceAndRegistrationGeneration() async throws {
        let runtime = try await makeRuntime()
        let registry = runtime.toolRegistry
        let id = MCPDomainToolRegistrationID()
        let bindings = try MCPDomainToolCatalog.windowToolNames.map(binding)
        let original = try await registry.register(registrationID: id, scope: .window(id: 1), bindings: bindings)
        let before = await registry.snapshot()
        let restricted = MCPRouteToolSupport.restricted(
            supportedToolNames: ["agent_manage"],
            projections: ["agent_manage": .init(operations: ["list_agents", "list_workflows"])]
        )
        let replacement = try await registry.registerWithResult(registrationID: id, scope: .window(id: 1), bindings: bindings, routeToolSupport: restricted)
        let after = await registry.snapshot()
        XCTAssertEqual(replacement.disposition, .replaced)
        XCTAssertNotEqual(original.generation, replacement.handle.generation)
        XCTAssertGreaterThan(after.revision, before.revision)
        XCTAssertEqual(before.catalogFingerprint, after.catalogFingerprint)
        let support = await registry.routeToolSupport(for: .window(id: 1))
        XCTAssertEqual(support, restricted)
        try await registry.register(registrationID: .init(), scope: .application, bindings: MCPDomainToolCatalog.globalToolNames.map(binding))
        let policy = MCPDomainClientPolicySnapshot(
            restrictedToolNames: ["read_file"],
            additionalToolNames: [],
            role: .direct,
            allowsAgentExternalControlTools: true,
            hasExactAgentSessionLinkGrant: true
        )
        let result = await runtime.domainHost.advertisedCatalog(.init(
            isGloballyEnabled: true,
            disabledToolNames: ["git"],
            policy: policy,
            routeToolSupport: restricted
        ))
        XCTAssertEqual(result.hiddenReasonsByToolName["read_file"], .restricted)
        XCTAssertEqual(result.hiddenReasonsByToolName["git"], .disabled)
        for name in ["ask_oracle", "agent_explore", "agent_session_link"] {
            XCTAssertEqual(result.hiddenReasonsByToolName[name], .unsupportedByRoute)
        }
        XCTAssertTrue(Set(MCPDomainToolCatalog.globalToolNames).isSubset(of: Set(result.definitions.map(\.name))))
        let full = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "agent_manage"))
        XCTAssertEqual(MCPRouteToolSupport.unrestricted.project(full).inputSchema, full.inputSchema)
        let projected = restricted.project(full)
        XCTAssertFalse(projected.description.contains("Cursor"))
        let fields = try XCTUnwrap(projected.inputSchema.objectValue?["properties"]?.objectValue)
        XCTAssertEqual(Set(fields.keys), ["op", "roles_only"])
        XCTAssertEqual(fields["op"]?.objectValue?["enum"], .array([.string("list_agents"), .string("list_workflows")]))
    }

    func testRegistryMutationImpactDistinguishesSharedDefinitionChangesFromScopedChanges() async throws {
        let runtime = try await makeRuntime()
        let registry = runtime.toolRegistry

        let window1ID = MCPDomainToolRegistrationID()
        let window2ID = MCPDomainToolRegistrationID()
        let readBinding = try binding(toolName: "read_file")
        let searchBinding = try binding(toolName: "file_search")

        // First registration introduces tool names globally.
        let firstWindow = try await registry.registerWithResult(
            registrationID: window1ID,
            scope: .window(id: 1),
            bindings: [readBinding, searchBinding]
        )
        XCTAssertEqual(firstWindow.disposition, .inserted)
        XCTAssertEqual(firstWindow.impact.affectedScopes, [.window(id: 1)])
        XCTAssertTrue(firstWindow.impact.sharedDefinitionsChanged)

        // Second window registering identical tool definitions does not alter shared definitions.
        let secondWindow = try await registry.registerWithResult(
            registrationID: window2ID,
            scope: .window(id: 2),
            bindings: [readBinding, searchBinding]
        )
        XCTAssertEqual(secondWindow.disposition, .inserted)
        XCTAssertEqual(secondWindow.impact.affectedScopes, [.window(id: 2)])
        XCTAssertFalse(secondWindow.impact.sharedDefinitionsChanged)

        // Replacing routeToolSupport only affects window 2 and keeps shared definitions unchanged.
        let restrictedSupport = MCPRouteToolSupport.restricted(supportedToolNames: ["read_file"], projections: [:])
        let replacedSupport = try await registry.registerWithResult(
            registrationID: window2ID,
            scope: .window(id: 2),
            bindings: [readBinding, searchBinding],
            routeToolSupport: restrictedSupport
        )
        XCTAssertEqual(replacedSupport.disposition, .replaced)
        XCTAssertEqual(replacedSupport.impact.affectedScopes, [.window(id: 2)])
        XCTAssertFalse(replacedSupport.impact.sharedDefinitionsChanged)

        // Moving a registration across windows reports both old and new scopes.
        let movedWindow = try await registry.registerWithResult(
            registrationID: window2ID,
            scope: .window(id: 3),
            bindings: [readBinding, searchBinding],
            routeToolSupport: restrictedSupport
        )
        XCTAssertEqual(movedWindow.disposition, .replaced)
        XCTAssertEqual(movedWindow.impact.affectedScopes, [.window(id: 2), .window(id: 3)])
        XCTAssertFalse(movedWindow.impact.sharedDefinitionsChanged)

        // Removing window 3 while window 1 still provides read_file and file_search stays window-scoped.
        let removedNonLast = await registry.unregisterWithResult(movedWindow.handle)
        XCTAssertEqual(removedNonLast.removal, .removed)
        XCTAssertEqual(removedNonLast.impact.affectedScopes, [.window(id: 3)])
        XCTAssertFalse(removedNonLast.impact.sharedDefinitionsChanged)

        // Sole owner modifying a tool definition fingerprint triggers shared definition change.
        let baseRead = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "read_file"))
        let modifiedRead = MCPDomainToolDefinition(
            name: baseRead.name,
            description: baseRead.description + " (updated)",
            inputSchema: baseRead.inputSchema,
            annotations: baseRead.annotations,
            isEnabledByDefault: baseRead.isEnabledByDefault
        )
        let updatedDefinition = try await registry.registerWithResult(
            registrationID: window1ID,
            scope: .window(id: 1),
            bindings: [MCPDomainToolBinding(definition: modifiedRead, operation: { _ in .null }), searchBinding]
        )
        XCTAssertEqual(updatedDefinition.disposition, .replaced)
        XCTAssertEqual(updatedDefinition.impact.affectedScopes, [.window(id: 1)])
        XCTAssertTrue(updatedDefinition.impact.sharedDefinitionsChanged)

        // Removing the last owner of a tool marks sharedDefinitionsChanged.
        let removedLast = await registry.unregisterWithResult(updatedDefinition.handle)
        XCTAssertEqual(removedLast.removal, .removed)
        XCTAssertEqual(removedLast.impact.affectedScopes, [.window(id: 1)])
        XCTAssertTrue(removedLast.impact.sharedDefinitionsChanged)

        // Application-scoped registrations report .application scope.
        let appID = MCPDomainToolRegistrationID()
        let appBindings = try MCPDomainToolCatalog.globalToolNames.map(binding)
        let appResult = try await registry.registerWithResult(
            registrationID: appID,
            scope: .application,
            bindings: appBindings
        )
        XCTAssertEqual(appResult.impact.affectedScopes, [.application])
        XCTAssertTrue(appResult.impact.sharedDefinitionsChanged)
    }

    // MARK: - Fixtures

    private func makeRuntime() async throws -> MCPDomainRuntime {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-admin-policy-\(UUID().uuidString)", isDirectory: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .standalone,
            profileIdentifier: "session-admin-policy-test",
            storageDirectory: directory,
            eventDirectory: directory,
            temporaryDirectory: directory,
            externalReloadInterval: nil
        ))
        try await runtime.start()
        return runtime
    }

    private func binding(toolName: String) throws -> MCPDomainToolBinding {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: toolName))
        return MCPDomainToolBinding(definition: definition, operation: { _ in .null })
    }
}
