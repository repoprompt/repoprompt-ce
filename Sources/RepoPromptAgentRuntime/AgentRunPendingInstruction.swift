import Foundation

/// A provider follow-up and its separately typed, locally restorable draft. Provider text
/// may mix local and managed ACP steering; its contents never establish draft authorship.
package struct AgentRunPendingInstruction: Equatable, ExpressibleByStringLiteral {
    /// Keep each producer's authority separate so revocation can remove only its segment.
    package struct ACPManagedFollowUpContext {
        package let segments: [AgentTabSession.ACPSteeringInstruction]
        package init(segments: [AgentTabSession.ACPSteeringInstruction]) {
            self.segments = segments
        }

        package var managedEntries: [AgentTabSession.ACPSteeringManagedContext] {
            segments.compactMap(\.managed)
        }
    }

    package let acpManagedContext: ACPManagedFollowUpContext?
    package let providerText: String
    package let localDraftText: String?
    /// Retains the producer's original Stop generation across terminal follow-up handoffs.
    package let stopFence: AgentRunStartStopFence?
    package var skipsSlashExpansion: Bool

    package init(providerText: String, localDraftText: String?, stopFence: AgentRunStartStopFence? = nil, skipsSlashExpansion: Bool = false, acpManagedContext: ACPManagedFollowUpContext? = nil) {
        self.acpManagedContext = acpManagedContext
        self.providerText = providerText
        self.localDraftText = localDraftText
        self.stopFence = stopFence
        self.skipsSlashExpansion = skipsSlashExpansion
    }

    package func retainingStopFence(_ fence: AgentRunStartStopFence) -> Self {
        Self(providerText: providerText, localDraftText: localDraftText, stopFence: fence, skipsSlashExpansion: skipsSlashExpansion, acpManagedContext: acpManagedContext)
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.providerText == rhs.providerText && lhs.localDraftText == rhs.localDraftText
            && lhs.stopFence == rhs.stopFence && lhs.skipsSlashExpansion == rhs.skipsSlashExpansion
            && lhs.acpManagedContext?.segments.map(\.id) == rhs.acpManagedContext?.segments.map(\.id)
    }

    package init(stringLiteral value: String) {
        self.init(providerText: value, localDraftText: value)
    }

    package static func providerOnly(_ text: String) -> Self {
        Self(providerText: text, localDraftText: nil)
    }
}
