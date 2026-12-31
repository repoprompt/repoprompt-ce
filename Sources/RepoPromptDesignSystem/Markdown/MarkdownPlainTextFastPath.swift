import AppKit
import Foundation
import SwiftUI

/// Structural attribute flags captured once during compilation so `CodeBlockTextView`
/// can skip full-storage attribute scans during sizing and drawing in O(1).
struct MarkdownAttributedMetadata: Equatable {
    let containsTextTables: Bool
    let containsCodeBlocks: Bool
    let containsInlineCode: Bool

    static let plain = Self(
        containsTextTables: false,
        containsCodeBlocks: false,
        containsInlineCode: false
    )
}

/// Reference-identity carrier passed from `MarkdownTextView` into `AttributedTextView`.
/// Supports both full compiled `NSAttributedString`s and O(delta) plain-paragraph streaming appends
/// that avoid allocating or comparing full-document `NSAttributedString` copies on every update.
final class MarkdownAttributedPayload: @unchecked Sendable {
    /// Tokens outlive a skipped payload without retaining its text or a chain of ancestors.
    /// A bare ObjectIdentifier can alias a later allocation after a tab has been hidden.
    final class Identity: Sendable {}

    let id = Identity()
    let metadata: MarkdownAttributedMetadata
    let isPlainParagraph: Bool
    let incrementalParentID: Identity?
    let incrementalBaseUTF16Length: Int
    let incrementalSuffix: NSAttributedString?
    private let materialized: NSAttributedString?
    private let plainSignature: MarkdownRenderSignature?

    init(
        attributedString: NSAttributedString,
        metadata: MarkdownAttributedMetadata,
        isPlainParagraph: Bool = false
    ) {
        materialized = attributedString
        self.metadata = metadata
        self.isPlainParagraph = isPlainParagraph
        incrementalParentID = nil
        incrementalBaseUTF16Length = 0
        incrementalSuffix = nil
        plainSignature = nil
    }

    init(
        incrementalParentID: Identity,
        baseUTF16Length: Int,
        suffix: NSAttributedString,
        fullPlainSignature: MarkdownRenderSignature
    ) {
        materialized = nil
        metadata = .plain
        isPlainParagraph = true
        self.incrementalParentID = incrementalParentID
        incrementalBaseUTF16Length = baseUTF16Length
        incrementalSuffix = suffix
        plainSignature = fullPlainSignature
    }

    var cachedMaterializedString: NSAttributedString? {
        materialized
    }

    func materializeFullAttributedString() -> NSAttributedString {
        if let materialized {
            return materialized
        }
        if let plainSignature {
            return MarkdownPlainTextFastPath.compilePlainParagraph(for: plainSignature)
        }
        return NSAttributedString()
    }
}

/// Pure, nonisolated fast path for append-only plain-text markdown paragraphs.
///
/// Validates strictly against CommonMark/GFM syntax so any construct that could produce
/// non-plain formatting, links, line breaks, lists, headings, code blocks, tables, or
/// reference definitions falls back to `Document(parsing:)` + `EnhancedMarkdownCompiler`.
enum MarkdownPlainTextFastPath {
    /// Returns `true` when `text` is guaranteed to parse in CommonMark/GFM as a single
    /// plain-text `Paragraph` with no inline/block formatting, links, entities, or whitespace trimming.
    static func isPlainParagraph(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return false }
        return validatePlainRange(
            in: text,
            startOffset: 0,
            initialAtLineStart: true,
            initialPreviousByte: 0
        )
    }

    /// Validates ONLY the newly appended UTF-8 bytes (`previousText.utf8.count ..< fullText.utf8.count`)
    /// assuming `previousText` already satisfied `isPlainParagraph`.
    static func canAppendPlainSuffix(toPreviousText previousText: String, fullText: String) -> Bool {
        let prevCount = previousText.utf8.count
        let fullCount = fullText.utf8.count
        guard prevCount > 0, fullCount > prevCount else { return false }
        let lastPrevByte = previousText.utf8.last ?? 0
        // Trailing space at the end of the previous text would have been rejected by `isPlainParagraph`.
        guard lastPrevByte != 0x20 else { return false }
        return validatePlainRange(
            in: fullText,
            startOffset: prevCount,
            initialAtLineStart: lastPrevByte == 0x0A,
            initialPreviousByte: lastPrevByte
        )
    }

    /// O(1) UTF-16 length of the compiled `NSAttributedString` produced for a validated plain paragraph.
    /// Every printable ASCII byte and internal `\n` (compiled as `" "`) is 1 UTF-16 unit; a single
    /// trailing `\n` at document end is omitted by CommonMark.
    static func compiledPlainUTF16Length(for text: String) -> Int {
        let count = text.utf8.count
        guard count > 0 else { return 0 }
        return text.utf8.last == 0x0A ? count - 1 : count
    }

    static func compilePlainParagraph(for signature: MarkdownRenderSignature) -> NSAttributedString {
        let rendered = renderedPlainString(from: signature.text, startOffset: 0, prependSpace: false)
        return NSAttributedString(string: rendered, attributes: plainAttributes(for: signature))
    }

    static func compilePlainAppendDelta(
        previousText: String,
        fullText: String,
        signature: MarkdownRenderSignature
    ) -> (baseUTF16Length: Int, suffix: NSAttributedString)? {
        guard !signature.preservesTrailingParagraphBreak,
              canAppendPlainSuffix(toPreviousText: previousText, fullText: fullText)
        else {
            return nil
        }
        let prevCount = previousText.utf8.count
        let prependSpace = previousText.utf8.last == 0x0A
        let rendered = renderedPlainString(
            from: fullText,
            startOffset: prevCount,
            prependSpace: prependSpace
        )
        let suffix = NSAttributedString(string: rendered, attributes: plainAttributes(for: signature))
        return (baseUTF16Length: compiledPlainUTF16Length(for: previousText), suffix: suffix)
    }

    /// Pure UTF-8 scan for `]:` (reference link definition marker), avoiding `NSString` bridging.
    static func containsReferenceDefinitionMarkerUTF8(_ text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ buffer -> Bool in
            guard buffer.count >= 2 else { return false }
            let limit = buffer.count - 1
            var idx = 0
            while idx < limit {
                if buffer[idx] == 0x5D, buffer[idx + 1] == 0x3A {
                    return true
                }
                idx += 1
            }
            return false
        }) {
            return result
        }
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if previous == 0x5D, byte == 0x3A {
                return true
            }
            previous = byte
        }
        return false
    }

    // MARK: - Private Helpers

    private static func plainAttributes(for signature: MarkdownRenderSignature) -> [NSAttributedString.Key: Any] {
        let font = if signature.useMonospaced {
            NSFont.monospacedSystemFont(ofSize: max(signature.fontSize, 10), weight: .regular)
        } else {
            NSFont.systemFont(ofSize: signature.fontSize, weight: .regular).rounded()
        }
        let color = NSColor(signature.forceTextColor ?? Color.primary)
        return [
            .font: font,
            .foregroundColor: color
        ]
    }

    private static func renderedPlainString(
        from text: String,
        startOffset: Int,
        prependSpace: Bool
    ) -> String {
        let utf8 = text.utf8
        let total = utf8.count
        let trailingLF = total > startOffset && utf8.last == 0x0A
        let endOffset = trailingLF ? total - 1 : total
        let sliceLength = max(0, endOffset - startOffset)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(sliceLength + (prependSpace ? 1 : 0))
        if prependSpace {
            bytes.append(0x20)
        }
        if sliceLength > 0 {
            let copied = utf8.withContiguousStorageIfAvailable { buffer -> Bool in
                var idx = startOffset
                while idx < endOffset {
                    let byte = buffer[idx]
                    bytes.append(byte == 0x0A ? 0x20 : byte)
                    idx += 1
                }
                return true
            }
            if copied == nil {
                let startIdx = utf8.index(utf8.startIndex, offsetBy: startOffset)
                let endIdx = utf8.index(startIdx, offsetBy: sliceLength)
                for byte in utf8[startIdx ..< endIdx] {
                    bytes.append(byte == 0x0A ? 0x20 : byte)
                }
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func validatePlainRange(
        in text: String,
        startOffset: Int,
        initialAtLineStart: Bool,
        initialPreviousByte: UInt8
    ) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ buffer -> Bool in
            validateContiguous(
                buffer,
                startOffset: startOffset,
                initialAtLineStart: initialAtLineStart,
                initialPreviousByte: initialPreviousByte
            )
        }) {
            return result
        }
        let utf8 = text.utf8
        let startIdx = utf8.index(utf8.startIndex, offsetBy: startOffset)
        return validateSequence(
            utf8[startIdx...],
            initialAtLineStart: initialAtLineStart,
            initialPreviousByte: initialPreviousByte
        )
    }

    private static func validateContiguous(
        _ buffer: UnsafeBufferPointer<UInt8>,
        startOffset: Int,
        initialAtLineStart: Bool,
        initialPreviousByte: UInt8
    ) -> Bool {
        var atLineStart = initialAtLineStart
        var previousByte = initialPreviousByte
        var idx = startOffset
        let count = buffer.count
        while idx < count {
            let byte = buffer[idx]
            if !stepValidation(byte: byte, atLineStart: &atLineStart, previousByte: &previousByte) {
                return false
            }
            idx += 1
        }
        return previousByte != 0x20
    }

    private static func validateSequence(
        _ sequence: some Sequence<UInt8>,
        initialAtLineStart: Bool,
        initialPreviousByte: UInt8
    ) -> Bool {
        var atLineStart = initialAtLineStart
        var previousByte = initialPreviousByte
        for byte in sequence {
            if !stepValidation(byte: byte, atLineStart: &atLineStart, previousByte: &previousByte) {
                return false
            }
        }
        return previousByte != 0x20
    }

    @inline(__always)
    private static func stepValidation(
        byte: UInt8,
        atLineStart: inout Bool,
        previousByte: inout UInt8
    ) -> Bool {
        if byte == 0x0A {
            // Reject blank lines (`\n\n` or leading `\n`) and trailing spaces before `\n`.
            if atLineStart || previousByte == 0x20 {
                return false
            }
            atLineStart = true
            previousByte = byte
            return true
        }
        // Restrict to printable ASCII so Unicode whitespace, bidi, and smart punctuation use full CommonMark.
        guard byte >= 0x20, byte <= 0x7E else {
            return false
        }
        if atLineStart {
            // Reject leading space, block prefixes (`# > - + * = _ ` ~`), and ordered-list digits (`0-9`).
            switch byte {
            case 0x20, 0x23, 0x2A, 0x2B, 0x2D, 0x30 ... 0x39, 0x3D, 0x3E, 0x5F, 0x60, 0x7E:
                return false
            default:
                break
            }
            atLineStart = false
        }
        // Reject CommonMark/GFM inline, table, entity, escape, image, HTML, and URL/ref-def markers.
        // Note: rejecting `:` (0x3A) guarantees no `http://`, `https://`, `mailto:`, or `]:` markers.
        switch byte {
        case 0x21, 0x26, 0x2A, 0x3A, 0x3C, 0x3E, 0x5C, 0x5F, 0x60, 0x7C, 0x7E:
            return false
        // The pinned parser enables smart punctuation. Quotes, double hyphens and
        // ellipses may be rewritten, including when the punctuation straddles a delta.
        case 0x22, 0x27:
            return false
        case 0x2D, 0x2E:
            if previousByte == byte {
                return false
            }
        case 0x28, 0x5B:
            // Reject `](` and `][` link forms.
            if previousByte == 0x5D {
                return false
            }
        default:
            break
        }
        previousByte = byte
        return true
    }
}
