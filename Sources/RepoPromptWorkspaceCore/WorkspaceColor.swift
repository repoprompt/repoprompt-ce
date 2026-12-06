import Foundation

/// The fixed palette a user can assign to a workspace (`workspace.json` key `color`).
///
/// Raw values are the persisted ids and an external contract (see
/// `docs/architecture/workspace-colors.md`): never rename or reuse one. Declaration order is the
/// menu order. Each colour renders its exact light/dark hex value through an appearance-resolving
/// `NSColor`, so external readers that copy the table match pixel for pixel.
public enum WorkspaceColor: String, CaseIterable, Identifiable, Sendable {
    case red
    case orange
    case yellow
    case lime
    case green
    case teal
    case aqua
    case blue
    case indigo
    case violet
    case magenta
    case pink
    case brown
    case grey

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Amber"
        case .lime: "Lime"
        case .green: "Green"
        case .teal: "Teal"
        case .aqua: "Sky"
        case .blue: "Blue"
        case .indigo: "Indigo"
        case .violet: "Violet"
        case .magenta: "Plum"
        case .pink: "Rose"
        case .brown: "Brown"
        // The id keeps the Map-compatible spelling; the UI uses US English.
        case .grey: "Gray"
        }
    }

    /// VoiceOver label shared by every dot that shows this colour; the workspace stickers also use
    /// it as their accessibility value.
    public var accessibilityLabel: String {
        "Workspace color: \(displayName)"
    }

    /// sRGB value for light appearances (darker, for contrast on light chrome).
    public var lightHex: UInt32 {
        switch self {
        case .red: 0xB83A3A
        case .orange: 0xC8612C
        case .yellow: 0xAE7D16
        case .lime: 0x708D28
        case .green: 0x2C7D46
        case .teal: 0x177A7A
        case .aqua: 0x2582B8
        case .blue: 0x305FBD
        case .indigo: 0x4343A2
        case .violet: 0x6E49B8
        case .magenta: 0x983A84
        case .pink: 0xC74A6E
        case .brown: 0x8A6246
        case .grey: 0x70757D
        }
    }

    /// sRGB value for dark appearances (brighter, for contrast on dark chrome).
    public var darkHex: UInt32 {
        switch self {
        case .red: 0xE06C6C
        case .orange: 0xE38C5A
        case .yellow: 0xDCB750
        case .lime: 0xA6C564
        case .green: 0x62B678
        case .teal: 0x49B5B0
        case .aqua: 0x63BCE8
        case .blue: 0x6893E6
        case .indigo: 0x6F76CC
        case .violet: 0xA485E4
        case .magenta: 0xD076BA
        case .pink: 0xE8839E
        case .brown: 0xBA9476
        case .grey: 0x9A9FA8
        }
    }

    /// Maps a persisted id to a colour. Trims and lowercases; empty or unknown ids mean None.
    public static func resolve(_ id: String?) -> WorkspaceColor? {
        guard let id = normalizedID(id) else { return nil }
        return WorkspaceColor(rawValue: id)
    }

    /// The canonical stored form of an id: trimmed and lowercased, nil when empty. Unknown ids are
    /// kept, so an id written by a newer build survives a re-save.
    public static func normalizedID(_ id: String?) -> String? {
        guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}

/// One swatch in the workspace colour picker: None (`color == nil`) or a palette colour.
public struct WorkspaceColorPickerOption: Equatable, Identifiable, Sendable {
    public let color: WorkspaceColor?
    public let isSelected: Bool

    public init(color: WorkspaceColor?, isSelected: Bool) {
        self.color = color
        self.isSelected = isSelected
    }

    public var id: String {
        color?.rawValue ?? ""
    }

    /// Tooltip and VoiceOver label for the swatch.
    public var label: String {
        color?.displayName ?? "None"
    }

    /// None first, then the palette in declaration order; exactly one option matches `selection`.
    public static func options(selection: WorkspaceColor?) -> [WorkspaceColorPickerOption] {
        ([nil] + WorkspaceColor.allCases.map(Optional.some)).map { color in
            WorkspaceColorPickerOption(color: color, isSelected: color == selection)
        }
    }
}
