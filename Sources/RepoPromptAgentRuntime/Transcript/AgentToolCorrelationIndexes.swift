import Foundation
import RepoPromptDomainRuntime

package enum AgentToolCorrelationBoundary: Equatable {
    case start
    case after(itemID: UUID, sequenceIndex: Int)
}

package struct AgentToolCorrelationIndexes: Equatable {
    package var activeTurnBoundary: AgentToolCorrelationBoundary = .start
    package var activeTurnStartIndex: Int = 0
    package var itemIndicesByInvocationID: [UUID: Set<Int>] = [:]
    package var itemIndicesBySignature: [String: Set<Int>] = [:]
    package var pendingCallIndicesBySignature: [String: Set<Int>] = [:]
    package var nilInvocationItemIndicesByName: [String: Set<Int>] = [:]

    package init(
        activeTurnBoundary: AgentToolCorrelationBoundary = .start,
        activeTurnStartIndex: Int = 0,
        itemIndicesByInvocationID: [UUID: Set<Int>] = [:],
        itemIndicesBySignature: [String: Set<Int>] = [:],
        pendingCallIndicesBySignature: [String: Set<Int>] = [:],
        nilInvocationItemIndicesByName: [String: Set<Int>] = [:]
    ) {
        self.activeTurnBoundary = activeTurnBoundary
        self.activeTurnStartIndex = activeTurnStartIndex
        self.itemIndicesByInvocationID = itemIndicesByInvocationID
        self.itemIndicesBySignature = itemIndicesBySignature
        self.pendingCallIndicesBySignature = pendingCallIndicesBySignature
        self.nilInvocationItemIndicesByName = nilInvocationItemIndicesByName
    }

    package static func normalizedToolName(_ toolName: String?) -> String {
        let normalized = RepoPromptToolNameResolver.normalizedRepoPromptToolName(toolName ?? "")
        if !normalized.isEmpty {
            return normalized
        }
        return toolName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    package static func canonicalInvocationSignature(toolName: String?, argsJSON: String?) -> String {
        let normalizedToolName = normalizedToolName(toolName)
        let normalizedArgs: String = {
            guard let raw = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
                  let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  JSONSerialization.isValidJSONObject(object),
                  let canonicalData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let canonical = String(data: canonicalData, encoding: .utf8)
            else {
                return argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            return canonical
        }()
        return "\(normalizedToolName)|\(normalizedArgs)"
    }

    package static func isCorrelationItem(_ item: AgentChatItem) -> Bool {
        item.kind == .toolCall || item.kind == .toolResult
    }

    package static func make(
        for items: [AgentChatItem],
        activeTurnBoundaryOverride: AgentToolCorrelationBoundary? = nil
    ) -> Self {
        var indexes = Self()
        let boundary: AgentToolCorrelationBoundary = if let activeTurnBoundaryOverride {
            activeTurnBoundaryOverride
        } else if let lastUserIndex = items.lastIndex(where: { $0.kind == .user }) {
            .after(
                itemID: items[lastUserIndex].id,
                sequenceIndex: items[lastUserIndex].sequenceIndex
            )
        } else {
            .start
        }
        indexes.activeTurnBoundary = boundary
        indexes.activeTurnStartIndex = resolvedStartIndex(for: items, boundary: boundary)
        guard indexes.activeTurnStartIndex < items.endIndex else { return indexes }
        for index in indexes.activeTurnStartIndex ..< items.endIndex {
            indexes.add(items[index], at: index)
        }
        return indexes
    }

    package static func resolvedStartIndex(
        for items: [AgentChatItem],
        boundary: AgentToolCorrelationBoundary
    ) -> Int {
        switch boundary {
        case .start:
            return items.startIndex
        case let .after(itemID, sequenceIndex):
            if let anchorIndex = items.firstIndex(where: { $0.id == itemID }) {
                return items.index(after: anchorIndex)
            }
            return items.firstIndex(where: { $0.sequenceIndex > sequenceIndex }) ?? items.endIndex
        }
    }

    package mutating func add(_ item: AgentChatItem, at index: Int) {
        guard Self.isCorrelationItem(item), index >= activeTurnStartIndex else { return }
        if let invocationID = item.toolInvocationID {
            itemIndicesByInvocationID[invocationID, default: []].insert(index)
        }
        let signature = Self.canonicalInvocationSignature(
            toolName: item.toolName,
            argsJSON: item.toolArgsJSON
        )
        itemIndicesBySignature[signature, default: []].insert(index)
        if item.kind == .toolCall {
            pendingCallIndicesBySignature[signature, default: []].insert(index)
        }
        if item.toolInvocationID == nil {
            let normalizedName = Self.normalizedToolName(item.toolName)
            nilInvocationItemIndicesByName[normalizedName, default: []].insert(index)
        }
    }

    package mutating func remove(_ item: AgentChatItem, at index: Int) {
        guard Self.isCorrelationItem(item), index >= activeTurnStartIndex else { return }
        if let invocationID = item.toolInvocationID {
            Self.remove(index, from: &itemIndicesByInvocationID, key: invocationID)
        }
        let signature = Self.canonicalInvocationSignature(
            toolName: item.toolName,
            argsJSON: item.toolArgsJSON
        )
        Self.remove(index, from: &itemIndicesBySignature, key: signature)
        if item.kind == .toolCall {
            Self.remove(index, from: &pendingCallIndicesBySignature, key: signature)
        }
        if item.toolInvocationID == nil {
            let normalizedName = Self.normalizedToolName(item.toolName)
            Self.remove(index, from: &nilInvocationItemIndicesByName, key: normalizedName)
        }
    }

    package mutating func rebuild(for items: [AgentChatItem], isRunActive: Bool) {
        let activeTurnBoundaryOverride = isRunActive ? activeTurnBoundary : nil
        self = Self.make(for: items, activeTurnBoundaryOverride: activeTurnBoundaryOverride)
    }

    package mutating func update(
        previousItem: AgentChatItem,
        updatedItem: AgentChatItem,
        at index: Int,
        items: [AgentChatItem],
        isRunActive: Bool
    ) {
        guard previousItem.kind != .user, updatedItem.kind != .user else {
            rebuild(for: items, isRunActive: isRunActive)
            return
        }
        guard index >= activeTurnStartIndex else { return }
        let previousIsCorrelation = Self.isCorrelationItem(previousItem)
        let updatedIsCorrelation = Self.isCorrelationItem(updatedItem)
        guard previousIsCorrelation || updatedIsCorrelation else { return }
        if previousIsCorrelation, updatedIsCorrelation {
            let sameKind = previousItem.kind == updatedItem.kind
            let sameInvocation = previousItem.toolInvocationID == updatedItem.toolInvocationID
            let sameToolName = previousItem.toolName == updatedItem.toolName
            let sameArgsJSON = previousItem.toolArgsJSON == updatedItem.toolArgsJSON
            if sameKind, sameInvocation, sameToolName, sameArgsJSON {
                return
            }
            if sameToolName, sameArgsJSON {
                if !sameInvocation {
                    if let previousInvocationID = previousItem.toolInvocationID {
                        Self.remove(index, from: &itemIndicesByInvocationID, key: previousInvocationID)
                    } else {
                        Self.remove(
                            index,
                            from: &nilInvocationItemIndicesByName,
                            key: Self.normalizedToolName(previousItem.toolName)
                        )
                    }
                    if let updatedInvocationID = updatedItem.toolInvocationID {
                        itemIndicesByInvocationID[updatedInvocationID, default: []].insert(index)
                    } else {
                        nilInvocationItemIndicesByName[Self.normalizedToolName(updatedItem.toolName), default: []].insert(index)
                    }
                }
                if !sameKind {
                    let signature = Self.canonicalInvocationSignature(
                        toolName: updatedItem.toolName,
                        argsJSON: updatedItem.toolArgsJSON
                    )
                    if previousItem.kind == .toolCall {
                        Self.remove(index, from: &pendingCallIndicesBySignature, key: signature)
                    }
                    if updatedItem.kind == .toolCall {
                        pendingCallIndicesBySignature[signature, default: []].insert(index)
                    }
                }
                return
            }
        }
        remove(previousItem, at: index)
        add(updatedItem, at: index)
    }

    package mutating func append(_ item: AgentChatItem, at index: Int, isRunActive: Bool) {
        if item.kind == .user {
            guard !isRunActive else { return }
            self = Self(
                activeTurnBoundary: .after(itemID: item.id, sequenceIndex: item.sequenceIndex),
                activeTurnStartIndex: index + 1
            )
            return
        }
        add(item, at: index)
    }

    package func indexedItemIndices(invocationID: UUID, in items: [AgentChatItem]) -> [Int] {
        sortedValidIndices(itemIndicesByInvocationID[invocationID] ?? [], in: items)
    }

    package func indexedItemIndices(signature: String, pendingCallsOnly: Bool = false, in items: [AgentChatItem]) -> [Int] {
        let indices = pendingCallsOnly
            ? pendingCallIndicesBySignature[signature] ?? []
            : itemIndicesBySignature[signature] ?? []
        return sortedValidIndices(indices, in: items)
    }

    package func indexedNilInvocationItemIndices(normalizedToolName: String, in items: [AgentChatItem]) -> [Int] {
        sortedValidIndices(nilInvocationItemIndicesByName[normalizedToolName] ?? [], in: items)
    }

    package func activeTurnToolItemIndices(
        in items: [AgentChatItem],
        where predicate: (AgentChatItem) -> Bool
    ) -> AgentToolCorrelationScanResult {
        var matches: [Int] = []
        var scannedItemCount = 0
        guard activeTurnStartIndex < items.endIndex else {
            return AgentToolCorrelationScanResult(indices: [], scannedItemCount: 0)
        }
        for index in stride(
            from: items.index(before: items.endIndex),
            through: activeTurnStartIndex,
            by: -1
        ) {
            scannedItemCount += 1
            if predicate(items[index]) {
                matches.append(index)
            }
        }
        matches.reverse()
        return AgentToolCorrelationScanResult(indices: matches, scannedItemCount: scannedItemCount)
    }

    private func sortedValidIndices(_ indices: Set<Int>, in items: [AgentChatItem]) -> [Int] {
        indices.lazy
            .filter { index in
                items.indices.contains(index)
                    && index >= activeTurnStartIndex
                    && Self.isCorrelationItem(items[index])
            }
            .sorted()
    }

    private static func remove<Key: Hashable>(
        _ index: Int,
        from map: inout [Key: Set<Int>],
        key: Key
    ) {
        guard var indices = map[key] else { return }
        indices.remove(index)
        map[key] = indices.isEmpty ? nil : indices
    }
}
