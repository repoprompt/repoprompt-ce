import Foundation

package extension DomainWorkspaceDocument {
    /// Publish a background/MCP agent session carrier by either binding an existing unbound
    /// compose tab (with optional rename) or appending a newly encoded tab directly on the
    /// canonical JSON. Preserves unrecognized fields on sibling tabs and carries forward
    /// cached digests without re-hashing all of the unchanged tabs.
    func patchingCanonicalAgentCarrier(
        contextID: UUID,
        sessionID: UUID,
        renameTo newName: String?,
        tabModified: Date,
        workspaceModified: Date,
        insertingTab: Data?,
        legacyTab: Data? = nil
    ) throws -> DomainWorkspaceDocument {
        // A pre-tab workspace gets a foreground tab from the app decoder.
        // Never make the first background child its only tab.
        guard insertingTab == nil || !metadata.contexts.isEmpty || legacyTab != nil else {
            throw DomainWorkspaceDocumentError.invalidContext(contextID)
        }
        return try patchingAgentTab(
            contextID,
            insertingDraft: insertingTab,
            legacyTab: legacyTab,
            modified: tabModified,
            workspaceModified: workspaceModified
        ) { tab, allTabs, stashedTabs in
            try Self.requireUniqueCarrier(
                contextID: contextID, sessionID: sessionID, tabs: allTabs, stashes: stashedTabs
            )
            if insertingTab == nil {
                guard tab["activeAgentSessionID"] == nil || tab["activeAgentSessionID"] is NSNull else {
                    throw DomainWorkspaceDocumentError.invalidContext(contextID)
                }
                if let newName {
                    tab["name"] = newName
                }
                tab["activeAgentSessionID"] = sessionID.uuidString
            } else if (tab["activeAgentSessionID"] as? String).flatMap(UUID.init(uuidString:)) != sessionID {
                throw DomainWorkspaceDocumentError.invalidContext(contextID)
            }
            tab.removeValue(forKey: "isForegroundAgentDraft")
        }
    }

    /// Check raw stashes too. Decoding an older projection can normalize them away.
    private static func requireUniqueCarrier(
        contextID: UUID, sessionID: UUID, tabs: [Any], stashes: [Any], excluding owner: Int? = nil
    ) throws {
        for (index, raw) in tabs.enumerated() where index != owner {
            let tab = raw as? [String: Any]
            if (tab?["activeAgentSessionID"] as? String).flatMap(UUID.init(uuidString:)) == sessionID {
                throw DomainWorkspaceDocumentError.invalidContext(contextID)
            }
        }
        for raw in stashes {
            let tab = (raw as? [String: Any])?["tab"] as? [String: Any]
            if (tab?["id"] as? String).flatMap(UUID.init(uuidString:)) == contextID ||
                (tab?["activeAgentSessionID"] as? String).flatMap(UUID.init(uuidString:)) == sessionID
            {
                throw DomainWorkspaceDocumentError.invalidContext(contextID)
            }
        }
    }

    enum AgentCarrierRecovery {
        case clearBinding(name: String, foregroundDraft: Bool)
        case removeTab(activeID: UUID, replacement: Data?)
    }

    /// Apply the admission owner's recovery decision to the current bytes. Serializing
    /// the projected workspace here would discard unknown fields on cancellation.
    func recoveringAgentCarrier(
        contextID: UUID, sessionID: UUID, change: AgentCarrierRecovery, modified: Date
    ) throws -> DomainWorkspaceDocument {
        try Task.checkCancellation()
        return try autoreleasepool {
            guard var object = try JSONSerialization.jsonObject(with: documentBytes) as? [String: Any],
                  var tabs = object["composeTabs"] as? [[String: Any]],
                  tabs.count == metadata.contexts.count,
                  let index = metadata.contexts.firstIndex(where: { $0.identity.contextID == contextID }),
                  (tabs[index]["id"] as? String).flatMap(UUID.init(uuidString:)) == contextID,
                  (tabs[index]["activeAgentSessionID"] as? String).flatMap(UUID.init(uuidString:)) == sessionID
            else { throw DomainWorkspaceDocumentError.invalidContext(contextID) }
            try Self.requireUniqueCarrier(
                contextID: contextID, sessionID: sessionID, tabs: tabs, stashes: object["stashedTabs"] as? [Any] ?? [], excluding: index
            )
            switch change {
            case let .clearBinding(name, foregroundDraft):
                tabs[index].removeValue(forKey: "activeAgentSessionID")
                tabs[index]["isForegroundAgentDraft"] = foregroundDraft ? true : nil
                tabs[index]["name"] = name
                tabs[index]["lastModified"] = modified.timeIntervalSinceReferenceDate
            case let .removeTab(activeID, replacement):
                tabs.remove(at: index)
                if tabs.isEmpty {
                    guard let replacement,
                          let fallback = try JSONSerialization.jsonObject(with: replacement) as? [String: Any],
                          fallback["activeAgentSessionID"] == nil
                    else { throw DomainWorkspaceDocumentError.invalidContext(contextID) }
                    tabs.append(fallback)
                }
                guard activeID != contextID,
                      tabs.contains(where: { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == activeID })
                else { throw DomainWorkspaceDocumentError.invalidContext(contextID) }
                object["activeComposeTabID"] = activeID.uuidString
            }
            object["composeTabs"] = tabs
            object["dateModified"] = modified.timeIntervalSinceReferenceDate
            try Task.checkCancellation()
            let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return try Self.decode(documentBytes: bytes, fileURL: fileURL)
        }
    }
}
