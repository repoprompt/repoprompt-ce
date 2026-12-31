import AppKit
import Markdown
import SwiftUI

// MARK: - Markdown Text View

package enum MarkdownRenderCadence: Equatable {
    case immediate
    case streamingCoalesced
}

enum MarkdownUTF8TextComparison {
    /// Exact UTF-8 byte equality with O(1) byte-length rejection, O(1) proven identical
    /// contiguous UTF-8 storage fast path, and `memcmp` for distinct contiguous buffers.
    static func bytesEqual(_ lhs: String, _ rhs: String) -> Bool {
        let lhsCount = lhs.utf8.count
        guard lhsCount == rhs.utf8.count else { return false }
        guard lhsCount > 0 else { return true }
        if let contiguousEqual = lhs.utf8.withContiguousStorageIfAvailable({ lhsBuffer -> Bool? in
            rhs.utf8.withContiguousStorageIfAvailable { rhsBuffer -> Bool in
                guard lhsBuffer.count == rhsBuffer.count else { return false }
                guard let lhsBase = lhsBuffer.baseAddress, let rhsBase = rhsBuffer.baseAddress else {
                    return lhsBuffer.isEmpty && rhsBuffer.isEmpty
                }
                if lhsBase == rhsBase {
                    return true
                }
                return memcmp(lhsBase, rhsBase, lhsBuffer.count) == 0
            }
        }), let equal = contiguousEqual {
            return equal
        }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    /// Exact UTF-8 byte prefix check with O(1) length rejection, O(1) identical contiguous
    /// storage fast path, and `memcmp` for distinct contiguous UTF-8 buffers.
    static func hasUTF8Prefix(_ text: String, prefix: String) -> Bool {
        let prefixCount = prefix.utf8.count
        guard prefixCount > 0 else { return true }
        guard text.utf8.count >= prefixCount else { return false }
        if let contiguousMatch = text.utf8.withContiguousStorageIfAvailable({ textBuffer -> Bool? in
            prefix.utf8.withContiguousStorageIfAvailable { prefixBuffer -> Bool in
                guard textBuffer.count >= prefixBuffer.count else { return false }
                guard let textBase = textBuffer.baseAddress, let prefixBase = prefixBuffer.baseAddress else {
                    return prefixBuffer.isEmpty
                }
                if textBase == prefixBase {
                    return true
                }
                return memcmp(textBase, prefixBase, prefixBuffer.count) == 0
            }
        }), let matches = contiguousMatch {
            return matches
        }
        return text.utf8.starts(with: prefix.utf8)
    }

    /// Hashes exact UTF-8 bytes without Unicode canonical normalization so `Hashable`
    /// remains strictly consistent with `bytesEqual(_:_:)`.
    static func hashUTF8Bytes(of text: String, into hasher: inout Hasher) {
        // Use the same Hasher operation for bridged and native representations.
        var source = text
        source.withUTF8 { buffer in
            hasher.combine(buffer.count)
            hasher.combine(bytes: UnsafeRawBufferPointer(buffer))
        }
    }
}

struct MarkdownRenderSignature: Equatable, Hashable {
    let text: String
    let fontSize: CGFloat
    let forceTextColor: Color?
    let useMonospaced: Bool
    let bareURLLinkificationPolicy: BareURLLinkificationPolicy
    let suppressBareLinksTouchingEndBoundary: Bool
    let preservesTrailingParagraphBreak: Bool
    let darkCodeHighlighting: Bool

    init(
        text: String,
        fontSize: CGFloat,
        forceTextColor: Color?,
        useMonospaced: Bool,
        bareURLLinkificationPolicy: BareURLLinkificationPolicy,
        suppressBareLinksTouchingEndBoundary: Bool = false,
        preservesTrailingParagraphBreak: Bool = false,
        darkCodeHighlighting: Bool = false
    ) {
        self.text = text
        self.fontSize = fontSize
        self.forceTextColor = forceTextColor
        self.useMonospaced = useMonospaced
        self.bareURLLinkificationPolicy = bareURLLinkificationPolicy
        self.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
        self.preservesTrailingParagraphBreak = preservesTrailingParagraphBreak
        self.darkCodeHighlighting = darkCodeHighlighting
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hasSameRenderingConfiguration(as: rhs)
            && MarkdownUTF8TextComparison.bytesEqual(lhs.text, rhs.text)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(fontSize)
        hasher.combine(forceTextColor)
        hasher.combine(useMonospaced)
        hasher.combine(bareURLLinkificationPolicy)
        hasher.combine(suppressBareLinksTouchingEndBoundary)
        hasher.combine(preservesTrailingParagraphBreak)
        hasher.combine(darkCodeHighlighting)
        MarkdownUTF8TextComparison.hashUTF8Bytes(of: text, into: &hasher)
    }

    func hasSameRenderingConfiguration(as other: Self) -> Bool {
        fontSize == other.fontSize &&
            useMonospaced == other.useMonospaced &&
            bareURLLinkificationPolicy == other.bareURLLinkificationPolicy &&
            suppressBareLinksTouchingEndBoundary == other.suppressBareLinksTouchingEndBoundary &&
            preservesTrailingParagraphBreak == other.preservesTrailingParagraphBreak &&
            darkCodeHighlighting == other.darkCodeHighlighting &&
            forceTextColor == other.forceTextColor
    }

    func isAppendOnlyRelative(to other: Self) -> Bool {
        hasSameRenderingConfiguration(as: other)
            && MarkdownUTF8TextComparison.hasUTF8Prefix(text, prefix: other.text)
    }
}

struct MarkdownStreamingAppendDelta: Equatable {
    let appendedCharacterCount: Int
    let appendedNewlineCount: Int

    static func between(previous: MarkdownRenderSignature, requested: MarkdownRenderSignature) -> Self? {
        guard requested.isAppendOnlyRelative(to: previous) else { return nil }
        let prevUTF8Count = previous.text.utf8.count
        let startIndex = requested.text.utf8.index(requested.text.utf8.startIndex, offsetBy: prevUTF8Count)
        let suffix = requested.text.utf8[startIndex...]
        var newlines = 0
        for byte in suffix where byte == 0x0A {
            newlines += 1
        }
        return Self(
            appendedCharacterCount: suffix.count,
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

        guard cadence == .streamingCoalesced, hasCompiledText, let lastPublishedSignature, let appendDelta = MarkdownStreamingAppendDelta.between(previous: lastPublishedSignature, requested: requestedSignature) else {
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
        let payload: MarkdownAttributedPayload
        let utf16Cost: Int
        var accessSequence: UInt64
    }

    private let maxEntries = 128
    private let maxTotalUTF16Units = 2_000_000
    private let maxSingleEntryUTF8Bytes = 512_000

    private var entries: [MarkdownRenderSignature: Entry] = [:]
    private var totalUTF16Units = 0
    private var accessCounter: UInt64 = 0

    func lookup(_ signature: MarkdownRenderSignature) -> NSAttributedString? {
        lookupPayload(signature)?.cachedMaterializedString
    }

    func lookupPayload(_ signature: MarkdownRenderSignature) -> MarkdownAttributedPayload? {
        guard var entry = entries[signature] else { return nil }
        accessCounter &+= 1
        entry.accessSequence = accessCounter
        entries[signature] = entry
        return entry.payload
    }

    func store(_ attributedString: NSAttributedString, for signature: MarkdownRenderSignature) {
        storePayload(
            MarkdownAttributedPayload(attributedString: attributedString, metadata: .plain),
            for: signature
        )
    }

    func storePayload(_ payload: MarkdownAttributedPayload, for signature: MarkdownRenderSignature) {
        guard !signature.text.isEmpty,
              signature.text.utf8.count <= maxSingleEntryUTF8Bytes,
              let attributedString = payload.cachedMaterializedString
        else {
            return
        }
        let cost = attributedString.length
        guard cost > 0, cost <= maxTotalUTF16Units else { return }
        if let existing = entries[signature] {
            totalUTF16Units -= existing.utf16Cost
        }
        accessCounter &+= 1
        entries[signature] = Entry(
            payload: payload,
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

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.startUTF8 == rhs.startUTF8
            && lhs.endUTF8 == rhs.endUTF8
            && MarkdownUTF8TextComparison.bytesEqual(lhs.text, rhs.text)
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(startUTF8)
        hasher.combine(endUTF8)
        MarkdownUTF8TextComparison.hashUTF8Bytes(of: text, into: &hasher)
    }
}

package enum MarkdownChunkPlanner {
    package static let activationUTF8Bytes = 10000
    package static let targetFrozenChunkUTF8Bytes = 6144
    package static let minTailUTF8Bytes = 2048
    private static let validationWindowUTF8Bytes = 32768

    package static func shouldUseChunkedRenderer(
        isMarkdown: Bool,
        allowsStreamingSegmentation: Bool,
        text: String
    ) -> Bool {
        isMarkdown && allowsStreamingSegmentation && text.utf8.count >= activationUTF8Bytes
    }

    /// Reference definitions can change the meaning of earlier paragraphs. Keep a single document
    /// whenever the source can contain a definition, including definitions within nested blocks.
    fileprivate static func hasIndependentParagraphs(_ text: String) -> Bool {
        !MarkdownPlainTextFastPath.containsReferenceDefinitionMarkerUTF8(text)
    }

    package static func computeFrozenEndOffsets(
        in text: String,
        startingAt initialChunkStart: Int = 0
    ) -> [Int] {
        guard hasIndependentParagraphs(text) else { return [] }
        return independentFrozenEndOffsets(in: text, startingAt: initialChunkStart)
    }

    fileprivate static func independentFrozenEndOffsets(
        in text: String,
        startingAt initialChunkStart: Int
    ) -> [Int] {
        let utf8 = text.utf8
        let total = utf8.count
        var chunkStart = initialChunkStart
        var offsets: [Int] = []
        while total - chunkStart >= targetFrozenChunkUTF8Bytes + minTailUTF8Bytes,
              let probe = boundaryProbe(in: utf8, from: chunkStart, total: total)
        {
            let firstNewOffset = offsets.count
            var previousParagraph: Paragraph?
            for child in Document(parsing: probe.source).children {
                let paragraph = child as? Paragraph
                defer { previousParagraph = paragraph }
                guard let paragraph,
                      let previousEndLine = previousParagraph?.range?.upperBound.line,
                      let startLine = paragraph.range?.lowerBound.line,
                      let endLine = paragraph.range?.upperBound.line,
                      startLine > previousEndLine + 1,
                      let offset = probe.blankLineEnds[startLine],
                      probe.blankLineEnds[endLine + 2] != nil,
                      offset - chunkStart >= targetFrozenChunkUTF8Bytes,
                      total - offset >= minTailUTF8Bytes
                else { continue }

                offsets.append(offset)
                chunkStart = offset
            }
            guard offsets.count > firstNewOffset, !probe.reachedEnd else { break }
        }
        return offsets
    }

    private struct BoundaryProbe {
        let source: String
        let blankLineEnds: [Int: Int]
        let reachedEnd: Bool
    }

    /// A bounded, complete-line lookahead is parsed only if it contains a possible new cut and a
    /// later blank line. The parser must confirm two complete top-level paragraphs around the cut.
    /// This leaves fences, lists, tables, headings, and multiline inline syntax to CommonMark.
    private static func boundaryProbe(
        in utf8: String.UTF8View,
        from start: Int,
        total: Int
    ) -> BoundaryProbe? {
        let byteCount = min(total - start, validationWindowUTF8Bytes)
        let startIndex = utf8.index(utf8.startIndex, offsetBy: start)
        let endIndex = utf8.index(startIndex, offsetBy: byteCount)
        var offset = start
        var line = 1
        var lastCompleteLineEnd = start
        var isBlank = true
        var pendingCR = false
        var hasCandidate = false
        var blankLineEnds: [Int: Int] = [:]
        for byte in utf8[startIndex ..< endIndex] {
            offset += 1
            // A bare carriage return needs a different line-offset map. Keep it whole.
            if pendingCR, byte != 0x0A {
                return nil
            }
            pendingCR = byte == 0x0D
            switch byte {
            case 0x0A:
                line += 1
                lastCompleteLineEnd = offset
                if isBlank {
                    blankLineEnds[line] = offset
                    if offset - start >= targetFrozenChunkUTF8Bytes, total - offset >= minTailUTF8Bytes {
                        hasCandidate = true
                    }
                }
                isBlank = true
            case 0x09, 0x0D, 0x20:
                break
            default:
                isBlank = false
            }
        }
        guard hasCandidate, blankLineEnds.count >= 2 else { return nil }
        let completeEndIndex = utf8.index(startIndex, offsetBy: lastCompleteLineEnd - start)
        return BoundaryProbe(
            source: String(decoding: utf8[startIndex ..< completeEndIndex], as: UTF8.self),
            blankLineEnds: blankLineEnds,
            reachedEnd: byteCount == total - start
        )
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

/// Bounded `@MainActor` cache of immutable frozen slices. Each hit verifies the frozen bytes
/// before reuse and probes only the mutable tail for additional paragraph boundaries.
@MainActor
package final class MarkdownChunkPlanCache {
    package static let shared = MarkdownChunkPlanCache()

    private struct Entry {
        let prefixAnchorUTF8: [UInt8] // first 64 UTF-8 bytes
        let frozenEndOffsets: [Int]
        let frozenSlices: [MarkdownChunkSlice]
        let lastFrozenSampleUTF8: [UInt8] // 32 bytes immediately before last frozen offset
        var lastPlan: RepeatPlan?
        var accessSequence: UInt64
    }

    /// Keep only frozen slices for very large sources. In particular, one long code fence
    /// can have no frozen slices at all. Bound the extra source and tail to at most
    /// 2 × 256 KB per entry, even after the originating window closes.
    private struct RepeatPlan {
        let source: String
        let tail: MarkdownChunkSlice

        init?(source: String, tail: MarkdownChunkSlice) {
            guard tail.endUTF8 <= 256_000 else { return nil }
            self.source = source
            self.tail = tail
        }
    }

    private let maxEntries = 16
    private var entries: [Entry] = []
    private var accessCounter: UInt64 = 0

    /// Exact repeats can reuse the tail too. Shared native storage needs no byte scan.
    func cachedPlan(for text: String) -> (frozen: [MarkdownChunkSlice], tail: MarkdownChunkSlice)? {
        let length = text.utf8.count
        for idx in entries.indices {
            guard let plan = entries[idx].lastPlan, plan.tail.endUTF8 == length,
                  MarkdownUTF8TextComparison.bytesEqual(text, plan.source)
            else { continue }
            accessCounter &+= 1
            entries[idx].accessSequence = accessCounter
            return (entries[idx].frozenSlices, plan.tail)
        }
        return nil
    }

    package func plan(for text: String) -> (frozen: [MarkdownChunkSlice], tail: MarkdownChunkSlice) {
        let utf8 = text.utf8
        let total = utf8.count
        guard total >= MarkdownChunkPlanner.activationUTF8Bytes else {
            return ([], MarkdownChunkSlice(startUTF8: 0, endUTF8: total, text: text))
        }

        if let cached = cachedPlan(for: text) { return cached }

        guard MarkdownChunkPlanner.hasIndependentParagraphs(text) else {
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
            guard total - lastOffset >= MarkdownChunkPlanner.minTailUTF8Bytes else { continue }
            if lastOffset > 0 {
                let sampleLen = candidate.lastFrozenSampleUTF8.count
                let sampleStart = utf8.index(utf8.startIndex, offsetBy: lastOffset - sampleLen)
                let sampleEnd = utf8.index(sampleStart, offsetBy: sampleLen)
                guard utf8[sampleStart ..< sampleEnd].elementsEqual(candidate.lastFrozenSampleUTF8),
                      matchesFrozenPrefix(candidate.frozenSlices, in: text)
                else { continue }
            }

            let additional = MarkdownChunkPlanner.independentFrozenEndOffsets(in: text, startingAt: lastOffset)
            accessCounter &+= 1
            if additional.isEmpty {
                let tailStartIdx = utf8.index(utf8.startIndex, offsetBy: lastOffset)
                let tail = MarkdownChunkSlice(
                    startUTF8: lastOffset,
                    endUTF8: total,
                    text: lastOffset == 0 ? text : String(text[tailStartIdx...])
                )
                entries[idx].lastPlan = RepeatPlan(source: text, tail: tail)
                entries[idx].accessSequence = accessCounter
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
                slices: updatedSlices,
                tail: tail
            )
            return (updatedSlices, tail)
        }

        let offsets = MarkdownChunkPlanner.independentFrozenEndOffsets(in: text, startingAt: 0)
        let planned = MarkdownChunkPlanner.slices(for: text, frozenEndOffsets: offsets)
        accessCounter &+= 1
        let entry = makeEntry(
            text: text,
            anchorBytes: anchorBytes,
            offsets: offsets,
            slices: planned.frozen,
            tail: planned.tail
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

    private func matchesFrozenPrefix(_ slices: [MarkdownChunkSlice], in text: String) -> Bool {
        if let contiguousResult = text.utf8.withContiguousStorageIfAvailable({ textBuffer -> Bool in
            guard let textBase = textBuffer.baseAddress else { return slices.isEmpty }
            var offset = 0
            for slice in slices {
                let sliceLength = slice.endUTF8 - slice.startUTF8
                guard offset + sliceLength <= textBuffer.count else { return false }
                let sliceMatches = slice.text.utf8.withContiguousStorageIfAvailable { sliceBuffer -> Bool in
                    guard sliceBuffer.count == sliceLength else { return false }
                    guard let sliceBase = sliceBuffer.baseAddress else { return sliceLength == 0 }
                    return memcmp(textBase.advanced(by: offset), sliceBase, sliceLength) == 0
                }
                if let sliceMatches {
                    guard sliceMatches else { return false }
                } else {
                    let utf8 = text.utf8
                    let start = utf8.index(utf8.startIndex, offsetBy: offset)
                    let end = utf8.index(start, offsetBy: sliceLength)
                    guard utf8[start ..< end].elementsEqual(slice.text.utf8) else { return false }
                }
                offset += sliceLength
            }
            return true
        }) {
            return contiguousResult
        }
        let utf8 = text.utf8
        var start = utf8.startIndex
        for slice in slices {
            let end = utf8.index(start, offsetBy: slice.endUTF8 - slice.startUTF8)
            guard utf8[start ..< end].elementsEqual(slice.text.utf8) else { return false }
            start = end
        }
        return true
    }

    private func makeEntry(
        text: String,
        anchorBytes: [UInt8],
        offsets: [Int],
        slices: [MarkdownChunkSlice],
        tail: MarkdownChunkSlice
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
            lastPlan: RepeatPlan(source: text, tail: tail),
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

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.allowInteraction == rhs.allowInteraction
            && lhs.useMonospaced == rhs.useMonospaced
            && lhs.bareURLLinkificationPolicy == rhs.bareURLLinkificationPolicy
            && lhs.suppressBareLinksTouchingEndBoundary == rhs.suppressBareLinksTouchingEndBoundary
            && lhs.renderCadence == rhs.renderCadence
            && lhs.forceTextColor == rhs.forceTextColor
            && MarkdownUTF8TextComparison.bytesEqual(lhs.text, rhs.text)
    }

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
                        preservesTrailingParagraphBreak: true,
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
    private let preservesTrailingParagraphBreak: Bool
    private let allowsStreamingSegmentation: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.windowIsPresentationVisible) private var windowIsPresentationVisible
    @Environment(\.markdownFileLinkOpener) private var markdownFileLinkOpener
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    @State private var renderedPayload: MarkdownAttributedPayload?
    @State private var lastPublishedWasPlainParagraph = false
    @State private var compileTask: Task<Void, Never>?
    @State private var inFlightSignature: MarkdownRenderSignature?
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
        preservesTrailingParagraphBreak: Bool = false,
        renderCadence: MarkdownRenderCadence = .immediate,
        allowsStreamingSegmentation: Bool = false
    ) {
        self.text = text
        self.isMarkdown = isMarkdown
        self.allowInteraction = allowInteraction
        self.forceTextColor = forceTextColor
        self.useMonospaced = useMonospaced
        self.bareURLLinkificationPolicy = bareURLLinkificationPolicy
        self.suppressBareLinksTouchingEndBoundary = suppressBareLinksTouchingEndBoundary
        self.preservesTrailingParagraphBreak = preservesTrailingParagraphBreak
        self.renderCadence = renderCadence
        self.allowsStreamingSegmentation = allowsStreamingSegmentation
    }

    package static func == (lhs: MarkdownTextView, rhs: MarkdownTextView) -> Bool {
        lhs.isMarkdown == rhs.isMarkdown &&
            lhs.allowInteraction == rhs.allowInteraction &&
            lhs.useMonospaced == rhs.useMonospaced &&
            lhs.bareURLLinkificationPolicy == rhs.bareURLLinkificationPolicy &&
            lhs.suppressBareLinksTouchingEndBoundary == rhs.suppressBareLinksTouchingEndBoundary &&
            lhs.preservesTrailingParagraphBreak == rhs.preservesTrailingParagraphBreak &&
            lhs.renderCadence == rhs.renderCadence &&
            lhs.allowsStreamingSegmentation == rhs.allowsStreamingSegmentation &&
            lhs.forceTextColor == rhs.forceTextColor &&
            MarkdownUTF8TextComparison.bytesEqual(lhs.text, rhs.text)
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
            payload: displayPayload,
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
                suppressBareLinksTouchingEndBoundary: suppressBareLinksTouchingEndBoundary,
                preservesTrailingParagraphBreak: preservesTrailingParagraphBreak,
                darkCodeHighlighting: colorScheme == .dark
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

    private var displayPayload: MarkdownAttributedPayload {
        let signature = renderRequestContext.signature
        if lastPublishedSignature == signature, let compiled = renderedPayload {
            return compiled
        }
        if let cached = MarkdownCompiledAttributionCache.shared.lookupPayload(signature) {
            return cached
        }
        // Keep streaming coalesced updates on the last published payload inside `body` so
        // `scheduleMarkdownCompile` enforces `MarkdownStreamingCompilePolicy` and delivers
        // O(delta) appends without rebuilding a full `NSAttributedString` on every render pass.
        if renderCadence == .streamingCoalesced,
           let compiled = renderedPayload,
           let lastPublishedSignature,
           signature.isAppendOnlyRelative(to: lastPublishedSignature)
        {
            return compiled
        }
        if windowIsPresentationVisible,
           !signature.preservesTrailingParagraphBreak,
           MarkdownPlainTextFastPath.isPlainParagraph(signature.text)
        {
            let payload = MarkdownAttributedPayload(
                attributedString: MarkdownPlainTextFastPath.compilePlainParagraph(for: signature),
                metadata: .plain
            )
            MarkdownCompiledAttributionCache.shared.storePayload(payload, for: signature)
            return payload
        }
        if windowIsPresentationVisible, signature.text.utf8.count <= Self.inlineCompileMaxUTF8Bytes {
            let payload = Self.compilePayloadOffMainActor(for: signature)
            MarkdownCompiledAttributionCache.shared.storePayload(payload, for: signature)
            return payload
        }
        if let compiled = renderedPayload, let lastPublishedSignature,
           signature.isAppendOnlyRelative(to: lastPublishedSignature)
        {
            return compiled
        }
        let font = useMonospaced ?
            NSFont.monospacedSystemFont(ofSize: CGFloat(fontPreset.rawValue), weight: .regular) :
            NSFont.systemFont(ofSize: CGFloat(fontPreset.rawValue))
        let color = forceTextColor.map { NSColor($0) } ?? NSColor.textColor
        return MarkdownAttributedPayload(
            attributedString: NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color
            ]),
            metadata: .plain
        )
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

        if let cached = MarkdownCompiledAttributionCache.shared.lookupPayload(context.signature) {
            if compileTask != nil {
                cancelPendingCompile()
            }
            if context.cadence == .streamingCoalesced {
                if lastPublishedSignature != context.signature || renderedPayload == nil {
                    latestRequestedSignature = context.signature
                    renderedPayload = cached
                    lastPublishedSignature = context.signature
                    lastPublishedWasPlainParagraph = !context.signature.preservesTrailingParagraphBreak
                        && MarkdownPlainTextFastPath.isPlainParagraph(context.signature.text)
                    lastPublishedAt = now
                }
            } else if context.signature.text.utf8.count > Self.inlineCompileMaxUTF8Bytes,
                      lastPublishedSignature != context.signature
            {
                latestRequestedSignature = context.signature
                renderedPayload = cached
                lastPublishedSignature = context.signature
                lastPublishedWasPlainParagraph = false
                lastPublishedAt = now
            }
            return
        }

        if context.cadence == .streamingCoalesced,
           !context.signature.preservesTrailingParagraphBreak
        {
            if let lastPublishedSignature,
               let previousPayload = renderedPayload,
               lastPublishedWasPlainParagraph,
               context.signature.isAppendOnlyRelative(to: lastPublishedSignature),
               MarkdownPlainTextFastPath.canAppendPlainSuffix(
                   toPreviousText: lastPublishedSignature.text,
                   fullText: context.signature.text
               )
            {
                let decision = MarkdownStreamingCompilePolicy.decision(
                    cadence: context.cadence,
                    hasCompiledText: true,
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
                    cancelPendingCompile()
                    applyIncrementalPlainParagraphAppend(
                        from: lastPublishedSignature,
                        parentPayload: previousPayload,
                        to: context.signature,
                        now: now
                    )
                    return
                case let .compileAfter(delay):
                    enqueueCompile(for: context.signature, after: delay)
                    return
                }
            }

            if renderedPayload == nil,
               MarkdownPlainTextFastPath.isPlainParagraph(context.signature.text)
            {
                cancelPendingCompile()
                let payload = MarkdownAttributedPayload(
                    attributedString: MarkdownPlainTextFastPath.compilePlainParagraph(for: context.signature),
                    metadata: .plain
                )
                MarkdownCompiledAttributionCache.shared.storePayload(payload, for: context.signature)
                latestRequestedSignature = context.signature
                renderedPayload = payload
                lastPublishedSignature = context.signature
                lastPublishedWasPlainParagraph = true
                lastPublishedAt = now
                return
            }
        }

        if context.cadence == .streamingCoalesced, let inFlightSignature,
           context.signature.isAppendOnlyRelative(to: inFlightSignature)
        {
            latestRequestedSignature = context.signature
            return
        }

        let decision = MarkdownStreamingCompilePolicy.decision(
            cadence: context.cadence,
            hasCompiledText: renderedPayload != nil,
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

    private func applyIncrementalPlainParagraphAppend(
        from previousSignature: MarkdownRenderSignature,
        parentPayload: MarkdownAttributedPayload,
        to targetSignature: MarkdownRenderSignature,
        now: Date
    ) {
        guard let delta = MarkdownPlainTextFastPath.compilePlainAppendDelta(
            previousText: previousSignature.text,
            fullText: targetSignature.text,
            signature: targetSignature
        ) else {
            lastPublishedWasPlainParagraph = false
            enqueueCompile(for: targetSignature, after: nil)
            return
        }
        renderedPayload = MarkdownAttributedPayload(
            incrementalParentID: ObjectIdentifier(parentPayload),
            baseUTF16Length: delta.baseUTF16Length,
            suffix: delta.suffix,
            fullPlainSignature: targetSignature
        )
        lastPublishedSignature = targetSignature
        lastPublishedWasPlainParagraph = true
        lastPublishedAt = now
    }

    private actor MarkdownCompileWorker {
        static let shared = MarkdownCompileWorker()

        func compile(_ signature: MarkdownRenderSignature) -> MarkdownAttributedPayload? {
            guard !Task.isCancelled else { return nil }
            return MarkdownTextView.compilePayloadOffMainActor(for: signature)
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

            guard !Task.isCancelled, latestRequestID == requestID, latestRequestedSignature == signature else { return }

            if lastPublishedWasPlainParagraph,
               let prevSig = lastPublishedSignature,
               let prevPayload = renderedPayload,
               !signature.preservesTrailingParagraphBreak,
               signature.isAppendOnlyRelative(to: prevSig),
               MarkdownPlainTextFastPath.canAppendPlainSuffix(toPreviousText: prevSig.text, fullText: signature.text)
            {
                compileTask = nil
                applyIncrementalPlainParagraphAppend(
                    from: prevSig,
                    parentPayload: prevPayload,
                    to: signature,
                    now: Date()
                )
                return
            }

            inFlightSignature = signature
            await compileMarkdown(for: signature, requestID: requestID)
        }
    }

    private func cancelPendingCompile() {
        compileTask?.cancel()
        compileTask = nil
        inFlightSignature = nil
    }

    private func clearSingleRendererRenderState() {
        guard renderedPayload != nil
            || compileTask != nil
            || latestRequestedSignature != nil
            || lastPublishedSignature != nil
            || lastPublishedAt != nil
        else {
            return
        }
        cancelPendingCompile()
        renderedPayload = nil
        lastPublishedWasPlainParagraph = false
        latestRequestedSignature = nil
        lastPublishedSignature = nil
        lastPublishedAt = nil
    }

    private func compileMarkdown(for signature: MarkdownRenderSignature, requestID: Int) async {
        let result: MarkdownAttributedPayload
        if let cached = MarkdownCompiledAttributionCache.shared.lookupPayload(signature) {
            result = cached
        } else if !signature.preservesTrailingParagraphBreak,
                  MarkdownPlainTextFastPath.isPlainParagraph(signature.text)
        {
            result = MarkdownAttributedPayload(
                attributedString: MarkdownPlainTextFastPath.compilePlainParagraph(for: signature),
                metadata: .plain
            )
            MarkdownCompiledAttributionCache.shared.storePayload(result, for: signature)
        } else {
            guard let compiledPayload = await MarkdownCompileWorker.shared.compile(signature),
                  !Task.isCancelled else { return }
            result = compiledPayload
            MarkdownCompiledAttributionCache.shared.storePayload(result, for: signature)
        }

        guard !Task.isCancelled, latestRequestID == requestID,
              let latest = latestRequestedSignature else { return }

        inFlightSignature = nil
        compileTask = nil
        guard latest.isAppendOnlyRelative(to: signature) else { return }
        renderedPayload = result
        lastPublishedSignature = signature
        lastPublishedWasPlainParagraph = !signature.preservesTrailingParagraphBreak
            && MarkdownPlainTextFastPath.isPlainParagraph(signature.text)
        lastPublishedAt = Date()

        // Publish completed prefixes during continuous appends and compile only the newest
        // pending snapshot after the current parse finishes.
        if latest != signature {
            scheduleMarkdownCompile(for: .init(signature: latest, cadence: .streamingCoalesced))
        }
    }

    private nonisolated static func compilePayloadOffMainActor(
        for signature: MarkdownRenderSignature
    ) -> MarkdownAttributedPayload {
        if !signature.preservesTrailingParagraphBreak,
           MarkdownPlainTextFastPath.isPlainParagraph(signature.text)
        {
            return MarkdownAttributedPayload(
                attributedString: MarkdownPlainTextFastPath.compilePlainParagraph(for: signature),
                metadata: .plain
            )
        }
        let document = Document(parsing: signature.text)
        var compiler = EnhancedMarkdownCompiler()
        compiler.fontSize = signature.fontSize
        compiler.forceTextColor = signature.forceTextColor
        compiler.useMonospaced = signature.useMonospaced
        compiler.bareURLLinkificationPolicy = signature.bareURLLinkificationPolicy
        compiler.suppressBareLinksTouchingEndBoundary = signature.suppressBareLinksTouchingEndBoundary
        compiler.preservesTrailingParagraphBreak = signature.preservesTrailingParagraphBreak
        compiler.darkCodeHighlighting = signature.darkCodeHighlighting
        var compiled = compiler.attributedString(from: document)
        if let forceTextColor = signature.forceTextColor {
            compiled = applyTextColor(
                compiled,
                color: forceTextColor,
                preserveLinkColor: true
            )
        }
        return MarkdownAttributedPayload(
            attributedString: NSAttributedString(attributedString: compiled),
            metadata: compiler.compiledMetadata
        )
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
