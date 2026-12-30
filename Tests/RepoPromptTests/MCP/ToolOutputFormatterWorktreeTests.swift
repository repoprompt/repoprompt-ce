import MCP
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptFileSystem
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class ToolOutputFormatterWorktreeTests: XCTestCase {
    func testGitWorktreeWarningsChooseMainSelectorsOrFullPathGuidance() {
        do {
            let caseLabel = "testGitWorktreeWarningRecommendsMainSelectorsOnlyWhenMainRootIsKnown"
            let warning = MCPGitToolProvider.worktreeWarning(from: .init(
                isWorktree: true,
                worktreeName: "feature",
                worktreeRoot: "/tmp/repo-feature",
                commonGitDir: "/tmp/repo/.git",
                mainWorktreeRoot: "/tmp/repo",
                worktreeBranch: "feature/demo",
                mainBranch: "main",
                worktreeHead: "abcdef1",
                mainHead: "1234567"
            ))

            XCTAssertTrue(warning?.contains("repo_root=\"@main\"") == true, caseLabel)
            XCTAssertTrue(warning?.contains("repo_root=\"@main:<branch>\"") == true, caseLabel)
            XCTAssertFalse(warning?.contains("could not be resolved") == true, caseLabel)
        }

        do {
            let caseLabel = "testGitWorktreeWarningUsesFullPathGuidanceWhenMainRootIsUnknown"
            let warning = MCPGitToolProvider.worktreeWarning(from: .init(
                isWorktree: true,
                worktreeName: "feature",
                worktreeRoot: "/tmp/repo-feature",
                commonGitDir: "/tmp/external-git-dir",
                mainWorktreeRoot: nil,
                worktreeBranch: "feature/demo",
                mainBranch: nil,
                worktreeHead: "abcdef1",
                mainHead: nil
            ))

            XCTAssertTrue(warning?.contains("primary checkout path could not be resolved") == true, caseLabel)
            XCTAssertTrue(warning?.contains("full path as repo_root") == true, caseLabel)
            XCTAssertFalse(warning?.contains("repo_root=\"@main\"") == true, caseLabel)
            XCTAssertFalse(warning?.contains("repo_root=\"@main:<branch>\"") == true, caseLabel)
        }
    }

    func testCreateOutputIncludesUsefulNextStepCommands() throws {
        let dto = ToolResultDTOs.ManageWorktreeReplyDTO(
            op: "create",
            worktree: Self.worktreeDTO(),
            createdWorktree: Self.worktreeDTO()
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatManageWorktree(args: [:], value: Self.value(dto)))

        XCTAssertTrue(text.contains("### Created"))
        XCTAssertTrue(text.contains("### Next Steps"))
        XCTAssertTrue(text.contains("\"op\":\"show\""))
        XCTAssertTrue(text.contains("\"op\":\"bind\""))
        XCTAssertTrue(text.contains("\"op\":\"start\""))
        XCTAssertTrue(text.contains("\"worktree_id\":\"wt_feature\""))
    }

    func testCreateOutputShowsWorktreeIncludeWarning() throws {
        let dto = ToolResultDTOs.ManageWorktreeReplyDTO(
            op: "create",
            worktree: Self.worktreeDTO(),
            createdWorktree: Self.worktreeDTO(),
            warning: "\n\n"
                + ".worktreeinclude copied 1 of 2 eligible file(s); some files were skipped or failed: destination already exists for .env.local\n"
                + "Worktree created but no session binding was applied."
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatManageWorktree(args: [:], value: Self.value(dto)))

        XCTAssertTrue(text.contains("> ⚠️ .worktreeinclude copied 1 of 2 eligible file(s)"), text)
        XCTAssertTrue(text.contains("destination already exists for .env.local"), text)
        XCTAssertTrue(text.contains("> Worktree created but no session binding was applied."), text)
    }

    func testBindOutputIncludesPreviousBindingAndNextStepCommands() throws {
        let dto = ToolResultDTOs.ManageWorktreeReplyDTO(
            op: "bind",
            worktree: Self.worktreeDTO(),
            binding: Self.bindingDTO(id: "new", worktreeID: "wt_new"),
            previousBinding: Self.bindingDTO(id: "old", worktreeID: "wt_previous")
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatManageWorktree(args: [:], value: Self.value(dto)))

        XCTAssertTrue(text.contains("### Binding"))
        XCTAssertTrue(text.contains("wt_new"))
        XCTAssertTrue(text.contains("### Previous Binding"))
        XCTAssertTrue(text.contains("wt_previous"))
        XCTAssertTrue(text.contains("### Next Steps"))
        XCTAssertTrue(text.contains("agent_run"))
        XCTAssertTrue(text.contains("circle.fill"))
        XCTAssertTrue(text.contains("ring"))
        XCTAssertFalse(text.contains("<session_id>"), "A completed bind should not suggest rebinding with a placeholder session id.")
    }

    func testListOutputShowsVisualIdentityAndBoundedGraph() throws {
        let dto = ToolResultDTOs.ManageWorktreeReplyDTO(
            op: "list",
            repository: .init(
                repositoryID: "gitrepo_123",
                repoKey: "repo-123",
                displayName: "Repo",
                rootPath: "/tmp/repo",
                commonGitDir: "/tmp/repo/.git",
                mainWorktreeRoot: "/tmp/repo"
            ),
            worktrees: [Self.listWorktreeDTO()],
            graph: .init(
                requested: true,
                limit: 12,
                lines: ["* abc1234 (HEAD -> feature/demo) Demo commit", "* def5678 Base commit"],
                source: "git log --graph --decorate --oneline --color=never -n 12"
            )
        )
        let blocks = try ToolOutputFormatter.formatManageWorktree(args: [:], value: Self.value(dto))
        let text = try Self.onlyText(blocks)

        XCTAssertTrue(text.contains("## Manage Worktree List"))
        XCTAssertTrue(text.contains("Repo (`repo-123`)"))
        XCTAssertTrue(text.contains("`wt_123`"))
        XCTAssertTrue(text.contains("feature/demo"))
        XCTAssertTrue(text.contains("#2563EB"))
        XCTAssertTrue(text.contains("### Commit / Worktree Graph"))
        XCTAssertTrue(text.contains("bounded to 12 lines"))
        XCTAssertTrue(text.contains("* abc1234 (HEAD -> feature/demo) Demo commit"))
        XCTAssertFalse(text.contains("placeholder"))
    }

    func testMergePreviewOutputUsesManageWorktreeHeaderAndNestedMergeBlock() throws {
        let dto = ToolResultDTOs.ManageWorktreeReplyDTO(
            op: "preview",
            merge: Self.mergeDTO(status: "preview")
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatManageWorktree(args: [:], value: Self.value(dto)))

        XCTAssertTrue(text.contains("## Manage Worktree Preview"), text)
        XCTAssertTrue(text.contains("### ASCII Visualization"), text)
        XCTAssertTrue(text.contains("### Preflight"), text)
        XCTAssertTrue(text.contains("### Artifacts"), text)
        XCTAssertTrue(text.contains("Apply after approval: manage_worktree"), text)
        XCTAssertFalse(text.contains("## Merge Worktree"), text)
    }

    func testMergeConflictOutputShowsConflictsAndContinueActions() throws {
        let dto = ToolResultDTOs.ManageWorktreeReplyDTO(
            op: "apply",
            merge: Self.mergeDTO(
                status: "conflicted",
                conflictFiles: ["Sources/App.swift"],
                nextActions: [
                    "Continue after resolving: manage_worktree {\"op\":\"continue\",\"operation_id\":\"merge_123\",\"confirm\":true}",
                    "Abort if needed: manage_worktree {\"op\":\"abort\",\"operation_id\":\"merge_123\",\"confirm\":true}"
                ]
            )
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatManageWorktree(args: [:], value: Self.value(dto)))

        XCTAssertTrue(text.contains("## Manage Worktree Apply ⚠️"), text)
        XCTAssertTrue(text.contains("### Conflicts"), text)
        XCTAssertTrue(text.contains("Sources/App.swift"), text)
        XCTAssertTrue(text.contains("manage_worktree {\"op\":\"continue\""), text)
    }

    func testDiscoveryToolOutputsShowSessionBoundWorktreeScope() throws {
        let fileTree = ToolResultDTOs.FileTreeDTO(
            rootsCount: 1,
            usesLegend: false,
            tree: "Project\n└── Sources",
            worktreeScope: Self.scope()
        )
        let search = ToolResultDTOs.SearchResultDTO(
            totalMatches: 1,
            totalFiles: 1,
            contentMatches: 1,
            pathMatches: 0,
            limitHit: false,
            perFileCounts: [.init(path: "Sources/App.swift", count: 1)],
            pathMatchLines: [],
            contentMatchGroups: [],
            worktreeScope: Self.scope()
        )
        let readFile = ToolResultDTOs.ReadFileReply(
            content: "print(\"hi\")",
            totalLines: 1,
            firstLine: 1,
            lastLine: 1,
            displayPath: "Sources/App.swift",
            worktreeScope: Self.scope()
        )
        let cases = try [
            (
                "file tree",
                Self.onlyText(ToolOutputFormatter.formatFileTree(value: Self.value(fileTree))),
                ["Project\n└── Sources"]
            ),
            (
                "file search",
                Self.onlyText(ToolOutputFormatter.formatSearch(value: Self.value(search))),
                ["filesystem searches use"]
            ),
            (
                "read file",
                Self.onlyText(ToolOutputFormatter.formatReadFile(args: ["path": Self.value("Sources/App.swift")], value: Self.value(readFile))),
                ["filesystem reads use", "```swift"]
            )
        ]

        for (name, text, expectedSnippets) in cases {
            Self.assertScopeBlock(in: text)
            for snippet in expectedSnippets {
                XCTAssertTrue(text.contains(snippet), "\(name): missing \(snippet)\n\(text)")
            }
        }
    }

    func testWorkspaceContextOutputHidesPhysicalRootInScopeBlocks() throws {
        let scope = Self.scope()
        let dto = ToolResultDTOs.PromptContextDTO(
            prompt: "",
            selection: nil,
            fileBlocks: nil,
            codeStructure: nil,
            fileTree: .init(
                rootsCount: 1,
                usesLegend: false,
                tree: "Project\n└── Sources",
                worktreeScope: scope
            ),
            tokenStats: nil,
            userTokenStats: nil,
            tokenStatsNote: nil,
            copyPreset: nil,
            copyPresets: nil,
            worktreeScope: scope
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatPromptState(value: Self.value(dto)))

        XCTAssertTrue(text.contains("Displayed paths use logical/canonical roots"), text)
        XCTAssertTrue(text.contains("`Project` → session-bound worktree"), text)
        XCTAssertFalse(text.contains("/repo/project"), text)
        XCTAssertFalse(text.contains("/tmp/worktrees/project-agent"), text)
        XCTAssertTrue(text.contains("wt_123"), text)
        XCTAssertTrue(text.contains("branch `feature/demo`"), text)
        XCTAssertTrue(text.contains("label `Demo Worktree`"), text)
        XCTAssertEqual(Self.occurrences(of: "session-bound worktree", in: text), 2, text)
        XCTAssertTrue(text.contains("### Selected File Tree"), text)
    }

    func testWorkspaceContextCodeMapsShowsPendingAndUnmappedWhenZeroFiles() throws {
        let scope = Self.scope()
        let dto = ToolResultDTOs.PromptContextDTO(
            prompt: "",
            selection: nil,
            fileBlocks: nil,
            codeStructure: .init(
                fileCount: 0,
                content: "",
                unmappedPaths: ["Project/README.md"],
                pendingPaths: ["Project/Sources/Pending.swift"]
            ),
            fileTree: nil,
            tokenStats: nil,
            userTokenStats: nil,
            tokenStatsNote: nil,
            copyPreset: nil,
            copyPresets: nil,
            worktreeScope: scope
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatPromptState(value: Self.value(dto)))

        XCTAssertTrue(text.contains("### Code Maps"), text)
        XCTAssertTrue(text.contains("- **Files with codemap**: 0"), text)
        XCTAssertTrue(text.contains("- **Pending codemaps**: 1"), text)
        XCTAssertTrue(text.contains("  - `Project/Sources/Pending.swift`"), text)
        XCTAssertTrue(text.contains("- **Unmapped codemap paths**: 1"), text)
        XCTAssertTrue(text.contains("  - `Project/README.md`"), text)
        XCTAssertFalse(text.contains("/repo/project"), text)
        XCTAssertFalse(text.contains("/tmp/worktrees/project-agent"), text)
    }

    func testManageSelectionCodeMapsShowsPendingAndUnmappedWhenZeroFiles() throws {
        let dto = ToolResultDTOs.SelectionReply(
            files: [],
            totalTokens: 0,
            status: "ok",
            codeStructure: .init(
                fileCount: 0,
                content: "",
                unmappedPaths: ["Project/README.md"],
                pendingPaths: ["Project/Sources/Pending.swift"]
            )
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatManageSelection(args: [:], value: Self.value(dto)))

        XCTAssertTrue(text.contains("Code Maps: 0 files"), text)
        XCTAssertTrue(text.contains("Pending codemaps: 1"), text)
        XCTAssertTrue(text.contains("  - `Project/Sources/Pending.swift`"), text)
        XCTAssertTrue(text.contains("Unmapped codemap paths: 1"), text)
        XCTAssertTrue(text.contains("  - `Project/README.md`"), text)
    }

    func testManageSelectionIncompleteZeroTokensShowsPendingAccounting() throws {
        let dto = ToolResultDTOs.SelectionReply(
            files: [
                .init(
                    path: "Project/Sources/Pending.swift",
                    tokens: 0,
                    renderMode: "full",
                    ranges: nil,
                    isAuto: false,
                    codemapOrigin: nil,
                    copyPreset: nil,
                    rootPath: "Project",
                    pathWithinRoot: "Sources/Pending.swift"
                )
            ],
            totalTokens: 0,
            status: "ok",
            codeStructure: .init(
                fileCount: 0,
                content: "",
                pendingPaths: ["Project/Sources/Pending.swift"]
            ),
            summary: .init(
                fullCount: 1,
                sliceCount: 0,
                codemapCount: 0,
                fullTokens: 0,
                sliceTokens: 0,
                codemapTokens: 0
            ),
            tokenStats: .init(total: 0, files: 0),
            tokenAccounting: .init(
                status: "incomplete",
                source: "active_tab_published",
                refreshPending: true,
                incompleteComponents: ["files", "codemap_presentation"]
            )
        )

        let text = try Self.onlyText(ToolOutputFormatter.formatManageSelection(args: [:], value: Self.value(dto)))

        XCTAssertTrue(text.contains("**Token accounting pending**"), text)
        XCTAssertFalse(text.contains("**0 total tokens**"), text)
        XCTAssertTrue(
            text.contains("Token accounting: incomplete from active_tab_published; refresh pending; incomplete: files, codemap_presentation"),
            text
        )
        XCTAssertTrue(text.contains("Files: pending (1 file)"), text)
        XCTAssertTrue(text.contains("Pending codemaps: 1"), text)
        XCTAssertFalse(text.contains("Unmapped codemap paths: 1"), text)

        let embedded = ToolOutputFormatter.formatSelectionReplyToString(dto)
        XCTAssertTrue(embedded.contains("- Total tokens: pending (Auto view)"), embedded)
        XCTAssertFalse(embedded.contains("- Total tokens: 0 (Auto view)"), embedded)
        XCTAssertTrue(
            embedded.contains("- Token accounting: incomplete from active_tab_published; refresh pending; incomplete: files, codemap_presentation"),
            embedded
        )
    }

    func testAgentRunApprovalGuidanceUsesCopyableCanonicalResponseCommand() throws {
        let sessionID = "11111111-1111-1111-1111-111111111111"
        let interactionID = "22222222-2222-2222-2222-222222222222"
        let cases: [([Value], Bool)] = [
            ([], true),
            (
                [
                    .object(["label": .string("accept")]),
                    .object(["label": .string("accept_with_amendment")]),
                    .object(["label": .string("decline")])
                ],
                true
            ),
            (
                [
                    .object(["label": .string("accept")]),
                    .object(["label": .string("decline")])
                ],
                false
            )
        ]

        for (options, expectsAmendment) in cases {
            let value = Value.object([
                "op": .string("wait"),
                "status": .string("waiting_for_input"),
                "session_id": .string(sessionID),
                "interaction_id": .string(interactionID),
                "interaction": .object([
                    "id": .string(interactionID),
                    "kind": .string("approval"),
                    "options": .array(options)
                ])
            ])
            let text = try Self.onlyText(ToolOutputFormatter.formatAgentRun(args: ["op": .string("wait")], value: value))

            XCTAssertTrue(text.contains("### How to respond"), text)
            XCTAssertTrue(
                text.contains(
                    "- Copyable response: `agent_run op=respond session_id=\"\(sessionID)\" interaction_id=\"\(interactionID)\" response=\"accept\"`"
                ),
                text
            )
            XCTAssertFalse(text.contains("Use `agent_run` with"), text)
            XCTAssertTrue(text.contains("- Allowed response values:"), text)
            XCTAssertFalse(text.contains("Allowed decisions"), text)
            XCTAssertFalse(text.contains("decision="), text)
            XCTAssertEqual(text.contains("response=\"accept_with_amendment\""), expectsAmendment, text)
        }
    }

    func testAgentRunOutputShowsWorktreeSummaryAndUnavailableState() throws {
        let cases = [
            (
                "available",
                AgentRunSnapshot(
                    op: "start",
                    status: "running",
                    sessionID: "session-available",
                    runID: "11111111-1111-1111-1111-111111111111",
                    session: Session(name: "Available feature agent"),
                    worktreeBindings: [
                        WorktreeBinding(
                            worktreeID: "wt_test",
                            worktreeRootPath: "/tmp/repo-feature",
                            worktreeName: "repo-feature",
                            branch: "feature/available",
                            logicalRootName: "Repo",
                            logicalRootPath: "/tmp/repo",
                            visualLabel: "Feature WT",
                            visualColorHex: "#3366FF",
                            unavailable: false
                        )
                    ]
                ),
                ["- Run ID: `11111111-1111-1111-1111-111111111111`", "- Worktree: **Feature WT**", "branch `feature/available`", "`wt_test`", "path `/tmp/repo-feature`", "#3366FF"]
            ),
            (
                "unavailable",
                AgentRunSnapshot(
                    op: "start",
                    status: "failed",
                    sessionID: "session-unavailable",
                    runID: "22222222-2222-2222-2222-222222222222",
                    session: Session(name: "Feature agent"),
                    worktreeBindings: [
                        WorktreeBinding(
                            worktreeID: "wt_missing",
                            worktreeRootPath: "/tmp/repo-missing",
                            worktreeName: "repo-missing",
                            branch: "feature/demo",
                            logicalRootName: "Repo",
                            logicalRootPath: "/tmp/repo",
                            visualLabel: "demo",
                            visualColorHex: "#2563EB",
                            unavailable: true
                        )
                    ]
                ),
                ["- Run ID: `22222222-2222-2222-2222-222222222222`", "- Worktree: **demo**", "branch `feature/demo`", "`wt_missing`", "path `/tmp/repo-missing`", "⚠️ unavailable"]
            )
        ]

        for (name, snapshot, expectedSnippets) in cases {
            let text = try Self.onlyText(ToolOutputFormatter.formatAgentRun(args: ["op": Self.value("start")], value: Self.value(snapshot)))
            for snippet in expectedSnippets {
                XCTAssertTrue(text.contains(snippet), "\(name): missing \(snippet)\n\(text)")
            }
        }
    }

    func testScopedReadProjectionPreservesLogicalPathRangeAndArtifactAlias() async throws {
        let prepared = await WorkspaceInteractiveReadProcessor.prepareOffActor("first\nsecond\nthird")
        for path in ["Project/file.swift", "git:HEAD:Project/file.swift"] {
            let scoped = try await MCPReadFileToolProjection.makeReply(
                preparedContent: prepared, startLine1Based: 2, lineCount: 1, displayPath: path, worktreeScope: Self.scope()
            )
            XCTAssertEqual(scoped.reply.worktreeScope, Self.scope())
            XCTAssertEqual(scoped.reply.displayPath, path)
            XCTAssertEqual(scoped.reply.firstLine, 2)
            XCTAssertEqual(scoped.reply.lastLine, 2)
            XCTAssertEqual(scoped.reply.totalLines, 3)
            XCTAssertEqual(scoped.returnedLineCount, 1)
            XCTAssertEqual(scoped.reply.content, "second\n")
        }
    }

    private static func scope() -> ToolResultDTOs.WorktreeScopeDTO {
        ToolResultDTOs.WorktreeScopeDTO(
            kind: "session_bound_worktree",
            displayIdentity: "logical_canonical_root",
            effectiveIdentity: "bound_worktree_root",
            rootMappings: [
                .init(
                    logicalRootName: "Project",
                    logicalRootPath: "Project",
                    effectiveRootName: "project-agent",
                    effectiveRootPath: "session-bound",
                    worktreeID: "wt_123",
                    worktreeName: "project-agent",
                    branch: "feature/demo",
                    label: "Demo Worktree"
                )
            ]
        )
    }

    private static func assertScopeBlock(in text: String) {
        XCTAssertTrue(text.contains("session-bound worktree"), text)
        XCTAssertTrue(text.contains("Displayed paths use logical/canonical roots"), text)
        XCTAssertTrue(text.contains("`Project`"), text)
        XCTAssertFalse(text.contains("/repo/project"), text)
        XCTAssertFalse(text.contains("/tmp/worktrees/project-agent"), text)
        XCTAssertTrue(text.contains("wt_123"), text)
        XCTAssertTrue(text.contains("branch `feature/demo`"), text)
        XCTAssertTrue(text.contains("label `Demo Worktree`"), text)
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    private static func mergeDTO(
        status: String,
        conflictFiles: [String]? = nil,
        nextActions: [String]? = nil
    ) -> ToolResultDTOs.ManageWorktreeReplyDTO.MergeDTO {
        .init(
            status: status,
            operationID: "merge_123",
            sessionID: "session_123",
            source: mergeEndpointDTO(label: "feature", path: "/tmp/repo-feature", branch: "feature/demo"),
            target: mergeEndpointDTO(label: "main", path: "/tmp/repo-main", branch: "main"),
            mergeBase: "1111111",
            sourceHead: "2222222",
            targetHeadBefore: "3333333",
            visualization: .init(
                requested: true,
                limit: 24,
                text: "target main\nsource feature",
                lines: ["target main", "source feature"],
                sourceWorktreeID: "wt_feature",
                targetWorktreeID: "wt_main",
                source: "manage_worktree.preview"
            ),
            preflight: .init(
                blocked: false,
                blockers: [],
                conflictPrediction: .init(status: "clean", files: [], message: nil)
            ),
            summary: .init(commits: 2, files: 4, insertions: 20, deletions: 5),
            artifacts: .init(
                snapshotID: "snapshot_123",
                snapshotDirectory: "/tmp/snapshot",
                manifestPath: "/tmp/snapshot/MAP.txt",
                mapPath: "/tmp/snapshot/MAP.txt",
                allPatchPath: "/tmp/snapshot/all.patch",
                sidecarPath: "/tmp/snapshot/merge_preview.json"
            ),
            conflictFiles: conflictFiles,
            nextActions: nextActions ?? ["Apply after approval: manage_worktree {\"op\":\"apply\",\"operation_id\":\"merge_123\",\"confirm_preview\":true}"]
        )
    }

    private static func mergeEndpointDTO(
        label: String,
        path: String,
        branch: String?
    ) -> ToolResultDTOs.ManageWorktreeReplyDTO.MergeDTO.EndpointDTO {
        .init(
            worktreeID: "wt_\(label)",
            repoKey: "repo-123",
            path: path,
            name: label,
            branch: branch,
            head: "0000000000000000000000000000000000000000",
            shortHead: "0000000",
            isMain: label == "main",
            label: label
        )
    }

    private static func worktreeDTO() -> ToolResultDTOs.ManageWorktreeReplyDTO.WorktreeDTO {
        .init(
            worktreeID: "wt_feature",
            specifier: "@id:wt_feature",
            path: "/tmp/repo-feature",
            gitDir: "/tmp/repo/.git/worktrees/repo-feature",
            name: "repo-feature",
            branch: "feature/demo",
            head: "abcdef0",
            isMain: false,
            isCurrent: true,
            isDetached: false,
            isLocked: false,
            lockReason: nil,
            isPrunable: false,
            prunableReason: nil,
            visual: .init(label: "demo", colorHex: "#2563EB", iconName: "circle.fill", markerStyle: "ring"),
            status: nil
        )
    }

    private static func listWorktreeDTO() -> ToolResultDTOs.ManageWorktreeReplyDTO.WorktreeDTO {
        .init(
            worktreeID: "wt_123",
            specifier: "@id:wt_123",
            path: "/tmp/repo-wt",
            gitDir: "/tmp/repo/.git/worktrees/repo-wt",
            name: "repo-wt",
            branch: "feature/demo",
            head: "abcdef0",
            isMain: false,
            isCurrent: true,
            isDetached: false,
            isLocked: false,
            lockReason: nil,
            isPrunable: false,
            prunableReason: nil,
            visual: .init(label: "demo", colorHex: "#2563EB", iconName: "circle.fill", markerStyle: "ring"),
            status: .init(staged: 1, modified: 2, untracked: 3, isDirty: true)
        )
    }

    private static func bindingDTO(id: String, worktreeID: String) -> ToolResultDTOs.ManageWorktreeReplyDTO.BindingDTO {
        .init(
            id: id,
            repositoryID: "gitrepo_123",
            repoKey: "repo-123",
            logicalRootPath: "/tmp/repo",
            logicalRootName: "Repo",
            worktreeID: worktreeID,
            worktreeRootPath: "/tmp/repo-feature",
            worktreeName: "repo-feature",
            branch: "feature/demo",
            head: "abcdef0",
            visualLabel: "demo",
            visualColorHex: "#2563EB",
            boundAt: "2026-05-22T00:00:00Z",
            source: "manage_worktree.bind"
        )
    }

    func testHistoryFormatterShowsFilesTouchedTruncation() throws {
        struct HistorySession: Encodable {
            let session_id = "s1"
            let session_name = "Big Session"
            let workspace_name = "Repo"
            let active_duration_seconds = 12
            let turn_count = 3
            let files_touched = ["A.swift", "B.swift", "C.swift"]
            let files_touched_count = 5
        }

        struct HistoryList: Encodable {
            let total_sessions = 1
            let truncated = false
            let sessions_scanned = 1
            let scan_truncated = false
            let skipped_workspaces: [String] = []
            let sessions = [HistorySession()]
        }

        let text = try Self.onlyText(ToolOutputFormatter.formatHistory(
            args: ["op": .string("list_sessions")],
            value: Self.value(HistoryList())
        ))
        XCTAssertTrue(text.contains("## History Sessions"))
        XCTAssertTrue(text.contains("Big Session"))
        XCTAssertTrue(text.contains("files: A.swift, B.swift, C.swift (+2 more)"))
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"))
    }

    func testHistoryFormatterShowsSearchFollowUpIdentifiersAndRequest() throws {
        struct HistoryMatch: Encodable {
            let session_id = "66A50D12-0000-0000-0000-000000000000"
            let session_name = "History polish"
            let workspace_name = "RepoPrompt"
            let turn_index = 4
            let role = "assistant"
            let timestamp = "2026-07-05T06:00:00Z"
            let snippet = "cache warmed and search returned quickly"
            let source = "activity"
            let turn_request_text = "what is the speed improvement?"
        }

        struct HistorySearch: Encodable {
            let total_matches = 1
            let truncated = false
            let sessions_scanned = 1
            let scan_truncated = false
            let skipped_workspaces: [String] = []
            let results = [HistoryMatch()]
        }

        let text = try Self.onlyText(ToolOutputFormatter.formatHistory(
            args: ["op": .string("search")],
            value: Self.value(HistorySearch())
        ))
        XCTAssertTrue(text.contains("`66A50D12-0000-0000-0000-000000000000` **History polish** turn 4 [activity] assistant @ 2026-07-05T06:00:00Z"))
        XCTAssertTrue(text.contains("request: what is the speed improvement?"))
    }

    func testHistoryFormatterLabelsStaleIndexSkipsPrecisely() throws {
        struct HistoryList: Encodable {
            let total_sessions = 1
            let truncated = false
            let sessions_scanned = 1
            let scan_truncated = false
            let skipped_workspaces = [
                "stale index schema v2: 9693",
                "stale index schema v1: 37"
            ]
            let sessions: [String] = []
        }

        let text = try Self.onlyText(ToolOutputFormatter.formatHistory(
            args: ["op": .string("list_sessions")],
            value: Self.value(HistoryList())
        ))
        XCTAssertTrue(text.contains("- **Skipped stale session indexes**: v2: 9693; v1: 37"))
        XCTAssertFalse(text.contains("Skipped workspaces"))
    }

    func testSessionAdminInventoryPreviewPreservesCountsCoverageAndStructuredRows() throws {
        let cases: [(label: String, total: Int, returned: Int, totalComplete: Bool, historyComplete: Bool, endpointsComplete: Bool, truncated: Bool)] = [
            ("complete selected records with incomplete endpoints", 97, 97, true, true, false, false),
            ("incomplete zero", 0, 0, false, false, false, false),
            ("row limit with complete coverage", 97, 1, true, true, true, true)
        ]
        for scenario in cases {
            let rows: [Value] = (0 ..< scenario.returned).map { index in
                .object([
                    "session_id": .string("session-\(index)"),
                    "name": .string(String(repeating: "Long session title 日本語 ", count: 16)),
                    "state": .string("unknown")
                ])
            }
            let value: Value = .object([
                "result": .string("ok"),
                "total": .int(scenario.total),
                "total_complete": .bool(scenario.totalComplete),
                "history_complete": .bool(scenario.historyComplete),
                "endpoints_complete": .bool(scenario.endpointsComplete),
                "truncated": .bool(scenario.truncated),
                "sessions": .array(rows)
            ])
            let args: [String: Value] = ["op": .string("inventory")]
            let text = try Self.onlyText(ToolOutputFormatter.buildContentBlocks(
                toolName: "session_admin", args: args, result: value, emitResources: false
            ))
            // The observed provider failure retained only this preview of a 97-row response.
            let preview = String(decoding: text.utf8.prefix(2000), as: UTF8.self)
            XCTAssertTrue(preview.contains("\(scenario.total) matching session identities"), scenario.label)
            XCTAssertTrue(preview.contains("\(scenario.returned) rows returned"), scenario.label)
            XCTAssertTrue(preview.contains("total_complete=\(scenario.totalComplete)"), scenario.label)
            XCTAssertTrue(preview.contains("history_complete=\(scenario.historyComplete)"), scenario.label)
            XCTAssertTrue(preview.contains("endpoints_complete=\(scenario.endpointsComplete)"), scenario.label)
            XCTAssertTrue(preview.contains("Row-limit truncated=\(scenario.truncated)"), scenario.label)
            XCTAssertTrue(preview.contains("not the number of visible rows"), scenario.label)
            XCTAssertEqual(preview.contains("does not prove an empty workspace"), !scenario.totalComplete, scenario.label)
            XCTAssertEqual(preview.contains("row limit omitted matches"), scenario.truncated, scenario.label)

            let jsonFence = try XCTUnwrap(text.range(of: "```json\n"), scenario.label)
            let jsonStart = jsonFence.upperBound
            let jsonEnd = try XCTUnwrap(text.range(of: "\n```", options: .backwards), scenario.label).lowerBound
            let decoded = try JSONDecoder().decode(Value.self, from: Data(text[jsonStart ..< jsonEnd].utf8))
            XCTAssertEqual(decoded, value, "The summary must preserve every structured row and coverage flag: \(scenario.label)")
            let summary = text[..<jsonFence.lowerBound]
            XCTAssertLessThan(summary.utf8.count, 2000, scenario.label)

            let raw = try Self.onlyText(ToolOutputFormatter.buildContentBlocks(
                toolName: "session_admin", args: args.merging(["_rawJSON": .bool(true)]) { _, new in new },
                result: value, emitResources: false
            ))
            XCTAssertEqual(try JSONDecoder().decode(Value.self, from: Data(raw.utf8)), value, scenario.label)
            XCTAssertEqual(String(text[jsonStart ..< jsonEnd]), raw, scenario.label)
        }
    }

    func testSessionAdminNonInventoryResponseUsesCompactJSON() throws {
        let value: Value = .object([
            "result": .string("denied"),
            "reason": .string("Review \n /tmp/example"),
            "capabilities": .array([.string("observe"), .string("organize")])
        ])
        let text = try Self.onlyText(ToolOutputFormatter.buildContentBlocks(
            toolName: "session_admin", args: ["op": .string("scope_status")], result: value, emitResources: false
        ))

        XCTAssertEqual(try JSONDecoder().decode(Value.self, from: Data(text.utf8)), value)
        XCTAssertFalse(text.contains("\n"))
    }

    func testIncompleteHistoryScansNeverImplyAnEmptyWorkspace() throws {
        for (scanTruncated, skipped) in [(true, [String]()), (false, ["stale index schema v2: 1"]), (false, [])] {
            let incomplete = scanTruncated || !skipped.isEmpty
            let list = HistoryListSessionsReply(
                totalSessions: 0, truncated: false, sessionsScanned: 0,
                scanTruncated: scanTruncated, scanDiagnostics: nil, totalsAreLowerBounds: nil,
                skippedWorkspaces: skipped, sessions: []
            )
            let search = HistorySearchReply(
                totalMatches: 0, truncated: false, scanTruncated: scanTruncated,
                scanDiagnostics: nil, totalsAreLowerBounds: nil, sessionsScanned: 0,
                skippedWorkspaces: skipped, results: []
            )
            let time = HistoryTimeReply(
                totalSessions: 0, totalActiveDurationSeconds: 0, truncated: false, sessionsScanned: 0,
                scanTruncated: scanTruncated, scanDiagnostics: nil, totalsAreLowerBounds: nil,
                skippedWorkspaces: skipped, groups: []
            )
            for (op, reply) in [("list_sessions", HistoryToolReply.listSessions(list)), ("search", .search(search)), ("time", .time(time))] {
                let value = try MCPHistoryToolProvider.encode(reply)
                XCTAssertEqual(value.objectValue?["scan_complete"], incomplete ? .bool(false) : nil)
                if incomplete {
                    XCTAssertEqual(value.objectValue?["totals_are_lower_bounds"], .bool(true))
                    XCTAssertTrue(try XCTUnwrap(value.objectValue?["scan_note"]?.stringValue).contains("No matches does not prove"))
                } else {
                    XCTAssertNil(value.objectValue?["scan_note"])
                }
                let text = try Self.onlyText(ToolOutputFormatter.formatHistory(args: ["op": .string(op)], value: value))
                XCTAssertEqual(text.contains("Scan completeness"), incomplete, op)
                if incomplete {
                    XCTAssertTrue(text.contains("No matches does not establish"), op)
                    XCTAssertFalse(text.contains("No matching sessions found"), op)
                    XCTAssertFalse(text.contains("No matching turns found"), op)
                    XCTAssertTrue(text.contains("⚠️"), op)
                } else if op != "time" {
                    XCTAssertTrue(text.contains("No matching"), op)
                }
            }
        }
    }

    func testHistoryFormatterShowsGetSessionWindow() throws {
        struct Entry: Encodable {
            let role = "assistant"
            let timestamp = "2026-07-05T06:00:00Z"
            let text = "Candidate issue: missing smoke coverage"
            let truncated = false
        }

        struct TokenUsage: Encodable {
            let run_id = "run-123"
            let input_tokens = 120
            let output_tokens = 30
        }

        struct Turn: Encodable {
            let turn_index = 4
            let started_at = "2026-07-05T06:00:00Z"
            let request_text = "Find unfiled issues"
            let tool_call_summary = "file_search success ×2"
            let run_ids = ["run-123"]
            let token_usage = [TokenUsage()]
            let entries = [Entry()]
            let truncated = false
        }

        struct TokenUsageSummary: Encodable {
            let provider_input_tokens = 120
            let provider_output_tokens = 30
            let attributed_run_count = 1
        }

        struct HistoryGetSession: Encodable {
            let session_id = "66A50D12-0000-0000-0000-000000000000"
            let session_name = "History polish"
            let workspace_name = "RepoPrompt"
            let total_turns = 12
            let returned_turn_start = 3
            let returned_turn_end = 5
            let truncated = true
            let token_usage_summary = TokenUsageSummary()
            let turns = [Turn()]
        }

        let text = try Self.onlyText(ToolOutputFormatter.formatHistory(
            args: ["op": .string("get_session")],
            value: Self.value(HistoryGetSession())
        ))
        XCTAssertTrue(text.contains("## History Session ✅"))
        XCTAssertTrue(text.contains("`66A50D12-0000-0000-0000-000000000000` **History polish**"))
        XCTAssertTrue(text.contains("**Turns**: 3–5 of 12"))
        XCTAssertTrue(text.contains("**Request**: Find unfiled issues"))
        XCTAssertTrue(text.contains("**Tools**: file_search success ×2"))
        XCTAssertTrue(text.contains("**Provider tokens**: input 120, output 30 • attributed runs: 1"))
        XCTAssertTrue(text.contains("**Run IDs**: run-123"))
        XCTAssertTrue(text.contains("**Token usage** (`run-123`): input 120, output 30"))
        XCTAssertTrue(text.contains("**assistant** @ 2026-07-05T06:00:00Z: Candidate issue: missing smoke coverage"))
    }

    // MARK: - agent_run snapshot contract additions (#399 / #400)

    func testAgentRunUnboundChildUnderBoundParentRendersStateAndWarning() throws {
        let value: Value = .object([
            "session_id": .string("child-1"),
            "status": .string("running"),
            "worktree_binding_state": .string("unbound"),
            "worktree": .null,
            "worktree_bindings": .array([]),
            "parent_worktree_bound": .bool(true),
            "worktree_binding_warning": .string("This child session is not bound to a worktree although its parent session is."),
            "session": .object(["id": .string("child-1"), "name": .string("Probe"), "parent_session_id": .string("parent-1")])
        ])
        let text = try Self.onlyText(ToolOutputFormatter.formatAgentRun(args: ["op": .string("start")], value: value))
        XCTAssertTrue(text.contains("- Worktree: **unbound**"), text)
        XCTAssertTrue(text.contains("⚠️ Worktree binding: This child session is not bound to a worktree"), text)
    }

    func testAgentRunBoundOrUnknownStateDoesNotRenderUnboundLine() throws {
        let unknown: Value = .object([
            "session_id": .string("s"), "status": .string("running"),
            "worktree_binding_state": .string("unknown"),
            "session": .object(["id": .string("s"), "name": .null])
        ])
        let unknownText = try Self.onlyText(ToolOutputFormatter.formatAgentRun(args: ["op": .string("poll")], value: unknown))
        XCTAssertFalse(unknownText.contains("Worktree:"), unknownText)

        let bound: Value = .object([
            "session_id": .string("s"), "status": .string("running"),
            "worktree_binding_state": .string("bound"),
            "worktree": .object(["worktree_id": .string("wt_1"), "branch": .string("task/x"), "worktree_root_path": .string("/tmp/x")]),
            "session": .object(["id": .string("s"), "name": .null])
        ])
        let boundText = try Self.onlyText(ToolOutputFormatter.formatAgentRun(args: ["op": .string("poll")], value: bound))
        XCTAssertTrue(boundText.contains("- Worktree: **task/x**"), boundText)
        XCTAssertFalse(boundText.contains("**unbound**"), boundText)
    }

    func testAgentRunTruncatedAssistantTextRendersNoticeWithTranscriptHint() throws {
        let value: Value = .object([
            "session_id": .string("s"), "status": .string("completed"),
            "assistant_text": .string("head of a long reply… [assistant_text truncated]"),
            "assistant_text_truncated": .bool(true),
            "assistant_text_characters": .int(123_456),
            "session": .object(["id": .string("s"), "name": .null])
        ])
        let text = try Self.onlyText(ToolOutputFormatter.formatAgentRun(args: ["op": .string("wait")], value: value))
        XCTAssertTrue(text.contains("**Output**"), text)
        XCTAssertTrue(text.contains("assistant_text truncated of 123456 characters; use `agent_manage get_log`"), text)
    }

    private static func value(_ value: some Encodable) throws -> Value {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(Value.self, from: data)
    }

    private static func onlyText(_ blocks: [MCP.Tool.Content]) throws -> String {
        let first = try XCTUnwrap(blocks.first)
        guard case let .text(text, _, _) = first else {
            XCTFail("Expected text content")
            return ""
        }
        return text
    }

    private struct AgentRunSnapshot: Encodable {
        let op: String
        let status: String
        let sessionID: String
        let runID: String
        let session: Session
        let worktreeBindings: [WorktreeBinding]

        private enum CodingKeys: String, CodingKey {
            case op, status, session
            case sessionID = "session_id"
            case runID = "run_id"
            case worktreeBindings = "worktree_bindings"
        }
    }

    private struct Session: Encodable {
        let name: String
    }

    private struct WorktreeBinding: Encodable {
        let worktreeID: String
        let worktreeRootPath: String
        let worktreeName: String
        let branch: String
        let logicalRootName: String
        let logicalRootPath: String
        let visualLabel: String
        let visualColorHex: String
        let unavailable: Bool

        private enum CodingKeys: String, CodingKey {
            case branch, unavailable
            case worktreeID = "worktree_id"
            case worktreeRootPath = "worktree_root_path"
            case worktreeName = "worktree_name"
            case logicalRootName = "logical_root_name"
            case logicalRootPath = "logical_root_path"
            case visualLabel = "visual_label"
            case visualColorHex = "visual_color_hex"
        }
    }
}

// MARK: - agent_run snapshot truncation round-trip (#399, follow-up to #1598)

/// Follow-up to #1598 (#399): the app's wait decoration decodes an already-published snapshot
/// and publishes it again. That round-trip must keep `assistant_text`, its truncation flag, and
/// the original character count stable, and suppressing the preview must drop all three.
@MainActor
final class AgentRunMCPSnapshotTruncationRoundTripTests: XCTestCase {
    func testOversizedSingleWaitRedecorationKeepsTruncationMetadataAcrossRepeatedRoundTrips() async throws {
        let service = Self.makeService()
        let agentModeVM = Self.makeAgentModeViewModel()
        let cases: [(label: String, text: String, characters: Int)] = [
            ("ascii", String(repeating: "x", count: 160_000), 160_000),
            ("byte-only", String(repeating: "👍🏽", count: 10000), 10000),
            ("single grapheme", "e" + String(repeating: "\u{0301}", count: 40000), 1)
        ]
        for (label, text, characters) in cases {
            var published = Self.snapshot(status: .completed, preview: text).asObject()
            published["_meta"] = .object(["wait_result": .string("completed")])
            let first = published
            var current = Value.object(published)
            for round in 1 ... 3 {
                current = try await service.test_finalDecoratedSingleWaitValue(from: current, agentModeVM: agentModeVM)
                let object = try XCTUnwrap(current.objectValue)
                let context = "\(label) round \(round)"
                XCTAssertEqual(object["_meta"]?.objectValue?["wait_result"], .string("completed"), context)
                XCTAssertEqual(object["assistant_text"], first["assistant_text"], context)
                XCTAssertTrue(
                    object["assistant_text"]?.stringValue?.hasSuffix(AgentRunMCPSnapshot.assistantTextTruncationMarker) == true,
                    context
                )
                XCTAssertEqual(object["assistant_text_truncated"], .bool(true), context)
                XCTAssertEqual(object["assistant_text_characters"]?.intValue, characters, context)
                XCTAssertLessThanOrEqual(
                    object["assistant_text"]?.stringValue?.utf8.count ?? .max,
                    AgentRunMCPSnapshot.assistantTextUTF8ByteLimit,
                    context
                )
            }
        }
    }

    func testDecodedSnapshotCarriesExplicitTruncationState() throws {
        let service = Self.makeService()
        let truncated = try service.test_decodeSnapshot(
            from: .object(Self.snapshot(status: .completed, preview: String(repeating: "y", count: 40000)).asObject())
        )
        XCTAssertEqual(truncated.latestAssistantPreviewTotalCharacters, 40000)

        let verbatim = try service.test_decodeSnapshot(
            from: .object(Self.snapshot(status: .completed, preview: "Short reply.").asObject())
        )
        XCTAssertNil(verbatim.latestAssistantPreviewTotalCharacters)
    }

    func testQueuedSteerReceiptCannotReportAnAlreadyCompletedPredecessorAsItsAnswer() throws {
        let service = Self.makeService()
        let previous = Self.snapshot(status: .completed, preview: "Previous answer")
        for delivery in [AgentMCPInstructionDispatch.queuedFollowUp, .queuedClaudeInterrupt, .queuedACPInterrupt] {
            let receipt = service.decoratedRunValue(snapshot: previous, delivery: delivery, isDispatchReceipt: true)
            let object = try XCTUnwrap(receipt.objectValue)
            XCTAssertEqual(object["_meta"]?.objectValue?["delivery"], .string(delivery.rawValue))
            Self.assertNoAssistantText(object, delivery.rawValue)
        }
        let completed = service.decoratedRunValue(snapshot: previous, delivery: .queuedFollowUp)
        XCTAssertEqual(completed.objectValue?["assistant_text"], .string("Previous answer"))
    }

    func testSuppressedPreviewDropsTruncationMetadata() async throws {
        let service = Self.makeService()
        let running = Self.snapshot(status: .running, preview: String(repeating: "r", count: 40000))
        var delivered = running.asObject()
        delivered["_meta"] = .object([
            "wake_reason": .string(AgentRunSessionStore.WakeReason.instructionDelivered.rawValue),
            "wait_result": .string("woken")
        ])
        let finalized = try await service.test_finalDecoratedSingleWaitValue(
            from: .object(delivered),
            agentModeVM: Self.makeAgentModeViewModel()
        )
        let redecorated = try XCTUnwrap(finalized.objectValue)
        Self.assertNoAssistantText(redecorated, "single wait suppression")
        XCTAssertEqual(redecorated["_meta"]?.objectValue?["wait_result"], .string("woken"))

        let interrupt = try XCTUnwrap(AgentRunMCPToolService.test_decoratedMultiWaitInterruptValue(
            sessionIDs: [running.sessionID],
            snapshots: [running],
            pendingSessionIDs: [running.sessionID],
            interruptedSessionID: running.sessionID
        ).objectValue)
        Self.assertNoAssistantText(interrupt, "multi-wait interrupt")
        for entry in interrupt["snapshots"]?.arrayValue ?? [] {
            try Self.assertNoAssistantText(XCTUnwrap(entry.objectValue), "multi-wait interrupt snapshot")
        }
    }

    // MARK: - Helpers

    private static func assertNoAssistantText(_ object: [String: Value], _ label: String) {
        XCTAssertNil(object["assistant_text"], label)
        XCTAssertNil(object["assistant_text_truncated"], label)
        XCTAssertNil(object["assistant_text_characters"], label)
    }

    private static func snapshot(status: AgentRunMCPSnapshot.Status, preview: String) -> AgentRunMCPSnapshot {
        AgentRunMCPSnapshot(
            sessionID: UUID(),
            runID: UUID(),
            tabID: UUID(),
            sessionName: "Child",
            agentRaw: "claudeCode",
            agentDisplayName: "Claude Code",
            modelRaw: "sonnet",
            reasoningEffortRaw: nil,
            status: status,
            statusText: nil,
            latestAssistantPreview: preview,
            interaction: nil,
            transcriptItemCount: 3,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            parentSessionID: nil,
            failureReason: nil,
            worktreeBindings: [],
            activeWorktreeMerges: []
        )
    }

    private static func makeAgentModeViewModel() -> AgentModeViewModel {
        AgentModeViewModel(
            testWindowID: -991,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Truncation round-trip tests must not start a Codex session")
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
    }

    private static func makeService() -> AgentRunMCPToolService {
        AgentRunMCPToolService(
            toolName: MCPWindowToolName.agentRun,
            captureRequestMetadata: {
                MCPServerViewModel.RequestMetadata(
                    connectionID: UUID(),
                    clientName: "agent-run-truncation-round-trip-tests",
                    windowID: 1
                )
            },
            requireTargetWindow: { throw MCPError.internalError("not used by round-trip tests") },
            resolveRequestedTabID: { _ in nil },
            resolveSpawnParentSourceTabID: { _ in nil },
            resolveSpawnParentSessionID: { _, _ in nil },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            startRun: { _, _, _, _, _, _, _, _, _, _, _, _, _ in
                throw MCPError.internalError("startRun is not used by round-trip tests")
            }
        )
    }
}
