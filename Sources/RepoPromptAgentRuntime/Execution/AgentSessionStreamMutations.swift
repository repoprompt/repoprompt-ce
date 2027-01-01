import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Pure, nonisolated formatting helpers for transient Claude reasoning status previews.
package enum AgentClaudeReasoningPreviewFormatter {
    package static let previewCharacterLimit = 128

    package static func debugSnippet(_ text: String, limit: Int = 160) -> String {
        text
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(limit)
            .description
    }

    package static func preview(
        from rawBuffer: String,
        normalize: (String) -> String = { $0 }
    ) -> String? {
        let trimmed = rawBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = normalize(trimmed)
        let candidateLine = normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last(where: { !$0.isEmpty })
            ?? normalized
        let collapsed = candidateLine
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let cleaned = stripPreviewDecoration(collapsed)
        guard !cleaned.isEmpty else { return nil }
        return tailTruncatedOneLine(cleaned, limit: previewCharacterLimit)
    }

    package static func displayableStatusText(_ raw: String?) -> String? {
        var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return nil }
        if let range = text.range(of: "Permission mode:", options: [.caseInsensitive]) {
            text = String(text[..<range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            while text.hasSuffix("—") || text.hasSuffix("-") {
                text.removeLast()
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard !text.isEmpty else { return nil }
        return text
    }

    private static func stripPreviewDecoration(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("#") {
            value.removeFirst()
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for marker in ["- ", "* ", "• "] where value.hasPrefix(marker) {
            value.removeFirst(marker.count)
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if value.hasPrefix("**"), value.hasSuffix("**"), value.count > 4 {
            value.removeFirst(2)
            value.removeLast(2)
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    private static func tailTruncatedOneLine(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let suffixLimit = max(1, limit - 1)
        var suffix = String(text.suffix(suffixLimit))
        if let firstWhitespace = suffix.firstIndex(where: { $0.isWhitespace }),
           firstWhitespace != suffix.startIndex
        {
            suffix = String(suffix[suffix.index(after: firstWhitespace)...])
        }
        if suffix.count > suffixLimit {
            suffix = String(suffix.suffix(suffixLimit))
        }
        return "…" + suffix
    }
}

package extension AgentTabSession {
    @discardableResult
    func setTransportRunningStatus(
        _ text: String?,
        allowOverrideReasoning: Bool = false
    ) -> Bool {
        if runningStatusSource == .reasoning, !allowOverrideReasoning {
            return false
        }
        if allowOverrideReasoning {
            clearClaudeReasoningStatus(clearDisplayedStatus: true)
        }
        return setRunningStatus(text, source: .transport)
    }

    func resumableStreamingAssistantIndexAcrossTrailingUserInterjections() -> Int? {
        for index in items.indices.reversed() {
            let item = items[index]
            if item.kind == .assistant, item.isStreaming {
                return index
            }
            guard item.kind == .user else {
                return nil
            }
        }
        return nil
    }

    @discardableResult
    func applyAssistantDelta(_ delta: String) -> Bool {
        if let streamingAssistantIndex = resumableStreamingAssistantIndexAcrossTrailingUserInterjections() {
            return appendAssistantText(delta, at: streamingAssistantIndex)
        }

        guard AgentDisplayableText.hasDisplayableBody(delta) else {
            return false
        }
        var assistantItem = AgentChatItem.assistant(delta, sequenceIndex: nextSequenceIndex)
        assistantItem.isStreaming = true
        appendItem(assistantItem)
        return true
    }

    /// Replaces the current turn's trailing assistant bubble (walking past interleaved system
    /// rows or trailing user interjections) or appends a fresh final assistant row.
    @discardableResult
    func applyFinalAssistantContent(_ content: String, outputStart: Int) -> Bool {
        guard AgentDisplayableText.hasDisplayableBody(content) else { return false }
        let tailAssistantIndex: Int? = {
            if let streamingAssistantIndex = resumableStreamingAssistantIndexAcrossTrailingUserInterjections(),
               items[streamingAssistantIndex].sequenceIndex >= outputStart
            {
                return streamingAssistantIndex
            }
            for index in items.indices.reversed() {
                switch items[index].kind {
                case .assistant:
                    return items[index].sequenceIndex >= outputStart ? index : nil
                case .system:
                    continue
                default:
                    return nil
                }
            }
            return nil
        }()

        if let index = tailAssistantIndex {
            var updated = items[index]
            updated.text = content
            updated.isStreaming = false
            replaceItem(at: index, with: updated)
        } else {
            let assistantItem = AgentChatItem.assistant(content, sequenceIndex: nextSequenceIndex)
            appendItem(assistantItem)
        }
        return true
    }

    func toolResultIndex(name: String, invocationID: UUID?, outputStart: Int) -> Int? {
        guard let invocationID else {
            // Some providers omit the result ID even when the call had one.
            return activeTurnToolItemIndices { item in
                item.sequenceIndex >= outputStart && item.kind == .toolCall && item.toolName == name
            }.lastIndex
        }
        if let exact = indexedToolItemIndices(invocationID: invocationID).last(where: {
            items[$0].sequenceIndex >= outputStart
        }) {
            return exact
        }
        // An ID arriving for the first time can complete a call that had no ID,
        // never a sibling with its own ID or a row from the prior attempt.
        let normalizedName = Self.normalizedToolCorrelationName(name)
        return indexedNilInvocationToolItemIndices(normalizedToolName: normalizedName).last { index in
            let item = items[index]
            return item.sequenceIndex >= outputStart && item.kind == .toolCall && item.toolName == name
        }
    }

    func applyToolResultPayload(
        name: String,
        invocationID: UUID?,
        argsJSON: String?,
        outputJSON: String,
        isError: Bool?,
        outputStart: Int
    ) {
        if let index = toolResultIndex(name: name, invocationID: invocationID, outputStart: outputStart) {
            var updated = items[index]
            updated.kind = .toolResult
            updated.toolInvocationID = invocationID ?? updated.toolInvocationID
            updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
            if let payload = AgentToolResultPayloadRetention.resolvedPayload(
                existing: updated.toolResultJSON,
                incoming: outputJSON,
                incomingIsError: isError
            ) {
                updated.toolResultJSON = payload
                updated.toolIsError = isError
                updated.text = payload
            }
            replaceItem(at: index, with: updated)
        } else {
            let toolResultItem = AgentChatItem.toolResult(
                name: name,
                invocationID: invocationID,
                argsJSON: argsJSON,
                resultJSON: outputJSON,
                isError: isError,
                sequenceIndex: nextSequenceIndex
            )
            appendItem(toolResultItem)
        }
    }

    /// If one refresh already lost a race, let its retry publish before the timer
    /// edits the source again. New bytes still collect in the same buffer. Explicit
    /// boundaries (tool starts, saves, completion) drain it immediately and retire the timer.
    func deliverTimedAssistantDelta(generation: UInt64, _ deliver: () -> Void) async {
        guard assistantDeltaTaskGeneration == generation else { return }
        if uiState.isRetryingLiveTranscriptRefresh, let retry = derivedTranscriptRefreshTask {
            await retry.value
            guard assistantDeltaTaskGeneration == generation else { return }
        }
        deliver()
    }

    func clearPendingAssistantDelta() {
        pendingAssistantDelta = ""
        assistantDeltaTaskGeneration &+= 1
        assistantDeltaFlushTask?.cancel()
        assistantDeltaFlushTask = nil
    }

    @discardableResult
    func endActiveAssistantSegment() -> Bool {
        guard items.contains(where: { $0.kind == .assistant && $0.isStreaming }) else { return false }
        return mutateItemsBatch(touchActivity: false) { items in
            for index in items.indices where items[index].kind == .assistant && items[index].isStreaming {
                items[index].isStreaming = false
            }
        }
    }

    func applyReasoningDelta(_ delta: String, groupID: String?) {
        if let groupID, let localID = reasoningItemIDsByGroupID[groupID],
           let index = items.firstIndex(where: { $0.id == localID })
        {
            mutateItem(at: index) { item in
                item.text += delta
            }
            activeReasoningItemID = localID
        } else if let activeID = activeReasoningItemID,
                  groupID == nil,
                  let index = items.firstIndex(where: { $0.id == activeID })
        {
            mutateItem(at: index) { item in
                item.text += delta
            }
        } else {
            var thinkingItem = AgentChatItem.thinking(delta, sequenceIndex: nextSequenceIndex)
            thinkingItem.isStreaming = true
            appendItem(thinkingItem)
            activeReasoningItemID = thinkingItem.id
            if let groupID {
                reasoningItemIDsByGroupID[groupID] = thinkingItem.id
            }
        }
    }

    func endActiveReasoningSegment() {
        let activeIDs = Set(reasoningItemIDsByGroupID.values)
        let allIDs = activeReasoningItemID.map { activeIDs.union([$0]) } ?? activeIDs
        guard !allIDs.isEmpty else { return }
        mutateItemsBatch(touchActivity: false) { items in
            for itemID in allIDs {
                if let index = items.firstIndex(where: { $0.id == itemID }),
                   items[index].kind == .thinking,
                   items[index].isStreaming
                {
                    items[index].isStreaming = false
                }
            }
        }
        activeReasoningItemID = nil
        reasoningItemIDsByGroupID.removeAll()
    }

    func finalizeStreamingItems() {
        guard items.contains(where: \.isStreaming) else { return }
        mutateItemsBatch(touchActivity: false) { items in
            for index in items.indices where items[index].isStreaming {
                items[index].isStreaming = false
            }
        }
    }

    @discardableResult
    func finalizePendingToolCalls(
        terminalState: AgentSessionRunState,
        includeExplicitRepoPromptToolCalls: Bool = false,
        maxSequenceIndexExclusive: Int? = nil,
        presentation: AgentSessionPresentationRuntime
    ) -> Int {
        var finalizedCount = 0
        mutateItemsBatch(touchActivity: false) { items in
            finalizedCount = Self.finalizePendingToolCallsInItems(
                &items,
                terminalState: terminalState,
                includeExplicitRepoPromptToolCalls: includeExplicitRepoPromptToolCalls,
                maxSequenceIndexExclusive: maxSequenceIndexExclusive
            )
        }
        if finalizedCount > 0 {
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(
                for: self,
                reason: .manualRefresh,
                buildDisplayProjection: presentation.hasTranscriptDisplayReaders(for: self)
            )
            presentation.derivedTranscriptChanged(self)
        }
        return finalizedCount
    }

    func flushPendingAssistantDelta(
        in scope: AgentSessionRuntimeStore.Scope?,
        presentation: AgentSessionPresentationRuntime
    ) {
        guard !pendingAssistantDelta.isEmpty else { return }
        if let owner = uiState.assistantDeltaMembership,
           scope?.canSealAssistantDelta(owner, for: self) != true { return }
        // Submit and steer can flush the first Codex delta before the adapter timer fires.
        // Keep its item binding so completion still finds this row after an interjection.
        let applied: Bool
        // Native Codex can stream without an item scope. A row rebuild can
        // invalidate the normalization cache while its text is still pending.
        if uiState.assistantDeltaMembership == nil,
           pendingCodexAssistantScope != nil || uiState.hasPendingCodexText
        {
            applied = flushPendingCodexAssistantDeltaState()
        } else {
            let delta = pendingAssistantDelta
            clearPendingAssistantDelta()
            applied = applyAssistantDelta(delta)
        }
        if applied {
            assistantDeltaFlushGeneration &+= 1
            presentation.assistantDeltaApplied(
                self,
                sourceItemsRevision: sourceItemsRevision,
                flushGeneration: assistantDeltaFlushGeneration
            )
        }
    }

    @discardableResult
    nonisolated static func finalizePendingToolCallsInItems(
        _ items: inout [AgentChatItem],
        terminalState: AgentSessionRunState,
        includeExplicitRepoPromptToolCalls: Bool = false,
        maxSequenceIndexExclusive: Int?
    ) -> Int {
        AgentTranscriptIO.finalizePendingToolCalls(
            in: &items,
            terminalState: terminalState,
            includeExplicitRepoPromptToolCalls: includeExplicitRepoPromptToolCalls,
            maxSequenceIndexExclusive: maxSequenceIndexExclusive,
            nonToolBoundary: AgentSessionTranscriptRefreshRuntime.pendingToolFinalizationNonToolBoundary
        )
    }
}

package extension AgentSessionRuntimeStore.Scope {
    func enqueueAssistantDelta(
        _ delta: String,
        for session: AgentTabSession,
        delay: @autoclosure () -> @Sendable () async throws -> Void
    ) {
        guard !delta.isEmpty, let owner = membership(of: session) else { return }
        if let previous = session.uiState.assistantDeltaMembership, previous != owner.identity {
            session.clearPendingAssistantDelta()
        }
        session.pendingAssistantDelta += delta
        guard session.assistantDeltaFlushTask == nil else { return }
        session.uiState.assistantDeltaMembership = owner.identity
        session.assistantDeltaTaskGeneration &+= 1
        let generation = session.assistantDeltaTaskGeneration
        let waitForFlush = delay()
        // Presentation lookup can synchronously flush the batch or install a successor.
        guard session.assistantDeltaTaskGeneration == generation else { return }
        // Retain this exact scope through delivery even if the last presenter goes away.
        session.assistantDeltaFlushTask = Task { [self, session] in
            do {
                try await waitForFlush()
            } catch {
                guard session.assistantDeltaTaskGeneration == generation else { return }
                session.clearPendingAssistantDelta()
                return
            }
            await session.deliverTimedAssistantDelta(generation: generation) {
                guard !Task.isCancelled, owner.isCurrent else {
                    session.clearPendingAssistantDelta()
                    return
                }
                session.flushPendingAssistantDelta(in: self, presentation: presentation)
            }
        }
    }
}
