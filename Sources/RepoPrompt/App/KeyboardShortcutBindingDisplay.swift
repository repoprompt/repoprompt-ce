import AppKit
import Combine
import KeyboardShortcuts
import Observation
import RepoPromptSettingsCore

/// Display only: assignments and dispatch remain owned by KeyboardShortcuts.
/// Managed menu items deliberately have no native key equivalent. A second menu binding
/// would reserve the old keys and make the library's recorder reject remapping on macOS 15.
@MainActor
@Observable
final class KeyboardShortcutBindingDisplay {
    private(set) var labels: [KeyboardShortcuts.Name: String] = [:]
    /// Mirrors the master switch so in-content hints for local bindings disappear when it is off.
    private(set) var shortcutsEnabled = true
    @ObservationIgnored private var observations: Set<AnyCancellable> = []
    @ObservationIgnored private var settingsObservation: SettingsSubscription?
    @ObservationIgnored private var cachedRawValues: [KeyboardShortcuts.Name: String] = [:]
    @ObservationIgnored private let changes = PassthroughSubject<Void, Never>()
    private static let catalogNames: [KeyboardShortcuts.Name] = KeyboardShortcutCatalog.sections
        .flatMap(\.bindings)
        .map(\.name)

    init() {
        refresh()
        // Shortcut descriptions depend on the keyboard layout as well as the stored chord.
        NotificationCenter.default.publisher(for: NSTextInputContext.keyboardSelectionDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observations)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshIfShortcutDefaultsChanged() }
            .store(in: &observations)
        settingsObservation = GlobalSettingsStore.shared.observeChanges { [weak self] in
            RunLoop.main.perform { MainActor.assumeIsolated { self?.refreshEnabledState() } }
        }
    }

    func observeChanges(_ action: @escaping @MainActor () -> Void) -> AnyCancellable {
        changes.sink { _ in
            MainActor.assumeIsolated { action() }
        }
    }

    private func refreshEnabledState() {
        let enabled = GlobalSettingsStore.shared.enableKeyboardShortcuts()
        if shortcutsEnabled != enabled {
            shortcutsEnabled = enabled
            changes.send(())
        }
    }

    private func refreshIfShortcutDefaultsChanged() {
        let defaults = UserDefaults.standard
        var changed = false
        for name in Self.catalogNames where cachedRawValues[name] != defaults.string(forKey: "KeyboardShortcuts_\(name.rawValue)") {
            changed = true
            break
        }
        if changed {
            refresh()
        } else {
            refreshEnabledState()
        }
    }

    func refresh() {
        let defaults = UserDefaults.standard
        var updatedRaw: [KeyboardShortcuts.Name: String] = [:]
        updatedRaw.reserveCapacity(Self.catalogNames.count)
        let updated = Dictionary(uniqueKeysWithValues: Self.catalogNames.map { name in
            updatedRaw[name] = defaults.string(forKey: "KeyboardShortcuts_\(name.rawValue)")
            return (name, KeyboardShortcuts.getShortcut(for: name)?.description ?? "")
        })
        cachedRawValues = updatedRaw
        var didChange = false
        if labels != updated {
            labels = updated
            didChange = true
        }
        let enabled = GlobalSettingsStore.shared.enableKeyboardShortcuts()
        if shortcutsEnabled != enabled {
            shortcutsEnabled = enabled
            didChange = true
        }
        if didChange {
            changes.send(())
        }
    }

    /// Hint text for a view-dispatched binding: empty when cleared or when shortcuts are off.
    func localLabel(for name: KeyboardShortcuts.Name) -> String {
        shortcutsEnabled ? labels[name] ?? "" : ""
    }

    func title(_ title: String, for name: KeyboardShortcuts.Name) -> String {
        guard let label = labels[name], !label.isEmpty else { return title }
        return "\(title)    \(label)"
    }
}
