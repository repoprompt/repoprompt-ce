import Foundation
import RepoPromptAgentRuntime
import XCTest

final class AgentModeSessionStateTypesTests: XCTestCase {
    func testSkillCatalogPathFilterMatchesSkillFilesAndImmediateChildrenOnly() {
        XCTAssertTrue(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".agents/skills/my-skill/SKILL.md"))
        XCTAssertTrue(AgentSkillCatalogPathFilter.isRelevant(relativePath: "/.claude/skills/review/skill.md"))
        XCTAssertTrue(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".agents/skills/nested/sub/SKILL.md"))
        XCTAssertTrue(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".agents/skills/my-skill"))
        XCTAssertTrue(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".claude/skills/my-skill"))
        XCTAssertFalse(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".agents/skills/my-skill/notes.md"))
        XCTAssertFalse(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".agents/skills/my-skill/sub/dir"))
        XCTAssertFalse(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".agents/skills/"))

        XCTAssertTrue(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".claude/commands/release.md"))
        XCTAssertTrue(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".agents/slash/triage.md"))
        XCTAssertFalse(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".claude/commands/nested/deep.md"))
        XCTAssertFalse(AgentSkillCatalogPathFilter.isRelevant(relativePath: ".agents/slash/"))
        XCTAssertFalse(AgentSkillCatalogPathFilter.isRelevant(relativePath: "Sources/RepoPrompt/App.swift"))
    }

    func testSidebarRestoreBatchSizeBoundsAtLeastOne() {
        XCTAssertEqual(AgentSessionSidebarRestorePolicy.batchSize(forPersistedTabCount: 0), 1)
        XCTAssertEqual(AgentSessionSidebarRestorePolicy.batchSize(forPersistedTabCount: -5), 1)
        XCTAssertEqual(AgentSessionSidebarRestorePolicy.batchSize(forPersistedTabCount: 1), 1)
        XCTAssertEqual(AgentSessionSidebarRestorePolicy.batchSize(forPersistedTabCount: 42), 42)
    }

    func testHoistedValueTypesPreserveEquatableSemantics() {
        let caps = AgentSessionSelectionCapabilities(
            allowedAgentRawValues: ["claude", "codex"],
            allowedModelRawValues: ["opus"],
            allowedReasoningEffortRawValues: ["high"],
            resolvedModelRaw: "opus",
            resolvedReasoningEffortRaw: "high",
            isMutable: true,
            agentUnavailableReason: nil,
            selectionUnavailableReason: nil
        )
        XCTAssertEqual(caps.resolvedModelRaw, "opus")
        XCTAssertTrue(caps.isMutable)

        let config = AgentSessionResolvedConfiguration(
            agentRaw: "codex",
            modelRaw: "gpt-5.4",
            reasoningEffortRaw: "medium"
        )
        XCTAssertEqual(config.agentRaw, "codex")

        let idA = UUID()
        let idB = UUID()
        let cleanup = AgentModeDeletedSessionCleanupResult(
            affectedTabIDs: [idA, idB],
            clearedComposeTabIDs: [idA],
            clearedStashedTabIDs: [idB]
        )
        XCTAssertEqual(cleanup.affectedTabIDs.count, 2)

        let authority = AgentModeMCPSessionTargetDiscardAuthority(authorityID: idA, workspaceID: idB)
        XCTAssertEqual(authority.authorityID, idA)
        XCTAssertEqual(authority.workspaceID, idB)

        let snapshot = AgentModeHandoffSourceWorktreeSnapshot(sourceSessionID: idA, bindings: [])
        XCTAssertEqual(snapshot.sourceSessionID, idA)
        XCTAssertTrue(snapshot.bindings.isEmpty)

        let states: [AgentModeAuthoritativeLiveSessionState] = [.notFound, .idle, .running, .ambiguous]
        XCTAssertEqual(Set(states.map { "\($0)" }).count, 4)
    }
}
