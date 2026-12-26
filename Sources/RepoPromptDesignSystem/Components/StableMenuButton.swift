import AppKit
import SwiftUI

/// A SwiftUI-labelled button that presents an AppKit `NSMenu`.
///
/// Use this instead of SwiftUI `Menu` for long-lived model pickers that sit in highly
/// reactive views. AppKit owns menu tracking, the open menu is screen-anchored, and a
/// shared presenter retains it — so unrelated SwiftUI invalidations and even removal
/// of this button's view do not tear down the open picker.
package struct StableMenuButton<Label: View>: View {
    package enum TriggerStyle {
        case automatic
        case borderless
        case plain
    }

    package let items: () -> [StableMenuItem]
    package let triggerStyle: TriggerStyle
    package let onOpen: @MainActor () -> Void
    @ViewBuilder package let label: () -> Label

    @StateObject private var anchor = StableMenuAnchor()

    package init(
        items: @escaping () -> [StableMenuItem],
        triggerStyle: TriggerStyle = .automatic,
        onOpen: @escaping @MainActor () -> Void = {},
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.items = items
        self.triggerStyle = triggerStyle
        self.onOpen = onOpen
        self.label = label
    }

    package var body: some View {
        switch triggerStyle {
        case .automatic:
            button
        case .borderless:
            button.buttonStyle(.borderless)
        case .plain:
            button.buttonStyle(.plain)
        }
    }

    private var button: some View {
        Button {
            onOpen()
            if let view = anchor.view {
                view.window?.stableMenuPresenter.present(items(), from: view)
            }
        } label: {
            label()
        }
        .background(
            StableMenuAnchorView(anchor: anchor)
                .allowsHitTesting(false)
        )
    }
}

package enum StableMenuItemStyle: Equatable {
    case normal
    case warning
    case tinted(NSColor)

    package var foregroundColor: NSColor? {
        switch self {
        case .normal: nil
        case .warning: .systemOrange
        case let .tinted(color): color
        }
    }
}

package struct StableMenuItem {
    private enum Kind {
        case action(() -> Void)
        case submenu([StableMenuItem], (@MainActor () -> StableMenuItem)?)
        case separator
        case header
    }

    private var kind: Kind
    package let title: String
    package let isEnabled: Bool
    package let isSelected: Bool
    package let imageSystemName: String?
    /// Colours only the item's symbol (a colour swatch), leaving the title in the menu's normal
    /// text colour. Takes precedence over `style` for the image.
    package let imageColor: NSColor?
    package let style: StableMenuItemStyle
    /// Optional VoiceOver overrides forwarded to the produced `NSMenuItem`: the label
    /// replaces the spoken title, the value carries counts/state, and the hint is help.
    package let accessibilityLabel: String?
    package let accessibilityValue: String?
    package let accessibilityHint: String?

    private init(
        title: String,
        kind: Kind,
        isEnabled: Bool = true,
        isSelected: Bool = false,
        imageSystemName: String? = nil,
        imageColor: NSColor? = nil,
        style: StableMenuItemStyle = .normal,
        accessibilityLabel: String? = nil,
        accessibilityValue: String? = nil,
        accessibilityHint: String? = nil
    ) {
        self.title = title
        self.kind = kind
        self.isEnabled = isEnabled
        self.isSelected = isSelected
        self.imageSystemName = imageSystemName
        self.imageColor = imageColor
        self.style = style
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
        self.accessibilityHint = accessibilityHint
    }

    package static func action(
        _ title: String,
        isEnabled: Bool = true,
        isSelected: Bool = false,
        imageSystemName: String? = nil,
        imageColor: NSColor? = nil,
        style: StableMenuItemStyle = .normal,
        accessibilityLabel: String? = nil,
        accessibilityValue: String? = nil,
        accessibilityHint: String? = nil,
        _ action: @escaping () -> Void
    ) -> StableMenuItem {
        StableMenuItem(
            title: title,
            kind: .action(action),
            isEnabled: isEnabled,
            isSelected: isSelected,
            imageSystemName: imageSystemName,
            imageColor: imageColor,
            style: style,
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue,
            accessibilityHint: accessibilityHint
        )
    }

    package static func submenu(
        _ title: String,
        imageSystemName: String? = nil,
        style: StableMenuItemStyle = .normal,
        accessibilityLabel: String? = nil,
        accessibilityValue: String? = nil,
        accessibilityHint: String? = nil,
        items: [StableMenuItem]
    ) -> StableMenuItem {
        StableMenuItem(
            title: title,
            kind: .submenu(items, nil),
            imageSystemName: imageSystemName,
            style: style,
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue,
            accessibilityHint: accessibilityHint
        )
    }

    package static func header(_ title: String) -> StableMenuItem {
        StableMenuItem(title: title, kind: .header, isEnabled: false)
    }

    package static func message(_ title: String) -> StableMenuItem {
        StableMenuItem(title: title, kind: .header, isEnabled: false)
    }

    package static var separator: StableMenuItem {
        StableMenuItem(title: "", kind: .separator, isEnabled: false)
    }

    package var submenuItems: [StableMenuItem]? {
        guard case let .submenu(items, _) = kind else { return nil }
        return items
    }

    /// Opt-in refresh at AppKit's pre-tracking update boundary. The parent item and
    /// root menu remain fixed; model publications never mutate a tracked submenu.
    package func refreshingSubmenu(_ items: @escaping @MainActor () -> StableMenuItem) -> StableMenuItem {
        guard case let .submenu(initialItems, _) = kind else { return self }
        var item = self
        item.kind = .submenu(initialItems, items)
        return item
    }

    fileprivate func makeMenuItem(fontPreset: FontScalePreset = .current) -> NSMenuItem {
        switch kind {
        case .separator:
            return .separator()
        case .header:
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            configureImage(on: item)
            configureTitle(on: item, fontPreset: fontPreset)
            configureAccessibility(on: item)
            return item
        case let .action(action):
            let item = NSMenuItem(title: title, action: #selector(StableMenuActionBox.invoke), keyEquivalent: "")
            let actionBox = StableMenuActionBox(action: action)
            item.target = actionBox
            item.representedObject = actionBox
            item.isEnabled = isEnabled
            item.state = isSelected ? .on : .off
            configureImage(on: item)
            configureTitle(on: item, fontPreset: fontPreset)
            configureAccessibility(on: item)
            return item
        case let .submenu(childItems, itemsProvider):
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = isEnabled
            item.state = isSelected ? .on : .off
            item.submenu = NSMenu.stableMenu(from: childItems, fontPreset: fontPreset)
            if let itemsProvider, let submenu = item.submenu {
                let updater = MainActor.assumeIsolated {
                    StableSubmenuUpdater(items: itemsProvider, fontPreset: fontPreset)
                }
                submenu.delegate = updater
                // NSMenu does not retain its delegate. Its lifetime follows this submenu,
                // independent of SwiftUI trigger updates or teardown during root tracking.
                objc_setAssociatedObject(submenu, &stableSubmenuUpdaterKey, updater, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
            configureImage(on: item)
            configureTitle(on: item, fontPreset: fontPreset)
            configureAccessibility(on: item)
            return item
        }
    }

    private func configureAccessibility(on item: NSMenuItem) {
        if let accessibilityLabel {
            item.setAccessibilityLabel(accessibilityLabel)
        }
        if let accessibilityValue {
            item.setAccessibilityValue(accessibilityValue)
        }
        if let accessibilityHint {
            item.setAccessibilityHelp(accessibilityHint)
        }
    }

    private func configureImage(on item: NSMenuItem) {
        guard let imageSystemName,
              let image = NSImage(systemSymbolName: imageSystemName, accessibilityDescription: title)
        else {
            return
        }
        if let color = imageColor ?? style.foregroundColor,
           let warningImage = image.withSymbolConfiguration(.init(paletteColors: [color]))
        {
            warningImage.isTemplate = false
            item.image = warningImage
        } else {
            image.isTemplate = true
            item.image = image
        }
    }

    private func configureTitle(on item: NSMenuItem, fontPreset: FontScalePreset) {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: fontPreset.nsFont(sizeAtNormal: CGFloat(NSFont.systemFontSize), rounded: false)
        ]
        if let color = style.foregroundColor {
            attributes[.foregroundColor] = color
        }
        item.attributedTitle = NSAttributedString(string: title, attributes: attributes)
    }
}

private var stableSubmenuUpdaterKey = 0

@MainActor
private final class StableSubmenuUpdater: NSObject, NSMenuDelegate {
    private let items: @MainActor () -> StableMenuItem
    private let fontPreset: FontScalePreset

    init(items: @escaping @MainActor () -> StableMenuItem, fontPreset: FontScalePreset) {
        self.items = items
        self.fontPreset = fontPreset
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let updatedItem = items()
        if let parent = menu.supermenu?.items.first(where: { $0.submenu === menu }) {
            parent.setAccessibilityValue(updatedItem.accessibilityValue)
        }
        menu.removeAllItems()
        for item in updatedItem.submenuItems ?? [] {
            menu.addItem(item.makeMenuItem(fontPreset: fontPreset))
        }
    }
}

package extension NSMenu {
    static func stableMenu(from items: [StableMenuItem], fontPreset: FontScalePreset = .current) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            menu.addItem(item.makeMenuItem(fontPreset: fontPreset))
        }
        return menu
    }
}

/// Per-button mount state used only to locate the trigger's on-screen position at
/// click time. The open menu's lifetime is owned by the window's `StableMenuPresenter`,
/// so tearing down or rebuilding the trigger cannot dismiss it mid-track.
@MainActor
package final class StableMenuAnchor: ObservableObject {
    package weak var view: NSView?

    package init() {}
}

private var stableMenuPresenterKey = 0

package extension NSWindow {
    /// The presenter owning this window's open `StableMenuButton` menu. Window-scoped
    /// rather than view-scoped so a trigger that unmounts mid-track cannot release the
    /// tracking menu — and window teardown can still dismiss it.
    var stableMenuPresenter: StableMenuPresenter {
        if let existing = objc_getAssociatedObject(self, &stableMenuPresenterKey) as? StableMenuPresenter {
            return existing
        }
        let presenter = StableMenuPresenter()
        objc_setAssociatedObject(self, &stableMenuPresenterKey, presenter, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return presenter
    }
}

/// Owner of the one AppKit menu currently tracking for `StableMenuButton` on a given
/// window. Retention lives on the window rather than in view-scoped state, so trigger
/// teardown cannot release the menu or break tracking.
@MainActor
package final class StableMenuPresenter: NSObject, NSMenuDelegate {
    /// The menu currently presented, retained for the duration of tracking.
    /// Exposed for tests that need to assert lifetime across trigger teardown.
    package private(set) var openMenu: NSMenu?
    private var windowCloseObserver: NSObjectProtocol?

    /// Presents `items` with its top corner at `anchorView`'s lower-left on-screen
    /// position, resolved once at click time. The `in: nil` popup interprets the
    /// point in screen coordinates, so tracking is not bound to the anchor view and
    /// survives the anchor leaving its window.
    package func present(_ items: [StableMenuItem], from anchorView: NSView?) {
        guard !items.isEmpty, let anchorView, let window = anchorView.window else { return }
        let menu = beginOpenMenu(items, in: window)

        let popupPoint = NSPoint(x: 0, y: anchorView.bounds.height + 2)
        let windowPoint = anchorView.convert(popupPoint, to: nil)
        let screenPoint = window.convertToScreen(NSRect(origin: windowPoint, size: .zero)).origin
        menu.popUp(positioning: nil, at: screenPoint, in: nil)
        finishOpenMenu(menu)
    }

    /// Presents `items` as a right-click context menu whose top corner sits at
    /// `screenPoint` — the click position. Screen anchoring (`in: nil`) keeps tracking
    /// unbound from any source view: a view-anchored popup's tracking session
    /// dismisses itself on the source view's next layout, which is the re-render
    /// teardown this path exists to prevent. Ownership matches `present(_:from:)` —
    /// the presenter retains the menu for the duration of tracking and window close
    /// cancels it.
    package func presentContextMenu(
        _ items: [StableMenuItem],
        atScreenPoint screenPoint: NSPoint,
        in window: NSWindow
    ) {
        guard !items.isEmpty else { return }
        let menu = beginOpenMenu(items, in: window)
        menu.popUp(positioning: nil, at: screenPoint, in: nil)
        finishOpenMenu(menu)
    }

    /// Builds the fixed root item tree, takes ownership for tracking, and arms the
    /// window-close observer. `closeOpenMenu` runs first so a reentrant presentation
    /// releases the previous observer token instead of overwriting it.
    private func beginOpenMenu(_ items: [StableMenuItem], in window: NSWindow) -> NSMenu {
        closeOpenMenu()
        let menu = NSMenu.stableMenu(from: items, fontPreset: FontScalePreset.current)
        menu.delegate = self
        openMenu = menu
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closeOpenMenu()
            }
        }
        return menu
    }

    /// `popUp` is synchronous: tracking has ended by the time it returns.
    /// `menuDidClose` clears `openMenu` when tracking ran; this covers the case where
    /// tracking never began (for example, no usable user session in a test host).
    private func finishOpenMenu(_ menu: NSMenu) {
        if openMenu === menu {
            releaseMenu()
        }
    }

    /// Cancels any in-flight tracking and releases the retained menu. Used when the
    /// owning window closes so an orphaned menu cannot linger.
    package func closeOpenMenu() {
        openMenu?.cancelTracking()
        releaseMenu()
    }

    private func releaseMenu() {
        openMenu = nil
        if let observer = windowCloseObserver {
            windowCloseObserver = nil
            NotificationCenter.default.removeObserver(observer)
        }
    }

    package func menuDidClose(_ menu: NSMenu) {
        guard openMenu === menu else { return }
        releaseMenu()
    }
}

/// Right-click target that presents a `StableMenuItem` context menu through the
/// window-scoped `StableMenuPresenter`. Used instead of SwiftUI `.contextMenu` on
/// surfaces whose menus a re-render dismantled mid-tracking: the presenter owns the
/// `NSMenu`, so host-view rebuilds cannot close it and window close still can.
///
/// Claiming hits directly would shadow the content underneath, so the region instead
/// listens through an app-local event monitor: a right mouse down or Control-click
/// landing inside the region's bounds is consumed and answered with the menu, and
/// every other event passes through untouched.
@MainActor
package final class StableMenuContextView: NSView {
    /// Evaluated per click; callers pass a snapshot-frozen builder.
    package var itemsProvider: () -> [StableMenuItem] = { [] }
    private var contextClickMonitor: Any?

    /// Never hit: the overlay covers the content but must not shadow its clicks —
    /// context clicks are intercepted by the event monitor before dispatch instead.
    override package func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    /// Installs the event monitor. Called by `StableMenuContextRegion` on mount.
    package func arm() {
        guard contextClickMonitor == nil else { return }
        contextClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.rightMouseDown, .leftMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated { self.handleContextClick(event) }
        }
    }

    /// Removes the event monitor. Called on dismantle and when the view leaves its
    /// window.
    package func disarm() {
        guard let monitor = contextClickMonitor else { return }
        contextClickMonitor = nil
        NSEvent.removeMonitor(monitor)
    }

    deinit {
        if let monitor = contextClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    override package func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            disarm()
        }
    }

    override package func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            arm()
        }
    }

    /// Returns `nil` (consuming the event) after scheduling presentation, or the
    /// event unchanged so normal dispatch continues.
    ///
    /// Presentation is deferred one run-loop pass so the blocking `popUp` does not
    /// run inside an event-monitor callback. The deferral deliberately bypasses the
    /// main dispatch queue — see `StableMenuDeferredPresentation`.
    private func handleContextClick(_ event: NSEvent) -> NSEvent? {
        let isContextClick = event.type == .rightMouseDown
            || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        let point = convert(event.locationInWindow, from: nil)
        guard isContextClick,
              window != nil,
              event.window === window,
              !isHiddenOrHasHiddenAncestor,
              bounds.contains(point),
              // `visibleRect` folds in clip-view clipping: a row scrolled out of a
              // non-lazy sidebar VStack keeps its bounds but has no visible slice,
              // so it must not steal clicks belonging to the content drawn there.
              visibleRect.contains(point)
        else { return event }
        let items = itemsProvider()
        guard !items.isEmpty else { return event }
        let windowPoint = event.locationInWindow
        StableMenuDeferredPresentation.schedule { [weak self] in
            self?.present(items, at: windowPoint)
        }
        return nil
    }

    /// VoiceOver's "Show Menu" action — presents at the region's own corner since
    /// there is no pointer position to anchor to.
    override package func accessibilityPerformShowMenu() -> Bool {
        presentAtRegionOrigin()
        return true
    }

    /// Presents the context menu at the region's upper-left on screen. Used by the
    /// VoiceOver path where no click position exists.
    package func presentAtRegionOrigin() {
        let items = itemsProvider()
        guard !items.isEmpty else { return }
        present(items, at: convert(NSPoint(x: bounds.minX, y: bounds.maxY), to: nil))
    }

    private func present(_ items: [StableMenuItem], at windowPoint: NSPoint) {
        guard let window else { return }
        let screenPoint = window.convertToScreen(
            NSRect(origin: windowPoint, size: .zero)
        ).origin
        window.stableMenuPresenter.presentContextMenu(
            items,
            atScreenPoint: screenPoint,
            in: window
        )
    }
}

/// Defers a menu presentation to the next main run-loop pass **without** going
/// through the main dispatch queue.
///
/// `NSMenu.popUp` runs a nested tracking run loop until the menu closes. libdispatch's
/// main-queue drain is not re-entrant, so a popup started from a
/// `DispatchQueue.main.async` block starves every other main-queue block — MainActor
/// jobs, timers that hop through the queue, Sentry's hang probe — for as long as the
/// menu stays open, which surfaced as the REPOPROMPT-16N "App Hanging" group. A
/// `CFRunLoopPerformBlock` callback carries no such guard: the nested tracking loop
/// keeps servicing the main queue while the menu is up.
package enum StableMenuDeferredPresentation {
    @MainActor
    package static func schedule(_ block: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                block()
            }
        }
        // Scheduling a block does not itself wake the loop; this call does.
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

/// Hosts a `StableMenuContextView` over the wrapped content's full bounds. The item
/// provider is re-evaluated at each click so callers can pass a hover-frozen snapshot
/// builder. `anchor` exposes the backing view for accessibility-driven presentation.
@MainActor
package struct StableMenuContextRegion: NSViewRepresentable {
    package let anchor: StableMenuAnchor
    private let identifier: NSUserInterfaceItemIdentifier?
    package let items: () -> [StableMenuItem]

    package init(
        anchor: StableMenuAnchor,
        identifier: NSUserInterfaceItemIdentifier? = nil,
        items: @escaping () -> [StableMenuItem]
    ) {
        self.anchor = anchor
        self.identifier = identifier
        self.items = items
    }

    package func makeNSView(context: Context) -> StableMenuContextView {
        let view = StableMenuContextView()
        view.identifier = identifier
        view.itemsProvider = items
        view.arm()
        anchor.view = view
        return view
    }

    package func updateNSView(_ nsView: StableMenuContextView, context: Context) {
        nsView.identifier = identifier
        nsView.itemsProvider = items
        anchor.view = nsView
    }

    package static func dismantleNSView(_ nsView: StableMenuContextView, coordinator: ()) {
        nsView.disarm()
    }
}

private final class StableMenuActionBox: NSObject {
    let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
    }

    @objc func invoke() {
        action()
    }
}

@MainActor
private struct StableMenuAnchorView: NSViewRepresentable {
    let anchor: StableMenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        // Intentionally empty: the presented menu is screen-anchored and owned by the
        // window's `StableMenuPresenter`, so dismantling the trigger must not touch it.
    }
}
