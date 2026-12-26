import Foundation
import OSLog
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// A single preset capturing which files/folders/prompts are included.
struct WorkspacePreset: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String

    var capturesFileSelection: Bool
    var capturesFileTreeExpansion: Bool
    var capturesSelectedPrompts: Bool

    var selectedFilePaths: [String]
    var expandedFolders: [String]
    var selectedPromptIDs: [UUID]

    var lastUpdated: Date

    /// Default init used by code
    init(
        id: UUID = UUID(),
        name: String,
        capturesFileSelection: Bool = true,
        capturesFileTreeExpansion: Bool = true,
        capturesSelectedPrompts: Bool = true,
        selectedFilePaths: [String] = [],
        expandedFolders: [String] = [],
        selectedPromptIDs: [UUID] = [],
        lastUpdated: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.capturesFileSelection = capturesFileSelection
        self.capturesFileTreeExpansion = capturesFileTreeExpansion
        self.capturesSelectedPrompts = capturesSelectedPrompts
        self.selectedFilePaths = selectedFilePaths
        self.expandedFolders = expandedFolders
        self.selectedPromptIDs = selectedPromptIDs
        self.lastUpdated = lastUpdated
    }

    /// Partial decoding approach to skip errors for mismatch or missing fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? WorkspaceDecodeSynthesis.mark(UUID())
        name = (try? c.decode(String.self, forKey: .name)) ?? "Unnamed Preset"
        capturesFileSelection = (try? c.decode(Bool.self, forKey: .capturesFileSelection)) ?? true
        capturesFileTreeExpansion = (try? c.decode(Bool.self, forKey: .capturesFileTreeExpansion)) ?? true
        capturesSelectedPrompts = (try? c.decode(Bool.self, forKey: .capturesSelectedPrompts)) ?? true
        selectedFilePaths = (try? c.decode([String].self, forKey: .selectedFilePaths)) ?? []
        expandedFolders = (try? c.decode([String].self, forKey: .expandedFolders)) ?? []
        selectedPromptIDs = (try? c.decode([UUID].self, forKey: .selectedPromptIDs)) ?? []
        lastUpdated = (try? c.decode(Date.self, forKey: .lastUpdated)) ?? WorkspaceDecodeSynthesis.mark(Date())
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case capturesFileSelection
        case capturesFileTreeExpansion
        case capturesSelectedPrompts
        case selectedFilePaths
        case expandedFolders
        case selectedPromptIDs
        case lastUpdated
    }
}

/// Records when workspace decoding synthesized values that are not a pure
/// function of the input bytes — `UUID()`/`Date()` fallbacks in the custom
/// decoders, and `normalizeComposeTabInvariants` creating a tab. Results that
/// synthesized values must not be memoized by the digest-keyed decode cache:
/// two distinct documents with identical minimal bytes previously received
/// independent identities, and must continue to.
enum WorkspaceDecodeSynthesis {
    /// Bound by `decodeWorkspace` for the duration of one decode; decodes
    /// outside that scope (other JSONDecoder call sites) leave it nil and
    /// `mark` is a no-op for them. Safe under `@unchecked Sendable` because
    /// each decode binds a fresh recorder and uses it only within that one
    /// synchronous call — adding detached/concurrent work inside the bound
    /// scope would require revisiting this.
    final class Recorder: @unchecked Sendable {
        var occurred = false
    }

    @TaskLocal static var recorder: Recorder?

    /// Marks the enclosing scoped decode as having synthesized a value, then
    /// returns the value. Use at every `UUID()`/`Date()` decode fallback.
    static func mark<T>(_ value: @autoclosure () -> T) -> T {
        recorder?.occurred = true
        return value()
    }
}

/// A stashed compose tab (stored for later retrieval)
struct StashedTab: Codable, Identifiable, Equatable {
    var id: UUID
    var tab: ComposeTabState
    var stashedAt: Date

    init(id: UUID = UUID(), tab: ComposeTabState, stashedAt: Date = Date()) {
        self.id = id
        self.tab = tab
        self.stashedAt = stashedAt
    }
}

/// A single Compose tab (auto-saved working state)
struct ComposeTabState: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var lastModified: Date
    var isPinned: Bool
    /// Explicitly ranked Agent pins precede unranked pins, which sort by recent activity.
    var pinnedOrder: Int?
    /// Optional sidebar group label for this tab's Agent session. nil means ungrouped.
    var sidebarGroup: String?
    /// Order of `sidebarGroup` among the workspace's groups, mirrored on every tab in the group.
    var sidebarGroupOrder: Int?
    /// Manual order of this tab within `sidebarGroup` when Custom Order is active.
    var sidebarGroupItemOrder: Int?
    /// User-chosen sidebar colour id for this tab's Agent session (`WorkspaceColor` ids); nil means
    /// None. Stored raw, so an id unknown to this build survives a re-save. Render through
    /// `sessionColor`.
    var color: String?
    var activeChatSessionID: UUID?
    /// Only New Session creates this unbound draft. Ordinary compose tabs, copies
    /// and provisional handoff carriers must never acquire first-send privileges.
    var isForegroundAgentDraft = false
    var activeAgentSessionID: UUID? {
        didSet {
            if activeAgentSessionID != nil { isForegroundAgentDraft = false }
        }
    }

    var selection: StoredSelection
    var expandedFolders: [String]

    var promptText: String
    var selectedMetaPromptIDs: [UUID]
    var activeSubView: FilesTab?
    var contextOverrides: ContextBuilderOverrides
    /// Active Context Builder tab config. Encodes/decodes under the legacy JSON key `discover`.
    var contextBuilder: ContextBuilderTabConfig

    static func nextDefaultName(in tabs: [Self]) -> String {
        let used = Set(tabs.compactMap { defaultTitleIndex($0.name) })
        let firstFree = (1 ... 999).first { !used.contains($0) }
        return "T\(firstFree ?? tabs.count + 1)"
    }

    static func defaultTitleIndex(_ name: String) -> Int? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.first == "T" || trimmed.first == "t" else { return nil }
        return Int(trimmed.dropFirst())
    }

    static func taskTitle(from prompt: String) -> String? {
        let pattern = #"^[ \t]*<taskname=(?:"([^"]*)"|'([^']*)'|([^/>]+?))\s*/?>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines]),
              let match = regex.firstMatch(in: prompt, range: NSRange(prompt.startIndex..., in: prompt)),
              let range = (1 ..< match.numberOfRanges).compactMap({ Range(match.range(at: $0), in: prompt) }).first else { return nil }
        let title = prompt[range].components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            .filter { !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
        return title.isEmpty ? nil : String(title.prefix(80))
    }

    /// Matches empty, placeholder, and T-number titles eligible for automatic naming.
    static func isDefaultName(_ name: String) -> Bool {
        if ChatSession.isPlaceholderName(name) { return true }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered == "agent session" || lowered == "new session" { return true }
        guard trimmed.count >= 2 else { return false }
        let prefix = trimmed.prefix(1)
        guard prefix == "T" || prefix == "t" else { return false }
        return Int(trimmed.dropFirst()) != nil
    }

    var hasDefaultName: Bool {
        Self.isDefaultName(name)
    }

    var sessionColor: WorkspaceColor? {
        WorkspaceColor.resolve(color)
    }

    init(
        id: UUID = UUID(),
        name: String = "T1",
        lastModified: Date = Date(),
        isPinned: Bool = false,
        pinnedOrder: Int? = nil,
        sidebarGroup: String? = nil,
        sidebarGroupOrder: Int? = nil,
        sidebarGroupItemOrder: Int? = nil,
        color: String? = nil,
        activeChatSessionID: UUID? = nil,
        activeAgentSessionID: UUID? = nil,
        selection: StoredSelection = .init(),
        expandedFolders: [String] = [],
        promptText: String = "",
        selectedMetaPromptIDs: [UUID] = [],
        activeSubView: FilesTab? = nil,
        contextOverrides: ContextBuilderOverrides = .init(),
        contextBuilder: ContextBuilderTabConfig = .init()
    ) {
        self.id = id
        self.name = name
        self.lastModified = lastModified
        self.isPinned = isPinned
        self.pinnedOrder = pinnedOrder
        self.sidebarGroup = sidebarGroup
        self.sidebarGroupOrder = sidebarGroupOrder
        self.sidebarGroupItemOrder = sidebarGroupItemOrder
        self.color = WorkspaceColor.normalizedID(color)
        self.activeChatSessionID = activeChatSessionID
        self.activeAgentSessionID = activeAgentSessionID
        self.selection = selection
        self.expandedFolders = expandedFolders
        self.promptText = promptText
        self.selectedMetaPromptIDs = selectedMetaPromptIDs
        self.activeSubView = activeSubView
        self.contextOverrides = contextOverrides
        self.contextBuilder = contextBuilder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? WorkspaceDecodeSynthesis.mark(UUID())
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "T1"
        lastModified = try c.decodeIfPresent(Date.self, forKey: .lastModified) ?? WorkspaceDecodeSynthesis.mark(Date())
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        pinnedOrder = try? c.decode(Int.self, forKey: .pinnedOrder)
        // Additive and optional like `pinnedOrder`: absent, malformed, or invalid names (empty,
        // multi-line, over-long) decode as ungrouped; valid names are trimmed like the ops write them.
        sidebarGroup = (try? c.decode(String.self, forKey: .sidebarGroup))
            .flatMap(DomainAgentSessionSidebarGroup.normalizedName)
        sidebarGroupOrder = sidebarGroup == nil ? nil : try? c.decode(Int.self, forKey: .sidebarGroupOrder)
        sidebarGroupItemOrder = sidebarGroup == nil ? nil : try? c.decode(Int.self, forKey: .sidebarGroupItemOrder)
        // Additive and optional: absent or malformed values decode as None.
        color = WorkspaceColor.normalizedID(try? c.decode(String.self, forKey: .color))
        activeChatSessionID = try c.decodeIfPresent(UUID.self, forKey: .activeChatSessionID)
        activeAgentSessionID = try c.decodeIfPresent(UUID.self, forKey: .activeAgentSessionID)
        isForegroundAgentDraft = activeAgentSessionID == nil && (try? c.decode(Bool.self, forKey: .isForegroundAgentDraft)) == true
        selection = (try? c.decodeIfPresent(StoredSelection.self, forKey: .selection)) ?? .init()
        expandedFolders = try c.decodeIfPresent([String].self, forKey: .expandedFolders) ?? []
        promptText = try c.decodeIfPresent(String.self, forKey: .promptText) ?? ""
        selectedMetaPromptIDs = try c.decodeIfPresent([UUID].self, forKey: .selectedMetaPromptIDs) ?? []
        activeSubView = try c.decodeIfPresent(FilesTab.self, forKey: .activeSubView)
        contextOverrides = try c.decodeIfPresent(ContextBuilderOverrides.self, forKey: .contextOverrides) ?? .init()
        contextBuilder = try c.decodeIfPresent(ContextBuilderTabConfig.self, forKey: .discover) ?? .init()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(lastModified, forKey: .lastModified)
        try c.encode(isPinned, forKey: .isPinned)
        try c.encodeIfPresent(pinnedOrder, forKey: .pinnedOrder)
        try c.encodeIfPresent(sidebarGroup, forKey: .sidebarGroup)
        try c.encodeIfPresent(sidebarGroupOrder, forKey: .sidebarGroupOrder)
        try c.encodeIfPresent(sidebarGroupItemOrder, forKey: .sidebarGroupItemOrder)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encodeIfPresent(activeChatSessionID, forKey: .activeChatSessionID)
        try c.encodeIfPresent(activeAgentSessionID, forKey: .activeAgentSessionID)
        if isForegroundAgentDraft, activeAgentSessionID == nil {
            try c.encode(true, forKey: .isForegroundAgentDraft)
        }
        try c.encode(selection, forKey: .selection)
        try c.encode(expandedFolders, forKey: .expandedFolders)
        try c.encode(promptText, forKey: .promptText)
        try c.encode(selectedMetaPromptIDs, forKey: .selectedMetaPromptIDs)
        try c.encodeIfPresent(activeSubView, forKey: .activeSubView)
        try c.encode(contextOverrides, forKey: .contextOverrides)
        try c.encode(contextBuilder, forKey: .discover)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case lastModified
        case isPinned
        case pinnedOrder
        case sidebarGroup
        case sidebarGroupOrder
        case sidebarGroupItemOrder
        case color
        case activeChatSessionID
        case activeAgentSessionID
        case isForegroundAgentDraft
        case selection
        case expandedFolders
        case promptText
        case selectedMetaPromptIDs
        case activeSubView
        case contextOverrides
        case discover
    }
}

/// A single workspace's data, describing a workspace: name, repo paths, presets, etc.
struct WorkspaceModel: Codable, Identifiable, Equatable {
    let id: UUID

    var schemaVersion: Int
    var dateModified: Date
    var customStoragePath: URL?

    /// Runtime-only witness supplied by the authority, never decoded from workspace bytes.
    private(set) var registeredDocumentURL: URL?
    private(set) var registeredStorageRoot: URL?

    func registered(at document: URL) -> Self {
        var copy = self
        copy.registeredDocumentURL = document.standardizedFileURL
        copy.registeredStorageRoot = Self.registeredStorageRoot(for: document, customStoragePath: customStoragePath)
        return copy
    }

    static func registeredStorageRoot(for document: URL, customStoragePath: URL?) -> URL? {
        let root = document.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
        if customStoragePath == nil, root.path != AppProfileLocations.current.workspaceRoot.standardizedFileURL.path,
           let selected = WorkspaceStoragePreference.customStoragePath(),
           root.path == AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: URL(fileURLWithPath: selected)).standardizedFileURL.path
        {
            return root
        }
        return nil
    }

    static func sessionWorkspace(from document: DomainWorkspaceDocument) throws -> Self {
        let workspace = try JSONDecoder().decode(Self.self, from: document.documentBytes)
        guard workspace.id == document.workspaceID else { throw CocoaError(.fileReadCorruptFile) }
        return workspace.registered(at: document.fileURL)
    }

    var isSystemWorkspace: Bool
    var isHiddenInMenus: Bool
    /// Library membership is independent of persistence: automation can retain history without
    /// occupying the user workspace list. nil preserves legacy classification until chosen.
    var isSavedWorkspace: Bool?
    /// The canonical workspace this recoverable duplicate was consolidated into.
    ///
    /// Distinct from `isHiddenInMenus`, which is a user-controlled visibility preference. A
    /// non-`nil` value retires this record from duplicate detection without deleting its unmerged
    /// sidecar data.
    var consolidatedIntoWorkspaceID: UUID?

    /// When true, the workspace is temporary and should not be persisted to disk
    var ephemeralFlag: Bool?

    var name: String
    var repoPaths: [String]

    /// Only the saved destination displayed for consent may be opened or joined.
    struct AgentOpenDestination: Equatable {
        let id: UUID
        let name: String
        let repoPaths: [String]
    }

    var agentOpenDestination: AgentOpenDestination {
        .init(id: id, name: name, repoPaths: repoPaths)
    }

    /// User-chosen colour id (`workspace.json` key `color`); nil means None. Stored raw, so an id
    /// unknown to this build is preserved on re-save. Render through `workspaceColor`.
    var color: String?

    var workspaceColor: WorkspaceColor? {
        WorkspaceColor.resolve(color)
    }

    var acceptsWorkspaceColor: Bool {
        !isSystemWorkspace && consolidatedIntoWorkspaceID == nil
    }

    var presets: [WorkspacePreset]
    var activePresetID: UUID?
    var lastUsed: Date

    // Optional custom fields
    var customPath: String?
    var currentPromptText: String?
    /// The last search query typed in the file-search panel (persisted per workspace)
    var lastSearchQuery: String?
    var selectedMetaPromptIDs: [UUID]

    // Copy and Chat Preset Fields
    var copyPresetId: UUID?
    var copyCustomizations: CopyCustomizations?
    var chatPresetId: UUID?

    // Compose tabs (auto-saved working contexts)
    var composeTabs: [ComposeTabState]
    var activeComposeTabID: UUID?

    /// Stashed tabs (stored for later retrieval)
    var stashedTabs: [StashedTab]

    /// Transient decode-time signal used by workspace loaders to persist current
    /// compose-tab invariant normalization once. Excluded from CodingKeys/Equatable.
    var normalizationRequiresSave: Bool

    /// An active tab shadowed a stashed tab in the decoded document. Preserve
    /// that ambiguity for recovery even after normalizing the presentation.
    private(set) var discardedOverlappingStashDuringDecode = false

    /// Transient decode-time count of compose tabs that could not be decoded and were dropped
    /// (at least 1 when the whole `composeTabs` value was unreadable). Excluded from
    /// CodingKeys/Equatable. Loaders use it to preserve the original document bytes before any
    /// writer can replace them with this lossy value, and to skip automatic write-backs (#335).
    var composeTabsDroppedDuringDecode: Int

    var composeTabsDecodeWasLossy: Bool {
        composeTabsDroppedDuringDecode > 0
    }

    private static let decodeLogger = Logger(subsystem: "com.repoprompt.workspace", category: "decode")
    private static var composeTabsDecodeWarningEmitted = false

    private static func logComposeTabsDecodeFailure(error: Error, workspaceID: UUID, droppedCount: Int, keptCount: Int) {
        guard !composeTabsDecodeWarningEmitted else { return }
        composeTabsDecodeWarningEmitted = true
        let message = "Failed to decode \(droppedCount) composeTabs entr\(droppedCount == 1 ? "y" : "ies") for workspace \(workspaceID.uuidString); kept \(keptCount). Error: \(error.localizedDescription)"
        decodeLogger.error("\(message, privacy: .public)")
    }

    /// Consumes one unkeyed element without interpreting it, so an unreadable tab can be skipped.
    private struct SkippedComposeTabPayload: Decodable {
        init(from decoder: Decoder) throws {}
    }

    /// Decodes compose tabs one at a time so a single stale or malformed tab cannot collapse the
    /// whole array (and, through normalization, the workspace into a fresh `T1`).
    private static func decodeComposeTabs(
        from c: KeyedDecodingContainer<CodingKeys>,
        workspaceID: UUID
    ) -> (tabs: [ComposeTabState], droppedCount: Int) {
        guard c.contains(.composeTabs), (try? c.decodeNil(forKey: .composeTabs)) == false else {
            return ([], 0)
        }
        var container: UnkeyedDecodingContainer
        do {
            container = try c.nestedUnkeyedContainer(forKey: .composeTabs)
        } catch {
            logComposeTabsDecodeFailure(error: error, workspaceID: workspaceID, droppedCount: 1, keptCount: 0)
            return ([], 1)
        }

        var tabs: [ComposeTabState] = []
        var droppedCount = 0
        var firstError: Error?
        while !container.isAtEnd {
            do {
                try tabs.append(container.decode(ComposeTabState.self))
            } catch {
                droppedCount += 1
                if firstError == nil { firstError = error }
                // A failed decode leaves the cursor on the element; consume it to move on. If the
                // cursor still cannot advance, stop rather than loop forever.
                let indexBeforeSkip = container.currentIndex
                _ = try? container.decode(SkippedComposeTabPayload.self)
                if container.currentIndex == indexBeforeSkip { break }
            }
        }
        if let firstError {
            logComposeTabsDecodeFailure(
                error: firstError,
                workspaceID: workspaceID,
                droppedCount: droppedCount,
                keptCount: tabs.count
            )
        }
        return (tabs, droppedCount)
    }

    /// Default init used by code
    init(
        id: UUID = UUID(),
        schemaVersion: Int = 1,
        dateModified: Date = Date(),
        name: String,
        repoPaths: [String],
        color: String? = nil,
        presets: [WorkspacePreset] = [],
        activePresetID: UUID? = nil,
        lastUsed: Date = Date(),
        customPath: String? = nil,
        currentPromptText: String? = nil,
        lastSearchQuery: String? = nil,
        selectedMetaPromptIDs: [UUID] = [],
        isSystemWorkspace: Bool = false,
        customStoragePath: URL? = nil,
        ephemeralFlag: Bool? = nil,
        isHiddenInMenus: Bool = false,
        isSavedWorkspace: Bool? = nil,
        consolidatedIntoWorkspaceID: UUID? = nil,
        copyPresetId: UUID? = nil,
        copyCustomizations: CopyCustomizations? = nil,
        chatPresetId: UUID? = nil,
        composeTabs: [ComposeTabState] = [],
        activeComposeTabID: UUID? = nil,
        stashedTabs: [StashedTab] = []
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.dateModified = dateModified
        self.name = name
        self.repoPaths = repoPaths
        self.color = WorkspaceColor.normalizedID(color)
        self.presets = presets
        self.activePresetID = activePresetID
        self.lastUsed = lastUsed
        self.customPath = customPath
        self.currentPromptText = currentPromptText
        self.selectedMetaPromptIDs = selectedMetaPromptIDs
        self.lastSearchQuery = lastSearchQuery
        self.isSystemWorkspace = isSystemWorkspace
        self.customStoragePath = customStoragePath
        self.ephemeralFlag = ephemeralFlag
        self.isHiddenInMenus = isHiddenInMenus
        self.isSavedWorkspace = isSavedWorkspace
        self.consolidatedIntoWorkspaceID = consolidatedIntoWorkspaceID
        self.copyPresetId = copyPresetId
        self.copyCustomizations = copyCustomizations
        self.chatPresetId = chatPresetId
        self.composeTabs = composeTabs
        self.activeComposeTabID = activeComposeTabID
        self.stashedTabs = stashedTabs
        normalizationRequiresSave = false
        composeTabsDroppedDuringDecode = 0
        normalizeComposeTabInvariants()
        normalizationRequiresSave = false
    }

    /// **Partial decoding** to handle missing fields and type mismatches gracefully.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        id = (try? c.decode(UUID.self, forKey: .id)) ?? WorkspaceDecodeSynthesis.mark(UUID())
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        let persistedDateModified = try? c.decode(Date.self, forKey: .dateModified)
        dateModified = persistedDateModified ?? WorkspaceDecodeSynthesis.mark(Date())
        customStoragePath = (try? c.decode(URL.self, forKey: .customStoragePath))
        isSystemWorkspace = (try? c.decode(Bool.self, forKey: .isSystemWorkspace)) ?? false
        isHiddenInMenus = (try? c.decode(Bool.self, forKey: .isHiddenInMenus)) ?? false
        isSavedWorkspace = try? c.decodeIfPresent(Bool.self, forKey: .isSavedWorkspace)
        consolidatedIntoWorkspaceID = try? c.decodeIfPresent(UUID.self, forKey: .consolidatedIntoWorkspaceID)
        ephemeralFlag = (try? c.decode(Bool?.self, forKey: .ephemeralFlag)) ?? nil
        name = (try? c.decode(String.self, forKey: .name)) ?? "Untitled Workspace"
        repoPaths = (try? c.decode([String].self, forKey: .repoPaths)) ?? []
        color = WorkspaceColor.normalizedID(try? c.decodeIfPresent(String.self, forKey: .color))
        presets = (try? c.decode([WorkspacePreset].self, forKey: .presets)) ?? []
        activePresetID = (try? c.decode(UUID.self, forKey: .activePresetID))
        lastUsed = (try? c.decode(Date.self, forKey: .lastUsed))
            ?? persistedDateModified
            ?? .distantPast
        customPath = (try? c.decode(String.self, forKey: .customPath))
        currentPromptText = (try? c.decode(String.self, forKey: .currentPromptText))
        lastSearchQuery = (try? c.decode(String.self, forKey: .lastSearchQuery))
        selectedMetaPromptIDs = (try? c.decode([UUID].self, forKey: .selectedMetaPromptIDs)) ?? []
        copyPresetId = (try? c.decode(UUID.self, forKey: .copyPresetId))
        copyCustomizations = (try? c.decode(CopyCustomizations.self, forKey: .copyCustomizations))
        chatPresetId = (try? c.decode(UUID.self, forKey: .chatPresetId))
        let decodedComposeTabs = Self.decodeComposeTabs(from: c, workspaceID: id)
        composeTabs = decodedComposeTabs.tabs
        composeTabsDroppedDuringDecode = decodedComposeTabs.droppedCount
        activeComposeTabID = (try? c.decode(UUID.self, forKey: .activeComposeTabID))
        if let decodedStash = try? c.decode([StashedTab].self, forKey: .stashedTabs) {
            stashedTabs = decodedStash
        } else {
            stashedTabs = []
            // An unreadable stash is replaced by `[]` on the next save just like an unreadable
            // compose tab, so it counts as a lossy decode (#335).
            if c.contains(.stashedTabs), (try? c.decodeNil(forKey: .stashedTabs)) != true {
                composeTabsDroppedDuringDecode += 1
            }
        }
        normalizationRequiresSave = false
        let decodedStashCount = stashedTabs.count
        normalizeComposeTabInvariants()
        discardedOverlappingStashDuringDecode = stashedTabs.count != decodedStashCount
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(dateModified, forKey: .dateModified)
        try c.encodeIfPresent(customStoragePath, forKey: .customStoragePath)
        try c.encode(isSystemWorkspace, forKey: .isSystemWorkspace)
        try c.encode(isHiddenInMenus, forKey: .isHiddenInMenus)
        try c.encodeIfPresent(isSavedWorkspace, forKey: .isSavedWorkspace)
        try c.encodeIfPresent(consolidatedIntoWorkspaceID, forKey: .consolidatedIntoWorkspaceID)
        try c.encode(name, forKey: .name)
        try c.encode(repoPaths, forKey: .repoPaths)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encode(presets, forKey: .presets)
        try c.encodeIfPresent(activePresetID, forKey: .activePresetID)
        try c.encode(lastUsed, forKey: .lastUsed)
        try c.encodeIfPresent(customPath, forKey: .customPath)
        try c.encodeIfPresent(currentPromptText, forKey: .currentPromptText)
        try c.encodeIfPresent(lastSearchQuery, forKey: .lastSearchQuery)
        try c.encode(selectedMetaPromptIDs, forKey: .selectedMetaPromptIDs)
        try c.encodeIfPresent(ephemeralFlag, forKey: .ephemeralFlag)
        try c.encodeIfPresent(copyPresetId, forKey: .copyPresetId)
        try c.encodeIfPresent(copyCustomizations, forKey: .copyCustomizations)
        try c.encodeIfPresent(chatPresetId, forKey: .chatPresetId)
        try c.encode(composeTabs, forKey: .composeTabs)
        try c.encodeIfPresent(activeComposeTabID, forKey: .activeComposeTabID)
        try c.encode(stashedTabs, forKey: .stashedTabs)
    }

    static func == (lhs: WorkspaceModel, rhs: WorkspaceModel) -> Bool {
        lhs.id == rhs.id &&
            lhs.schemaVersion == rhs.schemaVersion &&
            lhs.dateModified == rhs.dateModified &&
            lhs.name == rhs.name &&
            lhs.repoPaths == rhs.repoPaths &&
            lhs.color == rhs.color &&
            lhs.presets == rhs.presets &&
            lhs.activePresetID == rhs.activePresetID &&
            lhs.lastUsed == rhs.lastUsed &&
            lhs.customPath == rhs.customPath &&
            lhs.currentPromptText == rhs.currentPromptText &&
            lhs.lastSearchQuery == rhs.lastSearchQuery &&
            lhs.selectedMetaPromptIDs == rhs.selectedMetaPromptIDs &&
            lhs.isHiddenInMenus == rhs.isHiddenInMenus &&
            lhs.isSavedWorkspace == rhs.isSavedWorkspace &&
            lhs.consolidatedIntoWorkspaceID == rhs.consolidatedIntoWorkspaceID &&
            lhs.isSystemWorkspace == rhs.isSystemWorkspace &&
            lhs.customStoragePath == rhs.customStoragePath &&
            lhs.ephemeralFlag == rhs.ephemeralFlag &&
            lhs.copyPresetId == rhs.copyPresetId &&
            lhs.copyCustomizations == rhs.copyCustomizations &&
            lhs.chatPresetId == rhs.chatPresetId &&
            lhs.composeTabs == rhs.composeTabs &&
            lhs.activeComposeTabID == rhs.activeComposeTabID &&
            lhs.stashedTabs == rhs.stashedTabs
    }

    enum CodingKeys: String, CodingKey {
        case id
        case schemaVersion
        case dateModified
        case customStoragePath
        case isSystemWorkspace
        case isHiddenInMenus
        case isSavedWorkspace
        case consolidatedIntoWorkspaceID
        case name
        case repoPaths
        case color
        case presets
        case activePresetID
        case lastUsed
        case customPath
        case currentPromptText
        case lastSearchQuery
        case selectedMetaPromptIDs
        case ephemeralFlag
        case copyPresetId
        case copyCustomizations
        case chatPresetId
        case composeTabs
        case activeComposeTabID
        case stashedTabs
    }
}

extension WorkspaceModel {
    /// Canonical collapsed lifecycle kind (`.saved` vs `.scratch`).
    var lifecycleKind: WorkspaceLifecycleKind {
        WorkspaceLifecycleKind.classify(
            isEphemeral: isEphemeral,
            isSavedWorkspace: isSavedWorkspace,
            repoPaths: repoPaths
        )
    }

    /// Classifies library membership without migrating or deleting workspace documents.
    var isTemporaryWorkspace: Bool {
        lifecycleKind == .scratch
    }

    /// Indicates whether this workspace should not be persisted to disk
    var isEphemeral: Bool {
        get { ephemeralFlag ?? false }
        set { ephemeralFlag = newValue }
    }

    @discardableResult
    mutating func normalizeComposeTabInvariants() -> Bool {
        var mutated = false
        #if DEBUG
            let interval = WorkspaceProjectionDecodeDiagnostics.beginNormalization()
            defer { interval?.finish(mutated: mutated) }
        #endif

        if composeTabs.isEmpty {
            // The memberwise init defaults synthesize a fresh id and timestamp.
            _ = WorkspaceDecodeSynthesis.mark(())
            let tab = ComposeTabState(
                name: "T1",
                promptText: currentPromptText ?? "",
                selectedMetaPromptIDs: selectedMetaPromptIDs,
                activeSubView: nil // nil = use CE default files tab
            )
            composeTabs = [tab]
            activeComposeTabID = tab.id
            mutated = true
        }

        let activeTabIDs = Set(composeTabs.map(\.id))
        if activeComposeTabID.map({ !activeTabIDs.contains($0) }) ?? true {
            activeComposeTabID = composeTabs.first?.id
            mutated = true
        }

        let originalCount = stashedTabs.count
        stashedTabs.removeAll { activeTabIDs.contains($0.tab.id) }
        if stashedTabs.count != originalCount {
            mutated = true
        }

        if mutated {
            normalizationRequiresSave = true
        }
        return mutated
    }
}
