import Foundation
import RepoPromptWorkspaceCore
import XCTest

final class WorkspaceCoreValueTypesTests: XCTestCase {
    func testWorkspaceColorNormalizationResolutionAndPickerOptions() {
        XCTAssertEqual(WorkspaceColor.normalizedID("  Teal \n"), "teal")
        XCTAssertEqual(WorkspaceColor.normalizedID("  future-color "), "future-color")
        XCTAssertNil(WorkspaceColor.normalizedID("   "))
        XCTAssertNil(WorkspaceColor.normalizedID(nil))

        XCTAssertEqual(WorkspaceColor.resolve("  BLUE "), .blue)
        XCTAssertEqual(WorkspaceColor.resolve("grey"), .grey)
        XCTAssertNil(WorkspaceColor.resolve("unknown-future-id"))
        XCTAssertNil(WorkspaceColor.resolve(nil))

        XCTAssertEqual(WorkspaceColor.grey.displayName, "Gray")
        XCTAssertEqual(WorkspaceColor.grey.accessibilityLabel, "Workspace color: Gray")
        XCTAssertEqual(WorkspaceColor.blue.lightHex, 0x0088FF)
        XCTAssertEqual(WorkspaceColor.blue.darkHex, 0x0091FF)
        XCTAssertEqual(WorkspaceColor.lime.displayName, "Mint")

        let options = WorkspaceColorPickerOption.options(selection: .green)
        XCTAssertEqual(options.count, WorkspaceColor.pickerColors().count + 1)
        XCTAssertFalse(options.contains { $0.color == .magenta })
        XCTAssertEqual(WorkspaceColorPickerOption.options(selection: .magenta).last?.color, .magenta)
        XCTAssertNil(options.first?.color)
        XCTAssertEqual(options.first?.label, "None")
        XCTAssertEqual(options.filter(\.isSelected).map(\.color), [.green])
    }

    func testWorkspaceStoragePreferenceIgnoresInheritedOutsideSandbox() throws {
        let suiteName = "WorkspaceCoreValueTypesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-sandbox-\(UUID().uuidString)", isDirectory: true)
        let outsidePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-outside-\(UUID().uuidString)", isDirectory: true).path
        let insidePath = sandboxRoot.appendingPathComponent("custom", isDirectory: true).path

        defaults.set(outsidePath, forKey: WorkspaceStoragePreference.key)
        XCTAssertEqual(
            WorkspaceStoragePreference.customStoragePath(defaults: defaults, environment: [:]),
            outsidePath
        )

        let envIgnoringOutside = [
            WorkspaceStoragePreference.testSandboxEnvironmentKey: sandboxRoot.path,
            WorkspaceStoragePreference.inheritedPreferenceEnvironmentKey: outsidePath
        ]
        XCTAssertNil(
            WorkspaceStoragePreference.customStoragePath(defaults: defaults, environment: envIgnoringOutside)
        )

        defaults.set(insidePath, forKey: WorkspaceStoragePreference.key)
        let envInsideSandbox = [
            WorkspaceStoragePreference.testSandboxEnvironmentKey: sandboxRoot.path,
            WorkspaceStoragePreference.inheritedPreferenceEnvironmentKey: insidePath
        ]
        XCTAssertEqual(
            WorkspaceStoragePreference.customStoragePath(defaults: defaults, environment: envInsideSandbox),
            insidePath
        )
    }

    func testDuplicateCleanupAndContextBuilderValueTypes() throws {
        let canonicalID = UUID()
        let duplicateID = UUID()
        let summary = WorkspaceDuplicateGroupSummary(
            id: "group-1",
            normalizedRepoPaths: ["/tmp/repo"],
            canonicalWorkspaceID: canonicalID,
            canonicalWorkspaceName: "Main",
            duplicateWorkspaceIDs: [duplicateID, duplicateID],
            duplicateWorkspaceNames: ["Dup A", "Dup B"],
            windowIDsByWorkspaceID: [duplicateID: [3, 7]]
        )

        let rows = summary.duplicateWorkspaceRows
        XCTAssertEqual(rows.map(\.id), [0, 1])
        XCTAssertEqual(rows.map(\.name), ["Dup A", "Dup B"])
        XCTAssertEqual(rows.map(\.windowIDs), [[3, 7], [3, 7]])

        let skipped = WorkspaceDuplicateCleanupSkippedItem(
            workspaceID: duplicateID,
            workspaceName: "Dup A",
            windowID: 3,
            reason: "busy"
        )
        let result = WorkspaceDuplicateCleanupResult(
            groupsDetected: 1,
            groupsConsolidated: 0,
            reassignedWindowIDs: [],
            retiredWorkspaceIDs: [],
            skipped: [skipped],
            backupURL: nil
        )
        XCTAssertEqual(result.skipped, [skipped])

        let promptID = UUID()
        let overrides = ContextBuilderOverrides(useOverridePrompt: true, overridePromptText: "Custom")
        let config = ContextBuilderTabConfig(
            instructions: "Inspect modules",
            followUpTypeRaw: "plan",
            selectedContextBuilderPromptIDs: [promptID]
        )

        let decodedOverrides = try JSONDecoder().decode(
            ContextBuilderOverrides.self,
            from: JSONEncoder().encode(overrides)
        )
        let decodedConfig = try JSONDecoder().decode(
            ContextBuilderTabConfig.self,
            from: JSONEncoder().encode(config)
        )
        XCTAssertEqual(decodedOverrides, overrides)
        XCTAssertEqual(decodedConfig, config)
    }

    func testWorkspaceLifecycleKindCollapsesLegacyFlags() {
        XCTAssertEqual(
            WorkspaceLifecycleKind.classify(isEphemeral: false, isSavedWorkspace: true, repoPaths: ["/Users/dev/project"]),
            .saved
        )
        XCTAssertEqual(
            WorkspaceLifecycleKind.classify(isEphemeral: true, isSavedWorkspace: true, repoPaths: ["/Users/dev/project"]),
            .scratch
        )
        XCTAssertEqual(
            WorkspaceLifecycleKind.classify(isEphemeral: false, isSavedWorkspace: false, repoPaths: ["/Users/dev/project"]),
            .scratch
        )
        XCTAssertEqual(
            WorkspaceLifecycleKind.classify(isEphemeral: false, isSavedWorkspace: nil, repoPaths: ["/tmp/scratch-repo"]),
            .scratch
        )
        XCTAssertEqual(
            WorkspaceLifecycleKind.classify(
                isEphemeral: false,
                isSavedWorkspace: nil,
                repoPaths: ["/Users/dev/.repoprompt-worktrees/repo/wt-1"]
            ),
            .scratch
        )
        XCTAssertEqual(
            WorkspaceLifecycleKind.classify(
                isEphemeral: false,
                isSavedWorkspace: true,
                repoPaths: ["/Users/dev/.repoprompt-worktrees/repo/wt-1"]
            ),
            .saved
        )
    }
}
