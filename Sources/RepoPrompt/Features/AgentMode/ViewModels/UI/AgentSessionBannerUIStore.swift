import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// Per-tab fine-grained `@Observable` projection for session recovery, provider-switch,
/// and Claude overflow banners. Keeps SwiftUI banner views completely decoupled from
/// direct `AgentTabSession` property reads.
@MainActor
final class AgentSessionBannerUIStore {
    /// Tab IDs survive replacement. A menu opened earlier must address only
    /// the writer and restoration attempt that supplied its warning.
    struct Target: Hashable {
        let tabID: UUID
        let identity: ObjectIdentifier
        let binding: AgentSessionRestorationBindingToken?
        let generation: UInt64

        @MainActor
        init(_ session: AgentTabSession) {
            tabID = session.tabID
            identity = ObjectIdentifier(session)
            binding = session.currentRestorationBindingToken
            generation = session.bindingTransitionGeneration
        }

        @MainActor
        func matches(_ session: AgentTabSession) -> Bool {
            self == Target(session)
        }
    }

    struct RestorationBanner: Equatable {
        enum Kind: Equatable {
            case missingPayload
            case restorationFailed
            case restorationInterrupted
            case creationReadyToPersist
            case creationFailed(String)
        }

        let target: Target
        let kind: Kind
    }

    struct ProviderSwitchHandover: Equatable {
        let target: Target
        let revision: UInt64
    }

    struct ClaudeOverflowBanner: Equatable {
        enum Kind: Equatable {
            case awaitsLocalInput
            case recoveringSelfCompact
            case readyToContinueFresh(holdID: UUID, actionDisabled: Bool)
        }

        let target: Target
        let kind: Kind
    }

    struct SessionBanners: Equatable {
        let tabID: UUID
        let restoration: RestorationBanner?
        let providerSwitchHandover: ProviderSwitchHandover?
        let claudeOverflow: ClaudeOverflowBanner?

        var isEmpty: Bool {
            restoration == nil && providerSwitchHandover == nil && claudeOverflow == nil
        }
    }

    @MainActor
    @Observable
    fileprivate final class BannerSlot {
        var value: SessionBanners?
        var switchRevision: UInt64 = 0
        @ObservationIgnored var handoverObservation: AgentRuntimeSubscription?
    }

    private var slotsByTabID: [UUID: BannerSlot] = [:]
    private var previewObservation: AgentRuntimeSubscription?
    private var previewTabID: UUID?
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()

    func banners(for tabID: UUID) -> SessionBanners? {
        slot(for: tabID).value
    }

    func update(for session: AgentTabSession, banners: SessionBanners) {
        let tabID = session.tabID
        guard !banners.isEmpty || slotsByTabID[tabID] != nil else { return }
        let slot = slot(for: tabID)
        let next = banners.isEmpty ? nil : banners
        if slot.value != next { slot.value = next }
        if next?.providerSwitchHandover == nil {
            slot.handoverObservation = nil
        } else if slot.handoverObservation == nil {
            slot.handoverObservation = session.observeMonitorReadinessChanges { [weak slot] in
                slot?.switchRevision &+= 1
            }
        }
    }

    /// Read only by the switch controls. A binding change or a newly pending
    /// request can change admission even when the banner text stays the same.
    func switchRevision(for tabID: UUID) -> UInt64 {
        slot(for: tabID).switchRevision
    }

    func observePreview(_ session: AgentTabSession?) {
        previewObservation = nil
        previewTabID = session?.tabID
        guard let session else { return }
        let slot = slot(for: session.tabID)
        previewObservation = session.observeProviderSwitchInputs { [weak slot] in
            slot?.switchRevision &+= 1
        }
    }

    func clear(tabID: UUID) {
        if previewTabID == tabID { observePreview(nil) }
        guard let slot = slotsByTabID[tabID] else { return }
        slot.handoverObservation = nil
        slot.value = nil
        slot.switchRevision &+= 1
    }

    func clearAll() {
        observePreview(nil)
        for tabID in slotsByTabID.keys {
            clear(tabID: tabID)
        }
    }

    private func slot(for tabID: UUID) -> BannerSlot {
        if let existing = slotsByTabID[tabID] {
            return existing
        }
        let created = BannerSlot()
        slotsByTabID[tabID] = created
        return created
    }
}
