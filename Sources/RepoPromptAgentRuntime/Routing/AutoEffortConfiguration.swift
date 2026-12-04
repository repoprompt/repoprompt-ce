import Foundation

/// Durable Auto Effort intent. A missing service field retains the legacy Jev selection
/// without writing it; blank and unknown explicit values remain exact and unavailable.
package struct AutoEffortConfiguration: Equatable {
    package let enabled: Bool
    package let selectedBackendRawValue: String?
    package let revision: UInt64

    package var selectedBackendID: DecisionServiceID? {
        guard let raw = selectedBackendRawValue else { return .jev }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return DecisionServiceID(rawValue: raw)
    }

    package init(
        enabled: Bool,
        selectedBackendRawValue: String?,
        revision: UInt64
    ) {
        self.enabled = enabled
        self.selectedBackendRawValue = selectedBackendRawValue
        self.revision = revision
    }
}
