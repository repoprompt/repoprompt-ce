import AppKit
import RepoPromptDesignSystem
import RepoPromptDomainRuntime

// MARK: - Native AppKit Sidebar Cell Protocol

enum AppKitSidebarCellKind: Hashable {
    case hosted
    case dateHeader
    case message
    case archivedRow
}

@MainActor
protocol AppKitSidebarCellView: NSView {
    var cellKind: AppKitSidebarCellKind { get }
    var rowID: AppKitSidebarRowID? { get set }
    var contentRevision: UInt64? { get set }
    var activeOccurrenceID: AgentSidebarActiveOccurrenceID? { get set }

    @discardableResult
    func configure(
        rowID: AppKitSidebarRowID,
        width: CGFloat,
        renderKey: AppKitSidebarCellRenderKey,
        content: AppKitSidebarCellContent
    ) -> Bool

    func measuredHeight(forWidth width: CGFloat, fallback: CGFloat) -> CGFloat
    func resetForReuse()
}

// MARK: - Date Section Header Native Cell

/// Pure AppKit date bucket header ("Today", "Yesterday", "Last 7 Days", etc.) with zero
/// `NSHostingController` overhead and deterministic O(1) height measurement.
@MainActor
final class AppKitSidebarDateHeaderCellView: NSView, AppKitSidebarCellView {
    let cellKind: AppKitSidebarCellKind = .dateHeader
    var rowID: AppKitSidebarRowID?
    var contentRevision: UInt64?
    var activeOccurrenceID: AgentSidebarActiveOccurrenceID?

    private var lastRenderKey: AppKitSidebarCellRenderKey?
    private var fontPreset: FontScalePreset = .normal
    private var isFirstHeader = false

    private let titleLabel: NSTextField

    override var isFlipped: Bool {
        true
    }

    init() {
        titleLabel = NSTextField(labelWithString: "")
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.isBordered = false
        titleLabel.drawsBackground = false
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.usesSingleLineMode = true
        titleLabel.cell?.truncatesLastVisibleLine = true
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
        wantsLayer = false
        addSubview(titleLabel)
        setAccessibilityElement(true)
        // The typed heading constant is only available on macOS 26 and later.
        setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @discardableResult
    func configure(
        rowID: AppKitSidebarRowID,
        width _: CGFloat,
        renderKey: AppKitSidebarCellRenderKey,
        content: AppKitSidebarCellContent
    ) -> Bool {
        let needsUpdate = self.rowID != rowID || lastRenderKey != renderKey
        self.rowID = rowID
        guard needsUpdate else { return false }
        lastRenderKey = renderKey
        guard case let .dateHeader(title, isFirst, preset) = content else { return false }
        fontPreset = preset
        isFirstHeader = isFirst
        titleLabel.stringValue = title
        titleLabel.font = preset.nsFont(sizeAtNormal: 11, weight: .medium)
        setAccessibilityLabel(title)
        needsLayout = true
        return true
    }

    func measuredHeight(forWidth _: CGFloat, fallback _: CGFloat) -> CGFloat {
        let metrics = AgentSidebarMetrics(preset: fontPreset)
        let topPadding = isFirstHeader
            ? metrics.firstSectionHeaderTopPadding
            : fontPreset.scaledClamped(14, max: 20)
        let bottomPadding = fontPreset.scaledClamped(4, max: 6)
        let textHeight = ceil(titleLabel.intrinsicContentSize.height)
        return max(16, (topPadding + textHeight + bottomPadding).rounded(.up))
    }

    func resetForReuse() {
        rowID = nil
        lastRenderKey = nil
        contentRevision = nil
        activeOccurrenceID = nil
        titleLabel.stringValue = ""
        setAccessibilityLabel(nil)
    }

    override func layout() {
        super.layout()
        let metrics = AgentSidebarMetrics(preset: fontPreset)
        let topPadding = isFirstHeader
            ? metrics.firstSectionHeaderTopPadding
            : fontPreset.scaledClamped(14, max: 20)
        let leading = metrics.rowTextInset
        let trailing = metrics.rowHorizontalPadding
        let textHeight = ceil(titleLabel.intrinsicContentSize.height)
        let labelWidth = max(0, bounds.width - leading - trailing)
        titleLabel.frame = CGRect(x: leading, y: topPadding, width: labelWidth, height: textHeight)
    }
}

// MARK: - Message / Owner-Pending Native Cell

/// Pure AppKit message cell for restoring-conversations and empty-tab states.
@MainActor
final class AppKitSidebarMessageCellView: NSView, AppKitSidebarCellView {
    let cellKind: AppKitSidebarCellKind = .message
    var rowID: AppKitSidebarRowID?
    var contentRevision: UInt64?
    var activeOccurrenceID: AgentSidebarActiveOccurrenceID?

    private var lastRenderKey: AppKitSidebarCellRenderKey?
    private var configuredWidth: CGFloat = 0
    private var showsProgress = false
    private var leadingInset: CGFloat = 34
    private var trailingPadding: CGFloat = 10
    private var verticalPadding: CGFloat = 8

    private let progressIndicator: NSProgressIndicator
    private let messageLabel: NSTextField

    override var isFlipped: Bool {
        true
    }

    init() {
        progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.isHidden = true

        messageLabel = NSTextField(wrappingLabelWithString: "")
        messageLabel.isEditable = false
        messageLabel.isSelectable = false
        messageLabel.isBordered = false
        messageLabel.drawsBackground = false
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.lineBreakMode = .byWordWrapping

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
        wantsLayer = false
        addSubview(progressIndicator)
        addSubview(messageLabel)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @discardableResult
    func configure(
        rowID: AppKitSidebarRowID,
        width: CGFloat,
        renderKey: AppKitSidebarCellRenderKey,
        content: AppKitSidebarCellContent
    ) -> Bool {
        let needsUpdate = self.rowID != rowID || lastRenderKey != renderKey
        self.rowID = rowID
        if needsUpdate {
            lastRenderKey = renderKey
            configuredWidth = width
            guard case let .message(title, progress, leading, trailing, vertical, preset) = content else {
                return false
            }
            showsProgress = progress
            leadingInset = leading
            trailingPadding = trailing
            verticalPadding = vertical
            messageLabel.stringValue = title
            messageLabel.font = preset.nsFont(sizeAtNormal: 12)
            setAccessibilityLabel(title)
            if progress {
                progressIndicator.isHidden = false
                progressIndicator.startAnimation(nil)
            } else {
                progressIndicator.stopAnimation(nil)
                progressIndicator.isHidden = true
            }
            needsLayout = true
            return true
        }
        if abs(configuredWidth - width) >= 0.5 {
            configuredWidth = width
            needsLayout = true
            return true
        }
        return false
    }

    func measuredHeight(forWidth width: CGFloat, fallback: CGFloat) -> CGFloat {
        guard width > 0 else { return fallback }
        let spinnerWidth: CGFloat = showsProgress ? 22 : 0
        let availableTextWidth = max(1, width - leadingInset - trailingPadding - spinnerWidth)
        let fitted = messageLabel.sizeThatFits(NSSize(width: availableTextWidth, height: .greatestFiniteMagnitude))
        let contentHeight = max(showsProgress ? 16 : 0, ceil(fitted.height))
        return max(16, (contentHeight + verticalPadding * 2).rounded(.up))
    }

    func resetForReuse() {
        rowID = nil
        lastRenderKey = nil
        contentRevision = nil
        activeOccurrenceID = nil
        configuredWidth = 0
        progressIndicator.stopAnimation(nil)
        progressIndicator.isHidden = true
        messageLabel.stringValue = ""
        setAccessibilityLabel(nil)
    }

    override func layout() {
        super.layout()
        var x = leadingInset
        if showsProgress {
            let spinnerSize: CGFloat = 16
            let spinnerY = floor((bounds.height - spinnerSize) / 2)
            progressIndicator.frame = CGRect(x: x, y: spinnerY, width: spinnerSize, height: spinnerSize)
            x += spinnerSize + 6
        }
        let availableWidth = max(1, bounds.width - x - trailingPadding)
        let fitted = messageLabel.sizeThatFits(NSSize(width: availableWidth, height: .greatestFiniteMagnitude))
        let textHeight = ceil(fitted.height)
        let textY = floor((bounds.height - textHeight) / 2)
        messageLabel.frame = CGRect(x: x, y: max(verticalPadding, textY), width: availableWidth, height: textHeight)
    }
}

/// NSButton can run a nested event loop. A press on a row that was recycled while
/// tracking must never invoke the new occupant's action.
@MainActor
private class AppKitSidebarRowButton: NSButton {
    private var pressedBinding: NSObject?

    override func mouseDown(with event: NSEvent) {
        guard let row = superview as? AppKitSidebarArchivedRowCellView else { return }
        pressedBinding = row.binding
        defer { pressedBinding = nil }
        super.mouseDown(with: event)
    }

    func matches(_ binding: NSObject) -> Bool {
        pressedBinding == nil || pressedBinding === binding
    }
}

@MainActor
private final class AppKitSidebarHoverSymbolButton: AppKitSidebarRowButton {
    var normalColor: NSColor = .secondaryLabelColor {
        didSet { updateTint() }
    }

    var highlightColor: NSColor = .controlAccentColor {
        didSet { updateTint() }
    }

    private var isPointerInside = false
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        focusRingType = .none
        setButtonType(.momentaryChange)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureSymbol(_ symbolName: String, pointSize: CGFloat) {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        updateTint()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isPointerInside = true
        updateTint()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isPointerInside = false
        updateTint()
    }

    func resetHoverState() {
        isPointerInside = false
        updateTint()
    }

    private func updateTint() {
        contentTintColor = isPointerInside ? highlightColor : normalColor
    }
}

// MARK: - Archived Session Row Native Cell

/// Archived session row with native controls and no SwiftUI hosting tree.
@MainActor
final class AppKitSidebarArchivedRowCellView: NSView, AppKitSidebarCellView {
    let cellKind: AppKitSidebarCellKind = .archivedRow
    var rowID: AppKitSidebarRowID?
    var contentRevision: UInt64?
    var activeOccurrenceID: AgentSidebarActiveOccurrenceID?

    private var lastRenderKey: AppKitSidebarCellRenderKey?
    private var model: AgentSidebarArchivedRowModel?
    // A menu, a press or a VoiceOver action may outlive a cell's current occupant.
    fileprivate private(set) var binding = NSObject()
    private var pressedBinding: NSObject?
    private let copySessionID: @MainActor (AgentSidebarArchivedRowModel, AgentSidebarActiveRowActions) -> Void
    private var fontPreset: FontScalePreset = .normal
    private weak var actions: AgentSidebarActiveRowActions?
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    private let selectionButton: NSButton
    private let leadingIconView: NSImageView
    private let titleLabel: NSTextField
    private let creatorButton: NSButton
    private let progressIndicator: NSProgressIndicator
    private let restoreButton: AppKitSidebarHoverSymbolButton
    private let deleteButton: AppKitSidebarHoverSymbolButton
    private let pinIconView: NSImageView

    override var isFlipped: Bool {
        true
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    init(copySessionID: @escaping @MainActor (AgentSidebarArchivedRowModel, AgentSidebarActiveRowActions) -> Void = { model, actions in
        AgentSidebarSessionIDCopyAction.systemClipboard(sessionID: model.sessionID) { id in
            actions.isCurrentArchivedSessionID(id, for: model)
        }.perform()
    }) {
        self.copySessionID = copySessionID
        selectionButton = AppKitSidebarRowButton(frame: .zero)
        selectionButton.isBordered = false
        selectionButton.bezelStyle = .inline
        selectionButton.imagePosition = .imageOnly
        selectionButton.imageScaling = .scaleNone
        selectionButton.focusRingType = .none
        selectionButton.setButtonType(.momentaryChange)

        leadingIconView = NSImageView()
        leadingIconView.imageScaling = .scaleNone
        leadingIconView.contentTintColor = .secondaryLabelColor

        titleLabel = NSTextField(labelWithString: "")
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.isBordered = false
        titleLabel.drawsBackground = false
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.usesSingleLineMode = true
        titleLabel.cell?.truncatesLastVisibleLine = true

        creatorButton = AppKitSidebarRowButton(frame: .zero)
        creatorButton.isBordered = false
        creatorButton.bezelStyle = .inline
        creatorButton.imagePosition = .imageOnly
        creatorButton.imageScaling = .scaleNone
        creatorButton.focusRingType = .none
        creatorButton.contentTintColor = .secondaryLabelColor
        creatorButton.setButtonType(.momentaryChange)
        let creatorConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        creatorButton.image = NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(creatorConfig)

        progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.isHidden = true

        restoreButton = AppKitSidebarHoverSymbolButton(frame: .zero)
        restoreButton.configureSymbol("tray.and.arrow.up", pointSize: 11)
        restoreButton.highlightColor = .controlAccentColor
        restoreButton.toolTip = "Restore tab"
        restoreButton.setAccessibilityLabel("Restore tab")

        deleteButton = AppKitSidebarHoverSymbolButton(frame: .zero)
        deleteButton.configureSymbol("trash", pointSize: 11)
        deleteButton.highlightColor = .systemRed
        deleteButton.toolTip = "Delete stashed tab"
        deleteButton.setAccessibilityLabel("Delete stashed tab")

        pinIconView = NSImageView()
        pinIconView.imageScaling = .scaleNone
        pinIconView.contentTintColor = .tertiaryLabelColor
        pinIconView.setAccessibilityLabel("Pinned")

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
        wantsLayer = true
        layer?.masksToBounds = true

        selectionButton.target = self
        selectionButton.action = #selector(handleSelectionButtonClick)
        creatorButton.target = self
        creatorButton.action = #selector(handleCreatorButtonClick)
        restoreButton.target = self
        restoreButton.action = #selector(handleRestoreButtonClick)
        deleteButton.target = self
        deleteButton.action = #selector(handleDeleteButtonClick)

        addSubview(selectionButton)
        addSubview(leadingIconView)
        addSubview(titleLabel)
        addSubview(creatorButton)
        addSubview(progressIndicator)
        addSubview(restoreButton)
        addSubview(deleteButton)
        addSubview(pinIconView)

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var allowsDirectMutations: Bool {
        guard let model else { return false }
        return model.isInteractionEnabled && !model.showsSelectionPresentation
    }

    @discardableResult
    func configure(
        rowID: AppKitSidebarRowID,
        width _: CGFloat,
        renderKey: AppKitSidebarCellRenderKey,
        content: AppKitSidebarCellContent
    ) -> Bool {
        guard case let .archivedRow(rowModel, preset, rowActions) = content else { return false }
        let rowChanged = self.rowID != rowID
        guard rowChanged || lastRenderKey != renderKey || actions !== rowActions || fontPreset != preset else { return false }
        binding = NSObject()
        pressedBinding = nil
        self.rowID = rowID
        lastRenderKey = renderKey
        model = rowModel
        fontPreset = preset
        actions = rowActions
        if rowChanged {
            isHovered = false
            restoreButton.resetHoverState()
            deleteButton.resetHoverState()
        }
        #if DEBUG
            AgentSidebarRowRenderProbe.onStashedRowBody?(rowModel.stashedID)
        #endif
        applyModel(rowModel, fontPreset: preset)
        needsLayout = true
        return true
    }

    func measuredHeight(forWidth _: CGFloat, fallback: CGFloat) -> CGFloat {
        guard let model else { return fallback }
        let textHeight = ceil(titleLabel.intrinsicContentSize.height)
        let computed = max(model.metrics.rowMinHeight, textHeight + model.metrics.rowVerticalPadding * 2)
        return max(16, computed.rounded(.up))
    }

    func resetForReuse() {
        rowID = nil
        lastRenderKey = nil
        contentRevision = nil
        activeOccurrenceID = nil
        binding = NSObject()
        pressedBinding = nil
        model = nil
        actions = nil
        setAccessibilityLabel(nil)
        setAccessibilityValue(nil)
        setAccessibilityCustomActions(nil)
        selectionButton.isHidden = true
        selectionButton.setAccessibilityLabel(nil)
        selectionButton.setAccessibilityValue(nil)
        creatorButton.isHidden = true
        creatorButton.toolTip = nil
        creatorButton.setAccessibilityLabel(nil)
        restoreButton.isHidden = true
        deleteButton.isHidden = true
        pinIconView.isHidden = true
        isHovered = false
        restoreButton.resetHoverState()
        deleteButton.resetHoverState()
        progressIndicator.stopAnimation(nil)
        progressIndicator.isHidden = true
        titleLabel.stringValue = ""
        layer?.backgroundColor = nil
        layer?.borderColor = nil
        layer?.borderWidth = 0
    }

    private func applyModel(_ model: AgentSidebarArchivedRowModel, fontPreset: FontScalePreset) {
        let metrics = model.metrics

        // Selection checkbox
        selectionButton.isHidden = !model.showsSelectionPresentation
        if model.showsSelectionPresentation {
            let symbolName = model.isSelected ? "checkmark.circle.fill" : "circle"
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            selectionButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            selectionButton.contentTintColor = model.isSelected ? .controlAccentColor : .secondaryLabelColor
            selectionButton.isEnabled = model.isInteractionEnabled
            selectionButton.setAccessibilityLabel("\(model.isSelected ? "Deselect" : "Select") \(model.title)")
            selectionButton.setAccessibilityValue(model.isSelected ? "Selected" : "Not selected")
        }

        // Leading icon
        let leadingConfig = NSImage.SymbolConfiguration(pointSize: metrics.leadingIconSize, weight: .regular)
        leadingIconView.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(leadingConfig)

        // Title
        titleLabel.stringValue = model.title
        titleLabel.font = fontPreset.nsFont(sizeAtNormal: 13)

        // Creator provenance affordance
        if let createdByLabel = model.creatorDisplayName {
            let tooltip = AgentOversightUICopy.createdByTooltip(creator: createdByLabel)
            creatorButton.isHidden = false
            creatorButton.toolTip = tooltip
            creatorButton.setAccessibilityLabel(tooltip)
        } else {
            creatorButton.isHidden = true
            creatorButton.toolTip = nil
            creatorButton.setAccessibilityLabel(nil)
        }

        // Pin icon sizing
        let pinConfig = NSImage.SymbolConfiguration(pointSize: metrics.pinIconSize, weight: .regular)
        pinIconView.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(pinConfig)

        // Accessibility
        setAccessibilityLabel("\(model.title), archived session")
        setAccessibilityValue(model.isSelected ? "Selected" : "Not selected")
        if model.isInteractionEnabled {
            let toggleAction = NSAccessibilityCustomAction(
                name: model.isSelected ? "Deselect chat" : "Select chat"
            ) { [weak self, binding] in
                guard let self, self.binding === binding else { return false }
                return toggleSelection()
            }
            setAccessibilityCustomActions([toggleAction])
        } else {
            setAccessibilityCustomActions(nil)
        }

        updateTrailingControls()
        updateBackgroundAppearance()
    }

    private func updateTrailingControls() {
        guard let model else { return }
        if let commandProgressKind = model.commandProgressKind {
            progressIndicator.isHidden = false
            progressIndicator.startAnimation(nil)
            progressIndicator.setAccessibilityLabel(commandProgressKind.rowProgressAccessibilityLabel)
            restoreButton.isHidden = true
            deleteButton.isHidden = true
            pinIconView.isHidden = true
        } else if isHovered, allowsDirectMutations {
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
            restoreButton.isHidden = false
            deleteButton.isHidden = false
            pinIconView.isHidden = true
        } else if model.isPinned {
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
            restoreButton.isHidden = true
            deleteButton.isHidden = true
            pinIconView.isHidden = false
        } else {
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
            restoreButton.isHidden = true
            deleteButton.isHidden = true
            pinIconView.isHidden = true
        }
    }

    private func updateBackgroundAppearance() {
        guard let layer, let model else { return }
        layer.cornerRadius = model.metrics.rowCornerRadius
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if model.isSelected {
                layer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
                layer.borderColor = nil
                layer.borderWidth = 0
            } else if isHovered {
                layer.backgroundColor = nil
                layer.borderColor = NSColor.systemGray.withAlphaComponent(0.4).cgColor
                layer.borderWidth = 1
            } else {
                layer.backgroundColor = nil
                layer.borderColor = nil
                layer.borderWidth = 0
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackgroundAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isHovered else { return }
        isHovered = true
        updateTrailingControls()
        updateBackgroundAppearance()
        needsLayout = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isHovered else { return }
        isHovered = false
        restoreButton.resetHoverState()
        deleteButton.resetHoverState()
        updateTrailingControls()
        updateBackgroundAppearance()
        needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit === titleLabel || hit === leadingIconView || hit === pinIconView || hit === progressIndicator { return self }
        return hit
    }

    override func mouseDown(with _: NSEvent) {
        pressedBinding = model?.isInteractionEnabled == true ? binding : nil
    }

    override func mouseDragged(with _: NSEvent) {
        pressedBinding = nil
    }

    override func mouseUp(with event: NSEvent) {
        let pressed = pressedBinding
        pressedBinding = nil
        guard pressed === binding, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        _ = handleRowTap(.currentEvent)
    }

    override func accessibilityPerformPress() -> Bool {
        handleRowTap(.primary)
    }

    override func keyDown(with event: NSEvent) {
        if event.characters == " " {
            toggleSelection()
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for _: NSEvent) -> NSMenu? {
        guard let model, actions != nil else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ selector: Selector, enabled: Bool) {
            let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            item.target = self
            item.representedObject = binding
            item.isEnabled = enabled
        }

        item("Select chat", #selector(handleContextSelectChat), enabled: allowsDirectMutations)
        menu.addItem(.separator())
        item("Restore tab", #selector(handleRestoreButtonClick), enabled: allowsDirectMutations)
        item(
            AgentSidebarSessionIDCopyAction.menuTitle, #selector(handleContextCopySessionID),
            enabled: !model.showsSelectionPresentation && model.sessionID != nil
        )
        menu.addItem(.separator())
        item("Delete stashed tab", #selector(handleDeleteButtonClick), enabled: allowsDirectMutations)
        return menu
    }

    override func layout() {
        super.layout()
        guard let model else { return }
        let metrics = model.metrics
        let height = bounds.height
        var x = metrics.rowHorizontalPadding

        if !selectionButton.isHidden {
            let buttonSize: CGFloat = 24
            selectionButton.frame = CGRect(
                x: x - 5,
                y: floor((height - buttonSize) / 2),
                width: buttonSize,
                height: buttonSize
            )
            x += 14 + metrics.rowSpacing
        }

        let iconWidth = metrics.leadingIconSlotWidth
        leadingIconView.frame = CGRect(
            x: x,
            y: floor((height - iconWidth) / 2),
            width: iconWidth,
            height: iconWidth
        )
        x += iconWidth + metrics.rowSpacing

        // Lay out trailing controls from the right edge inward.
        var trailingLimit = bounds.width - metrics.rowHorizontalPadding
        if !progressIndicator.isHidden {
            let size: CGFloat = 16
            trailingLimit -= size
            progressIndicator.frame = CGRect(
                x: trailingLimit,
                y: floor((height - size) / 2),
                width: size,
                height: size
            )
            trailingLimit -= 4
        } else if !deleteButton.isHidden, !restoreButton.isHidden {
            let buttonSize: CGFloat = 18
            trailingLimit -= buttonSize
            deleteButton.frame = CGRect(
                x: trailingLimit,
                y: floor((height - buttonSize) / 2),
                width: buttonSize,
                height: buttonSize
            )
            trailingLimit -= metrics.rowSpacing + buttonSize
            restoreButton.frame = CGRect(
                x: trailingLimit,
                y: floor((height - buttonSize) / 2),
                width: buttonSize,
                height: buttonSize
            )
            trailingLimit -= 4
        } else if !pinIconView.isHidden {
            let pinSize = ceil(metrics.pinIconSize + 4)
            trailingLimit -= pinSize
            pinIconView.frame = CGRect(
                x: trailingLimit,
                y: floor((height - pinSize) / 2),
                width: pinSize,
                height: pinSize
            )
            trailingLimit -= 4
        }

        let availableTitleArea = max(0, trailingLimit - x)
        let titleHeight = ceil(titleLabel.intrinsicContentSize.height)
        let titleY = floor((height - titleHeight) / 2)

        if !creatorButton.isHidden {
            let creatorSize: CGFloat = 16
            let intrinsicTitleWidth = ceil(titleLabel.intrinsicContentSize.width)
            let maxTitleWidth = max(0, availableTitleArea - metrics.titlePinSpacing - creatorSize)
            let titleWidth = min(intrinsicTitleWidth, maxTitleWidth)
            titleLabel.frame = CGRect(x: x, y: titleY, width: titleWidth, height: titleHeight)
            creatorButton.frame = CGRect(
                x: x + titleWidth + metrics.titlePinSpacing,
                y: floor((height - creatorSize) / 2),
                width: creatorSize,
                height: creatorSize
            )
        } else {
            titleLabel.frame = CGRect(x: x, y: titleY, width: availableTitleArea, height: titleHeight)
        }
    }

    // MARK: - Actions

    private func handleRowTap(_ gesture: AgentSidebarSelectionGesture) -> Bool {
        guard let model, let actions, model.isInteractionEnabled else { return false }
        switch actions.handleArchivedSelectionGesture(gesture, model: model) {
        case .activate:
            actions.restoreArchived(model)
            return true
        case .selectionChanged:
            return true
        case .ignored:
            return false
        }
    }

    @discardableResult
    private func toggleSelection() -> Bool {
        guard let model, let actions, model.isInteractionEnabled else { return false }
        return actions.handleArchivedSelectionGesture(.toggle, model: model) != .ignored
    }

    private func isCurrentAction(_ sender: Any) -> Bool {
        if let item = sender as? NSMenuItem {
            return item.isEnabled && (item.representedObject as? NSObject) === binding
        }
        guard let button = sender as? AppKitSidebarRowButton else { return false }
        return button.superview === self && !button.isHidden && button.isEnabled && button.matches(binding)
    }

    @objc private func handleSelectionButtonClick(_ sender: NSButton) {
        guard isCurrentAction(sender), model?.showsSelectionPresentation == true else { return }
        toggleSelection()
    }

    @objc private func handleContextSelectChat(_ sender: NSMenuItem) {
        guard isCurrentAction(sender), allowsDirectMutations else { return }
        toggleSelection()
    }

    @objc private func handleCreatorButtonClick(_ sender: NSButton) {
        guard isCurrentAction(sender), let model, let actions else { return }
        actions.openArchivedCreator(model)
    }

    @objc private func handleRestoreButtonClick(_ sender: Any) {
        guard isCurrentAction(sender), allowsDirectMutations, let model, let actions else { return }
        actions.restoreArchived(model)
    }

    @objc private func handleDeleteButtonClick(_ sender: Any) {
        guard isCurrentAction(sender), allowsDirectMutations, let model, let actions else { return }
        actions.deleteArchived(model)
    }

    @objc private func handleContextCopySessionID(_ sender: NSMenuItem) {
        guard isCurrentAction(sender), let model, let actions,
              !model.showsSelectionPresentation, model.sessionID != nil else { return }
        copySessionID(model, actions)
    }
}
