import RepoPromptSettingsCore

//
//  TooltipBubble.swift
//  RepoPrompt
//
//  Updated 2025-12-17.
//  All tooltip runtime state moved to reference container (TooltipHoverRuntime) to prevent
//  AppKit updateConstraints/layout recursion crashes when tooltips are used inside popovers.
//

import AppKit // ← access FontScalePreset.current
import Foundation
import SwiftUI

// ──────────────────────────────────
// MARK: - Bubble

/// ──────────────────────────────────
package struct TooltipBubble: View {
    package let content: TooltipContent
    package let preset: FontScalePreset // NEW

    package init(content: TooltipContent, preset: FontScalePreset) {
        self.content = content
        self.preset = preset
    }

    private var maxWidth: CGFloat {
        320 * preset.scaleFactor
    }

    package var body: some View {
        Text(content.attributedText ?? AttributedString(content.text))
            .font(preset.captionFont) // was .caption
            .multilineTextAlignment(.leading)
            .padding(8 * preset.scaleFactor) // scale padding
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: maxWidth, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(6 * preset.scaleFactor) // scale corner radius
            .overlay(
                RoundedRectangle(cornerRadius: 6 * preset.scaleFactor)
                    .stroke(Color.primary.opacity(0.15), lineWidth: 0.5)
            )
            .shadow(radius: 2 * preset.scaleFactor)
            .allowsHitTesting(false)
    }
}

// ──────────────────────────────────
// MARK: - Placement

/// ──────────────────────────────────
package enum TooltipPlacement { case top, bottom, left, right, topLeft, topRight, bottomLeft, bottomRight }

package struct TooltipContent {
    package let text: String
    package let attributedText: AttributedString?

    package init(_ text: String) {
        self.text = text
        attributedText = nil
    }

    package init(attributedText: AttributedString, plainText: String) {
        text = plainText
        self.attributedText = attributedText
    }
}

// ──────────────────────────────────
// MARK: - Modifier

/// ──────────────────────────────────
@MainActor
private struct HoverTooltipModifier: ViewModifier {
    let tooltipContent: TooltipContent?
    let placement: TooltipPlacement
    private let showDelay: TimeInterval = 0.3 // 300 ms

    /// Reference state avoids publishing SwiftUI changes during AppKit layout.
    @State private var runtime = TooltipHoverRuntime()

    /// Forces AnchorGeometryView to re-report when hover starts (fixes ScrollView offset staleness).
    @State private var anchorRefreshID: UInt64 = 0

    /// Read lazily on the main actor (body/hover callbacks) instead of capturing the
    /// `@MainActor` singleton in a stored property initializer. Every `.hoverTooltip`
    /// call constructs this struct, and eagerly touching `GlobalSettingsStore.shared`
    /// during construction crashed with EXC_BAD_ACCESS (REPOPROMPT-1H5).
    private var showTooltips: Bool {
        GlobalSettingsStore.shared.showTooltips()
    }

    private var preset: FontScalePreset {
        .current
    }

    func body(content: Content) -> some View {
        let rt = runtime
        content
            .background(AnchorGeometryView(refreshID: anchorRefreshID, onUpdate: rt.updateAnchor))
            .onHover { inside in
                if inside, showTooltips, let tooltipContent {
                    // Scrolling does not relayout the anchor; force a fresh report.
                    anchorRefreshID &+= 1
                    rt.schedulePresentation(after: showDelay, isEnabled: { showTooltips }) { [weak rt = rt, placement, preset] owner, rect in
                        rt?.showOverlay(content: tooltipContent, owner: owner, rect: rect, placement: placement, preset: preset)
                    }
                } else {
                    rt.cleanup()
                }
            }
            .onDisappear {
                rt.cleanup(resetContext: true)
            }
            .onReceive(GlobalSettingsStore.shared.objectWillChange) { _ in
                // `objectWillChange` fires before the new value is stored; re-check next turn.
                Task { @MainActor in
                    if !GlobalSettingsStore.shared.showTooltips() {
                        rt.cleanup()
                    }
                }
            }
    }
}

// ──────────────────────────────────
// MARK: - Public helper

/// ──────────────────────────────────
package extension View {
    /// Adds a pure-SwiftUI hover tooltip that adapts to font presets.
    func hoverTooltip(
        _ text: String?,
        _ placement: TooltipPlacement = .top
    ) -> some View {
        modifier(HoverTooltipModifier(tooltipContent: text.map(TooltipContent.init), placement: placement))
    }

    /// Adds a pure-SwiftUI hover tooltip with attributed text for small emphasis.
    func hoverTooltip(
        _ attributedText: AttributedString?,
        plainText: String,
        _ placement: TooltipPlacement = .top
    ) -> some View {
        modifier(HoverTooltipModifier(tooltipContent: attributedText.map { TooltipContent(attributedText: $0, plainText: plainText) }, placement: placement))
    }
}
