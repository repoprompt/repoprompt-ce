import Foundation
import RepoPromptCodexProvider

/// Pure, nonisolated text and key reduction helpers for Codex streaming assistant
/// and reasoning payloads. Safe to call off the main actor.
package enum CodexStreamTextReducer {
    package static func reasoningAggregationKey(
        for payload: CodexNativeSessionController.ReasoningDeltaPayload
    ) -> String? {
        let trimmedItemID = payload.itemID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let itemID = trimmedItemID, !itemID.isEmpty, let index = payload.index {
            return "reasoning:\(itemID):\(index)"
        }
        if let itemID = trimmedItemID, !itemID.isEmpty {
            return itemID
        }
        if let groupID = payload.groupID?.trimmingCharacters(in: .whitespacesAndNewlines), !groupID.isEmpty {
            return normalizedReasoningGroupID(groupID) ?? groupID
        }
        if let index = payload.index {
            return "reasoning-\(index)"
        }
        return nil
    }

    package static func normalizedReasoningGroupID(_ groupID: String) -> String? {
        for prefix in ["summary:", "text:"] where groupID.hasPrefix(prefix) {
            let suffix = groupID.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !suffix.isEmpty else { return nil }
            return "reasoning:\(suffix)"
        }
        return nil
    }

    package static func latestReasoningSummaryTitle(
        from markdown: String,
        normalize: (String) -> String = { $0 },
        maxTitleLength: Int = 80
    ) -> String? {
        let normalized = normalize(markdown)
        var latestTitle: String?
        for line in normalized.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("**"), trimmed.hasSuffix("**"), trimmed.count > 4 else {
                continue
            }
            let title = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.count <= maxTitleLength else {
                continue
            }
            latestTitle = title
        }
        return latestTitle
    }

    package static func hasPendingReasoningTitle(_ markdown: String) -> Bool {
        guard let firstLine = markdown
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty })
        else {
            return false
        }
        return firstLine.hasPrefix("**") && !firstLine.hasSuffix("**")
    }

    package static func parseReasoningSummary(
        from markdown: String,
        maxTitleLength: Int = 80
    ) -> (title: String, bodyMarkdown: String?)? {
        let normalized = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let lines = normalized.components(separatedBy: .newlines)
        guard let firstIndex = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }
        let firstLine = lines[firstIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        guard firstLine.hasPrefix("**"), firstLine.hasSuffix("**"), firstLine.count > 4 else { return nil }
        let rawTitle = String(firstLine.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTitle.isEmpty, rawTitle.count <= maxTitleLength else { return nil }
        let remainingLines = Array(lines[(firstIndex + 1)...])
        let body = remainingLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (rawTitle, body.isEmpty ? nil : body)
    }

    package static func shouldUseReasoningSummaryAsStatus(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60 else { return false }
        guard let firstWord = trimmed.split(whereSeparator: \.isWhitespace).first else { return false }
        let normalizedFirstWord = firstWord
            .trimmingCharacters(in: CharacterSet(charactersIn: ":.,!?()[]{}\"'“”‘’"))
            .lowercased()
        return normalizedFirstWord.hasSuffix("ing")
    }

    package static func renderedReasoningMarkdown(
        for segment: AgentCodexReasoningSegmentState
    ) -> String? {
        let summary = segment.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = segment.bodyMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty,
           let parsed = parseReasoningSummary(from: summary),
           parsed.bodyMarkdown == nil,
           body.isEmpty
        {
            return nil
        }
        if !summary.isEmpty, hasPendingReasoningTitle(summary), body.isEmpty {
            return nil
        }
        let parts = [summary, body].filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n\n")
    }

    package static func reconciledAssistantText(existing: String, completed: String) -> String {
        let existingUTF8 = existing.utf8
        let completedUTF8 = completed.utf8
        guard !completedUTF8.elementsEqual(existingUTF8) else { return existing }
        if completedUTF8.starts(with: existingUTF8) {
            return existing + String(decoding: completedUTF8.dropFirst(existingUTF8.count), as: UTF8.self)
        }
        return completed
    }
}

package struct CodexReasoningDeltaApplicationResult: Equatable {
    package let didUpdateTranscript: Bool
    package let statusTitle: String?
    package let clearedPreviousStatusTitle: String?
}

package struct CodexReasoningCompletionResult: Equatable {
    package let didChange: Bool
    package let latestStatusTitle: String?
}

package extension AgentTabSession {
    func codexAssistantRowIndex(scope: CodexItemScope?) -> Int? {
        let last = items.indices.last
        if let scope, let rowID = codexAssistantRowIDByScope[scope] {
            if let last, items[last].id == rowID { return last }
            if let index = items.firstIndex(where: { $0.id == rowID }) { return index }
        }
        guard let last, items[last].kind == .assistant, items[last].isStreaming else { return nil }
        return last
    }

    func applyCodexAssistantDelta(_ delta: String, scope: CodexItemScope?) {
        let previousID = scope.flatMap { codexAssistantRowIDByScope[$0] }
        let rowID: UUID
        if let targetIndex = codexAssistantRowIndex(scope: scope) {
            rowID = items[targetIndex].id
            flushCodexAssistantText(delta, at: targetIndex)
        } else {
            guard AgentDisplayableText.hasDisplayableBody(delta) else { return }
            var assistantItem = AgentChatItem.assistant(delta, sequenceIndex: nextSequenceIndex)
            assistantItem.isStreaming = true
            rowID = assistantItem.id
            appendItem(assistantItem)
        }
        // A synchronous transcript refresh can trim the prefix or reassign this scope.
        guard let scope, codexAssistantRowIDByScope[scope] == previousID else { return }
        codexAssistantRowIDByScope[scope] = liveItemIDs.contains(rowID) ? rowID : nil
    }

    func clearPendingCodexAssistantDeltaState() {
        pendingAssistantDelta = ""
        assistantDeltaTaskGeneration &+= 1
        assistantDeltaFlushTask?.cancel()
        assistantDeltaFlushTask = nil
    }

    @discardableResult
    func flushPendingCodexAssistantDeltaState() -> Bool {
        guard !pendingAssistantDelta.isEmpty else { return false }
        let delta = pendingAssistantDelta
        let scope = pendingCodexAssistantScope
        clearPendingCodexAssistantDeltaState()
        applyCodexAssistantDelta(delta, scope: scope)
        return true
    }

    @discardableResult
    func endActiveCodexAssistantSegmentState() -> Bool {
        guard items.contains(where: { $0.kind == .assistant && $0.isStreaming }) else { return false }
        return mutateItemsBatch(touchActivity: false) { items in
            for index in items.indices where items[index].kind == .assistant && items[index].isStreaming {
                items[index].isStreaming = false
            }
        }
    }

    @discardableResult
    func reconcileCodexAssistantCompletion(
        _ payload: CodexNativeSessionController.AssistantCompletionPayload
    ) -> Bool {
        if let rowID = codexAssistantRowIDByScope[payload.scope],
           let index = items.firstIndex(where: { $0.id == rowID })
        {
            if !AgentDisplayableText.hasDisplayableBody(payload.text) {
                _ = removeItem(at: index)
                codexAssistantRowIDByScope.removeValue(forKey: payload.scope)
                return true
            }
            let existingText = items[index].text
            let reconciledText = CodexStreamTextReducer.reconciledAssistantText(
                existing: existingText,
                completed: payload.text
            )
            guard reconciledText != existingText || items[index].isStreaming else { return false }
            mutateItem(at: index) { item in
                item.text = reconciledText
                item.isStreaming = false
            }
            return true
        }
        guard AgentDisplayableText.hasDisplayableBody(payload.text) else { return false }
        var assistantItem = AgentChatItem.assistant(
            payload.text,
            sequenceIndex: nextSequenceIndex
        )
        assistantItem.isStreaming = false
        appendItem(assistantItem)
        codexAssistantRowIDByScope[payload.scope] = assistantItem.id
        return true
    }

    func insertTranscriptItemPreservingSequence(_ item: AgentChatItem, at index: Int) {
        var insertedItem = item
        mutateItemsBatch { items in
            let insertionIndex = min(max(index, 0), items.count)
            guard insertionIndex < items.count else {
                insertedItem.sequenceIndex = nextSequenceIndex
                items.append(insertedItem)
                return
            }
            let insertionSequence = items[insertionIndex].sequenceIndex
            for shiftedIndex in insertionIndex ..< items.count {
                items[shiftedIndex].sequenceIndex += 1
            }
            insertedItem.sequenceIndex = insertionSequence
            items.insert(insertedItem, at: insertionIndex)
        }
    }

    @discardableResult
    func upsertCodexReasoningTranscript(for key: String) -> Bool {
        guard var segment = codexReasoningSegmentsByKey[key] else { return false }
        guard let markdown = CodexStreamTextReducer.renderedReasoningMarkdown(for: segment) else {
            codexReasoningSegmentsByKey[key] = segment
            return false
        }
        if let transcriptItemID = segment.transcriptItemID,
           let index = items.firstIndex(where: { $0.id == transcriptItemID })
        {
            guard items[index].text != markdown || !items[index].isStreaming else {
                return false
            }
            mutateItem(at: index) { item in
                item.text = markdown
                item.isStreaming = true
            }
            codexReasoningSegmentsByKey[key] = segment
            return true
        }
        var thinkingItem = AgentChatItem.thinking(markdown, sequenceIndex: nextSequenceIndex)
        thinkingItem.isStreaming = true
        appendItem(thinkingItem)
        segment.transcriptItemID = thinkingItem.id
        codexReasoningSegmentsByKey[key] = segment
        return true
    }

    func applyCodexReasoningDelta(
        _ payload: CodexNativeSessionController.ReasoningDeltaPayload,
        normalize: (String) -> String = { $0 }
    ) -> CodexReasoningDeltaApplicationResult {
        guard !payload.text.isEmpty else {
            return CodexReasoningDeltaApplicationResult(
                didUpdateTranscript: false,
                statusTitle: nil,
                clearedPreviousStatusTitle: nil
            )
        }
        let key = CodexStreamTextReducer.reasoningAggregationKey(for: payload) ?? UUID().uuidString
        var segment = codexReasoningSegmentsByKey[key] ?? .init()
        let previousStatusTitle = segment.statusTitle
        switch payload.kind {
        case .summary:
            segment.summaryMarkdown += payload.text
            segment.summaryMarkdown = normalize(segment.summaryMarkdown)
        case .text:
            segment.bodyMarkdown += payload.text
        }
        if let title = CodexStreamTextReducer.latestReasoningSummaryTitle(from: segment.summaryMarkdown, normalize: normalize),
           CodexStreamTextReducer.shouldUseReasoningSummaryAsStatus(title)
        {
            segment.statusTitle = title
        } else {
            segment.statusTitle = nil
        }
        codexReasoningSegmentsByKey[key] = segment
        let didUpdateTranscript = upsertCodexReasoningTranscript(for: key)
        return CodexReasoningDeltaApplicationResult(
            didUpdateTranscript: didUpdateTranscript,
            statusTitle: segment.statusTitle,
            clearedPreviousStatusTitle: segment.statusTitle == nil ? previousStatusTitle : nil
        )
    }

    func reconcileCodexReasoningCompletion(
        _ payload: CodexNativeSessionController.ReasoningCompletionPayload,
        normalize: (String) -> String = { $0 }
    ) -> CodexReasoningCompletionResult {
        let itemID = payload.scope.itemID
        let keyPrefix = "reasoning:\(itemID):"
        let count = max(payload.summary.count, payload.content.count)
        let authoritativeKeys = Set((0 ..< count).map { "\(keyPrefix)\($0)" })
        let existingKeys = codexReasoningSegmentsByKey.keys.filter {
            $0 == itemID || $0 == "reasoning:\(itemID)" || $0.hasPrefix(keyPrefix)
        }
        var didChange = false
        for key in existingKeys where !authoritativeKeys.contains(key) {
            if let rowID = codexReasoningSegmentsByKey[key]?.transcriptItemID,
               let index = items.firstIndex(where: { $0.id == rowID })
            {
                _ = removeItem(at: index)
                didChange = true
            }
            codexReasoningSegmentsByKey.removeValue(forKey: key)
        }

        var latestStatusTitle: String?
        for index in 0 ..< count {
            let key = "\(keyPrefix)\(index)"
            let summary = index < payload.summary.count
                ? normalize(payload.summary[index])
                : ""
            let content = index < payload.content.count ? payload.content[index] : ""
            var segment = codexReasoningSegmentsByKey[key] ?? .init()
            let previousRowID = segment.transcriptItemID
            segment.summaryMarkdown = summary
            segment.bodyMarkdown = content
            if let title = CodexStreamTextReducer.latestReasoningSummaryTitle(from: summary, normalize: normalize),
               CodexStreamTextReducer.shouldUseReasoningSummaryAsStatus(title)
            {
                segment.statusTitle = title
                latestStatusTitle = title
            } else {
                segment.statusTitle = nil
            }
            codexReasoningSegmentsByKey[key] = segment

            guard let markdown = CodexStreamTextReducer.renderedReasoningMarkdown(for: segment) else {
                if let previousRowID,
                   let rowIndex = items.firstIndex(where: { $0.id == previousRowID })
                {
                    _ = removeItem(at: rowIndex)
                    segment.transcriptItemID = nil
                    codexReasoningSegmentsByKey[key] = segment
                    didChange = true
                }
                continue
            }
            if let previousRowID,
               let rowIndex = items.firstIndex(where: { $0.id == previousRowID })
            {
                if items[rowIndex].text != markdown || items[rowIndex].isStreaming {
                    mutateItem(at: rowIndex) { item in
                        item.text = markdown
                        item.isStreaming = false
                    }
                    didChange = true
                }
            } else {
                var thinkingItem = AgentChatItem.thinking(
                    markdown,
                    sequenceIndex: nextSequenceIndex
                )
                thinkingItem.isStreaming = false
                let higherRowIndex = ((index + 1) ..< count).compactMap { higherIndex -> Int? in
                    let higherKey = "\(keyPrefix)\(higherIndex)"
                    guard let rowID = codexReasoningSegmentsByKey[higherKey]?.transcriptItemID else {
                        return nil
                    }
                    return items.firstIndex(where: { $0.id == rowID })
                }.min()
                let lowerRowIndex = (0 ..< index).reversed().compactMap { lowerIndex -> Int? in
                    let lowerKey = "\(keyPrefix)\(lowerIndex)"
                    guard let rowID = codexReasoningSegmentsByKey[lowerKey]?.transcriptItemID else {
                        return nil
                    }
                    return items.firstIndex(where: { $0.id == rowID })
                }.first
                if let insertionIndex = higherRowIndex ?? lowerRowIndex.map({ $0 + 1 }) {
                    insertTranscriptItemPreservingSequence(thinkingItem, at: insertionIndex)
                } else {
                    appendItem(thinkingItem)
                }
                segment.transcriptItemID = thinkingItem.id
                codexReasoningSegmentsByKey[key] = segment
                didChange = true
            }
        }

        return CodexReasoningCompletionResult(
            didChange: didChange,
            latestStatusTitle: latestStatusTitle
        )
    }

    func resetCodexStreamingTransientState() {
        activeReasoningItemID = nil
        reasoningItemIDsByGroupID.removeAll()
        codexReasoningSegmentsByKey.removeAll()
        pendingCodexAssistantScope = nil
        codexAssistantRowIDByScope.removeAll()
    }
}
