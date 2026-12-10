//
//  EnhancedMarkdownView.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-05-28.
//

import AppKit
import Markdown
import SwiftUI

// MARK: - Enhanced Text Rendering

/// High-performance markdown text view that renders complete attributed strings
struct EnhancedMarkdownView: View {
    let text: String
    let isFinalized: Bool
    let allowTextSelection: Bool

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    @State private var attributedString: NSAttributedString?
    @State private var renderTask: Task<Void, Never>?

    var body: some View {
        content
            .onAppear {
                generateAttributedString()
            }
            .onChange(of: text) { _, _ in
                generateAttributedString()
            }
            .onChange(of: fontScale.preset) { _, _ in
                generateAttributedString()
            }
    }

    @ViewBuilder
    private var content: some View {
        if let attributedString {
            AttributedTextView(
                attributedString: attributedString,
                isEditable: false,
                allowsTextSelection: allowTextSelection
            )
        } else {
            Text(text)
                .font(fontPreset.font)
                .textSelection(.disabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func generateAttributedString() {
        renderTask?.cancel()
        renderTask = nil

        guard isFinalized else {
            attributedString = nil
            return
        }

        let textToParse = text
        let fontPresetValue = fontPreset.rawValue

        renderTask = Task {
            let document = Markdown.Document(parsing: textToParse)
            var compiler = EnhancedMarkdownCompiler()
            compiler.fontSize = CGFloat(fontPresetValue)

            let result = compiler.attributedString(from: document)

            await MainActor.run {
                guard !Task.isCancelled else { return }
                guard text == textToParse else { return }
                guard fontPreset.rawValue == fontPresetValue else { return }
                attributedString = result
            }
        }
    }
}

// MARK: - Synchronous Backing Layer Guard ------------------------------

/// AppKit's `NSViewBackingLayer` attaches tiled `ContentLayer` sublayers with
/// `drawsAsynchronously = true` inside scroll views, which can allocate an IOSurface-backed
/// `CABackingStore` that stalls `CABackingStoreUpdate_` -> `A8_mark_constmask` for ~60ms on
/// the main thread per streaming/scroll/mount commit. Keeping backing sublayers synchronous
/// routes CoreAnimation to a cacheable CPU backing buffer (~1–2ms per frame) using public
/// CALayer KVO.
@MainActor
final class SynchronousBackingLayerGuard {
    private var viewLayerObservation: NSKeyValueObservation?
    private weak var observedBackingLayer: CALayer?
    private var backingSublayersObservation: NSKeyValueObservation?
    private var asyncSublayerObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]

    func attach(toView view: NSView) {
        viewLayerObservation = view.observe(\.layer, options: [.initial, .new]) { [weak self] observedView, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.attach(to: observedView.layer)
                }
            }
        }
    }

    func attach(to rootLayer: CALayer?) {
        guard let rootLayer else {
            clearLayerObservations()
            return
        }
        if rootLayer.drawsAsynchronously {
            rootLayer.drawsAsynchronously = false
        }
        if observedBackingLayer === rootLayer, backingSublayersObservation != nil {
            enforceSynchronousSublayers(of: rootLayer)
            return
        }
        clearLayerObservations()
        observedBackingLayer = rootLayer
        backingSublayersObservation = rootLayer.observe(\.sublayers, options: [.initial, .new]) { [weak self] observedLayer, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.enforceSynchronousSublayers(of: observedLayer)
                }
            }
        }
    }

    func clear() {
        viewLayerObservation = nil
        clearLayerObservations()
    }

    private func clearLayerObservations() {
        observedBackingLayer = nil
        backingSublayersObservation = nil
        asyncSublayerObservations.removeAll()
    }

    private func enforceSynchronousSublayers(of rootLayer: CALayer) {
        let currentSublayers = rootLayer.sublayers ?? []
        let activeIDs = Set(currentSublayers.map(ObjectIdentifier.init))
        if !asyncSublayerObservations.isEmpty {
            asyncSublayerObservations = asyncSublayerObservations.filter { activeIDs.contains($0.key) }
        }
        for sublayer in currentSublayers {
            if sublayer.drawsAsynchronously {
                sublayer.drawsAsynchronously = false
            }
            let identifier = ObjectIdentifier(sublayer)
            if asyncSublayerObservations[identifier] == nil {
                asyncSublayerObservations[identifier] = sublayer.observe(\.drawsAsynchronously, options: [.new]) { changedLayer, _ in
                    if changedLayer.drawsAsynchronously {
                        changedLayer.drawsAsynchronously = false
                    }
                }
            }
        }
    }
}

// MARK: - Custom TextView with Code Block Backgrounds ---------------

/// A non-scrolling `NSTextView` that renders code block / inline code
/// backgrounds. Sizing is handled externally by `AttributedTextView.sizeThatFits`
/// rather than via `intrinsicContentSize`, which avoids the asynchronous
/// invalidation feedback loop that previously caused ScrollView jitter.
package final class CodeBlockTextView: NSTextView {
    /// Last measured size, used as a stable fallback when SwiftUI hasn't
    /// proposed a concrete width yet (e.g. the very first layout pass).
    private(set) var lastMeasuredSize: CGSize = .init(width: 0, height: 20)

    /// Monotonically increasing version, bumped when text content changes.
    /// Used by the measurement cache to avoid redundant `ensureLayout` calls.
    private(set) var contentVersion: UInt64 = 0

    /// Keep the source attributes for prefix checks after TextKit normalizes storage.
    fileprivate var lastReadOnlyInput: NSAttributedString?

    private static let plainTextLayoutHeightAllowance: CGFloat = 2
    private static let textTableLayoutHeightAllowance: CGFloat = 4

    /// The (contentVersion, width) pair that produced `lastMeasuredSize`.
    private var cachedMeasurementKey: (version: UInt64, width: CGFloat) = (0, 0)

    /// Re-entrancy guard: setting `textContainer.containerSize` during `measuredHeight`
    /// can cause AppKit to call `setFrameSize` with the previous frame width before
    /// SwiftUI assigns the new frame. Ignore that re-entrant frame sync so it does not
    /// clobber the measurement container width back to the stale width.
    private var isMeasuringHeight = false

    private let backingLayerGuard = SynchronousBackingLayerGuard()

    static func makeTextKit1(containerWidth: CGFloat) -> CodeBlockTextView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = false
        let container = NSTextContainer(size: NSSize(width: containerWidth, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        return CodeBlockTextView(frame: .zero, textContainer: container)
    }

    override package var layer: CALayer? {
        didSet {
            backingLayerGuard.attach(to: layer)
        }
    }

    func scrollWheelForwardingTarget() -> NSScrollView? {
        var ancestor = superview
        while let current = ancestor {
            if let scrollView = current as? NSScrollView {
                return scrollView
            }
            ancestor = current.superview
        }
        return nil
    }

    func shouldForwardScrollWheelToAncestorScrollView() -> Bool {
        !isEditable
    }

    override package func scrollWheel(with event: NSEvent) {
        guard shouldForwardScrollWheelToAncestorScrollView(),
              let target = scrollWheelForwardingTarget()
        else {
            super.scrollWheel(with: event)
            return
        }

        target.scrollWheel(with: event)
    }

    /// Cached text-table detection for the current attributed-string content.
    private var cachedTextTablePresence: (version: UInt64, containsTextTables: Bool)?

    /// Call after replacing the text storage content so the next
    /// `measuredHeight(constrainedTo:)` performs a real measurement.
    func incrementContentVersion() {
        contentVersion &+= 1
        cachedTextTablePresence = nil
    }

    /// Synchronously measures the wrapped-text height for the given width.
    /// This is called from `AttributedTextView.sizeThatFits` during SwiftUI
    /// layout — no async invalidation, no deferred dispatch.
    ///
    /// **Caching**: If the content hasn't changed and the width is the same
    /// (within 0.5pt), the previously measured height is returned without
    /// touching the text container or layout manager. This is critical
    /// because `sizeThatFits` is called on every layout pass (including
    /// during scrolling), and calling `ensureLayout` each time creates
    /// AppKit side-effects that can corrupt the parent ScrollView's state.
    ///
    /// **Important**: the text container's `widthTracksTextView` must be
    /// `false` so that this method is the sole authority for the container
    /// width.
    // MARK: Frame-driven container sync --------------------------------

    /// Keeps the text container width in sync with the actual frame width
    /// assigned by SwiftUI. This is a lightweight alternative to
    /// `widthTracksTextView = true` that avoids AppKit's full width-tracking
    /// machinery (which triggers intrinsic-size invalidation and can cause
    /// layout feedback loops in scrolling contexts).
    ///
    /// When `sizeThatFits` returns a size and SwiftUI assigns the frame,
    /// the container width must match the frame for correct text wrapping.
    /// Without this, a stale container width from a previous measurement
    /// causes text to render at the wrong width.
    override package func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard !isMeasuringHeight, newSize.width > 1 else { return }
        if let container = textContainer,
           abs(container.containerSize.width - newSize.width) > 0.5
        {
            container.containerSize = NSSize(
                width: newSize.width,
                height: .greatestFiniteMagnitude
            )
            // Keep the fallback width aligned with the actual frame, but invalidate
            // the measured-height cache. During rapid shrinks SwiftUI can assign a
            // narrower frame after measuring at a wider proposal; preserving that
            // old cached height lets the table render taller than its allocation
            // until a later 1px resize forces another measurement.
            lastMeasuredSize = CGSize(
                width: newSize.width,
                height: lastMeasuredSize.height
            )
            cachedMeasurementKey = (version: contentVersion &+ 1, width: -1)
            needsDisplay = true
        }
    }

    /// Applies a pre-measured height from `AttributedTextMeasuredHeightCache` without running
    /// synchronous TextKit `ensureLayout` during SwiftUI `sizeThatFits` passes (e.g. on tab switch
    /// or transcript remount for already-compiled attributed strings).
    func applyCachedMeasuredHeight(_ height: CGFloat, constrainedTo width: CGFloat) {
        let measureWidth = max(width, 1)
        isMeasuringHeight = true
        defer { isMeasuringHeight = false }
        if let container = textContainer, container.containerSize.width != measureWidth {
            container.containerSize = NSSize(
                width: measureWidth,
                height: .greatestFiniteMagnitude
            )
        }
        lastMeasuredSize = CGSize(width: measureWidth, height: height)
        cachedMeasurementKey = (contentVersion, measureWidth)
    }

    func measuredHeight(constrainedTo width: CGFloat) -> CGFloat {
        let measureWidth = max(width, 1)

        // Fast path: return cached result when content and width are unchanged.
        if cachedMeasurementKey.version == contentVersion, cachedMeasurementKey.width == measureWidth {
            return lastMeasuredSize.height
        }

        isMeasuringHeight = true
        defer { isMeasuringHeight = false }

        textContainer?.containerSize = NSSize(
            width: measureWidth,
            height: .greatestFiniteMagnitude
        )
        if let container = textContainer {
            #if DEBUG
                if layoutManager != nil {
                    AgentTranscriptTailRenderProbe.sink?(.native(.ensureLayout, nil, self))
                }
            #endif
            layoutManager?.ensureLayout(for: container)
        }
        let used = layoutManager?.usedRect(for: textContainer!).size ?? .zero
        let heightAllowance = containsTextTableBlocks()
            ? Self.textTableLayoutHeightAllowance
            : Self.plainTextLayoutHeightAllowance
        let height = ceil(used.height) + heightAllowance

        lastMeasuredSize = CGSize(width: measureWidth, height: height)
        cachedMeasurementKey = (contentVersion, measureWidth)
        return height
    }

    private func containsTextTableBlocks() -> Bool {
        if let cachedTextTablePresence,
           cachedTextTablePresence.version == contentVersion
        {
            return cachedTextTablePresence.containsTextTables
        }

        guard let storage = textStorage, storage.length > 0 else {
            cachedTextTablePresence = (contentVersion, false)
            return false
        }

        var containsTextTables = false
        let fullRange = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.paragraphStyle, in: fullRange) { value, _, stop in
            guard let paragraphStyle = value as? NSParagraphStyle else { return }
            if paragraphStyle.textBlocks.contains(where: { $0 is NSTextTableBlock }) {
                containsTextTables = true
                stop.pointee = true
            }
        }

        cachedTextTablePresence = (contentVersion, containsTextTables)
        return containsTextTables
    }

    override package func draw(_ dirtyRect: NSRect) {
        #if DEBUG
            AgentTranscriptTailRenderProbe.sink?(.native(.draw, nil, self))
        #endif
        // Draw code block backgrounds first, then inline code chips
        drawCodeBlockBackgrounds()
        drawInlineCodeBackgrounds()

        // Then draw the text
        super.draw(dirtyRect)
    }

    /// Draws rounded-rect backgrounds behind inline code spans (backtick text).
    private func drawInlineCodeBackgrounds() {
        guard let storage = textStorage,
              let layoutManager,
              let container = textContainer else { return }

        let full = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.inlineCode, in: full) { value, range, _ in
            guard value != nil else { return }

            layoutManager.ensureLayout(for: container)

            let glyphRange = layoutManager.glyphRange(
                forCharacterRange: range,
                actualCharacterRange: nil
            )

            // Collect per-line bounding rects (inline code can wrap across lines)
            var rects: [NSRect] = []
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                rects.append(rect)
            }

            let hPad: CGFloat = 0.5
            let radius: CGFloat = 3.0

            for var rect in rects {
                // Shift into view coordinates (no vertical expansion)
                rect.origin.x += self.textContainerOrigin.x - hPad
                rect.size.width += hPad * 2
                rect.origin.y += self.textContainerOrigin.y

                let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

                // Fill only – no border to keep inline code lightweight
                let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let fillAlpha: CGFloat = isDark ? 0.25 : 0.1
                NSColor.controlColor.withAlphaComponent(fillAlpha).setFill()
                path.fill()
            }
        }
    }

    private func drawCodeBlockBackgrounds() {
        guard let storage = textStorage,
              let layoutManager,
              let container = textContainer else { return }

        let full = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.codeBlockSource, in: full) { value, range, _ in
            guard value != nil else { return }

            // Ensure layout is current
            layoutManager.ensureLayout(for: container)

            // Get the union of line fragment rects (includes empty lines)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var unionLineRect = NSRect.null
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, _, _ in
                unionLineRect = unionLineRect.union(lineRect)
            }

            // Add visual padding around the background (beyond text bounds)
            let backgroundPadding: CGFloat = 6

            // Start with the line fragment rect which includes text insets
            var rect = unionLineRect

            // Expand the background outward by padding amount
            rect = rect.insetBy(dx: -backgroundPadding, dy: -backgroundPadding)

            // Constrain to container bounds
            rect.origin.x = max(0, rect.origin.x)
            rect.size.width = min(container.size.width, rect.size.width)

            // Convert to view coordinates
            rect.origin.x += textContainerOrigin.x
            rect.origin.y += textContainerOrigin.y

            // Draw rounded background - increased opacity for better visibility
            let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
            NSColor.controlColor.withAlphaComponent(0.1).setFill() // Increased from 0.05
            path.fill()

            // Draw border
            NSColor.separatorColor.withAlphaComponent(0.5).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
    }

    override package func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            backingLayerGuard.clear()
        } else {
            backingLayerGuard.attach(to: layer)
        }
        needsDisplay = true
    }
}

// MARK: - AttributedTextView with Custom Drawing ----------------------

final class MarkdownTextViewCoordinator: NSObject, NSTextViewDelegate {
    var opener: MarkdownFileLinkOpener?

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let target = fileLinkTarget(in: textView, link: link, charIndex: charIndex) else {
            return false
        }
        guard let opener else {
            return true
        }

        Task { @MainActor in
            _ = await opener.open(target)
        }
        return true
    }

    private func fileLinkTarget(in textView: NSTextView, link: Any, charIndex: Int) -> MarkdownFileLinkTarget? {
        let rawDestination: String? = if let storage = textView.textStorage, charIndex >= 0, charIndex < storage.length {
            storage.attribute(.markdownRawLink, at: charIndex, effectiveRange: nil) as? String
        } else {
            nil
        }

        if let rawDestination {
            return MarkdownFileLinkTarget.parse(rawDestination: rawDestination)
        }
        if let link = link as? URL {
            return MarkdownFileLinkTarget.parse(rawDestination: link.absoluteString)
        }
        if let link = link as? String {
            return MarkdownFileLinkTarget.parse(rawDestination: link)
        }
        return nil
    }
}

enum AttributedTextMeasurementWidthResolver {
    private static let minimumValidWidth: CGFloat = 1
    private static let meaningfulWidthDifference: CGFloat = 0.5

    static func resolveWidth(
        proposedWidth: CGFloat?,
        boundsWidth: CGFloat,
        lastMeasuredWidth: CGFloat,
        fallbackWidth: CGFloat?
    ) -> CGFloat? {
        if let proposedWidth, isValid(proposedWidth) {
            return proposedWidth
        }

        if let fallbackWidth, isValid(fallbackWidth) {
            if isValid(boundsWidth), boundsWidth < fallbackWidth - meaningfulWidthDifference {
                return boundsWidth
            }
            return fallbackWidth
        }

        if isValid(lastMeasuredWidth) {
            if isValid(boundsWidth) {
                return min(lastMeasuredWidth, boundsWidth)
            }
            return lastMeasuredWidth
        }

        if isValid(boundsWidth) {
            return boundsWidth
        }

        return nil
    }

    private static func isValid(_ width: CGFloat) -> Bool {
        width.isFinite && width > minimumValidWidth
    }
}

/// Bounded `@MainActor` LRU cache of measured heights for immutable `NSAttributedString` instances
/// keyed by object identity and measured width, with weak owner verification so deallocated
/// addresses can never alias and no attributed strings are retained by the cache.
@MainActor
final class AttributedTextMeasuredHeightCache {
    static let shared = AttributedTextMeasuredHeightCache()

    private struct Key: Hashable {
        let objectID: ObjectIdentifier
        let width: CGFloat
    }

    private struct Entry {
        weak var owner: NSAttributedString?
        let height: CGFloat
        var accessSequence: UInt64
    }

    private let maxEntries = 256
    private var entries: [Key: Entry] = [:]
    private var accessCounter: UInt64 = 0

    func lookup(_ attributedString: NSAttributedString, width: CGFloat) -> CGFloat? {
        let key = makeKey(attributedString, width: width)
        guard var entry = entries[key] else { return nil }
        guard entry.owner === attributedString else {
            entries.removeValue(forKey: key)
            return nil
        }
        accessCounter &+= 1
        entry.accessSequence = accessCounter
        entries[key] = entry
        return entry.height
    }

    func store(_ height: CGFloat, for attributedString: NSAttributedString, width: CGFloat) {
        let key = makeKey(attributedString, width: width)
        accessCounter &+= 1
        entries[key] = Entry(owner: attributedString, height: height, accessSequence: accessCounter)
        if entries.count > maxEntries {
            pruneDeadAndEvictLRU()
        }
    }

    func removeAll() {
        entries.removeAll()
    }

    private func makeKey(_ attributedString: NSAttributedString, width: CGFloat) -> Key {
        Key(
            objectID: ObjectIdentifier(attributedString),
            width: max(width, 1)
        )
    }

    private func pruneDeadAndEvictLRU() {
        entries = entries.filter { $0.value.owner != nil }
        while entries.count > maxEntries,
              let lruKey = entries.min(by: { $0.value.accessSequence < $1.value.accessSequence })?.key
        {
            entries.removeValue(forKey: lruKey)
        }
    }
}

struct AttributedTextView: NSViewRepresentable {
    @Environment(\.windowIsPresentationVisible) private var windowIsPresentationVisible
    #if DEBUG
        @Environment(\.agentTranscriptProbeRowID) private var probeRowID
    #endif
    let attributedString: NSAttributedString
    let isEditable: Bool
    let allowsTextSelection: Bool
    let linkOpener: MarkdownFileLinkOpener?
    let fallbackMeasurementWidth: CGFloat?

    init(
        attributedString: NSAttributedString,
        isEditable: Bool,
        allowsTextSelection: Bool,
        linkOpener: MarkdownFileLinkOpener? = nil,
        fallbackMeasurementWidth: CGFloat? = nil
    ) {
        self.attributedString = attributedString
        self.isEditable = isEditable
        self.allowsTextSelection = allowsTextSelection
        self.linkOpener = linkOpener
        self.fallbackMeasurementWidth = fallbackMeasurementWidth
    }

    // MARK: Coordinator -------------------------------------------------

    typealias Coordinator = MarkdownTextViewCoordinator

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.opener = linkOpener
        return coordinator
    }

    // MARK: View creation -----------------------------------------------

    func makeNSView(context: Context) -> CodeBlockTextView {
        let tv = CodeBlockTextView.makeTextKit1(containerWidth: fallbackMeasurementWidth ?? 700)
        configure(textView: tv, context: context)
        #if DEBUG
            AgentTranscriptTailRenderProbe.sink?(.native(.make, probeRowID, tv))
        #endif
        return tv
    }

    func updateNSView(_ textView: CodeBlockTextView, context: Context) {
        #if DEBUG
            AgentTranscriptTailRenderProbe.sink?(.native(.update, probeRowID, textView))
        #endif
        updateTextView(textView, coordinator: context.coordinator, presentationVisible: windowIsPresentationVisible)
    }

    func updateTextView(_ textView: CodeBlockTextView, coordinator: Coordinator, presentationVisible: Bool) {
        coordinator.opener = linkOpener
        if isEditable || textView.isEditable {
            textView.lastReadOnlyInput = nil
        }
        if presentationVisible || isEditable {
            updateContent(in: textView)
        }

        // Refresh delegates and links, but avoid unchanged AppKit interaction setters.
        if textView.isEditable != isEditable { textView.isEditable = isEditable }
        if textView.isSelectable != allowsTextSelection { textView.isSelectable = allowsTextSelection }
        textView.delegate = coordinator
        if textView.isContinuousSpellCheckingEnabled { textView.isContinuousSpellCheckingEnabled = false }
        if textView.isGrammarCheckingEnabled { textView.isGrammarCheckingEnabled = false }
        if textView.isAutomaticSpellingCorrectionEnabled { textView.isAutomaticSpellingCorrectionEnabled = false }
        if textView.isAutomaticQuoteSubstitutionEnabled { textView.isAutomaticQuoteSubstitutionEnabled = false }
        if textView.isAutomaticTextReplacementEnabled { textView.isAutomaticTextReplacementEnabled = false }
        if textView.layoutManager?.allowsNonContiguousLayout != false {
            textView.layoutManager?.allowsNonContiguousLayout = false
        }
        // Materializing `layoutManager` converts macOS 12+ NSTextView from TextKit 2 to
        // TextKit 1, which can reset text-container tracking properties. Re-assert them
        // after TextKit 1 is active so `sizeThatFits` stays sole authority over width.
        if textView.textContainer?.widthTracksTextView != false {
            textView.textContainer?.widthTracksTextView = false
        }
        if textView.textContainer?.lineFragmentPadding != 0 {
            textView.textContainer?.lineFragmentPadding = 0
        }
    }

    private var reusableInput: NSAttributedString? {
        guard !isEditable, !(attributedString is NSMutableAttributedString) else { return nil }
        return attributedString
    }

    private func updateContent(in textView: CodeBlockTextView) {
        let previousInput = textView.lastReadOnlyInput
        guard previousInput !== attributedString, let storage = textView.textStorage else { return }
        defer { textView.lastReadOnlyInput = reusableInput }
        guard !storage.isEqual(to: attributedString) else { return }

        #if DEBUG
            AgentTranscriptTailRenderProbe.sink?(.native(.replacement, probeRowID, textView))
        #endif
        let previousSelection = textView.selectedRange()
        let shouldScrollSelectionToVisible = TextViewSelectionRestorePolicy
            .shouldScrollSelectionToVisibleAfterAttributedReplacement(
                isEditable: isEditable,
                wasFirstResponder: textView.window?.firstResponder === textView
            )
        let existingLength = storage.length
        let previousContent = previousInput ?? storage
        if !isEditable, existingLength > 0, existingLength < attributedString.length,
           previousContent.length == existingLength,
           previousContent.isEqual(to: attributedString.attributedSubstring(from: NSRange(location: 0, length: existingLength)))
        {
            // Keep TextKit's existing layout for streaming updates with an unchanged prefix.
            let suffix = NSRange(location: existingLength, length: attributedString.length - existingLength)
            storage.append(attributedString.attributedSubstring(from: suffix))
        } else {
            storage.setAttributedString(attributedString)
        }
        textView.restoreSelectionCandidate(previousSelection, scrollToVisible: shouldScrollSelectionToVisible)
        textView.incrementContentVersion()
        // Text storage invalidates the affected display itself. Invalidating the full
        // view here can synchronously lay out its entire bounds inside updateNSView.
    }

    // MARK: Explicit sizing -----------------------------------------------

    /// Provides synchronous, width-constrained sizing to SwiftUI.
    /// This replaces the old `IntrinsicTextView` approach which used deferred
    /// `invalidateIntrinsicContentSize()` and caused a layout feedback loop
    /// that destabilized the Agent Mode transcript ScrollView.
    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView textView: CodeBlockTextView,
        context: Context
    ) -> CGSize? {
        #if DEBUG
            AgentTranscriptTailRenderProbe.sink?(.native(.size, probeRowID, textView))
        #endif
        return resolvedSize(for: proposal, textView: textView)
    }

    func resolvedSize(
        for proposal: ProposedViewSize,
        textView: CodeBlockTextView
    ) -> CGSize {
        // Resolve a measurement width from the proposal, the last successful
        // measurement, an explicit fallback width, or the view's current bounds.
        //
        // IMPORTANT: lastMeasuredSize is preferred over bounds.width because
        // during scrolling SwiftUI may re-call sizeThatFits without a concrete
        // proposal, and bounds.width can be transient/stale at that point.
        // Using volatile bounds would poison the measurement cache and cause
        // the view to render at the wrong height until a full layout pass
        // repairs it.
        let proposedWidth = proposal.width
        let resolvedWidth = AttributedTextMeasurementWidthResolver.resolveWidth(
            proposedWidth: proposedWidth,
            boundsWidth: textView.bounds.width,
            lastMeasuredWidth: textView.lastMeasuredSize.width,
            fallbackWidth: fallbackMeasurementWidth
        )

        guard let resolvedWidth else {
            // Very first layout pass with no width info — return last known
            // finite size to avoid collapsing or reporting `.infinity`.
            let finiteProposedWidth = proposedWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            return CGSize(
                width: finiteProposedWidth ?? textView.lastMeasuredSize.width,
                height: textView.lastMeasuredSize.height
            )
        }

        // A hidden or not-yet-updated NSTextView can size its old storage before updateContent.
        let installedInput = textView.lastReadOnlyInput === reusableInput ? reusableInput : nil
        let measuredHeight: CGFloat
        if let input = installedInput,
           let cachedHeight = AttributedTextMeasuredHeightCache.shared.lookup(input, width: resolvedWidth)
        {
            textView.applyCachedMeasuredHeight(cachedHeight, constrainedTo: resolvedWidth)
            measuredHeight = cachedHeight
        } else {
            measuredHeight = textView.measuredHeight(constrainedTo: resolvedWidth)
            if let input = installedInput {
                AttributedTextMeasuredHeightCache.shared.store(measuredHeight, for: input, width: resolvedWidth)
            }
        }
        return CGSize(width: resolvedWidth, height: measuredHeight)
    }

    // MARK: Helpers ------------------------------------------------------

    private func configure(textView: CodeBlockTextView, context: Context) {
        textView.drawsBackground = false
        textView.isEditable = isEditable
        textView.isSelectable = allowsTextSelection
        textView.isRichText = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = false
        textView.textContainerInset = .zero
        textView.delegate = context.coordinator
        // `makeTextKit1(containerWidth:)` builds TextKit 1 directly without constructing
        // and tearing down TextKit 2; re-assert container invariants if a caller passed an
        // externally initialized instance.
        if textView.layoutManager?.allowsNonContiguousLayout != false {
            textView.layoutManager?.allowsNonContiguousLayout = false
        }
        if textView.textContainer?.widthTracksTextView != false {
            textView.textContainer?.widthTracksTextView = false
        }
        if textView.textContainer?.lineFragmentPadding != 0 {
            textView.textContainer?.lineFragmentPadding = 0
        }
        let targetWidth = fallbackMeasurementWidth ?? 700
        if let container = textView.textContainer, abs(container.containerSize.width - targetWidth) > 0.5 {
            container.containerSize = NSSize(
                width: targetWidth,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        // Disable all text-checking features to prevent NSTextCheckingController
        // from initialising synchronously on the main thread when large attributed
        // strings are set, which would cause app hangs of 2+ seconds.
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        // Leave textStorage empty during makeNSView so AppKit's addSubview /
        // _setSuperview does not synchronously lay out the full string before
        // SwiftUI's immediate updateNSView and sizeThatFits establish final width.
    }
}

/// Enhanced code block with syntax highlighting and better performance
struct EnhancedCodeBlock: View {
    let code: String
    let language: String?
    let isFinalized: Bool
    let allowTextSelection: Bool

    @State private var highlightedCode: NSAttributedString?
    @State private var isCopyHovering = false

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var scaledCodeFontSize: CGFloat {
        let baseFontSize: CGFloat = 12.0
        return baseFontSize * fontScale.preset.scaleFactor
    }

    // NEW: extract the copy button so it can be reused in overlay
    private var copyButtonView: some View {
        Button(action: copyCode) {
            Image(systemName: "doc.on.clipboard")
                .foregroundColor(
                    isCopyHovering ? BubbleColors.copyIconHover
                        : BubbleColors.copyIconNormal
                )
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .padding(8) // keep padding inside overlay
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                isCopyHovering = hovering
            }
        }
    }

    var body: some View {
        codeContent
            .padding(8) // Add insets around the code block
            .background(BubbleColors.codeBlockBackground)
            .cornerRadius(8)
            // ❶  Overlay the button ‑ only the button area
            //    receives mouse events; the transparent remainder
            //    lets text-selection pass straight to the text view.
            .overlay(alignment: .topTrailing) {
                copyButtonView
            }
            .onAppear {
                if isFinalized { generateHighlightedCode() }
            }
            .onChange(of: code) { _, _ in
                if isFinalized { generateHighlightedCode() }
            }
            .onChange(of: fontScale.preset) { _, _ in
                if isFinalized { generateHighlightedCode() }
            }
    }

    // MARK: UI -----------------------------------------------------

    @ViewBuilder
    private var codeContent: some View {
        if let highlightedCode, isFinalized {
            // ① final + highlighted
            AttributedTextView(
                attributedString: highlightedCode,
                isEditable: false,
                allowsTextSelection: allowTextSelection
            )
        } else {
            // ② streaming / not-highlighted → still attributed (no more SwiftUI.Text)
            AttributedTextView(
                attributedString: plainAttributedCode,
                isEditable: false,
                allowsTextSelection: allowTextSelection
            )
        }
    }

    // MARK: Helpers ------------------------------------------------

    /// Lightweight monospaced rendering used while the block is still streaming
    /// or before the async highlighter finishes.
    private var plainAttributedCode: NSAttributedString {
        let font = NSFont.monospacedSystemFont(
            ofSize: scaledCodeFontSize,
            weight: .regular
        )
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.textColor
        ]
        return NSAttributedString(string: code, attributes: attrs)
    }

    private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }

    private func generateHighlightedCode() {
        highlightedCode = applySyntaxHighlighting(to: code, language: language)
    }

    private func applySyntaxHighlighting(to code: String, language: String?) -> NSAttributedString {
        // Use the shared cache for better performance
        CodeHighlightCache.shared.highlighted(code, language: language, fontPointSize: scaledCodeFontSize)
    }
}
