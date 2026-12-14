import Foundation

/// Strategy for restoring draft text back to the composer.
package enum AgentDraftRestorationStrategy: Equatable {
    /// Only restore if the composer is currently empty.
    case replaceIfEmpty
    /// Always prepend the restored text, even if the user has started typing.
    case prependAlways
    /// Replace the composer content with the restored text. Used when the
    /// caller has already composed the restored draft together with any
    /// newer typing, so applying the event again must not re-prepend.
    case replaceAlways
}

package struct AgentComposerDraftRestorationOperation: Equatable {
    package struct Fragment: Equatable {
        package let sequence: UInt64
        package let text: String

        package init(sequence: UInt64, text: String) {
            self.sequence = sequence
            self.text = text
        }
    }

    package let rejectedDraftText: String
    package let draftTextBeforeRestoration: String
    package let composedDraftText: String
    package let fragments: [Fragment]

    package init(
        rejectedDraftText: String,
        draftTextBeforeRestoration: String,
        composedDraftText: String,
        fragments: [Fragment]
    ) {
        self.rejectedDraftText = rejectedDraftText
        self.draftTextBeforeRestoration = draftTextBeforeRestoration
        self.composedDraftText = composedDraftText
        self.fragments = fragments
    }
}

package struct AgentComposerDraftSnapshot {
    package let text: String
    package let restorationSequence: UInt64

    package init(text: String, restorationSequence: UInt64) {
        self.text = text
        self.restorationSequence = restorationSequence
    }
}

/// The producer retains only fragments not yet acknowledged by this tab's composer.
/// A stored snapshot carries the highest sequence already included in its text.
package struct AgentComposerDraftRestorationLedger {
    package struct TabState {
        package var nextSequence: UInt64
        package var acknowledgedSequence: UInt64
        package var storedDraftSequence: UInt64
        package var replacementSequence: UInt64 = 0
        package var pendingFragments: [AgentComposerDraftRestorationOperation.Fragment]

        package init(
            nextSequence: UInt64 = 0,
            acknowledgedSequence: UInt64 = 0,
            storedDraftSequence: UInt64 = 0,
            pendingFragments: [AgentComposerDraftRestorationOperation.Fragment] = []
        ) {
            self.nextSequence = nextSequence
            self.acknowledgedSequence = acknowledgedSequence
            self.storedDraftSequence = storedDraftSequence
            self.pendingFragments = pendingFragments
        }
    }

    package private(set) var tabs: [UUID: TabState]

    package init(tabs: [UUID: TabState] = [:]) {
        self.tabs = tabs
    }

    package mutating func append(tabID: UUID, text: String) -> [AgentComposerDraftRestorationOperation.Fragment] {
        var state = tabs[tabID] ?? TabState()
        state.nextSequence += 1
        state.pendingFragments.append(.init(sequence: state.nextSequence, text: text))
        state.storedDraftSequence = state.nextSequence
        tabs[tabID] = state
        return state.pendingFragments
    }

    /// A tab can keep the same editor when its saved session changes. Retire the old
    /// fragments and place the replacement after every snapshot the editor could hold.
    mutating func retireRecovery(tabID: UUID) {
        var state = tabs[tabID] ?? TabState()
        state.nextSequence += 1
        state.replacementSequence = state.nextSequence
        state.storedDraftSequence = state.nextSequence
        state.acknowledgedSequence = state.nextSequence
        state.pendingFragments.removeAll()
        tabs[tabID] = state
    }

    package mutating func acknowledge(tabID: UUID, through sequence: UInt64) {
        guard var state = tabs[tabID] else { return }
        state.acknowledgedSequence = max(state.acknowledgedSequence, min(sequence, state.nextSequence))
        state.pendingFragments.removeAll { $0.sequence <= state.acknowledgedSequence }
        tabs[tabID] = state
    }

    package mutating func markStoredDraft(tabID: UUID, through sequence: UInt64) {
        guard var state = tabs[tabID] else { return }
        state.storedDraftSequence = max(state.replacementSequence, min(sequence, state.nextSequence))
        tabs[tabID] = state
    }

    package mutating func remove(tabID: UUID) {
        tabs.removeValue(forKey: tabID)
    }

    package mutating func removeAll() {
        tabs.removeAll()
    }
}

package enum AgentComposerDraftRestorationReducer {
    package static func compose(restoredText: String, above existingText: String) -> String {
        let restoredIsEmpty = restoredText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !restoredIsEmpty else { return existingText }
        let existingIsEmpty = existingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !existingIsEmpty else { return restoredText }
        return restoredText + "\n" + existingText
    }

    package static func apply(
        _ operation: AgentComposerDraftRestorationOperation,
        to currentLocalText: String,
        acknowledgedSequence: UInt64
    ) -> String {
        let missingFragments = operation.fragments.filter { $0.sequence > acknowledgedSequence }
        guard !missingFragments.isEmpty else { return currentLocalText }
        if currentLocalText == operation.composedDraftText
            || currentLocalText == operation.draftTextBeforeRestoration
        {
            return operation.composedDraftText
        }
        return missingFragments.reduce(currentLocalText) { text, fragment in
            compose(restoredText: fragment.text, above: text)
        }
    }
}
