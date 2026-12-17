import AppKit
import Combine

/// SwiftUI supplies a standard Close item independently of our explicit commands.
/// Keep that item clickable, but let the configurable close-session/window binding
/// own its keyboard equivalent. Never strip unrelated responder-chain shortcuts.
@MainActor
final class ManagedCloseMenuShortcut {
    private var observations: Set<AnyCancellable> = []

    private let menus: () -> (main: NSMenu?, windows: NSMenu?)
    private let changedMenus = NSHashTable<NSMenu>.weakObjects()
    private var pending = false

    init(
        notifications: NotificationCenter = .default,
        menus: (() -> (main: NSMenu?, windows: NSMenu?))? = nil
    ) {
        self.menus = menus ?? { (NSApplication.shared.mainMenu, NSApplication.shared.windowsMenu) }
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification, NSMenu.didBeginTrackingNotification] {
            notifications.publisher(for: name)
                .sink { [weak self] note in
                    guard Thread.isMainThread, let menu = note.object as? NSMenu else { return }
                    MainActor.assumeIsolated { self?.scheduleReconciliation(for: menu) }
                }
                .store(in: &observations)
        }
    }

    private func scheduleReconciliation(for menu: NSMenu) {
        changedMenus.add(menu)
        guard !pending else { return }
        pending = true
        // SwiftUI can build a replacement before attaching it. Check ancestry on the
        // next default-mode turn, outside AppKit tracking, against the current main menu.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.reconcileChanges() }
        }
    }

    private func reconcileChanges() {
        defer {
            changedMenus.removeAllObjects()
            pending = false
        }
        let (main, windows) = menus()
        guard let main else { return }
        for menu in changedMenus.allObjects {
            var ancestor: NSMenu? = menu
            while let current = ancestor, current !== windows {
                if current === main {
                    Self.removeAutomaticCloseEquivalent(in: main, excluding: windows)
                    return
                }
                ancestor = current.supermenu
            }
        }
    }

    func reconcile() {
        let (main, windows) = menus()
        guard let main else { return }
        Self.removeAutomaticCloseEquivalent(in: main, excluding: windows)
    }

    static func removeAutomaticCloseEquivalent(in menu: NSMenu, excluding windows: NSMenu? = nil) {
        guard menu !== windows else { return }
        for item in menu.items {
            if item.action == #selector(NSWindow.performClose(_:)),
               item.keyEquivalent == "w",
               item.keyEquivalentModifierMask.intersection([.command, .control, .option, .shift]) == .command
            {
                item.keyEquivalent = ""
            }
            if let submenu = item.submenu { removeAutomaticCloseEquivalent(in: submenu, excluding: windows) }
        }
    }
}
