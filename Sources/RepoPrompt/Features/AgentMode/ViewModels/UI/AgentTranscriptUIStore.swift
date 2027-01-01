import Combine
import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptInstrumentation
import SwiftUI

struct AgentTranscriptUISnapshot: Equatable {
    var currentTabID: UUID?
    var presentation: AgentTranscriptPresentationSnapshot {
        didSet { renderEntries = nil }
    }

    var renderEntries: AgentTranscriptRenderEntries?
    var isHydrated: Bool
    var presentationRevision: Int
    var followBindingState: AgentModeViewModel.ActiveTranscriptFollowBindingState
    var activeSessionLoadInProgressTabID: UUID?
    var activeBashLiveExecutionByItemID: [UUID: AgentModeViewModel.BashLiveExecutionState]
    var runtimeFooterByItemID: [UUID: AgentMessageRuntimeFooter]
    var fallbackFollowArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState
    var archivedBlocks: [AgentTranscriptRenderBlock]
    var panePresentation: AgentTranscriptPanePresentation
    var paneTarget: AgentTranscriptPaneTarget

    /// A restored transcript may have only folded, archived history and no visible rows.
    var showsNavigationRail: Bool {
        panePresentation == .transcript
    }

    static let empty = AgentTranscriptUISnapshot(
        currentTabID: nil,
        presentation: .empty,
        isHydrated: false,
        presentationRevision: 0,
        followBindingState: .init(),
        activeSessionLoadInProgressTabID: nil,
        activeBashLiveExecutionByItemID: [:],
        runtimeFooterByItemID: [:],
        fallbackFollowArmingState: .armed,
        archivedBlocks: [],
        panePresentation: .resolving,
        paneTarget: .unresolved
    )

    /// Custom equality uses `presentationRevision` as a cheap fingerprint for
    /// the full `AgentTranscriptPresentationSnapshot`. The revision is bumped
    /// by `AgentModeViewModel` whenever the presentation content changes, so
    /// matching revisions (and matching tab scope) imply identical rows /
    /// blocks / anchors without walking the large arrays. Other fields remain
    /// compared directly because they can change independently of the
    /// transcript presentation (follow state, live bash, runtime footers,
    /// archived blocks, etc.).
    private static func renderBlocksEqual(
        _ lhs: [AgentTranscriptRenderBlock],
        _ rhs: [AgentTranscriptRenderBlock]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        let sameStorage = lhs.withUnsafeBufferPointer { lhsBuffer in
            rhs.withUnsafeBufferPointer { rhsBuffer in
                lhsBuffer.baseAddress == rhsBuffer.baseAddress
            }
        }
        if sameStorage { return true }
        return lhs == rhs
    }

    static func == (lhs: AgentTranscriptUISnapshot, rhs: AgentTranscriptUISnapshot) -> Bool {
        lhs.currentTabID == rhs.currentTabID
            && lhs.presentationRevision == rhs.presentationRevision
            && lhs.presentation.tabID == rhs.presentation.tabID
            && lhs.isHydrated == rhs.isHydrated
            && lhs.followBindingState == rhs.followBindingState
            && lhs.activeSessionLoadInProgressTabID == rhs.activeSessionLoadInProgressTabID
            && lhs.fallbackFollowArmingState == rhs.fallbackFollowArmingState
            && lhs.activeBashLiveExecutionByItemID == rhs.activeBashLiveExecutionByItemID
            && lhs.runtimeFooterByItemID == rhs.runtimeFooterByItemID
            && renderBlocksEqual(lhs.archivedBlocks, rhs.archivedBlocks)
            && lhs.panePresentation == rhs.panePresentation
            && lhs.paneTarget == rhs.paneTarget
    }
}

struct AgentTranscriptDisclosureScope {
    let store: AgentTranscriptUIStore
    let workspaceID: UUID?
    let tabID: UUID?
    let itemID: UUID
    var isTool = false

    @MainActor
    func binding(for control: String, fallback: Binding<Bool>, recordsChoice: Bool = true) -> Binding<Bool> {
        let key = AgentTranscriptDisclosureStore.Key(workspaceID: workspaceID, tabID: tabID, itemID: itemID, control: control, isTool: isTool)
        return Binding(
            get: {
                if let choice = store.disclosures.disclosureChoice(for: key) {
                    return choice
                }
                if isTool, let bulk = store.disclosures.activeBulkToolFoldTarget(for: tabID, workspaceID: workspaceID) {
                    return bulk
                }
                // Manual assistant choices live in the scope. Clearing one with Expand all
                // must also clear its effect in a row that remains mounted.
                if tabID != nil, control == AgentTranscriptDisclosureStore.assistantMessage,
                   store.disclosures.activeBulkToolFoldTarget(for: tabID, workspaceID: workspaceID) != nil
                {
                    return true
                }
                return fallback.wrappedValue
            },
            set: {
                if recordsChoice {
                    store.disclosures.setDisclosureChoice($0, for: key)
                } else if store.disclosures.disclosureChoice(for: key) != nil {
                    return
                }
                fallback.wrappedValue = $0
            }
        )
    }

    @MainActor
    func hasChoice(for control: String) -> Bool {
        store.disclosures.disclosureChoice(for: .init(workspaceID: workspaceID, tabID: tabID, itemID: itemID, control: control, isTool: isTool)) != nil
    }
}

extension EnvironmentValues {
    @Entry var agentTranscriptDisclosureScope: AgentTranscriptDisclosureScope? = nil
    @Entry var agentTranscriptBulkToolDisclosureRevision: UInt64 = 0
}

/// Only explicit interaction creates a retained choice.
@MainActor
@propertyWrapper
struct AgentTranscriptDisclosure: DynamicProperty {
    @Environment(\.agentTranscriptDisclosureScope) private var scope
    @Environment(\.agentTranscriptBulkToolDisclosureRevision) private var bulkToolDisclosureRevision
    @State private var initialValue: Bool
    @State private var localChange: Bool?
    private let control: String

    init(wrappedValue: Bool, _ control: String) {
        _initialValue = State(initialValue: wrappedValue)
        self.control = control
    }

    var wrappedValue: Bool {
        get {
            projectedValue.wrappedValue
        }
        nonmutating set {
            binding(recordsChoice: false).wrappedValue = newValue
        }
    }

    var projectedValue: Binding<Bool> {
        binding(recordsChoice: true)
    }

    var automaticBinding: Binding<Bool> {
        binding(recordsChoice: false)
    }

    private func binding(recordsChoice: Bool) -> Binding<Bool> {
        // Read revision via both environment and direct `@Observable` store access so
        // `$isExpanded` (ToolCards) and `isExpanded` (`CollapsibleAssistantTranscriptContent`)
        // always invalidate on bulk expand/fold even beneath `.equatable()` row wrappers.
        _ = bulkToolDisclosureRevision
        _ = scope?.store.disclosures.revision
        let fallback = Binding(get: { localChange ?? initialValue }, set: { localChange = $0 })
        return scope?.binding(for: control, fallback: fallback, recordsChoice: recordsChoice) ?? fallback
    }
}

@MainActor
@Observable
final class AgentTranscriptUIStore {
    private struct CachedRenderEntries {
        let entries: AgentTranscriptRenderEntries
        var accessSequence: UInt64
    }

    private static let maxCachedRenderEntriesTabs = 16

    @ObservationIgnored var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    @ObservationIgnored private var cachedRenderEntriesByTabID: [UUID: CachedRenderEntries] = [:]
    @ObservationIgnored private var renderEntriesCacheClock: UInt64 = 0
    @ObservationIgnored private let paneTargetSubject = CurrentValueSubject<AgentTranscriptPaneTarget, Never>(
        AgentTranscriptUISnapshot.empty.paneTarget
    )
    #if DEBUG
        @ObservationIgnored private let snapshotUpdatesForTesting = PassthroughSubject<AgentTranscriptUISnapshot, Never>()
    #endif
    private(set) var snapshot: AgentTranscriptUISnapshot = .empty {
        didSet {
            if snapshot.paneTarget != oldValue.paneTarget {
                paneTargetSubject.send(snapshot.paneTarget)
            }
            #if DEBUG
                snapshotUpdatesForTesting.send(snapshot)
            #endif
        }
    }

    var paneTargetChanges: AnyPublisher<AgentTranscriptPaneTarget, Never> {
        paneTargetSubject.eraseToAnyPublisher()
    }

    #if DEBUG
        func observeSnapshotsForTesting(
            emitCurrent: Bool = true,
            _ observer: @escaping (AgentTranscriptUISnapshot) -> Void
        ) -> AnyCancellable {
            if emitCurrent {
                return snapshotUpdatesForTesting.prepend(snapshot).sink(receiveValue: observer)
            }
            return snapshotUpdatesForTesting.sink(receiveValue: observer)
        }
    #endif

    let disclosures: AgentTranscriptDisclosureStore

    init(disclosures: AgentTranscriptDisclosureStore? = nil) {
        self.disclosures = disclosures ?? AgentTranscriptDisclosureStore()
    }

    func update(_ snapshot: AgentTranscriptUISnapshot) {
        guard self.snapshot != snapshot else {
            #if DEBUG
                perfRecorder.recordStoreUpdate("transcript", published: false)
            #endif
            return
        }
        var snapshot = snapshot
        let recentAssistantIDs = snapshot.presentation.metadata.recentAssistantItemIDs
        let blocks = snapshot.presentation.visibleBlocks
        let sameTabScope = self.snapshot.currentTabID == snapshot.currentTabID
            && self.snapshot.presentation.tabID == snapshot.presentation.tabID
            && self.snapshot.paneTarget == snapshot.paneTarget
        let cacheTabID = snapshot.presentation.tabID ?? snapshot.currentTabID
        if snapshot.renderEntries == nil {
            if sameTabScope,
               let existing = self.snapshot.renderEntries,
               existing.matches(blocks: blocks, recentAssistantItemIDs: recentAssistantIDs)
            {
                snapshot.renderEntries = existing
            } else if let cacheTabID,
                      var cached = cachedRenderEntriesByTabID[cacheTabID],
                      cached.entries.matches(blocks: blocks, recentAssistantItemIDs: recentAssistantIDs)
            {
                renderEntriesCacheClock &+= 1
                cached.accessSequence = renderEntriesCacheClock
                cachedRenderEntriesByTabID[cacheTabID] = cached
                snapshot.renderEntries = cached.entries
            } else {
                let reusable = sameTabScope
                    ? self.snapshot.renderEntries
                    : cacheTabID.flatMap { cachedRenderEntriesByTabID[$0]?.entries }
                snapshot.renderEntries = .init(
                    blocks: blocks,
                    recentAssistantItemIDs: recentAssistantIDs,
                    reusing: reusable
                )
            }
        }
        if let cacheTabID {
            if snapshot.panePresentation == .transcript, !blocks.isEmpty, let entries = snapshot.renderEntries {
                renderEntriesCacheClock &+= 1
                cachedRenderEntriesByTabID[cacheTabID] = CachedRenderEntries(
                    entries: entries,
                    accessSequence: renderEntriesCacheClock
                )
                if cachedRenderEntriesByTabID.count > Self.maxCachedRenderEntriesTabs,
                   let lruTabID = cachedRenderEntriesByTabID.min(by: { $0.value.accessSequence < $1.value.accessSequence })?.key
                {
                    cachedRenderEntriesByTabID.removeValue(forKey: lruTabID)
                }
            } else if blocks.isEmpty,
                      snapshot.panePresentation != .resolving,
                      snapshot.panePresentation != .restoring
            {
                cachedRenderEntriesByTabID.removeValue(forKey: cacheTabID)
            }
        }
        #if DEBUG
            perfRecorder.recordStoreUpdate(
                "transcript",
                published: true,
                details: [
                    "tabID": perfRecorder.shortID(snapshot.currentTabID),
                    "presentationRevision": String(snapshot.presentationRevision),
                    "visibleRows": String(snapshot.presentation.visibleRows.count),
                    "workingRows": String(snapshot.presentation.workingRows.count),
                    "runtimeFooters": String(snapshot.runtimeFooterByItemID.count),
                    "liveBash": String(snapshot.activeBashLiveExecutionByItemID.count),
                    "archivedBlocks": String(snapshot.archivedBlocks.count)
                ]
            )
        #endif
        self.snapshot = snapshot
    }
}
