import AppKit
import Markdown
import SwiftUI

// MARK: - Markdown Text View

package enum MarkdownRenderCadence: Equatable {
    case immediate
    case streamingCoalesced
}

struct MarkdownRenderSignature: Equatable, Hashable {
    let text: String
    let fontSize: CGFloat
    let forceTextColor: Color?
    let useMonospaced: Bool
    let bareURLLinkificationPolicy: BareURLLinkificationPolicy
    let suppressBareLinksTouchingEndBoundary: Bool

    init(
        text: String,
        fontSize: CGFloat,
        forceTextColor: Color?,
        useMonospaced: Bool,
        bareURLLinkificationPolicy: BareURLLinkificationPolicy,
        suppressBareLinksTouchingEndBoundary: Bool = false
    ) {
        self.text = text
        self.fontSize = fontSize
        self.forceTextColor = forceTextColor
        self.useMonospaced = useMonospaced
        self.bareURLLinkificationPolicy = bareURLLinkificationPolicy
        self.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
    }

    func hasSameRenderingConfiguration(as other: Self) -> Bool {
        fontSize == other.fontSize &&
            forceTextColor == other.forceTextColor &&
            useMonospaced == other.useMonospaced &&
            bareURLLinkificationPolicy == other.bareURLLinkificationPolicy &&
            suppressBareLinksTouchingEndBoundary == other.suppressBareLinksTouchingEndBoundary
    }

    func isAppendOnlyRelative(to other: Self) -> Bool {
        guard hasSameRenderingConfiguration(as: other),
              text.utf8.count >= other.text.utf8.count
        else {
            return false
        }
        return text.hasPrefix(other.text)
    }
}

struct MarkdownStreamingAppendDelta: Equatable {
    let appendedCharacterCount: Int
    let appendedNewlineCount: Int

    static func between(previous: MarkdownRenderSignature, requested: MarkdownRenderSignature) -> Self? {
        guard requested.isAppendOnlyRelative(to: previous) else { return nil }
        let prevUTF8Count = previous.text.utf8.count
        let startIndex = requested.text.utf8.index(requested.text.utf8.startIndex, offsetBy: prevUTF8Count)
        let suffix = requested.text[startIndex...]
        var newlines = 0
        for byte in suffix.utf8 where byte == 0x0A {
            newlines += 1
        }
        return Self(
            appendedCharacterCount: suffix.utf8.count,
            appendedNewlineCount: newlines
        )
    }
}

enum MarkdownRenderSchedulingDecision: Equatable {
    case skip
    case compileNow
    case compileAfter(TimeInterval)
}

enum MarkdownStreamingCompileTier {
    case normal
    case large
    case extreme

    init(text: String) {
        switch text.utf8.count {
        case 20000...:
            self = .extreme
        case 10000...:
            self = .large
        default:
            self = .normal
        }
    }

    var minimumPublishInterval: TimeInterval {
        switch self {
        case .normal:
            0
        case .large:
            0.024
        case .extreme:
            0.050
        }
    }

    var quietWindow: TimeInterval {
        switch self {
        case .normal:
            0
        case .large:
            0.016
        case .extreme:
            0.025
        }
    }

    var minimumAppendedCharacterCount: Int {
        0
    }

    var minimumAppendedNewlineCount: Int {
        0
    }
}

enum MarkdownStreamingCompilePolicy {
    static func decision(
        cadence: MarkdownRenderCadence,
        hasCompiledText: Bool,
        lastPublishedSignature: MarkdownRenderSignature?,
        requestedSignature: MarkdownRenderSignature,
        lastPublishedAt: Date?,
        now: Date
    ) -> MarkdownRenderSchedulingDecision {
        if lastPublishedSignature == requestedSignature {
            return .skip
        }

        guard cadence == .streamingCoalesced else {
            return .compileNow
        }

        guard hasCompiledText else {
            return .compileNow
        }

        guard let lastPublishedSignature else {
            return .compileNow
        }

        guard let appendDelta = MarkdownStreamingAppendDelta.between(previous: lastPublishedSignature, requested: requestedSignature) else {
            return .compileNow
        }

        let tier = MarkdownStreamingCompileTier(text: requestedSignature.text)
        let elapsedSinceLastPublish = lastPublishedAt.map { now.timeIntervalSince($0) } ?? .infinity
        if elapsedSinceLastPublish < tier.minimumPublishInterval {
            return .compileAfter(max(0, tier.minimumPublishInterval - elapsedSinceLastPublish))
        }

        guard tier.minimumAppendedCharacterCount > 0 || tier.minimumAppendedNewlineCount > 0 else {
            return .compileNow
        }

        if appendDelta.appendedCharacterCount < tier.minimumAppendedCharacterCount,
           appendDelta.appendedNewlineCount < tier.minimumAppendedNewlineCount
        {
            return .compileAfter(tier.quietWindow)
        }

        return .compileNow
    }
}

/// Bounded `@MainActor` LRU cache of compiled `NSAttributedString`s keyed by `MarkdownRenderSignature`.
/// Prevents tab switches, scroll re-realizations, and frozen streaming chunks from re-parsing identical
/// markdown on the main thread while strictly capping retained memory.
@MainActor
final class MarkdownCompiledAttributionCache {
    static let shared = MarkdownCompiledAttributionCache()

    private struct Entry {
        let attributedString: NSAttributedString
        let utf16Cost: Int
        var accessSequence: UInt64
    }

    private let maxEntries = 128
    private let maxTotalUTF16Units = 2_000_000
    private let maxSingleEntryUTF8Bytes = 256_000

    private var entries: [MarkdownRenderSignature: Entry] = [:]
    private var totalUTF16Units = 0
    private var accessCounter: UInt64 = 0

    func lookup(_ signature: MarkdownRenderSignature) -> NSAttributedString? {
        guard var entry = entries[signature] else { return nil }
        accessCounter &+= 1
        entry.accessSequence = accessCounter
        entries[signature] = entry
        return entry.attributedString
    }

    func store(_ attributedString: NSAttributedString, for signature: MarkdownRenderSignature) {
        guard !signature.text.isEmpty, signature.text.utf8.count <= maxSingleEntryUTF8Bytes else { return }
        let cost = attributedString.length
        guard cost > 0, cost <= maxTotalUTF16Units else { return }
        if let existing = entries[signature] {
            totalUTF16Units -= existing.utf16Cost
        }
        accessCounter &+= 1
        entries[signature] = Entry(
            attributedString: attributedString,
            utf16Cost: cost,
            accessSequence: accessCounter
        )
        totalUTF16Units += cost
        evictIfNeeded()
    }

    func removeAll() {
        entries.removeAll()
        totalUTF16Units = 0
    }

    private func evictIfNeeded() {
        while entries.count > maxEntries || totalUTF16Units > maxTotalUTF16Units {
            guard let lruKey = entries.min(by: { $0.value.accessSequence < $1.value.accessSequence })?.key,
                  let removed = entries.removeValue(forKey: lruKey)
            else {
                break
            }
            totalUTF16Units -= removed.utf16Cost
        }
    }
}

/// Deterministic, append-stable multi-chunk boundary planner for large markdown messages.
/// Keeps every compiled chunk bounded (~4–8 KiB) so streaming and finalized large replies never
/// re-parse or re-layout hundreds of kilobytes on the main thread.
package struct MarkdownChunkSlice: Equatable, Hashable, Identifiable {
    package let startUTF8: Int
    package let endUTF8: Int
    package let text: String

    package var id: Int {
        startUTF8
    }

    package init(startUTF8: Int, endUTF8: Int, text: String) {
        self.startUTF8 = startUTF8
        self.endUTF8 = endUTF8
        self.text = text
    }
}

package enum MarkdownChunkPlanner {
    package static let activationUTF8Bytes = 10000
    package static let minFrozenChunkUTF8Bytes = 2048
    package static let targetFrozenChunkUTF8Bytes = 6144
    package static let maxFrozenChunkUTF8Bytes = 8192
    package static let minTailUTF8Bytes = 2048

    package static func shouldUseChunkedRenderer(
        isMarkdown: Bool,
        allowsStreamingSegmentation: Bool,
        text: String
    ) -> Bool {
        isMarkdown && allowsStreamingSegmentation && text.utf8.count >= activationUTF8Bytes
    }

    /// Computes forward-deterministic UTF-8 split offsets starting at `startOffset` (0 for a fresh
    /// scan, or the previous frozen end offset when appending to an existing prefix).
    ///
    /// Returns the newly frozen split offsets (strictly increasing, each in `startOffset ..< totalUTF8`).
    package static func computeFrozenEndOffsets(
        in text: String,
        startingAt initialChunkStart: Int = 0
    ) -> [Int] {
        let utf8 = text.utf8
        let total = utf8.count
        guard total - initialChunkStart >= targetFrozenChunkUTF8Bytes + minTailUTF8Bytes else {
            return []
        }

        // Fast single-pass UTF-8 scan with zero per-line String/Substring allocations.
        var splitOffsets: [Int] = []
        var chunkStart = initialChunkStart
        var activeFence: UInt8? // 0x60 (`) or 0x7E (~)
        var prevLineWasPipeTable = false

        var lastBlankBoundary: Int?
        var lastSafeLineBoundary: Int?

        let startIndex = utf8.index(utf8.startIndex, offsetBy: initialChunkStart)
        var cursor = startIndex
        var cursorOffset = initialChunkStart

        while cursorOffset < total {
            let lineStart = cursor
            let lineStartOffset = cursorOffset
            var lineEnd = cursor
            var lineEndOffset = cursorOffset
            while lineEndOffset < total {
                let byte = utf8[lineEnd]
                lineEnd = utf8.index(after: lineEnd)
                lineEndOffset += 1
                if byte == 0x0A { // '\n'
                    break
                }
            }

            // Inspect leading non-space bytes of this line.
            var scan = lineStart
            var scanOffset = lineStartOffset
            while scanOffset < lineEndOffset {
                let b = utf8[scan]
                if b == 0x20 || b == 0x09 { // ' ' or '\t'
                    scan = utf8.index(after: scan)
                    scanOffset += 1
                } else {
                    break
                }
            }

            let isBlankLine: Bool
            if scanOffset == lineEndOffset {
                isBlankLine = true
            } else {
                let b = utf8[scan]
                isBlankLine = (b == 0x0A) || (b == 0x0D && scanOffset + 1 == lineEndOffset - 1)
            }

            var currentLineIsPipeTable = false
            if !isBlankLine {
                let firstByte = utf8[scan]
                if firstByte == 0x60 || firstByte == 0x7E { // '`' or '~'
                    var markerCount = 0
                    var markerScan = scan
                    var markerOffset = scanOffset
                    while markerOffset < lineEndOffset, utf8[markerScan] == firstByte {
                        markerCount += 1
                        markerScan = utf8.index(after: markerScan)
                        markerOffset += 1
                    }
                    if markerCount >= 3 {
                        if activeFence == firstByte {
                            activeFence = nil
                        } else if activeFence == nil {
                            activeFence = firstByte
                        }
                    }
                } else if activeFence == nil, firstByte == 0x7C { // '|'
                    currentLineIsPipeTable = true
                }
            }

            let endedWithNewline = lineEndOffset > lineStartOffset && utf8[utf8.index(before: lineEnd)] == 0x0A
            let chunkLen = lineEndOffset - chunkStart
            if endedWithNewline, activeFence == nil {
                if isBlankLine {
                    if chunkLen >= minFrozenChunkUTF8Bytes, !prevLineWasPipeTable {
                        lastBlankBoundary = lineEndOffset
                    }
                } else if !currentLineIsPipeTable, !prevLineWasPipeTable {
                    if chunkLen >= minFrozenChunkUTF8Bytes {
                        lastSafeLineBoundary = lineEndOffset
                    }
                }
            }

            prevLineWasPipeTable = currentLineIsPipeTable
            cursor = lineEnd
            cursorOffset = lineEndOffset

            // Freeze as soon as we have a blank-line boundary past target size, or a safe line
            // boundary past max size, while always leaving at least `minTailUTF8Bytes` in the tail.
            var chosenBoundary: Int?
            if let blank = lastBlankBoundary,
               chunkLen >= targetFrozenChunkUTF8Bytes,
               total - blank >= minTailUTF8Bytes
            {
                chosenBoundary = blank
            } else if let safe = lastSafeLineBoundary,
                      chunkLen >= maxFrozenChunkUTF8Bytes,
                      total - safe >= minTailUTF8Bytes
            {
                chosenBoundary = safe
            }

            if let boundary = chosenBoundary {
                splitOffsets.append(boundary)
                chunkStart = boundary
                lastBlankBoundary = nil
                lastSafeLineBoundary = nil
                // If we chose an earlier boundary than `cursorOffset`, rewind scan to `boundary`
                // so fence/table state for the next chunk starts cleanly from `boundary`.
                if boundary < cursorOffset {
                    cursor = utf8.index(utf8.startIndex, offsetBy: boundary)
                    cursorOffset = boundary
                    activeFence = nil
                    prevLineWasPipeTable = false
                }
                if total - chunkStart < targetFrozenChunkUTF8Bytes + minTailUTF8Bytes {
                    break
                }
            }
        }

        return splitOffsets
    }

    static func slices(for text: String, frozenEndOffsets: [Int]) -> (frozen: [MarkdownChunkSlice], tail: MarkdownChunkSlice) {
        let utf8 = text.utf8
        let total = utf8.count
        var frozen: [MarkdownChunkSlice] = []
        frozen.reserveCapacity(frozenEndOffsets.count)

        var previousOffset = 0
        var previousIndex = utf8.startIndex
        for endOffset in frozenEndOffsets where endOffset > previousOffset && endOffset < total {
            let endIndex = utf8.index(previousIndex, offsetBy: endOffset - previousOffset)
            frozen.append(MarkdownChunkSlice(
                startUTF8: previousOffset,
                endUTF8: endOffset,
                text: String(text[previousIndex ..< endIndex])
            ))
            previousOffset = endOffset
            previousIndex = endIndex
        }
        let tail = MarkdownChunkSlice(
            startUTF8: previousOffset,
            endUTF8: total,
            text: String(text[previousIndex...])
        )
        return (frozen, tail)
    }
}

/// Bounded `@MainActor` cache of append-stable chunk split offsets and immutable frozen slices so
/// streaming flushes advance boundaries in O(delta) with zero frozen-chunk String reallocations,
/// and tab switches reuse exact chunk slices immediately.
@MainActor
package final class MarkdownChunkPlanCache {
    package static let shared = MarkdownChunkPlanCache()

    private struct Entry {
        let prefixAnchorUTF8: [UInt8] // first 64 UTF-8 bytes
        let frozenEndOffsets: [Int]
        let frozenSlices: [MarkdownChunkSlice]
        let lastFrozenSampleUTF8: [UInt8] // 32 bytes immediately before last frozen offset
        var accessSequence: UInt64
    }

    private let maxEntries = 16
    private var entries: [Entry] = []
    private var accessCounter: UInt64 = 0

    package func plan(for text: String) -> (frozen: [MarkdownChunkSlice], tail: MarkdownChunkSlice) {
        let utf8 = text.utf8
        let total = utf8.count
        guard total >= MarkdownChunkPlanner.activationUTF8Bytes else {
            return ([], MarkdownChunkSlice(startUTF8: 0, endUTF8: total, text: text))
        }

        let anchorLen = min(64, total)
        let anchorEnd = utf8.index(utf8.startIndex, offsetBy: anchorLen)
        let anchorBytes = Array(utf8[utf8.startIndex ..< anchorEnd])

        // Check for an append-compatible cached plan.
        for idx in entries.indices {
            let candidate = entries[idx]
            guard candidate.prefixAnchorUTF8 == anchorBytes else { continue }
            let lastOffset = candidate.frozenEndOffsets.last ?? 0
            guard lastOffset <= total else { continue }
            if lastOffset > 0 {
                let sampleLen = candidate.lastFrozenSampleUTF8.count
                let sampleStart = utf8.index(utf8.startIndex, offsetBy: lastOffset - sampleLen)
                let sampleEnd = utf8.index(sampleStart, offsetBy: sampleLen)
                guard utf8[sampleStart ..< sampleEnd].elementsEqual(candidate.lastFrozenSampleUTF8) else {
                    continue
                }
            }

            // Incremental extension: scan ONLY from `lastOffset` forward!
            let additional = MarkdownChunkPlanner.computeFrozenEndOffsets(in: text, startingAt: lastOffset)
            accessCounter &+= 1
            if additional.isEmpty {
                entries[idx].accessSequence = accessCounter
                let tailStartIdx = utf8.index(utf8.startIndex, offsetBy: lastOffset)
                let tail = MarkdownChunkSlice(
                    startUTF8: lastOffset,
                    endUTF8: total,
                    text: lastOffset == 0 ? text : String(text[tailStartIdx...])
                )
                return (candidate.frozenSlices, tail)
            }

            let updatedOffsets = candidate.frozenEndOffsets + additional
            var updatedSlices = candidate.frozenSlices
            updatedSlices.reserveCapacity(updatedOffsets.count)
            var prevOffset = lastOffset
            var prevIdx = utf8.index(utf8.startIndex, offsetBy: lastOffset)
            for endOffset in additional where endOffset > prevOffset && endOffset < total {
                let endIdx = utf8.index(prevIdx, offsetBy: endOffset - prevOffset)
                updatedSlices.append(MarkdownChunkSlice(
                    startUTF8: prevOffset,
                    endUTF8: endOffset,
                    text: String(text[prevIdx ..< endIdx])
                ))
                prevOffset = endOffset
                prevIdx = endIdx
            }
            let tail = MarkdownChunkSlice(
                startUTF8: prevOffset,
                endUTF8: total,
                text: String(text[prevIdx...])
            )
            entries[idx] = makeEntry(
                text: text,
                anchorBytes: anchorBytes,
                offsets: updatedOffsets,
                slices: updatedSlices
            )
            return (updatedSlices, tail)
        }

        let offsets = MarkdownChunkPlanner.computeFrozenEndOffsets(in: text, startingAt: 0)
        let planned = MarkdownChunkPlanner.slices(for: text, frozenEndOffsets: offsets)
        accessCounter &+= 1
        let entry = makeEntry(
            text: text,
            anchorBytes: anchorBytes,
            offsets: offsets,
            slices: planned.frozen
        )
        entries.append(entry)
        if entries.count > maxEntries,
           let lruIndex = entries.indices.min(by: { entries[$0].accessSequence < entries[$1].accessSequence })
        {
            entries.remove(at: lruIndex)
        }
        return planned
    }

    package func removeAll() {
        entries.removeAll()
    }

    private func makeEntry(
        text: String,
        anchorBytes: [UInt8],
        offsets: [Int],
        slices: [MarkdownChunkSlice]
    ) -> Entry {
        let utf8 = text.utf8
        let lastOffset = offsets.last ?? 0
        let sample: [UInt8]
        if lastOffset > 0 {
            let sampleLen = min(32, lastOffset)
            let sampleStart = utf8.index(utf8.startIndex, offsetBy: lastOffset - sampleLen)
            let sampleEnd = utf8.index(sampleStart, offsetBy: sampleLen)
            sample = Array(utf8[sampleStart ..< sampleEnd])
        } else {
            sample = []
        }
        return Entry(
            prefixAnchorUTF8: anchorBytes,
            frozenEndOffsets: offsets,
            frozenSlices: slices,
            lastFrozenSampleUTF8: sample,
            accessSequence: accessCounter
        )
    }
}

private struct MarkdownRenderRequestContext: Equatable {
    let signature: MarkdownRenderSignature
    let cadence: MarkdownRenderCadence
}

private struct ChunkedMarkdownTextView: View, Equatable {
    let text: String
    let allowInteraction: Bool
    let forceTextColor: Color?
    let useMonospaced: Bool
    let bareURLLinkificationPolicy: BareURLLinkificationPolicy
    let suppressBareLinksTouchingEndBoundary: Bool
    let renderCadence: MarkdownRenderCadence

    var body: some View {
        let planned = MarkdownChunkPlanCache.shared.plan(for: text)
        if planned.frozen.isEmpty {
            MarkdownTextView(
                text: text,
                isMarkdown: true,
                allowInteraction: allowInteraction,
                forceTextColor: forceTextColor,
                useMonospaced: useMonospaced,
                bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary,
                renderCadence: renderCadence,
                allowsStreamingSegmentation: false
            )
            .equatable()
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(planned.frozen) { chunk in
                    MarkdownTextView(
                        text: chunk.text,
                        isMarkdown: true,
                        allowInteraction: allowInteraction,
                        forceTextColor: forceTextColor,
                        useMonospaced: useMonospaced,
                        bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                        suppressBareLinksTouchingEndBoundary: false,
                        renderCadence: .immediate,
                        allowsStreamingSegmentation: false
                    )
                    .equatable()
                    .id(chunk.id)
                }
                MarkdownTextView(
                    text: planned.tail.text,
                    isMarkdown: true,
                    allowInteraction: allowInteraction,
                    forceTextColor: forceTextColor,
                    useMonospaced: useMonospaced,
                    bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                    suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary,
                    renderCadence: renderCadence,
                    allowsStreamingSegmentation: false
                )
                .equatable()
                .id(planned.tail.id)
            }
        }
    }
}

/// Renders text content - either as Markdown or plain Text.
/// Uses EnhancedMarkdownCompiler to create NSAttributedString once, then displays via AttributedTextView.
/// Tables are compiled into NSTextTable-backed attributed text and render through the same non-scrolling text view path.
package struct MarkdownTextView: View, Equatable {
    package let text: String
    package let isMarkdown: Bool
    package let allowInteraction: Bool
    package let forceTextColor: Color?
    package let useMonospaced: Bool
    package let bareURLLinkificationPolicy: BareURLLinkificationPolicy
    package let suppressBareLinksTouchingEndBoundary: Bool
    package let renderCadence: MarkdownRenderCadence
    private let allowsStreamingSegmentation: Bool
    @Environment(\.windowIsPresentationVisible) private var windowIsPresentationVisible
    @Environment(\.markdownFileLinkOpener) private var markdownFileLinkOpener
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    @State private var attributedText: NSAttributedString?
    @State private var compileTask: Task<Void, Never>?
    @State private var latestRequestedSignature: MarkdownRenderSignature?
    @State private var lastPublishedSignature: MarkdownRenderSignature?
    @State private var lastPublishedAt: Date?
    @State private var latestRequestID: Int = 0

    package init(
        text: String,
        isMarkdown: Bool = true,
        allowInteraction: Bool = true,
        forceTextColor: Color? = nil,
        useMonospaced: Bool = false,
        bareURLLinkificationPolicy: BareURLLinkificationPolicy = .disabled,
        suppressBareLinksTouchingEndBoundary: Bool = false,
        renderCadence: MarkdownRenderCadence = .immediate,
        allowsStreamingSegmentation: Bool = true
    ) {
        self.text = text
        self.isMarkdown = isMarkdown
        self.allowInteraction = allowInteraction
        self.forceTextColor = forceTextColor
        self.useMonospaced = useMonospaced
        self.bareURLLinkificationPolicy = bareURLLinkificationPolicy
        self.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
        self.renderCadence = renderCadence
        self.allowsStreamingSegmentation = allowsStreamingSegmentation
    }

    package static func == (lhs: MarkdownTextView, rhs: MarkdownTextView) -> Bool {
        lhs.text == rhs.text &&
            lhs.isMarkdown == rhs.isMarkdown &&
            lhs.allowInteraction == rhs.allowInteraction &&
            lhs.forceTextColor == rhs.forceTextColor &&
            lhs.useMonospaced == rhs.useMonospaced &&
            lhs.bareURLLinkificationPolicy == rhs.bareURLLinkificationPolicy &&
            lhs.suppressBareLinksTouchingEndBoundary == rhs.suppressBareLinksTouchingEndBoundary &&
            lhs.renderCadence == rhs.renderCadence &&
            lhs.allowsStreamingSegmentation == rhs.allowsStreamingSegmentation &&
            lhs.fontScale.preset.scaleFactor == rhs.fontScale.preset.scaleFactor
    }

    package var body: some View {
        if isMarkdown {
            markdownBody
                .onAppear {
                    updateMarkdownRenderingLifecycle()
                }
                .onChange(of: renderRequestContext) { _, _ in
                    updateMarkdownRenderingLifecycle()
                }
                .onChange(of: windowIsPresentationVisible) { _, _ in
                    updateMarkdownRenderingLifecycle()
                }
                .onDisappear {
                    cancelPendingCompile()
                }
        } else {
            Text(text)
                .font(useMonospaced ? .system(size: CGFloat(fontPreset.rawValue), design: .monospaced) : fontPreset.font)
                .textSelection(.enabled)
                .allowsHitTesting(allowInteraction)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var markdownBody: some View {
        if shouldUseChunkedRenderer {
            ChunkedMarkdownTextView(
                text: text,
                allowInteraction: allowInteraction,
                forceTextColor: forceTextColor,
                useMonospaced: useMonospaced,
                bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary,
                renderCadence: renderCadence
            )
            .equatable()
        } else {
            markdownContent
        }
    }

    private var markdownContent: some View {
        AttributedTextView(
            attributedString: displayAttributedString,
            isEditable: false,
            allowsTextSelection: allowInteraction,
            linkOpener: markdownFileLinkOpener
        )
    }

    private var renderRequestContext: MarkdownRenderRequestContext {
        MarkdownRenderRequestContext(
            signature: MarkdownRenderSignature(
                text: text,
                fontSize: CGFloat(fontPreset.rawValue),
                forceTextColor: forceTextColor,
                useMonospaced: useMonospaced,
                bareURLLinkificationPolicy: bareURLLinkificationPolicy,
                suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary
            ),
            cadence: renderCadence
        )
    }

    private var shouldUseChunkedRenderer: Bool {
        MarkdownChunkPlanner.shouldUseChunkedRenderer(
            isMarkdown: isMarkdown,
            allowsStreamingSegmentation: allowsStreamingSegmentation,
            text: text
        )
    }

    /// Upper UTF-8 size bound for synchronous inline compilation into `MarkdownCompiledAttributionCache`
    /// during `displayAttributedString`, eliminating the stale-frame + async-hop double layout pass
    /// for bounded streaming tail chunks and ordinary replies while keeping oversized unchunkable
    /// blocks off `@MainActor`.
    private static let inlineCompileMaxUTF8Bytes = 10000

    private var displayAttributedString: NSAttributedString {
        let signature = renderRequestContext.signature
        if lastPublishedSignature == signature, let compiled = attributedText {
            return compiled
        }
        if let cached = MarkdownCompiledAttributionCache.shared.lookup(signature) {
            return cached
        }
        if windowIsPresentationVisible, signature.text.utf8.count <= Self.inlineCompileMaxUTF8Bytes {
            let compiled = Self.compileAttributedStringOffMainActor(for: signature).value
            MarkdownCompiledAttributionCache.shared.store(compiled, for: signature)
            return compiled
        }
        if let compiled = attributedText {
            return compiled
        }
        let font = useMonospaced ?
            NSFont.monospacedSystemFont(ofSize: CGFloat(fontPreset.rawValue), weight: .regular) :
            NSFont.systemFont(ofSize: CGFloat(fontPreset.rawValue))
        let color = forceTextColor.map { NSColor($0) } ?? NSColor.textColor
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color
        ])
    }

    private func updateMarkdownRenderingLifecycle(now: Date = Date()) {
        guard isMarkdown, windowIsPresentationVisible else {
            cancelPendingCompile()
            return
        }
        guard !shouldUseChunkedRenderer else {
            clearSingleRendererRenderState()
            return
        }
        scheduleMarkdownCompile(for: renderRequestContext, now: now)
    }

    private func scheduleMarkdownCompile(for context: MarkdownRenderRequestContext, now: Date = Date()) {
        guard isMarkdown, windowIsPresentationVisible else {
            cancelPendingCompile()
            return
        }

        if let cached = MarkdownCompiledAttributionCache.shared.lookup(context.signature) {
            if compileTask != nil {
                cancelPendingCompile()
            }
            // Small/cached chunks were already delivered synchronously by `displayAttributedString`;
            // avoid mutating `@State` here so SwiftUI does not schedule a redundant second layout pass.
            if context.signature.text.utf8.count > Self.inlineCompileMaxUTF8Bytes,
               lastPublishedSignature != context.signature
            {
                latestRequestedSignature = context.signature
                attributedText = cached
                lastPublishedSignature = context.signature
                lastPublishedAt = now
            }
            return
        }

        let decision = MarkdownStreamingCompilePolicy.decision(
            cadence: context.cadence,
            hasCompiledText: attributedText != nil,
            lastPublishedSignature: lastPublishedSignature,
            requestedSignature: context.signature,
            lastPublishedAt: lastPublishedAt,
            now: now
        )

        latestRequestedSignature = context.signature

        switch decision {
        case .skip:
            return
        case .compileNow:
            enqueueCompile(for: context.signature, after: nil)
        case let .compileAfter(delay):
            enqueueCompile(for: context.signature, after: delay)
        }
    }

    private final class SendableAttributedStringBox: @unchecked Sendable {
        let value: NSAttributedString

        init(_ value: NSAttributedString) {
            self.value = value
        }
    }

    private func enqueueCompile(for signature: MarkdownRenderSignature, after delay: TimeInterval?) {
        cancelPendingCompile()
        latestRequestID += 1
        let requestID = latestRequestID

        compileTask = Task { @MainActor in
            if let delay, delay > 0 {
                let nanoseconds = UInt64(delay * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
            }

            guard !Task.isCancelled else { return }
            guard latestRequestID == requestID else { return }
            guard latestRequestedSignature == signature else { return }

            await compileMarkdown(for: signature, requestID: requestID)
        }
    }

    private func cancelPendingCompile() {
        compileTask?.cancel()
        compileTask = nil
    }

    private func clearSingleRendererRenderState() {
        guard attributedText != nil
            || compileTask != nil
            || latestRequestedSignature != nil
            || lastPublishedSignature != nil
            || lastPublishedAt != nil
        else {
            return
        }
        cancelPendingCompile()
        attributedText = nil
        latestRequestedSignature = nil
        lastPublishedSignature = nil
        lastPublishedAt = nil
    }

    private func compileMarkdown(for signature: MarkdownRenderSignature, requestID: Int) async {
        let result: NSAttributedString
        if let cached = MarkdownCompiledAttributionCache.shared.lookup(signature) {
            result = cached
        } else {
            let compiledBox = await Task.detached(priority: .userInitiated) {
                Self.compileAttributedStringOffMainActor(for: signature)
            }.value
            guard !Task.isCancelled else { return }
            result = compiledBox.value
            MarkdownCompiledAttributionCache.shared.store(result, for: signature)
        }

        guard !Task.isCancelled else { return }
        guard latestRequestID == requestID else { return }
        guard latestRequestedSignature == signature else { return }
        guard renderRequestContext.signature == signature else { return }

        attributedText = result
        lastPublishedSignature = signature
        lastPublishedAt = Date()
        compileTask = nil
    }

    private nonisolated static func compileAttributedStringOffMainActor(
        for signature: MarkdownRenderSignature
    ) -> SendableAttributedStringBox {
        let document = Document(parsing: signature.text)
        var compiler = EnhancedMarkdownCompiler()
        compiler.fontSize = signature.fontSize
        compiler.forceTextColor = signature.forceTextColor
        compiler.useMonospaced = signature.useMonospaced
        compiler.bareURLLinkificationPolicy = signature.bareURLLinkificationPolicy
        compiler.suppressBareLinksTouchingEndBoundary = signature.suppressBareLinksTouchingEndBoundary
        var compiled = compiler.attributedString(from: document)
        if let forceTextColor = signature.forceTextColor {
            compiled = applyTextColor(
                compiled,
                color: forceTextColor,
                preserveLinkColor: true
            )
        }
        return SendableAttributedStringBox(NSAttributedString(attributedString: compiled))
    }

    private nonisolated static func applyTextColor(
        _ attributedString: NSAttributedString,
        color: Color,
        preserveLinkColor: Bool
    ) -> NSAttributedString {
        let mutable = attributedString.mutableCopy() as! NSMutableAttributedString
        mutable.applyForegroundColor(NSColor(color), preservingLinkRanges: preserveLinkColor)
        return mutable
    }
}

// MARK: - Preview

#if DEBUG
    struct MarkdownTextView_Previews: PreviewProvider {
        static var previews: some View {
            VStack(alignment: .leading, spacing: 16) {
                MarkdownTextView(
                    text: "# Hello World\n\nThis is **bold** and *italic* text.\n\n```swift\nlet x = 42\n```",
                    isMarkdown: true
                )

                MarkdownTextView(
                    text: "Plain text without markdown rendering",
                    isMarkdown: false
                )
            }
            .padding()
            .frame(width: 400)
        }
    }
#endif
