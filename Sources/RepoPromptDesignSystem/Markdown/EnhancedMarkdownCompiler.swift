//
//  EnhancedMarkdownCompiler.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-05-28.
//
//  MARKDOWNOSAUR ATTRIBUTION
//  Portions adapted from Markdownosaur by Christian Selig:
//  https://github.com/christianselig/Markdownosaur
//  Licensed under Apache-2.0 and substantially modified for RepoPrompt.
//

import AppKit
import Foundation
import Markdown
import SwiftUI

// MARK: - Enhanced Markdown Compiler

struct EnhancedMarkdownCompiler: Markdown.MarkupVisitor {
    typealias Result = NSAttributedString

    var forceTextColor: Color?
    var fontSize: CGFloat = 16.0
    var useMonospaced: Bool = false
    var bareURLLinkificationPolicy: BareURLLinkificationPolicy = .disabled
    var suppressBareLinksTouchingEndBoundary = false
    var preservesTrailingParagraphBreak = false
    var darkCodeHighlighting: Bool?

    private static let maxTextTableRowsForInlineLayout = 300
    private static let maxTextTableCharactersForInlineLayout = 50000

    // Internal state for list depth
    private var currentListDepth: Int = 0
    private var currentListTracker: OrderedListMarkerGenerator? // For ordered lists
    private var cachedBaseFont: NSFont?
    private var cachedBaseColor: NSColor?
    private var cachedDefaultAttributes: [NSAttributedString.Key: Any]?

    mutating func attributedString(from markup: Markdown.Markup) -> NSAttributedString {
        let resolvedBaseFont = useMonospaced ?
            NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular) :
            NSFont.systemFont(ofSize: fontSize, weight: .regular).rounded()
        let baseColor = NSColor(forceTextColor ?? Color.primary)
        cachedBaseFont = resolvedBaseFont
        cachedBaseColor = baseColor
        cachedDefaultAttributes = [
            .font: resolvedBaseFont,
            .foregroundColor: baseColor
        ]
        let result = visit(markup).mutableCopy() as! NSMutableAttributedString
        if suppressBareLinksTouchingEndBoundary {
            removeBareLinksTouchingEndBoundary(from: result)
        }
        guard useMonospaced else {
            return result
        }

        let baseFont = NSFont.monospacedSystemFont(ofSize: max(fontSize, 10), weight: .regular)
        return makeMonospaced(result, baseFont: baseFont)
    }

    mutating func visit(_ markup: any Markdown.Markup) -> NSAttributedString {
        markup.accept(&self)
    }

    mutating func defaultVisit(_ markup: any Markdown.Markup) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for child in markup.children {
            result.append(visit(child))
        }
        return result
    }

    private func removeBareLinksTouchingEndBoundary(from result: NSMutableAttributedString) {
        guard result.length > 0 else { return }

        var range = NSRange(location: 0, length: 0)
        guard result.attribute(.repoPromptBareURLLink, at: result.length - 1, effectiveRange: &range) != nil else {
            return
        }

        let normalTextColor = NSColor(forceTextColor ?? Color.primary)
        result.removeAttribute(.link, range: range)
        result.removeAttribute(.underlineStyle, range: range)
        result.removeAttribute(.repoPromptBareURLLink, range: range)
        result.addAttribute(.foregroundColor, value: normalTextColor, range: range)
    }

    private func attributes(
        font: NSFont? = nil,
        paragraphStyle: NSParagraphStyle? = nil,
        additional: [NSAttributedString.Key: Any] = [:]
    ) -> [NSAttributedString.Key: Any] {
        if font == nil, paragraphStyle == nil, additional.isEmpty, let cachedDefaultAttributes {
            return cachedDefaultAttributes
        }
        var attrs: [NSAttributedString.Key: Any] = additional
        if let font {
            attrs[.font] = font
        } else if let cachedBaseFont {
            attrs[.font] = cachedBaseFont
        } else {
            attrs[.font] = useMonospaced ?
                NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular) :
                NSFont.systemFont(ofSize: fontSize, weight: .regular).rounded()
        }

        if let cachedBaseColor {
            attrs[.foregroundColor] = cachedBaseColor
        } else {
            let resolvedForceTextColor = forceTextColor ?? Color.primary
            attrs[.foregroundColor] = NSColor(resolvedForceTextColor)
        }

        if let paragraphStyle {
            attrs[.paragraphStyle] = paragraphStyle
        }
        return attrs
    }

    // MARK: - Code Block ----------------------------------------------------

    // MARK: - List Items ----------------------------------------------------

    // MARK: - List Item ------------------------------------------------------

    // MARK: - Ordered List ---------------------------------------------------

    // MARK: - Unordered List -------------------------------------------------

    // MARK: - Tables

    mutating func visitTableCell(_ tableCell: Markdown.Table.Cell) -> NSAttributedString {
        // Build cell content independently so inline markdown remains rich inside
        // the NSTextTable-backed table renderer.
        let originalUseMonospaced = useMonospaced
        useMonospaced = false
        let firstPass = trimmedTableCell(defaultVisit(tableCell))
        useMonospaced = originalUseMonospaced

        if hasRichTableCellAttributes(firstPass) {
            return firstPass
        }

        let cellFont = NSFont.systemFont(ofSize: fontSize, weight: .regular).rounded()
        return NSAttributedString(
            string: firstPass.string,
            attributes: attributes(font: cellFont)
        )
    }

    private func trimmedTableCell(_ attributed: NSAttributedString) -> NSAttributedString {
        let text = attributed.string as NSString
        var start = 0
        var end = text.length
        while start < end,
              let scalar = UnicodeScalar(text.character(at: start)),
              CharacterSet.whitespacesAndNewlines.contains(scalar)
        {
            start += 1
        }
        while end > start,
              let scalar = UnicodeScalar(text.character(at: end - 1)),
              CharacterSet.whitespacesAndNewlines.contains(scalar)
        {
            end -= 1
        }
        guard start > 0 || end < text.length else { return attributed }
        guard end > start else { return NSAttributedString() }
        return attributed.attributedSubstring(from: NSRange(location: start, length: end - start))
    }

    private func hasRichTableCellAttributes(_ attributed: NSAttributedString) -> Bool {
        var isRich = false
        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: fullRange) { attributes, _, stop in
            if attributes.keys.contains(where: { key in
                key != .font && key != .foregroundColor && key != .paragraphStyle
            }) {
                isRich = true
                stop.pointee = true
                return
            }
            if let font = attributes[.font] as? NSFont {
                let traits = font.fontDescriptor.symbolicTraits
                if traits.contains(.bold) || traits.contains(.italic) || font.fontName.lowercased().contains("mono") {
                    isRich = true
                    stop.pointee = true
                }
            }
        }
        return isRich
    }

    // MARK: - Doxygen and other specific types (default behavior)

    // MARK: - Table Helper (NEW) - attributedCells

    private mutating func attributedCells(in row: Markdown.Table.Row) -> [NSAttributedString] {
        row.children
            .compactMap { $0 as? Markdown.Table.Cell }
            .map { visitTableCell($0) }
    }

    // MARK: - Table Helper (NEW) - attributedCells for header  🆕

    private mutating func attributedCells(in head: Markdown.Table.Head) -> [NSAttributedString] {
        head.children
            .compactMap { $0 as? Markdown.Table.Cell }
            .map { visitTableCell($0) }
    }
}

// MARK: - Markdown Structure Extensions

extension Markdown.Markup {
    var hasPredecessor: Bool {
        indexInParent >= 1
    }

    var hasSuccessor: Bool {
        guard let parent else { return false }
        return indexInParent < parent.childCount - 1
    }

    /// More robust successor check, especially for block elements needing double newlines.
    var hasSuccessorConsideringBlockElements: Bool {
        guard let parent else { return false }
        if indexInParent < parent.childCount - 1 {
            // Check if the current element is a block element that typically has space after it
            // This is a heuristic; specific Markdown elements might have their own rules.
            return true
        }
        return false
    }
}

extension Markdown.OrderedList {
    /// True if this list is nested within another list.
    var isContainedInList: Bool {
        (parent as? Markdown.ListItemContainer) != nil
    }
}

extension Markdown.ListItemContainer {
    var listDepth: Int {
        var depth = 0
        var current: Markdown.Markup? = parent
        while let c = current {
            if c is Markdown.ListItemContainer {
                depth += 1
            }
            current = c.parent
        }
        return depth
    }
}

extension Markdown.BlockQuote {
    var quoteDepth: Int {
        var depth = 0
        var current: Markdown.Markup? = parent
        while let c = current {
            if c is Markdown.BlockQuote {
                depth += 1
            }
            current = c.parent
        }
        return depth
    }
}

/// Helper for ordered list markers
struct OrderedListMarkerGenerator {
    private var current: Int
    init(start: Int) {
        current = start
    }

    mutating func next() -> String {
        let marker = "\(current)."
        current += 1
        return marker
    }
}

// MARK: - Utilities for Table Rendering (Largely Preserved)

extension NSAttributedString.Key {
    /// Marks the range that represents one full Markdown code-block –
    /// the value stored under this key is the raw source string so a
    /// button can copy it to the pasteboard.
    static let codeBlockSource = NSAttributedString.Key("codeBlockSource")

    /// Indicates the nesting depth of a list item
    static let listDepth = NSAttributedString.Key("listDepth")
    /// Indicates the nesting depth of a block quote
    static let quoteDepth = NSAttributedString.Key("quoteDepth")
    /// Marks a range as inline code so the text view can draw a rounded background.
    static let inlineCode = NSAttributedString.Key("inlineCode")
}

private func makeMonospaced(_ src: NSAttributedString, baseFont mono: NSFont) -> NSAttributedString {
    let out = src.mutableCopy() as! NSMutableAttributedString
    let full = NSRange(location: 0, length: out.length)

    out.enumerateAttribute(.font, in: full) { value, range, _ in
        let original = (value as? NSFont) ?? mono
        let traits = original.fontDescriptor.symbolicTraits
        let weight: NSFont.Weight = traits.contains(.bold) ? .bold : .regular

        var monoSizedFont = NSFont.monospacedSystemFont(ofSize: mono.pointSize, weight: weight)

        if traits.contains(.italic) {
            monoSizedFont = NSFontManager.shared.convert(monoSizedFont, toHaveTrait: .italicFontMask)
        }
        out.addAttribute(.font, value: monoSizedFont, range: range)
        // Preserve original foreground color if different from default
        if let originalColor = src.attribute(.foregroundColor, at: range.location, effectiveRange: nil) {
            out.addAttribute(.foregroundColor, value: originalColor, range: range)
        }
    }
    return out
}

// MARK: - NSFont Extension for Rounded Design

extension NSFont {
    /// Returns a version of this font with rounded design
    func rounded() -> NSFont {
        let descriptor = fontDescriptor.withDesign(.rounded) ?? fontDescriptor
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}
