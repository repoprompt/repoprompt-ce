import Foundation

package struct AgentEphemeralToolResultPayloadStore: Equatable {
    package var payloadByItemID: [UUID: String] = [:]
    package var revisionByItemID: [UUID: Int] = [:]
    package var nextRevision: Int = 1

    package init(
        payloadByItemID: [UUID: String] = [:],
        revisionByItemID: [UUID: Int] = [:],
        nextRevision: Int = 1
    ) {
        self.payloadByItemID = payloadByItemID
        self.revisionByItemID = revisionByItemID
        self.nextRevision = nextRevision
    }

    package mutating func replaceMap(_ payloadByItemID: [UUID: String], liveItemIDs: Set<UUID>) {
        let filteredPayloadByItemID = payloadByItemID.filter { itemID, payload in
            liveItemIDs.contains(itemID) && !payload.isEmpty
        }
        let previousPayloadByItemID = self.payloadByItemID
        self.payloadByItemID = filteredPayloadByItemID
        for itemID in Set(previousPayloadByItemID.keys).union(filteredPayloadByItemID.keys) {
            guard previousPayloadByItemID[itemID] != filteredPayloadByItemID[itemID] else { continue }
            if filteredPayloadByItemID[itemID] != nil {
                revisionByItemID[itemID] = consumeNextRevision()
            } else {
                revisionByItemID.removeValue(forKey: itemID)
            }
        }
        pruneRevisions(liveItemIDs: liveItemIDs)
    }

    package mutating func setPayload(_ payload: String?, for itemID: UUID) {
        let retainedPayload = payload.flatMap { $0.isEmpty ? nil : $0 }
        let previousPayload = payloadByItemID[itemID]
        guard previousPayload != retainedPayload else { return }
        if let retainedPayload {
            payloadByItemID[itemID] = retainedPayload
            revisionByItemID[itemID] = consumeNextRevision()
        } else {
            payloadByItemID.removeValue(forKey: itemID)
            revisionByItemID.removeValue(forKey: itemID)
        }
    }

    package mutating func refresh(for item: AgentChatItem) {
        if let retainedPayload = AgentToolResultPersistencePolicy.retainedEphemeralRawPayload(for: item) {
            setPayload(retainedPayload, for: item.id)
        } else {
            setPayload(nil, for: item.id)
        }
    }

    package mutating func pruneRevisions(liveItemIDs: Set<UUID>) {
        revisionByItemID = revisionByItemID.filter {
            liveItemIDs.contains($0.key) && payloadByItemID[$0.key] != nil
        }
    }

    private mutating func consumeNextRevision() -> Int {
        let revision = nextRevision
        nextRevision &+= 1
        return revision
    }
}
