import AppKit
import Carbon.HIToolbox
import KeyboardShortcuts
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import SwiftUI

/// User-assignable bindings that are dispatched by the focused view instead of Carbon.
///
/// Carbon hot keys swallow their key everywhere in the app, so contextual commands (Re-prompt in the
/// composer, Send original while a rewrite is shown) would break ordinary typing if registered there.
/// These names live in the Settings catalog like every other binding, but the coordinator keeps them
/// unregistered and the owning view matches the current assignment itself.
enum LocalKeyboardShortcut {
    static let names: [KeyboardShortcuts.Name] = [
        .repromptDraft,
        .repromptSendOriginal,
        .queueMessage,
        .transcriptScrollToTop,
        .transcriptScrollToBottom,
        .transcriptPreviousResponse,
        .transcriptNextResponse,
        .transcriptToggleFoldAllTools
    ]

    /// Local bindings honor the Settings master switch like every other catalog row.
    @MainActor
    static var isEnabled: Bool {
        GlobalSettingsStore.shared.enableKeyboardShortcuts()
    }

    /// Whether `event` is the current, enabled assignment for `name`. Keypad Enter matches Return.
    @MainActor
    static func matches(_ event: NSEvent, _ name: KeyboardShortcuts.Name) -> Bool {
        guard isEnabled, let shortcut = KeyboardShortcuts.getShortcut(for: name) else { return false }
        return matches(event, shortcut)
    }

    static func matches(_ event: NSEvent, _ shortcut: KeyboardShortcuts.Shortcut) -> Bool {
        guard event.type == .keyDown else { return false }
        let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        return normalizedKeyCode(Int(event.keyCode)) == normalizedKeyCode(shortcut.carbonKeyCode)
            && event.modifierFlags.intersection(relevant) == shortcut.modifiers.intersection(relevant)
    }

    /// Return and keypad Enter are one key for these commands, whichever was recorded.
    static func sameBinding(_ lhs: KeyboardShortcuts.Shortcut, _ rhs: KeyboardShortcuts.Shortcut) -> Bool {
        let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        return normalizedKeyCode(lhs.carbonKeyCode) == normalizedKeyCode(rhs.carbonKeyCode)
            && lhs.modifiers.intersection(relevant) == rhs.modifiers.intersection(relevant)
    }

    private static func normalizedKeyCode(_ keyCode: Int) -> Int {
        keyCode == kVK_ANSI_KeypadEnter ? kVK_Return : keyCode
    }

    /// SwiftUI equivalent of the current, enabled assignment, for `.keyboardShortcut(_:)` on local buttons.
    @MainActor
    static func swiftUIShortcut(for name: KeyboardShortcuts.Name, isActive: Bool = true) -> SwiftUI.KeyboardShortcut? {
        guard isActive, isEnabled, let shortcut = KeyboardShortcuts.getShortcut(for: name),
              let keyEquivalent = swiftUIKeyEquivalent(for: shortcut)
        else { return nil }
        var modifiers: SwiftUI.EventModifiers = []
        if shortcut.modifiers.contains(.command) { modifiers.insert(.command) }
        if shortcut.modifiers.contains(.option) { modifiers.insert(.option) }
        if shortcut.modifiers.contains(.control) { modifiers.insert(.control) }
        if shortcut.modifiers.contains(.shift) { modifiers.insert(.shift) }
        return SwiftUI.KeyboardShortcut(keyEquivalent, modifiers: modifiers)
    }

    /// Maps Carbon special keys (arrows, Home/End, Page Up/Down, Return, etc.) to SwiftUI's
    /// function-key `KeyEquivalent` scalars instead of printable menu glyphs like `"↑"`.
    @MainActor
    private static func swiftUIKeyEquivalent(for shortcut: KeyboardShortcuts.Shortcut) -> SwiftUI.KeyEquivalent? {
        switch normalizedKeyCode(shortcut.carbonKeyCode) {
        case kVK_UpArrow:
            return .upArrow
        case kVK_DownArrow:
            return .downArrow
        case kVK_LeftArrow:
            return .leftArrow
        case kVK_RightArrow:
            return .rightArrow
        case kVK_Home:
            return .home
        case kVK_End:
            return .end
        case kVK_PageUp:
            return .pageUp
        case kVK_PageDown:
            return .pageDown
        case kVK_Return:
            return .return
        case kVK_Escape:
            return .escape
        case kVK_Tab:
            return .tab
        case kVK_Space:
            return .space
        case kVK_Delete:
            return .delete
        case kVK_ForwardDelete:
            return .deleteForward
        default:
            guard let character = shortcut.nsMenuItemKeyEquivalent?.first else { return nil }
            return KeyEquivalent(character)
        }
    }
}

/// Limit shortcut remap updates to the hint instead of invalidating the editor.
private struct LocalShortcutTooltip: ViewModifier {
    let title: String
    let name: KeyboardShortcuts.Name
    private let display = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    func body(content: Content) -> some View {
        let key = display.localLabel(for: name)
        content.hoverTooltip(key.isEmpty ? title : "\(title) (\(key))")
    }
}

/// Observes `KeyboardShortcutBindingDisplay` locally so remaps update `.keyboardShortcut(_:)`
/// live without invalidating the parent view.
private struct LocalKeyboardShortcutModifier: ViewModifier {
    let name: KeyboardShortcuts.Name
    let isActive: Bool
    private let display = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    func body(content: Content) -> some View {
        let _ = display.localLabel(for: name)
        content.keyboardShortcut(LocalKeyboardShortcut.swiftUIShortcut(for: name, isActive: isActive))
    }
}

extension View {
    func localShortcutTooltip(_ title: String, for name: KeyboardShortcuts.Name) -> some View {
        modifier(LocalShortcutTooltip(title: title, name: name))
    }

    /// Applies the current assignment of a local binding; no shortcut when cleared.
    func localKeyboardShortcut(_ name: KeyboardShortcuts.Name, isActive: Bool = true) -> some View {
        modifier(LocalKeyboardShortcutModifier(name: name, isActive: isActive))
    }
}
