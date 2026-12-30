import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptInstrumentation

/// Per-tab fine-grained `@Observable` projection for session recovery, provider-switch,
/// and Claude overflow banners. Keeps SwiftUI banner views completely decoupled from
/// direct `AgentTabSession` property reads.
@MainActor
final class AgentSessionBannerUIStore {
    struct RestorationBanner: Equatable {
        enum Kind: Equatable {
            case missingPayload
            case restorationFailed
            case restorationInterrupted
            case creationReadyToPersist
            case creationFailed(String)
        }

        let tabID: UUID
        let kind: Kind
    }

    struct ProviderSwitchHandover: Equatable {
        let unconfirmedProviderDisplayName: String?
        let discardDisabled: Bool
    }

    struct ClaudeOverflowBanner: Equatable {
        enum Kind: Equatable {
            case awaitsLocalInput
            case recoveringSelfCompact
            case readyToContinueFresh(holdID: UUID, actionDisabled: Bool)
        }

        let tabID: UUID
        let bindingToken: AgentSessionRestorationBindingToken?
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
    }

    private var slotsByTabID: [UUID: BannerSlot] = [:]
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()

    func banners(for tabID: UUID) -> SessionBanners? {
        slot(for: tabID).value
    }

    func update(for tabID: UUID, banners: SessionBanners?) {
        let normalized = banners?.isEmpty == true ? nil : banners
        guard let existing = slotsByTabID[tabID] else {
            guard let normalized else { return }
            let slot = BannerSlot()
            slot.value = normalized
            slotsByTabID[tabID] = slot
            return
        }
        guard existing.value != normalized else { return }
        existing.value = normalized
    }

    func clear(tabID: UUID) {
        slotsByTabID[tabID]?.value = nil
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
