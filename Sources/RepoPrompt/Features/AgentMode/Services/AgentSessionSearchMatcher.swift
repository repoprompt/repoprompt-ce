import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Raw, un-normalized inputs required to materialize `AgentSessionSearchFields`
/// for one sidebar row.
///
/// Sidebar rows capture this source instead of the normalized fields because
/// `AgentSessionSearchNormalizer.normalize(_:)` performs ICU case/diacritic/width
/// folding per field, and a row carries ~25-40 fields. Materializing during every
/// projection rebuild spent that cost on values no consumer reads while the
/// sidebar search box is empty (see `filteredSidebarSessions`, which only touches
/// search fields on the non-empty-query branch).
///
/// Constructing a source is allocation-free: every stored property is a retain of
/// a value the row builder already computed.
///
/// Equality is intentionally *stricter* than the normalized output it replaces,
/// not identical to it. Normalization is lossy in two ways: `searchFields(source:)`
/// reads only some members of the worktree/merge summaries it is given (a summary
/// whose `updatedAt`, `status`, or `conflictFileCount` changed produces byte-identical
/// fields), and `AgentSessionSearchFields.init` drops fields that normalize to
/// empty (so `nil` and `""` inputs collapse together). Comparing sources therefore
/// reports "changed" in a few cases where comparing normalized fields reported
/// "unchanged".
///
/// That direction is the safe one: a row can be considered unequal when its
/// rendered content is in fact identical, which costs at most a redundant view
/// diff or search-field re-materialization. It can never report a row as equal
/// after its search-relevant inputs changed, so search results and row identity
/// cannot go stale.
struct AgentSessionSearchFieldSource: Equatable {
    static let empty = AgentSessionSearchFieldSource()

    var title: String = ""
    var runState: AgentSessionRunState?
    var isMCPControlled: Bool = false
    var worktree: AgentWorktreeIndicator?
    var mergeAttention: AgentWorktreeMergeAttention?
    var sessionID: UUID?
    var tabID: UUID?
    var entryID: UUID?
    var entryParentSessionID: UUID?
    var lastRunStateRaw: String?
    var agentKindRaw: String?
    var agentModelRaw: String?
    var agentReasoningEffortRaw: String?
    var autoEditEnabled: Bool = false
    var hasUnknownConversationContent: Bool = false
    var worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary] = []
    var activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary] = []
    /// Facets for `is:pinned` / `group:`, and the sidebar's group & manual-order metadata.
    var isPinned: Bool = false
    var pinnedOrder: Int?
    var sidebarGroup: String?
    var sidebarGroupOrder: Int?
    var sidebarGroupItemOrder: Int?
}
