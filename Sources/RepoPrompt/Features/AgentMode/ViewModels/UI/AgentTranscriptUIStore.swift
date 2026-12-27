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
        let key = AgentTranscriptUIStore.DisclosureKey(workspaceID: workspaceID, tabID: tabID, itemID: itemID, control: control, isTool: isTool)
        return Binding(
            get: {
                if let choice = store.disclosureChoice(for: key) {
                    return choice
                }
                if isTool, let bulkTarget = store.activeBulkToolFoldTarget(for: tabID, workspaceID: workspaceID) {
                    return bulkTarget
                }
                return fallback.wrappedValue
            },
            set: {
                if recordsChoice {
                    store.setDisclosureChoice($0, for: key)
                } else if store.disclosureChoice(for: key) != nil {
                    return
                }
                fallback.wrappedValue = $0
            }
        )
    }

    @MainActor
    func hasChoice(for control: String) -> Bool {
        store.disclosureChoice(for: .init(workspaceID: workspaceID, tabID: tabID, itemID: itemID, control: control, isTool: isTool)) != nil
    }
}

extension EnvironmentValues {
    @Entry var agentTranscriptDisclosureScope: AgentTranscriptDisclosureScope? = nil
    @Entry var agentTranscriptBulkToolDisclosureRevision: UInt64 = 0
}

/// The mounted row invalidates locally; only explicit interaction creates a retained choice.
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
            _ = bulkToolDisclosureRevision
            return projectedValue.wrappedValue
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
        let fallback = Binding(get: { localChange ?? initialValue }, set: { localChange = $0 })
        return scope?.binding(for: control, fallback: fallback, recordsChoice: recordsChoice) ?? fallback
    }
}

@MainActor
@Observable
final class AgentTranscriptUIStore {
    @ObservationIgnored var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    @ObservationIgnored private let paneTargetSubject = CurrentValueSubject<AgentTranscriptPaneTarget, Never>(
        AgentTranscriptUISnapshot.empty.paneTarget
    )
    #if DEBUG
        @ObservationIgnored private let snapshotUpdatesForTesting = PassthroughSubject<AgentTranscriptUISnapshot, Never>()
    #endif
    private(set) var bulkToolDisclosureRevision: UInt64 = 0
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

    struct DisclosureKey: Hashable {
        let workspaceID: UUID?
        let tabID: UUID?
        let itemID: UUID
        let control: String
        var isTool = false
    }

    struct BlockDisclosureKey: Hashable {
        let workspaceID: UUID?
        let tabID: UUID?
        let blockID: String
    }

    private struct BulkToolDisclosureScope: Hashable {
        let workspaceID: UUID?
        let tabID: UUID
    }

    /// Only user-operated disclosures are recorded; reading a row does not populate this map.
    @ObservationIgnored private var disclosureChoices: [UUID: [DisclosureKey: Bool]] = [:]
    @ObservationIgnored private var blockDisclosureChoices: [UUID: [BlockDisclosureKey: Bool]] = [:]
    @ObservationIgnored private var bulkToolFoldTargetByScope: [BulkToolDisclosureScope: Bool] = [:]

    func disclosureChoice(for key: DisclosureKey) -> Bool? {
        guard let tabID = key.tabID else { return nil }
        return disclosureChoices[tabID]?[key]
    }

    func setDisclosureChoice(_ value: Bool, for key: DisclosureKey) {
        guard let tabID = key.tabID else { return }
        disclosureChoices[tabID, default: [:]][key] = value
    }

    func blockDisclosureChoice(workspaceID: UUID?, tabID: UUID?, blockID: String) -> Bool? {
        guard let tabID else { return nil }
        let key = BlockDisclosureKey(workspaceID: workspaceID, tabID: tabID, blockID: blockID)
        if let explicit = blockDisclosureChoices[tabID]?[key] {
            return explicit
        }
        return activeBulkToolFoldTarget(for: tabID, workspaceID: workspaceID)
    }

    func setBlockDisclosureChoice(_ value: Bool, workspaceID: UUID?, tabID: UUID?, blockID: String) {
        guard let tabID else { return }
        let key = BlockDisclosureKey(workspaceID: workspaceID, tabID: tabID, blockID: blockID)
        blockDisclosureChoices[tabID, default: [:]][key] = value
    }

    func activeBulkToolFoldTarget(for tabID: UUID?, workspaceID: UUID?) -> Bool? {
        guard let tabID else { return nil }
        return bulkToolFoldTargetByScope[.init(workspaceID: workspaceID, tabID: tabID)]
    }

    func setAllToolDisclosures(expanded: Bool, workspaceID: UUID?, tabID: UUID?) {
        guard let tabID else { return }
        disclosureChoices[tabID] = disclosureChoices[tabID]?.filter { !$0.key.isTool || $0.key.workspaceID != workspaceID }
        blockDisclosureChoices[tabID] = blockDisclosureChoices[tabID]?.filter { $0.key.workspaceID != workspaceID }
        bulkToolFoldTargetByScope[.init(workspaceID: workspaceID, tabID: tabID)] = expanded
        bulkToolDisclosureRevision &+= 1
    }

    func clearDisclosureChoices(for tabID: UUID) {
        disclosureChoices.removeValue(forKey: tabID)
        blockDisclosureChoices.removeValue(forKey: tabID)
        bulkToolFoldTargetByScope = bulkToolFoldTargetByScope.filter { $0.key.tabID != tabID }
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
        let sameTabScope = self.snapshot.currentTabID == snapshot.currentTabID
            && self.snapshot.presentation.tabID == snapshot.presentation.tabID
            && self.snapshot.paneTarget == snapshot.paneTarget
        if snapshot.renderEntries == nil {
            if sameTabScope,
               let existing = self.snapshot.renderEntries,
               existing.matches(blocks: snapshot.presentation.visibleBlocks, recentAssistantItemIDs: recentAssistantIDs)
            {
                snapshot.renderEntries = existing
            } else {
                snapshot.renderEntries = .init(
                    blocks: snapshot.presentation.visibleBlocks,
                    recentAssistantItemIDs: recentAssistantIDs,
                    reusing: sameTabScope ? self.snapshot.renderEntries : nil
                )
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
