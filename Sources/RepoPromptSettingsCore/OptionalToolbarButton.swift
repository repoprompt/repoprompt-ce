/// Presentation only: these preferences never authorize or disable a feature.
package enum OptionalToolbarButton: CaseIterable, Hashable {
    case interview
    case reprompt
    case modelRouter
    case autoEffort
    case codeMaps
    case computerUse

    var preference: WritableKeyPath<GlobalScalarPreferences.UISettings, Bool?> {
        switch self {
        case .interview: \.showInterviewButton
        case .reprompt: \.showRepromptButton
        case .modelRouter: \.showModelRouterButton
        case .autoEffort: \.showAutoEffortButton
        case .codeMaps: \.showCodeMapButtons
        case .computerUse: \.showComputerUseButton
        }
    }

    package func isVisible(in shownButtons: Set<Self>, eligible: Bool = true, activeOrBusy: Bool = false) -> Bool {
        eligible && (shownButtons.contains(self) || (self != .codeMaps && activeOrBusy))
    }
}
