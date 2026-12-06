import SwiftUI

package enum AppSidebarSizing {
    package static let minWidth: CGFloat = 325
    package static let idealWidth: CGFloat = 364
    package static let maxWidth: CGFloat = 425
}

package enum AgentSidebarSizing {
    package static let minWidth: CGFloat = 300
    package static let idealWidth: CGFloat = 340
    package static let maxWidth: CGFloat = 425
    package static let minimumDetailWidth: CGFloat = 560

    package static func minWidth(for preset: FontScalePreset) -> CGFloat {
        preset.scaledClamped(minWidth, max: 390)
    }

    package static func idealWidth(for preset: FontScalePreset) -> CGFloat {
        max(minWidth(for: preset), preset.scaledClamped(idealWidth, max: 460))
    }

    package static func maxWidth(for preset: FontScalePreset) -> CGFloat {
        max(idealWidth(for: preset), preset.scaledClamped(maxWidth, max: 560))
    }

    package static func resolvedMaxWidth(for containerWidth: CGFloat, preset: FontScalePreset) -> CGFloat {
        let scaledMinWidth = minWidth(for: preset)
        let clampedWidth = max(scaledMinWidth, containerWidth - minimumDetailWidth)
        return min(maxWidth(for: preset), clampedWidth)
    }

    package static func resolvedIdealWidth(for containerWidth: CGFloat, preset: FontScalePreset) -> CGFloat {
        min(idealWidth(for: preset), resolvedMaxWidth(for: containerWidth, preset: preset))
    }

    package static func resolvedMaxWidth(for containerWidth: CGFloat) -> CGFloat {
        resolvedMaxWidth(for: containerWidth, preset: FontScalePreset.current)
    }

    package static func resolvedIdealWidth(for containerWidth: CGFloat) -> CGFloat {
        resolvedIdealWidth(for: containerWidth, preset: FontScalePreset.current)
    }
}
