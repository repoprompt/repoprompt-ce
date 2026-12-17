import Foundation

/// The fixed palette a user can assign to a workspace (`workspace.json` key `color`) or to an Agent
/// session (`composeTabs[].color`).
///
/// Raw values are the persisted ids and an external contract (see
/// `docs/architecture/workspace-colors.md`): never rename or reuse one. The palette is Apple's
/// system colours in the order Apple's own apps list them; the app renders the live
/// `NSColor.system*` value, so colours follow light/dark and Increase Contrast exactly like Finder,
/// Reminders and Calendar. Declaration order is the menu order. `magenta` predates the Apple palette
/// and has no system equivalent: it still resolves and renders, but pickers only offer it while it
/// is the current choice (see `pickerColors(including:)`).
public enum WorkspaceColor: String, CaseIterable, Identifiable, Sendable {
    case red
    case orange
    case yellow
    case green
    case lime
    case teal
    case aqua
    case blue
    case indigo
    case violet
    case pink
    case brown
    case grey
    case magenta

    public var id: String {
        rawValue
    }

    /// Apple's names for the system colours. Ids keep their original spelling (`lime`, `aqua`,
    /// `violet`, `grey`) because they are persisted.
    public var displayName: String {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .lime: "Mint"
        case .teal: "Teal"
        case .aqua: "Cyan"
        case .blue: "Blue"
        case .indigo: "Indigo"
        case .violet: "Purple"
        case .pink: "Pink"
        case .brown: "Brown"
        case .grey: "Gray"
        case .magenta: "Magenta"
        }
    }

    /// VoiceOver label shared by every dot that shows this colour as a workspace colour; the
    /// workspace stickers also use it as their accessibility value.
    public var accessibilityLabel: String {
        "Workspace color: \(displayName)"
    }

    /// Whether pickers list this colour for a new choice. Only the legacy `magenta` is hidden.
    public var isOfferedInPickers: Bool {
        self != .magenta
    }

    /// The colours a picker lists, in menu order: the Apple palette, plus `current` when it is a
    /// legacy colour, so an existing choice still shows its checkmark.
    public static func pickerColors(including current: WorkspaceColor? = nil) -> [WorkspaceColor] {
        allCases.filter { $0.isOfferedInPickers || $0 == current }
    }

    /// Reference sRGB value of the system colour in the standard light appearance (macOS 26), for
    /// external readers. The app renders the live system colour, which Apple may retune between
    /// releases; `magenta` renders exactly this value.
    public var lightHex: UInt32 {
        switch self {
        case .red: 0xFF383C
        case .orange: 0xFF8D28
        case .yellow: 0xFFCC00
        case .green: 0x34C759
        case .lime: 0x00C8B3
        case .teal: 0x00C3D0
        case .aqua: 0x00C0E8
        case .blue: 0x0088FF
        case .indigo: 0x6155F5
        case .violet: 0xCB30E0
        case .pink: 0xFF2D55
        case .brown: 0xAC7F5E
        case .grey: 0x8E8E93
        case .magenta: 0xC23BB0
        }
    }

    /// Reference sRGB value of the system colour in the standard dark appearance (macOS 26).
    public var darkHex: UInt32 {
        switch self {
        case .red: 0xFF4245
        case .orange: 0xFF9230
        case .yellow: 0xFFD600
        case .green: 0x30D158
        case .lime: 0x00DAC3
        case .teal: 0x00D2E0
        case .aqua: 0x3CD3FE
        case .blue: 0x0091FF
        case .indigo: 0x6D7CFF
        case .violet: 0xDB34F2
        case .pink: 0xFF375F
        case .brown: 0xB78A66
        case .grey: 0x98989D
        case .magenta: 0xE15FD0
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

    /// None first, then the offered palette in declaration order; exactly one option matches
    /// `selection` (a legacy selection is listed so it stays visible).
    public static func options(selection: WorkspaceColor?) -> [WorkspaceColorPickerOption] {
        ([nil] + WorkspaceColor.pickerColors(including: selection).map(Optional.some)).map { color in
            WorkspaceColorPickerOption(color: color, isSelected: color == selection)
        }
    }
}
