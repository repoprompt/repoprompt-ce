import Foundation

/// Canonical two-state workspace lifecycle model (#2060 Phase 5).
///
/// Collapses overlapping legacy lifecycle flags (`isSystemWorkspace`, `isEphemeral`,
/// `isSavedWorkspace`, `consolidatedIntoWorkspaceID`) into persisted saved workspaces
/// (with optional `isHiddenInMenus`) vs. scratch/temporary sessions, while preserving
/// lossless forward migration from legacy `workspace.json` documents.
public enum WorkspaceLifecycleKind: String, Codable, Equatable, Hashable, Sendable {
    /// Persisted user workspace in the workspace library (may optionally be hidden in menus).
    case saved
    /// Non-persisted ephemeral scratch session or unmanaged temporary worktree session.
    case scratch

    public static func classify(
        isEphemeral: Bool,
        isSavedWorkspace: Bool?,
        repoPaths: [String]
    ) -> WorkspaceLifecycleKind {
        if isEphemeral { return .scratch }
        if let isSavedWorkspace { return isSavedWorkspace ? .saved : .scratch }
        let isManagedTemporaryRoot = !repoPaths.isEmpty && repoPaths.allSatisfy { rawPath in
            let path = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL.path
            let components = URL(fileURLWithPath: path).pathComponents
            return path.hasPrefix("/tmp/") || path.hasPrefix("/private/tmp/")
                || path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path + "/")
                || components.contains(".repoprompt-worktrees")
                || zip(components, components.dropFirst()).contains { $0 == ".codex" && $1 == "worktrees" }
        }
        return isManagedTemporaryRoot ? .scratch : .saved
    }
}

public struct WorkspaceDuplicateGroupSummary: Identifiable, Equatable, Sendable {
    public struct DuplicateWorkspaceRow: Identifiable, Equatable, Sendable {
        public let id: Int
        public let workspaceID: UUID
        public let name: String
        public let windowIDs: [Int]

        public init(id: Int, workspaceID: UUID, name: String, windowIDs: [Int]) {
            self.id = id
            self.workspaceID = workspaceID
            self.name = name
            self.windowIDs = windowIDs
        }
    }

    public let id: String
    public let normalizedRepoPaths: [String]
    public let canonicalWorkspaceID: UUID
    public let canonicalWorkspaceName: String
    public let duplicateWorkspaceIDs: [UUID]
    public let duplicateWorkspaceNames: [String]
    public let windowIDsByWorkspaceID: [UUID: [Int]]

    public init(
        id: String,
        normalizedRepoPaths: [String],
        canonicalWorkspaceID: UUID,
        canonicalWorkspaceName: String,
        duplicateWorkspaceIDs: [UUID],
        duplicateWorkspaceNames: [String],
        windowIDsByWorkspaceID: [UUID: [Int]]
    ) {
        self.id = id
        self.normalizedRepoPaths = normalizedRepoPaths
        self.canonicalWorkspaceID = canonicalWorkspaceID
        self.canonicalWorkspaceName = canonicalWorkspaceName
        self.duplicateWorkspaceIDs = duplicateWorkspaceIDs
        self.duplicateWorkspaceNames = duplicateWorkspaceNames
        self.windowIDsByWorkspaceID = windowIDsByWorkspaceID
    }

    /// A value snapshot for display. Ordinal IDs keep repeated recovered workspace IDs distinct.
    public var duplicateWorkspaceRows: [DuplicateWorkspaceRow] {
        zip(duplicateWorkspaceIDs, duplicateWorkspaceNames).enumerated().map { entry in
            let (workspaceID, name) = entry.element
            return DuplicateWorkspaceRow(
                id: entry.offset,
                workspaceID: workspaceID,
                name: name,
                windowIDs: windowIDsByWorkspaceID[workspaceID] ?? []
            )
        }
    }
}

public struct WorkspaceDuplicateCleanupSkippedItem: Equatable, Sendable {
    public let workspaceID: UUID
    public let workspaceName: String
    public let windowID: Int?
    public let reason: String

    public init(
        workspaceID: UUID,
        workspaceName: String,
        windowID: Int?,
        reason: String
    ) {
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.windowID = windowID
        self.reason = reason
    }
}

public struct WorkspaceDuplicateCleanupResult: Equatable, Sendable {
    public let groupsDetected: Int
    public let groupsConsolidated: Int
    public let reassignedWindowIDs: [Int]
    public let retiredWorkspaceIDs: [UUID]
    public let skipped: [WorkspaceDuplicateCleanupSkippedItem]
    public let backupURL: URL?

    public init(
        groupsDetected: Int,
        groupsConsolidated: Int,
        reassignedWindowIDs: [Int],
        retiredWorkspaceIDs: [UUID],
        skipped: [WorkspaceDuplicateCleanupSkippedItem],
        backupURL: URL?
    ) {
        self.groupsDetected = groupsDetected
        self.groupsConsolidated = groupsConsolidated
        self.reassignedWindowIDs = reassignedWindowIDs
        self.retiredWorkspaceIDs = retiredWorkspaceIDs
        self.skipped = skipped
        self.backupURL = backupURL
    }
}

/// Per-tab overrides for Context Builder (prompt overrides only for now)
public struct ContextBuilderOverrides: Codable, Equatable, Sendable {
    public var useOverridePrompt: Bool
    public var overridePromptText: String

    public init(useOverridePrompt: Bool = false, overridePromptText: String = "") {
        self.useOverridePrompt = useOverridePrompt
        self.overridePromptText = overridePromptText
    }
}

public struct ContextBuilderTabConfig: Codable, Equatable, Sendable {
    public var instructions: String = ""

    /// Selected follow-up type for analysis (plan/review/question)
    public var followUpTypeRaw: String? = nil
    /// Selected Context Builder prompt IDs for this tab
    public var selectedContextBuilderPromptIDs: [UUID] = []

    private enum CodingKeys: String, CodingKey {
        case instructions
        case followUpTypeRaw
        case selectedContextBuilderPromptIDs
    }

    public init(
        instructions: String = "",
        followUpTypeRaw: String? = nil,
        selectedContextBuilderPromptIDs: [UUID] = []
    ) {
        self.instructions = instructions
        self.followUpTypeRaw = followUpTypeRaw
        self.selectedContextBuilderPromptIDs = selectedContextBuilderPromptIDs
    }
}
