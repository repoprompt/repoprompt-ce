import AppKit
import RepoPromptWorkspaceCore
import SwiftUI

extension WorkspaceColor {
    /// The live Apple system colour, so it adapts to light/dark, vibrancy and Increase Contrast the
    /// same way it does in Apple's apps. Only the legacy `magenta` uses its fixed reference values.
    var nsColor: NSColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .lime: .systemMint
        case .teal: .systemTeal
        case .aqua: .systemCyan
        case .blue: .systemBlue
        case .indigo: .systemIndigo
        case .violet: .systemPurple
        case .pink: .systemPink
        case .brown: .systemBrown
        case .grey: .systemGray
        case .magenta: Self.appearanceColor(light: lightHex, dark: darkHex)
        }
    }

    var color: Color {
        Color(nsColor: nsColor)
    }

    /// A small filled circle for menu items. Not a template image, so menus keep its colour; it
    /// draws lazily, so it follows the menu's appearance.
    var menuSwatchImage: NSImage {
        let fill = nsColor
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            fill.setFill()
            circle.fill()
            NSColor.labelColor.withAlphaComponent(0.15).setStroke()
            circle.lineWidth = 0.5
            circle.stroke()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = displayName
        return image
    }

    private static func appearanceColor(light: UInt32, dark: UInt32) -> NSColor {
        let light = srgb(light)
        let dark = srgb(dark)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    private static func srgb(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
