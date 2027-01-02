import AppKit
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import SwiftUI

extension AgentSidebarSelectionGesture {
    @MainActor
    static var currentEvent: Self {
        var modifiers: AgentSidebarSelectionModifiers = []
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return Self(modifiers: modifiers)
    }
}

@MainActor
func agentSidebarSelectionButton(isSelected: Bool, isInteractionEnabled: Bool, title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .padding(6)
            .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .padding(-6) // Keep the row layout unchanged around the larger hit target.
    .disabled(!isInteractionEnabled)
    .accessibilityLabel("\(isSelected ? "Deselect" : "Select") \(title)")
    .accessibilityValue(isSelected ? "Selected" : "Not selected")
}

@MainActor
func agentSidebarRowActionButton(systemImage: String, isHovered: Binding<Bool>, highlightColor: Color, tooltip: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: systemImage)
            .font(.system(size: 11))
            .foregroundColor(isHovered.wrappedValue ? highlightColor : .secondary)
    }
    .buttonStyle(.plain)
    .onHover { isHovered.wrappedValue = $0 }
    .hoverTooltip(tooltip)
}

/// Everything the stashed row needs scaled for the caller's font preset, as plain values.
/// The preset-aware initializer lives next to the call site (`AgentSessionsSidebarView`) so this
/// file stays free of App-layer references.
struct AgentStashedSessionRowMetrics: Equatable {
    var rowMinHeight, rowHorizontalPadding, rowVerticalPadding, rowCornerRadius: CGFloat
    var rowSpacing, titlePinSpacing, leadingIconSize, leadingIconSlotWidth, pinIconSize: CGFloat
}
