//
//  CollapsibleUserMessage.swift
//  RepoPrompt
//
//  Shared component for user message bubbles that can collapse/expand.
//  Used by both Chat (Bubbles.swift) and Agent Mode (AgentMessageBubble.swift).
//

import AppKit
import SwiftUI

// MARK: - Content Width Observation

// MARK: - Collapsible User Message

package struct CollapsibleUserMessagePreview {
    package let text: String
    package let needsCollapse: Bool

    package init(text: String, characterLimit: Int) {
        precondition(characterLimit >= 0, "characterLimit must be nonnegative")

        guard let previewEnd = text.index(
            text.startIndex,
            offsetBy: characterLimit,
            limitedBy: text.endIndex
        ), previewEnd != text.endIndex else {
            self.text = text
            needsCollapse = false
            return
        }

        self.text = String(text[..<previewEnd])
        needsCollapse = true
    }
}
