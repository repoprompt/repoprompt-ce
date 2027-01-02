import AppKit
import RepoPromptDesignSystem
import RepoPromptWorkspaceContext
import SwiftUI

// MARK: - Pure Native AppKit Context File Browser

/// Render key for a single row in `AppKitContextFileBrowseListView`. Unchanged visible rows skip
/// AppKit subview mutation completely while scrolling or during batch selection/token refreshes.
private enum AppKitContextBrowseRowRenderKey: Equatable {
    case container(
        nodeID: AgentContextFileBrowseNodeID,
        title: String,
        tooltip: String,
        depth: Int,
        membership: AgentContextFileBrowseContainerMembership,
        isDisabled: Bool,
        isExpanded: Bool,
        isFocused: Bool,
        checkboxTooltip: String,
        checkboxLabel: String,
        checkboxValue: String,
        tokenText: String,
        tokenDimmed: Bool,
        tokenTooltip: String,
        fontPreset: FontScalePreset
    )
    case file(
        nodeID: AgentContextFileBrowseNodeID,
        name: String,
        tooltip: String,
        depth: Int,
        isChecked: Bool,
        isDisabled: Bool,
        isCodemapBlocked: Bool,
        isFocused: Bool,
        badgeText: String?,
        badgeKind: AppKitContextBrowseBadgeKind?,
        checkboxTooltip: String,
        checkboxLabel: String,
        checkboxValue: String,
        checkboxHint: String,
        tokenText: String,
        tokenDimmed: Bool,
        tokenTooltip: String,
        fontPreset: FontScalePreset
    )
    case searchHeader(text: String, fontPreset: FontScalePreset)
    case loading(depth: Int, fontPreset: FontScalePreset)
    case emptyContainer(depth: Int, fontPreset: FontScalePreset)
}

private enum AppKitContextBrowseBadgeKind: Equatable {
    case full
    case slice
    case codemap
    case autoMap

    var nsColor: NSColor {
        switch self {
        case .full: .controlAccentColor
        case .slice: .systemOrange
        case .codemap: .systemPurple
        case .autoMap: .systemPurple.withAlphaComponent(0.6)
        }
    }
}

/// Pure native AppKit row cell for the Context Drawer file browser.
/// Zero `NSHostingController`, zero SwiftUI `HoverResponder`, zero `AnchorGeometryView`.
@MainActor
private final class AppKitContextBrowseRowCellView: NSView {
    private var lastRenderKey: AppKitContextBrowseRowRenderKey?
    private var currentDepth = 0
    private var currentFontPreset: FontScalePreset = .normal

    var onToggleCheckbox: (() -> Void)?
    var onToggleExpansion: (() -> Void)?
    var onRowClicked: (() -> Void)?

    private let checkboxButton = NSButton()
    private let disclosureButton = NSButton()
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let badgeField = NSTextField(labelWithString: "")
    private let tokenField = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()

    override var isFlipped: Bool {
        true
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
        wantsLayer = true
        layer?.cornerRadius = 7

        checkboxButton.isBordered = false
        checkboxButton.bezelStyle = .inline
        checkboxButton.imagePosition = .imageOnly
        checkboxButton.setButtonType(.momentaryChange)
        checkboxButton.setAccessibilityRole(.checkBox)
        checkboxButton.target = self
        checkboxButton.action = #selector(handleCheckboxClick)
        addSubview(checkboxButton)

        disclosureButton.isBordered = false
        disclosureButton.bezelStyle = .inline
        disclosureButton.imagePosition = .imageOnly
        disclosureButton.setButtonType(.momentaryChange)
        disclosureButton.target = self
        disclosureButton.action = #selector(handleDisclosureClick)
        addSubview(disclosureButton)

        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleField.lineBreakMode = .byTruncatingMiddle
        titleField.maximumNumberOfLines = 1
        titleField.isSelectable = false
        titleField.drawsBackground = false
        addSubview(titleField)

        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1
        subtitleField.isSelectable = false
        subtitleField.drawsBackground = false
        addSubview(subtitleField)

        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 5
        badgeField.lineBreakMode = .byClipping
        badgeField.maximumNumberOfLines = 1
        badgeField.alignment = .center
        badgeField.isSelectable = false
        badgeField.drawsBackground = false
        badgeContainer.addSubview(badgeField)
        addSubview(badgeContainer)

        tokenField.lineBreakMode = .byClipping
        tokenField.maximumNumberOfLines = 1
        tokenField.alignment = .right
        tokenField.isSelectable = false
        tokenField.drawsBackground = false
        addSubview(tokenField)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleCheckboxClick() {
        focusList()
        onToggleCheckbox?()
    }

    @objc private func handleDisclosureClick() {
        focusList()
        onToggleExpansion?()
    }

    override func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if !checkboxButton.isHidden, checkboxButton.frame.contains(localPoint) {
            super.mouseDown(with: event)
            return
        }
        if !disclosureButton.isHidden, disclosureButton.frame.contains(localPoint) {
            super.mouseDown(with: event)
            return
        }
        guard let onRowClicked else { return }
        focusList()
        onRowClicked()
    }

    private func focusList() {
        guard let document = enclosingScrollView?.documentView else { return }
        window?.makeFirstResponder(document)
    }

    func resetForReuse() {
        lastRenderKey = nil
        onToggleCheckbox = nil
        onToggleExpansion = nil
        onRowClicked = nil
        toolTip = nil
        spinner.stopAnimation(nil)
        layer?.backgroundColor = nil
        layer?.borderWidth = 0
        layer?.borderColor = nil
    }

    func configure(
        renderKey: AppKitContextBrowseRowRenderKey,
        onToggleCheckbox: (() -> Void)?,
        onToggleExpansion: (() -> Void)?,
        onRowClicked: (() -> Void)?
    ) {
        self.onToggleCheckbox = onToggleCheckbox
        self.onToggleExpansion = onToggleExpansion
        self.onRowClicked = onRowClicked

        guard lastRenderKey != renderKey else { return }
        lastRenderKey = renderKey
        // A pooled search heading can next be used as a regular file or folder.
        if case .searchHeader = renderKey {
            titleField.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
        } else {
            titleField.setAccessibilityRole(.staticText)
        }

        switch renderKey {
        case let .container(
            _,
            title,
            tooltip,
            depth,
            membership,
            isDisabled,
            isExpanded,
            isFocused,
            checkboxTooltip,
            checkboxLabel,
            checkboxValue,
            tokenText,
            tokenDimmed,
            tokenTooltip,
            fontPreset
        ):
            currentDepth = depth
            currentFontPreset = fontPreset
            applyFocusHighlight(isFocused)
            toolTip = tooltip

            checkboxButton.isHidden = false
            disclosureButton.isHidden = false
            iconView.isHidden = false
            titleField.isHidden = false
            subtitleField.isHidden = true
            badgeContainer.isHidden = true
            tokenField.isHidden = false
            spinner.stopAnimation(nil)
            spinner.isHidden = true

            configureCheckbox(
                state: membership,
                isDisabled: isDisabled,
                tooltip: checkboxTooltip,
                label: checkboxLabel,
                value: checkboxValue,
                hint: ""
            )
            let chevronSymbol = isExpanded ? "chevron.down" : "chevron.right"
            let chevronConfig = NSImage.SymbolConfiguration(
                pointSize: fontPreset.scaledMetric(10),
                weight: .semibold
            )
            disclosureButton.image = NSImage(systemSymbolName: chevronSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(chevronConfig)
            disclosureButton.contentTintColor = .secondaryLabelColor
            disclosureButton.setAccessibilityLabel("\(isExpanded ? "Collapse" : "Expand") \(title)")
            disclosureButton.setAccessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            let iconConfig = NSImage.SymbolConfiguration(pointSize: fontPreset.scaledMetric(12), weight: .medium)
            iconView.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?
                .withSymbolConfiguration(iconConfig)
            iconView.contentTintColor = .secondaryLabelColor

            titleField.stringValue = title
            titleField.font = fontPreset.nsFont(sizeAtNormal: 12)
            titleField.textColor = .labelColor

            configureTokenField(text: tokenText, dimmed: tokenDimmed, tooltip: tokenTooltip, fontPreset: fontPreset)

        case let .file(
            _,
            name,
            tooltip,
            depth,
            isChecked,
            isDisabled,
            isCodemapBlocked,
            isFocused,
            badgeText,
            badgeKind,
            checkboxTooltip,
            checkboxLabel,
            checkboxValue,
            checkboxHint,
            tokenText,
            tokenDimmed,
            tokenTooltip,
            fontPreset
        ):
            currentDepth = depth
            currentFontPreset = fontPreset
            applyFocusHighlight(isFocused)
            toolTip = tooltip

            checkboxButton.isHidden = false
            disclosureButton.isHidden = true
            iconView.isHidden = false
            titleField.isHidden = false
            subtitleField.isHidden = true
            tokenField.isHidden = false
            spinner.stopAnimation(nil)
            spinner.isHidden = true

            configureCheckbox(
                state: isChecked ? .all : .none,
                isDisabled: isDisabled,
                tooltip: checkboxTooltip,
                label: checkboxLabel,
                value: checkboxValue,
                hint: checkboxHint
            )

            let iconConfig = NSImage.SymbolConfiguration(pointSize: fontPreset.scaledMetric(12), weight: .medium)
            iconView.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)?
                .withSymbolConfiguration(iconConfig)
            iconView.contentTintColor = .secondaryLabelColor

            titleField.stringValue = name
            titleField.font = fontPreset.nsFont(sizeAtNormal: 12)
            titleField.textColor = isCodemapBlocked ? .secondaryLabelColor : .labelColor

            if let badgeText, let badgeKind {
                badgeContainer.isHidden = false
                badgeField.stringValue = badgeText
                badgeField.font = fontPreset.nsFont(sizeAtNormal: 10, weight: .semibold)
                badgeField.textColor = badgeKind.nsColor
                badgeContainer.layer?.backgroundColor = badgeKind.nsColor.withAlphaComponent(0.14).cgColor
            } else {
                badgeField.stringValue = ""
                badgeContainer.isHidden = true
            }

            configureTokenField(text: tokenText, dimmed: tokenDimmed, tooltip: tokenTooltip, fontPreset: fontPreset)

        case let .searchHeader(text, fontPreset):
            currentDepth = 0
            currentFontPreset = fontPreset
            applyFocusHighlight(false)
            toolTip = nil

            checkboxButton.isHidden = true
            disclosureButton.isHidden = true
            iconView.isHidden = true
            titleField.isHidden = false
            subtitleField.isHidden = true
            badgeContainer.isHidden = true
            tokenField.isHidden = true
            spinner.stopAnimation(nil)
            spinner.isHidden = true

            titleField.stringValue = text.uppercased()
            titleField.font = fontPreset.nsFont(sizeAtNormal: 11, weight: .semibold)
            titleField.textColor = .tertiaryLabelColor

        case let .loading(depth, fontPreset):
            currentDepth = depth
            currentFontPreset = fontPreset
            applyFocusHighlight(false)
            toolTip = nil

            checkboxButton.isHidden = true
            disclosureButton.isHidden = true
            iconView.isHidden = true
            titleField.isHidden = true
            subtitleField.isHidden = true
            badgeContainer.isHidden = true
            tokenField.isHidden = true
            spinner.isHidden = false
            spinner.startAnimation(nil)

        case let .emptyContainer(depth, fontPreset):
            currentDepth = depth
            currentFontPreset = fontPreset
            applyFocusHighlight(false)
            toolTip = nil

            checkboxButton.isHidden = true
            disclosureButton.isHidden = true
            iconView.isHidden = true
            titleField.isHidden = false
            subtitleField.isHidden = false
            badgeContainer.isHidden = true
            tokenField.isHidden = true
            spinner.stopAnimation(nil)
            spinner.isHidden = true

            titleField.stringValue = "No files"
            titleField.font = fontPreset.nsFont(sizeAtNormal: 12, weight: .semibold)
            titleField.textColor = .secondaryLabelColor

            subtitleField.stringValue = "This folder contains no selectable files."
            subtitleField.font = fontPreset.nsFont(sizeAtNormal: 12)
            subtitleField.textColor = .tertiaryLabelColor
        }

        needsLayout = true
    }

    private func configureCheckbox(
        state: AgentContextFileBrowseContainerMembership,
        isDisabled: Bool,
        tooltip: String,
        label: String,
        value: String,
        hint: String
    ) {
        let symbolName: String
        let tint: NSColor
        switch state {
        case .all:
            symbolName = "checkmark.square"
            tint = .controlAccentColor
        case .mixed:
            symbolName = "minus.square"
            tint = .controlAccentColor
        case .none:
            symbolName = "square"
            tint = .secondaryLabelColor
        }
        let config = NSImage.SymbolConfiguration(pointSize: currentFontPreset.scaledMetric(13), weight: .regular)
        checkboxButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?
            .withSymbolConfiguration(config)
        checkboxButton.contentTintColor = tint
        checkboxButton.isEnabled = !isDisabled
        checkboxButton.alphaValue = isDisabled ? 0.4 : 1.0
        checkboxButton.toolTip = tooltip
        checkboxButton.setAccessibilityLabel(label)
        let checked = switch state {
        case .none: 0
        case .all: 1
        case .mixed: 2
        }
        checkboxButton.setAccessibilityValue(NSNumber(value: checked))
        checkboxButton.setAccessibilityValueDescription(value)
        checkboxButton.setAccessibilityHelp(hint)
    }

    private func configureTokenField(
        text: String,
        dimmed: Bool,
        tooltip: String,
        fontPreset: FontScalePreset
    ) {
        tokenField.stringValue = text
        tokenField.font = NSFont.monospacedDigitSystemFont(
            ofSize: fontPreset.scaledMetric(12),
            weight: .regular
        )
        tokenField.textColor = .secondaryLabelColor
        tokenField.alphaValue = dimmed ? 0.5 : 1.0
        tokenField.toolTip = tooltip
    }

    private func applyFocusHighlight(_ focused: Bool) {
        if focused {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor
        } else {
            layer?.backgroundColor = nil
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height
        guard width > 0, height > 0 else { return }

        let indentX = min(CGFloat(currentDepth) * 16, max(0, width - 120))
        let horizontalPad: CGFloat = 7
        let spacing: CGFloat = 8

        switch lastRenderKey {
        case .container, .file:
            // Keep the controls and a readable name in a narrow drawer, even for deep paths.
            let checkboxSize: CGFloat = 20
            let disclosureWidth: CGFloat = 14
            let iconSize: CGFloat = 14
            let leadingWidth = checkboxSize + iconSize + 2 * spacing
                + (disclosureButton.isHidden ? 0 : disclosureWidth + spacing)
            let spare = max(0, width - 2 * horizontalPad - leadingWidth - 64)
            tokenField.sizeToFit()
            let tokenWidth = min(max(tokenField.frame.width, 18), 80)
            let hasBadge = disclosureButton.isHidden && !badgeField.stringValue.isEmpty
            if hasBadge { badgeField.sizeToFit() }
            let badgeWidth = badgeField.frame.width + 12
            badgeContainer.isHidden = !hasBadge || badgeWidth + spacing > spare
            let remaining = spare - (badgeContainer.isHidden ? 0 : badgeWidth + spacing)
            tokenField.isHidden = tokenWidth + spacing > remaining
            let maxIndent = remaining - (tokenField.isHidden ? 0 : tokenWidth + spacing)
            var leftX = horizontalPad + min(indentX, maxIndent)
            checkboxButton.frame = NSRect(
                x: leftX,
                y: ((height - checkboxSize) / 2).rounded(.down),
                width: checkboxSize,
                height: checkboxSize
            )
            leftX += checkboxSize + spacing

            if !disclosureButton.isHidden {
                disclosureButton.frame = NSRect(
                    x: leftX,
                    y: ((height - 20) / 2).rounded(.down),
                    width: disclosureWidth,
                    height: 20
                )
                leftX += disclosureWidth + spacing
            }

            iconView.frame = NSRect(
                x: leftX,
                y: ((height - iconSize) / 2).rounded(.down),
                width: iconSize,
                height: iconSize
            )
            leftX += iconSize + spacing

            var rightX = width - horizontalPad
            if !tokenField.isHidden {
                let tokenHeight = tokenField.frame.height
                rightX -= tokenWidth
                tokenField.frame = NSRect(
                    x: rightX,
                    y: ((height - tokenHeight) / 2).rounded(.down),
                    width: tokenWidth,
                    height: tokenHeight
                )
                rightX -= spacing
            }
            if !badgeContainer.isHidden {
                let badgeHeight = badgeField.frame.height + 3
                rightX -= badgeWidth
                badgeContainer.frame = NSRect(
                    x: rightX,
                    y: ((height - badgeHeight) / 2).rounded(.down),
                    width: badgeWidth,
                    height: badgeHeight
                )
                badgeField.frame = NSRect(
                    x: 6,
                    y: 1.5,
                    width: badgeField.frame.width,
                    height: badgeField.frame.height
                )
                rightX -= spacing
            }

            let titleWidth = max(0, rightX - leftX)
            titleField.sizeToFit()
            let titleHeight = titleField.frame.height
            titleField.frame = NSRect(
                x: leftX,
                y: ((height - titleHeight) / 2).rounded(.down),
                width: titleWidth,
                height: titleHeight
            )

        case .searchHeader:
            titleField.sizeToFit()
            let titleHeight = titleField.frame.height
            titleField.frame = NSRect(
                x: horizontalPad,
                y: max(0, height - titleHeight - 3),
                width: max(0, width - horizontalPad * 2),
                height: titleHeight
            )

        case .loading:
            let spinnerSize: CGFloat = 16
            spinner.frame = NSRect(
                x: indentX + 8,
                y: ((height - spinnerSize) / 2).rounded(.down),
                width: spinnerSize,
                height: spinnerSize
            )

        case .emptyContainer:
            let leftX = indentX + 8
            let availableWidth = max(0, width - leftX - horizontalPad)
            titleField.sizeToFit()
            subtitleField.sizeToFit()
            let titleHeight = titleField.frame.height
            let subtitleHeight = subtitleField.frame.height
            let topY: CGFloat = 4
            titleField.frame = NSRect(x: leftX, y: topY, width: availableWidth, height: titleHeight)
            subtitleField.frame = NSRect(
                x: leftX,
                y: topY + titleHeight + 2,
                width: availableWidth,
                height: subtitleHeight
            )

        case nil:
            break
        }
    }
}

// MARK: - Virtualized Document View

@MainActor
final class AppKitContextBrowseDocumentView: NSView {
    private static let viewportOverscan: CGFloat = 120
    private static let maxPooledCells = 24
    private static let contentInset: CGFloat = 5
    private static let rowSpacing: CGFloat = 2

    private var rows: [AgentContextFileBrowseRow] = []
    private var rowFrames: [(y: CGFloat, height: CGFloat)] = []
    private var rowIndexByNodeID: [AgentContextFileBrowseNodeID: Int] = [:]
    private var fontPreset: FontScalePreset = .normal
    private var isSearchMode = false
    private(set) weak var model: AgentContextFileBrowseModel?
    private var rowsRevision: UInt64?
    private var contentHeight: CGFloat = 0

    private var mountedCellsByRowID: [AgentContextFileBrowseRow.ID: AppKitContextBrowseRowCellView] = [:]
    private var cellPool: [AppKitContextBrowseRowCellView] = []
    private var isReconciling = false
    private(set) var needsReconcileAfterLayout = false

    var mountedRowCount: Int {
        mountedCellsByRowID.count
    }

    var totalRowCount: Int {
        rows.count
    }

    override var isFlipped: Bool {
        true
    }

    /// NSScrollView forwards focus to its document. Handle keyboard navigation
    /// here so AppKit can deliver real key events after leaving Search.
    override var acceptsFirstResponder: Bool {
        model != nil
    }

    override func keyDown(with event: NSEvent) {
        guard let model else {
            super.keyDown(with: event)
            return
        }
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 126: // up arrow
            model.focusPreviousRow()
        case 125: // down arrow
            model.focusNextRow()
        case 123: // left arrow
            if case let .row(nodeID) = model.focusTarget,
               model.expandedNodeIDs.contains(nodeID)
            {
                model.toggleExpansion(nodeID)
            }
        case 124: // right arrow
            if case let .row(nodeID) = model.focusTarget,
               !model.expandedNodeIDs.contains(nodeID)
            {
                switch nodeID {
                case .root, .folder:
                    model.toggleExpansion(nodeID)
                case .file, .searchRootHeader, .searchDirectoryHeader:
                    break
                }
            }
        case 49: // space
            if !model.toggleFocusedRow() { super.keyDown(with: event) }
        case 53: // escape
            model.clearQueryOrEnd()
        default:
            super.keyDown(with: event)
        }
    }

    func update(
        model: AgentContextFileBrowseModel,
        isSearchMode: Bool,
        fontPreset: FontScalePreset
    ) {
        if self.model !== model {
            detach()
            self.model = model
        }
        self.isSearchMode = isSearchMode

        // Token, selection and keyboard focus updates only affect the mounted rows.
        let revision = model.displayRevision.rows
        if revision != rowsRevision || self.fontPreset != fontPreset {
            rowsRevision = revision
            rows = model.rows
            self.fontPreset = fontPreset
            rebuildLayoutFrames()
        }
        reconcileForViewportChange(refreshMountedRows: true)
    }

    func reconcileForViewportChange(refreshMountedRows: Bool = false) {
        guard model != nil, !isReconciling, let clip = enclosingScrollView?.contentView else { return }
        let size = clip.bounds.size
        guard size.width > 0, size.height > 0 else {
            needsReconcileAfterLayout = true
            return
        }
        isReconciling = true
        defer { isReconciling = false }
        let refresh = refreshMountedRows || needsReconcileAfterLayout
        needsReconcileAfterLayout = false

        let target = NSSize(width: size.width, height: max(contentHeight, size.height))
        if frame.size != target {
            setFrameSize(target)
        }
        // A shorter tree can clamp the scroll origin synchronously during setFrameSize.
        reconcileVisibleCells(in: clip.bounds, refreshMountedRows: refresh)
    }

    func rowFrame(for nodeID: AgentContextFileBrowseNodeID) -> CGRect? {
        guard let index = rowIndexByNodeID[nodeID], index < rowFrames.count else { return nil }
        let entry = rowFrames[index]
        return CGRect(x: 0, y: entry.y, width: frame.width, height: entry.height)
    }

    func detach() {
        let previous = model
        model = nil
        rowsRevision = nil
        rows = []
        rowFrames = []
        rowIndexByNodeID = [:]
        needsReconcileAfterLayout = false
        for (id, cell) in mountedCellsByRowID {
            if case let .node(.file(fileID)) = id {
                previous?.rowDisappeared(.file(fileID))
            }
            cell.removeFromSuperview()
            recycle(cell)
        }
        mountedCellsByRowID.removeAll(keepingCapacity: true)
    }

    private func rowHeight(for row: AgentContextFileBrowseRow) -> CGFloat {
        switch row {
        case .root, .folder, .file:
            fontPreset.scaledClamped(28, min: 26, max: 36)
        case .searchRootHeader, .searchDirectoryHeader:
            fontPreset.scaledClamped(24, min: 22, max: 32)
        case .loading:
            fontPreset.scaledClamped(26, min: 24, max: 34)
        case .emptyContainer:
            fontPreset.scaledClamped(42, min: 38, max: 54)
        }
    }

    private func rebuildLayoutFrames() {
        rowFrames.removeAll(keepingCapacity: true)
        rowFrames.reserveCapacity(rows.count)
        rowIndexByNodeID.removeAll(keepingCapacity: true)
        rowIndexByNodeID.reserveCapacity(rows.count)

        var y = Self.contentInset
        for (index, row) in rows.enumerated() {
            let height = rowHeight(for: row)
            rowFrames.append((y: y, height: height))
            if let nodeID = row.interactiveNodeID {
                rowIndexByNodeID[nodeID] = index
            }
            y += height
            if index + 1 < rows.count {
                y += Self.rowSpacing
            }
        }
        contentHeight = y + Self.contentInset
    }

    private func visibleIndexRange(in visibleRect: CGRect) -> Range<Int> {
        guard !rowFrames.isEmpty else { return 0 ..< 0 }
        let minY = max(0, visibleRect.minY - Self.viewportOverscan)
        let maxY = visibleRect.maxY + Self.viewportOverscan

        var low = 0
        var high = rowFrames.count
        while low < high {
            let mid = (low + high) >> 1
            let entry = rowFrames[mid]
            if entry.y + entry.height < minY {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let first = low
        guard first < rowFrames.count else { return rowFrames.count ..< rowFrames.count }

        low = first
        high = rowFrames.count
        while low < high {
            let mid = (low + high) >> 1
            if rowFrames[mid].y <= maxY {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return first ..< low
    }

    private func reconcileVisibleCells(in visibleRect: CGRect, refreshMountedRows: Bool) {
        guard let model else { return }
        let range = visibleIndexRange(in: visibleRect)
        let contentWidth = max(1, visibleRect.width - Self.contentInset * 2)

        var desiredIDs = Set<AgentContextFileBrowseRow.ID>()
        desiredIDs.reserveCapacity(range.count)
        for index in range {
            desiredIDs.insert(rows[index].id)
        }

        if !mountedCellsByRowID.isEmpty {
            var toRemove: [AgentContextFileBrowseRow.ID] = []
            for id in mountedCellsByRowID.keys where !desiredIDs.contains(id) {
                toRemove.append(id)
            }
            for id in toRemove {
                if let cell = mountedCellsByRowID.removeValue(forKey: id) {
                    if case let .node(.file(fileID)) = id {
                        model.rowDisappeared(.file(fileID))
                    }
                    cell.removeFromSuperview()
                    recycle(cell)
                }
            }
        }

        var newlyVisibleNodeIDs: [AgentContextFileBrowseNodeID] = []

        for index in range {
            let row = rows[index]
            let rowID = row.id
            let mounted = mountedCellsByRowID[rowID]
            let cell: AppKitContextBrowseRowCellView
            if let mounted {
                cell = mounted
            } else {
                cell = dequeueCell()
                mountedCellsByRowID[rowID] = cell
                addSubview(cell)
            }

            // A scroll by a few points should not recreate strings and actions for every row.
            if mounted == nil || refreshMountedRows {
                let configuration = buildRowConfiguration(for: row, model: model)
                cell.configure(
                    renderKey: configuration.renderKey,
                    onToggleCheckbox: configuration.onToggleCheckbox,
                    onToggleExpansion: configuration.onToggleExpansion,
                    onRowClicked: configuration.onRowClicked
                )
            }

            let frameEntry = rowFrames[index]
            let targetFrame = CGRect(
                x: Self.contentInset,
                y: frameEntry.y,
                width: contentWidth,
                height: frameEntry.height
            )
            if cell.frame != targetFrame {
                cell.frame = targetFrame
                cell.layoutSubtreeIfNeeded()
            }

            if mounted == nil, case let .file(file, _) = row {
                newlyVisibleNodeIDs.append(.file(file.id))
            }
        }

        for nodeID in newlyVisibleNodeIDs {
            model.rowBecameVisible(nodeID)
        }
    }

    private func buildRowConfiguration(
        for row: AgentContextFileBrowseRow,
        model: AgentContextFileBrowseModel
    ) -> (
        renderKey: AppKitContextBrowseRowRenderKey,
        onToggleCheckbox: (() -> Void)?,
        onToggleExpansion: (() -> Void)?,
        onRowClicked: (() -> Void)?
    ) {
        let isCodemapMode = model.addMode == .codemapOnly
        let tokenTooltip = isCodemapMode
            ? "Estimated full-file cost; codemap cost is available after selection"
            : "Approximate full-file token cost"

        switch row {
        case let .root(root):
            return buildContainerConfig(
                nodeID: .root(root.id),
                title: agentContextFileBrowseTreeRootTitle(root),
                tooltip: root.physicalPath,
                depth: 0,
                model: model,
                isCodemapMode: isCodemapMode,
                tokenTooltip: tokenTooltip
            )

        case let .folder(folder, depth):
            return buildContainerConfig(
                nodeID: .folder(folder.id),
                title: folder.name,
                tooltip: folder.standardizedFullPath,
                depth: depth,
                model: model,
                isCodemapMode: isCodemapMode,
                tokenTooltip: tokenTooltip
            )

        case let .file(file, depth):
            let nodeID = AgentContextFileBrowseNodeID.file(file.id)
            let status = model.fileStatus(for: file)
            let heldMode = status.heldMode
            let isAutoMapped = status.isAutomaticallyMapped
            let isDisabled = status.toggleEligibility.targetState == nil
            let estimate = model.tokenEstimate(for: nodeID)
            let badge: (String, AppKitContextBrowseBadgeKind)? = if let heldMode {
                switch heldMode {
                case .full: ("Full", .full)
                case .slice: ("Slice", .slice)
                case .codemap: ("Map", .codemap)
                }
            } else if isAutoMapped {
                ("Auto Map", .autoMap)
            } else {
                nil
            }
            let key = AppKitContextBrowseRowRenderKey.file(
                nodeID: nodeID,
                name: file.name,
                tooltip: file.projectedDisplayPath,
                depth: isSearchMode ? 1 : depth,
                isChecked: heldMode != nil,
                isDisabled: isDisabled,
                isCodemapBlocked: status.isCodemapBlocked,
                isFocused: model.focusTarget == .row(nodeID),
                badgeText: badge?.0,
                badgeKind: badge?.1,
                checkboxTooltip: fileCheckboxTooltip(
                    file: file,
                    heldMode: heldMode,
                    isCodemapBlocked: status.isCodemapBlocked,
                    model: model
                ),
                checkboxLabel: fileCheckboxLabel(file: file, heldMode: heldMode, model: model),
                checkboxValue: fileCheckboxValue(heldMode: heldMode, isAutoMapped: isAutoMapped, estimate: estimate),
                checkboxHint: status.isCodemapBlocked ? codemapBlockedExplanation(file: file, model: model) : "",
                tokenText: AgentContextFileBrowseView.tokenText(for: estimate),
                tokenDimmed: isCodemapMode,
                tokenTooltip: tokenTooltip,
                fontPreset: fontPreset
            )
            return (
                key,
                onToggleCheckbox: { [weak model] in
                    guard let model else { return }
                    model.setFocusTarget(.row(nodeID))
                    _ = model.toggleFile(file)
                },
                onToggleExpansion: nil,
                onRowClicked: { [weak model] in
                    guard let model else { return }
                    model.setFocusTarget(.row(nodeID))
                }
            )

        case let .searchRootHeader(group):
            let text = "\(group.root.scopeLabel) · \(group.matchCount) \(group.matchCount == 1 ? "match" : "matches")"
            return (.searchHeader(text: text, fontPreset: fontPreset), nil, nil, nil)

        case let .searchDirectoryHeader(group):
            return (.searchHeader(text: group.directoryPath, fontPreset: fontPreset), nil, nil, nil)

        case let .loading(_, depth):
            return (.loading(depth: depth, fontPreset: fontPreset), nil, nil, nil)

        case let .emptyContainer(_, depth):
            return (.emptyContainer(depth: depth, fontPreset: fontPreset), nil, nil, nil)
        }
    }

    private func buildContainerConfig(
        nodeID: AgentContextFileBrowseNodeID,
        title: String,
        tooltip: String,
        depth: Int,
        model: AgentContextFileBrowseModel,
        isCodemapMode: Bool,
        tokenTooltip: String
    ) -> (
        renderKey: AppKitContextBrowseRowRenderKey,
        onToggleCheckbox: (() -> Void)?,
        onToggleExpansion: (() -> Void)?,
        onRowClicked: (() -> Void)?
    ) {
        let status = model.containerStatus(for: nodeID)
        let isExpanded = model.expandedNodeIDs.contains(nodeID)
        let membership = model.containerDisplayMembership(for: nodeID)
        let estimate = model.tokenEstimate(for: nodeID)
        let isDisabled = status?.toggleEligibility.targetState == nil

        let key = AppKitContextBrowseRowRenderKey.container(
            nodeID: nodeID,
            title: title,
            tooltip: tooltip,
            depth: depth,
            membership: membership,
            isDisabled: isDisabled,
            isExpanded: isExpanded,
            isFocused: model.focusTarget == .row(nodeID),
            checkboxTooltip: containerCheckboxTooltip(nodeID: nodeID, title: title, status: status, model: model),
            checkboxLabel: containerCheckboxLabel(nodeID: nodeID, title: title, status: status, model: model),
            checkboxValue: containerCheckboxValue(nodeID: nodeID, status: status, model: model),
            tokenText: AgentContextFileBrowseView.tokenText(for: estimate),
            tokenDimmed: isCodemapMode,
            tokenTooltip: tokenTooltip,
            fontPreset: fontPreset
        )
        let toggleExpansion = { [weak model] in
            guard let model else { return }
            model.setFocusTarget(.row(nodeID))
            model.toggleExpansion(nodeID)
        }
        return (
            key,
            onToggleCheckbox: { [weak model] in
                guard let model else { return }
                model.setFocusTarget(.row(nodeID))
                _ = model.toggleContainer(nodeID)
            },
            onToggleExpansion: toggleExpansion,
            onRowClicked: toggleExpansion
        )
    }

    private func dequeueCell() -> AppKitContextBrowseRowCellView {
        if let recycled = cellPool.popLast() {
            return recycled
        }
        return AppKitContextBrowseRowCellView()
    }

    private func recycle(_ cell: AppKitContextBrowseRowCellView) {
        cell.resetForReuse()
        if cellPool.count < Self.maxPooledCells {
            cellPool.append(cell)
        }
    }

    // MARK: - Accessibility & Tooltip Formatting

    private func pluralFiles(_ count: Int) -> String {
        count == 1 ? "file" : "files"
    }

    private func unresolvedContainerDescription(
        nodeID: AgentContextFileBrowseNodeID,
        title: String,
        model: AgentContextFileBrowseModel
    ) -> String {
        if model.expandedNodeIDs.contains(nodeID) { return "Loading folder contents" }
        return model.containerDisplayMembership(for: nodeID) == .mixed
            ? "\(title) contains selected files \u{2014} expand it to change the selection"
            : "Expand \(title) to change its selection"
    }

    private func containerCheckboxTooltip(
        nodeID: AgentContextFileBrowseNodeID,
        title: String,
        status: AgentContextFileBrowseContainerStatus?,
        model: AgentContextFileBrowseModel
    ) -> String {
        guard let status else { return unresolvedContainerDescription(nodeID: nodeID, title: title, model: model) }
        if status.totalFileCount == 0 { return "This folder contains no selectable files" }
        if status.membership == .all {
            return "Remove \(status.selectedFileCount) selected \(pluralFiles(status.selectedFileCount)) in \(title)"
        }
        var text = "Add \(status.addableFileCount) \(pluralFiles(status.addableFileCount)) in \(title)"
        if model.addMode == .codemapOnly, status.unsupportedFileCount > 0 {
            text += " — \(status.unsupportedFileCount) \(pluralFiles(status.unsupportedFileCount)) cannot be added as codemaps"
        }
        return text
    }

    private func containerCheckboxLabel(
        nodeID: AgentContextFileBrowseNodeID,
        title: String,
        status: AgentContextFileBrowseContainerStatus?,
        model: AgentContextFileBrowseModel
    ) -> String {
        guard let status else { return unresolvedContainerDescription(nodeID: nodeID, title: title, model: model) }
        if status.membership == .all {
            return "Remove \(status.selectedFileCount) selected \(pluralFiles(status.selectedFileCount)) in \(title)"
        }
        return "Add \(status.addableFileCount) \(pluralFiles(status.addableFileCount)) in \(title)"
    }

    private func containerCheckboxValue(
        nodeID: AgentContextFileBrowseNodeID,
        status: AgentContextFileBrowseContainerStatus?,
        model: AgentContextFileBrowseModel
    ) -> String {
        guard let status else {
            if model.expandedNodeIDs.contains(nodeID) { return "Loading" }
            return model.containerDisplayMembership(for: nodeID) == .mixed ? "Mixed" : "Unchecked"
        }
        var parts = ["\(status.selectedFileCount) of \(status.selectableFileCount) selected"]
        if model.addMode == .codemapOnly {
            parts.append("codemap add mode")
            if status.unsupportedFileCount > 0 {
                parts.append("\(status.unsupportedFileCount) unsupported")
            }
        }
        return parts.joined(separator: ", ")
    }

    private func fileCheckboxTooltip(
        file: AgentContextFileBrowseFile,
        heldMode: AgentContextFileBrowseHeldMode?,
        isCodemapBlocked: Bool,
        model: AgentContextFileBrowseModel
    ) -> String {
        if heldMode != nil { return "Remove \(file.name) from selection" }
        if isCodemapBlocked { return codemapBlockedExplanation(file: file, model: model) }
        return model.addMode == .full ? "Add \(file.name) as full file" : "Add \(file.name) as codemap"
    }

    private func fileCheckboxLabel(
        file: AgentContextFileBrowseFile,
        heldMode: AgentContextFileBrowseHeldMode?,
        model: AgentContextFileBrowseModel
    ) -> String {
        if heldMode != nil { return "Remove \(file.name) from selection" }
        return model.addMode == .full ? "Add \(file.name) as full file" : "Add \(file.name) as codemap"
    }

    private func fileCheckboxValue(
        heldMode: AgentContextFileBrowseHeldMode?,
        isAutoMapped: Bool,
        estimate: AgentContextFileBrowseTokenEstimate
    ) -> String {
        var parts: [String] = []
        switch heldMode {
        case .full: parts.append("Selected as full file")
        case .slice: parts.append("Selected as sliced file")
        case .codemap: parts.append("Selected as codemap")
        case nil: parts.append(isAutoMapped ? "Not selected, automatically codemapped" : "Not selected")
        }
        if case let .known(tokens) = estimate {
            parts.append("approximately \(tokens) tokens as full file")
        }
        return parts.joined(separator: ", ")
    }

    private func codemapBlockedExplanation(
        file: AgentContextFileBrowseFile,
        model: AgentContextFileBrowseModel
    ) -> String {
        model.codeMapsGloballyDisabled
            ? "Codemaps are globally disabled in Settings"
            : "\(file.name) does not support codemaps"
    }
}

// MARK: - NSScrollView Container

@MainActor
final class AppKitContextBrowseScrollView: NSScrollView {
    let browseDocumentView = AppKitContextBrowseDocumentView()
    private var clipBoundsObserver: NSObjectProtocol?
    private var lastViewportSize: CGSize = .zero
    private var lastFocusedNodeID: AgentContextFileBrowseNodeID?
    private var previousFocusTarget: AgentContextFileBrowseFocusTarget?

    init() {
        super.init(frame: .zero)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        borderType = .noBorder
        drawsBackground = false
        scrollerStyle = .overlay
        contentView.postsBoundsChangedNotifications = true
        documentView = browseDocumentView

        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileViewport()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let clipBoundsObserver {
            NotificationCenter.default.removeObserver(clipBoundsObserver)
        }
    }

    override func mouseMoved(with _: NSEvent) {
        // Absorb pointer movement at the scroll-view boundary to avoid triggering ancestor
        // SwiftUI `HoverEventDispatcher` → `platformViewHitTest` traversals.
    }

    override func layout() {
        super.layout()
        let size = contentView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if abs(lastViewportSize.width - size.width) >= 0.5
            || abs(lastViewportSize.height - size.height) >= 0.5
            || browseDocumentView.needsReconcileAfterLayout
            || abs(browseDocumentView.frame.width - size.width) >= 0.5
        {
            lastViewportSize = size
            reconcileViewport()
        }
    }

    func update(model: AgentContextFileBrowseModel, isSearchMode: Bool, fontPreset: FontScalePreset) {
        if browseDocumentView.model !== model {
            previousFocusTarget = nil
            lastFocusedNodeID = nil
        }
        browseDocumentView.update(model: model, isSearchMode: isSearchMode, fontPreset: fontPreset)
        // Only arrow navigation out of Search transfers focus here. A remembered row is
        // not a request to take first responder back from the composer during a refresh.
        if previousFocusTarget == .search, case .row = model.focusTarget {
            window?.makeFirstResponder(browseDocumentView)
        }
        previousFocusTarget = model.focusTarget
        scrollFocusedNodeIfNeeded()
    }

    func detach() {
        if let clipBoundsObserver {
            NotificationCenter.default.removeObserver(clipBoundsObserver)
            self.clipBoundsObserver = nil
        }
        browseDocumentView.detach()
    }

    private func reconcileViewport() {
        browseDocumentView.reconcileForViewportChange()
        scrollFocusedNodeIfNeeded()
    }

    private func scrollFocusedNodeIfNeeded() {
        guard case let .row(nodeID) = browseDocumentView.model?.focusTarget else {
            lastFocusedNodeID = nil
            return
        }
        guard lastFocusedNodeID != nodeID, !browseDocumentView.needsReconcileAfterLayout,
              let targetFrame = browseDocumentView.rowFrame(for: nodeID)
        else { return }
        lastFocusedNodeID = nodeID
        browseDocumentView.scrollToVisible(targetFrame)
    }
}

// MARK: - NSViewRepresentable Bridge

struct AppKitContextFileBrowseListView: NSViewRepresentable {
    let model: AgentContextFileBrowseModel
    // Value inputs tell SwiftUI which changes in the shared model need a display pass.
    let rowsRevision: UInt64
    let isSearchMode: Bool
    let focusTarget: AgentContextFileBrowseFocusTarget?
    let tokenRevision: UInt64
    let statusRevision: UInt64
    let fontPreset: FontScalePreset

    func makeNSView(context _: Context) -> AppKitContextBrowseScrollView {
        AppKitContextBrowseScrollView()
    }

    func updateNSView(_ scrollView: AppKitContextBrowseScrollView, context _: Context) {
        scrollView.update(model: model, isSearchMode: isSearchMode, fontPreset: fontPreset)
    }

    static func dismantleNSView(_ scrollView: AppKitContextBrowseScrollView, coordinator _: ()) {
        scrollView.detach()
    }
}
