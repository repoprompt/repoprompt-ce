import Foundation
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionLifecycleAuthority {
    /// Content owned by a host context write. Keep both sides so a later window
    /// projection can preserve newer local edits to individual fields.
    struct HostContextCommit: Equatable {
        struct Content: Equatable {
            let tabID: UUID
            let sessionID: UUID?
            var name: String
            let selection: StoredSelection
            let promptText: String
            let contextOverrides: ContextBuilderOverrides

            init(_ tab: ComposeTabState) {
                tabID = tab.id
                sessionID = tab.activeAgentSessionID
                name = tab.name
                selection = tab.selection
                promptText = tab.promptText
                contextOverrides = tab.contextOverrides
            }
        }

        let id = UUID()
        private(set) var before: Content
        let after: Content

        init(previousTab: ComposeTabState, committedTab: ComposeTabState) {
            before = Content(previousTab)
            after = Content(committedTab)
        }

        func matches(_ tab: ComposeTabState) -> Bool {
            matches(Content(tab))
        }

        private func matches(_ projected: Content) -> Bool {
            guard before.tabID == after.tabID, before.sessionID == after.sessionID else { return false }
            var expected = after
            // A later automatic rename can replace a placeholder. All context
            // fields and both identities must still match the host publication.
            if before.name == after.name, ComposeTabState.isDefaultName(after.name),
               !ComposeTabState.isDefaultName(projected.name)
            {
                expected.name = projected.name
            }
            return expected == projected
        }

        func applying(to tab: ComposeTabState) -> ComposeTabState {
            var next = tab
            if tab.name == before.name { next.name = after.name }
            if tab.selection == before.selection { next.selection = after.selection }
            if tab.promptText == before.promptText { next.promptText = after.promptText }
            if tab.contextOverrides == before.contextOverrides { next.contextOverrides = after.contextOverrides }
            return next
        }

        /// Several consecutive successful writes may be published as a single catalog update.
        fileprivate func following(_ earlier: Self?) -> Self {
            guard let earlier, earlier.matches(before) else { return self }
            var merged = self
            merged.before = earlier.before
            return merged
        }
    }

    /// One tab can have a successful write awaiting projection and a new write
    /// awaiting its store result. A rejected write only releases its own slot.
    struct HostContextWrites: Equatable {
        private var committed: HostContextCommit?
        private var pending: HostContextCommit?

        var isEmpty: Bool {
            committed == nil && pending == nil
        }

        mutating func begin(_ commit: HostContextCommit) -> Bool {
            guard pending == nil else { return false }
            pending = commit
            return true
        }

        mutating func finish(_ id: UUID, succeeded: Bool) {
            guard let pending, pending.id == id else { return }
            if succeeded { committed = pending.following(committed) }
            self.pending = nil
        }

        /// The catalog may observe a successful publication before its writer resumes.
        func matching(_ tab: ComposeTabState) -> HostContextCommit? {
            if let pending, pending.matches(tab) { return pending.following(committed) }
            guard let committed, committed.matches(tab) else { return nil }
            return committed
        }

        mutating func settle(_ ids: Set<UUID>) {
            if let pending, ids.contains(pending.id) {
                self.pending = nil
                committed = nil
            } else if let committed, ids.contains(committed.id) {
                self.committed = nil
            }
        }
    }
}
