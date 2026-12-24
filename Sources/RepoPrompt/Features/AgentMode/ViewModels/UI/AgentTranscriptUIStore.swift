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

    @MainActor
    func binding(for control: String, fallback: Binding<Bool>, recordsChoice: Bool = true) -> Binding<Bool> {
        let key = AgentTranscriptUIStore.DisclosureKey(workspaceID: workspaceID, tabID: tabID, itemID: itemID, control: control)
        return Binding(
            get: { store.disclosureChoice(for: key) ?? fallback.wrappedValue },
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
        store.disclosureChoice(for: .init(workspaceID: workspaceID, tabID: tabID, itemID: itemID, control: control)) != nil
    }
}

extension EnvironmentValues {
    @Entry var agentTranscriptDisclosureScope: AgentTranscriptDisclosureScope? = nil
}

/// The mounted row invalidates locally; only explicit interaction creates a retained choice.
@MainActor
@propertyWrapper
struct AgentTranscriptDisclosure: DynamicProperty {
    @Environment(\.agentTranscriptDisclosureScope) private var scope
    @State private var initialValue: Bool
    @State private var localChange: Bool?
    private let control: String

    init(wrappedValue: Bool, _ control: String) {
        _initialValue = State(initialValue: wrappedValue)
        self.control = control
    }

    var wrappedValue: Bool {
        get { projectedValue.wrappedValue }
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
    }

    /// Only user-operated disclosures are recorded; reading a row does not populate this map.
    @ObservationIgnored private var disclosureChoices: [UUID: [DisclosureKey: Bool]] = [:]

    func disclosureChoice(for key: DisclosureKey) -> Bool? {
        guard let tabID = key.tabID else { return nil }
        return disclosureChoices[tabID]?[key]
    }

    func setDisclosureChoice(_ value: Bool, for key: DisclosureKey) {
        guard let tabID = key.tabID else { return }
        disclosureChoices[tabID, default: [:]][key] = value
    }

    func clearDisclosureChoices(for tabID: UUID) {
        disclosureChoices.removeValue(forKey: tabID)
    }

    func update(_ snapshot: AgentTranscriptUISnapshot) {
        guard self.snapshot != snapshot else {
            #if DEBUG
                perfRecorder.recordStoreUpdate("transcript", published: false)
            #endif
            return
        }
        var snapshot = snapshot
        if snapshot.renderEntries == nil {
            let previousRenderEntries = self.snapshot.presentation.tabID == snapshot.presentation.tabID
                ? self.snapshot.renderEntries
                : nil
            snapshot.renderEntries = .init(
                blocks: snapshot.presentation.visibleBlocks,
                recentAssistantItemIDs: snapshot.presentation.metadata.recentAssistantItemIDs,
                reusing: previousRenderEntries
            )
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
