import AppKit
import RepoPromptWorkspaceCore
import SwiftUI

extension WorkspaceColor {
    /// Appearance-aware colour: the dark value for dark appearances, else the light value.
    var nsColor: NSColor {
        let light = Self.srgb(lightHex)
        let dark = Self.srgb(darkHex)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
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

    private static func srgb(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
