import Foundation

/// Target-local retained-data projection, not a queue or an oversight publication source.
/// Fresh ordinals can only be allocated by exact composer settlement. Historical typed copies seed
/// an epoch; deletion/edit reconciliation is bounded by the sixteen retained records.
package struct AgentSessionLinkRetainedLocalInputIndex {
    package static let capacity = 16
    package static let maximumCharacters = 600

    private static func isEligibleUserInput(origin: AgentUserInputOrigin?, hasNonLocalProvenance: Bool) -> Bool {
        origin == .localComposer && !hasNonLocalProvenance
    }

    package struct Content: Hashable {
        package let text: String?
        package let excerptStart: String
        package let excerptEnd: String
        package let keptCharacterCount: Int
        package let fullSanitizedCharacterCount: Int
        package let truncated: Bool
        /// Derived only from the Read-bounded, sanitized representation. Keep escaping on the
        /// existing bounded settlement path, rather than repeating it for every claim candidate.
        package let escapedBody: String

        package static func project(_ item: AgentChatItem) -> Content? {
            guard item.kind == .user,
                  isEligibleUserInput(origin: item.userInputOrigin, hasNonLocalProvenance: item.hasNonLocalProvenance) else { return nil }
            return projectEligibleText(item.text)
        }

        fileprivate static func projectEligibleText(_ text: String) -> Content {
            let narrative = AgentSessionLinkTranscriptSanitizer.sanitizedNarrative(text)
            let safe = AgentSessionLinkMessageEnvelope.sanitizedBody(narrative.boundedText)
            let fullCount = narrative.fullCharacterCount
            let truncated = narrative.wasByteCapped || fullCount > maximumCharacters
            if !truncated {
                return Content(
                    text: AgentDisplayableText.hasDisplayableBody(safe) ? safe : nil,
                    excerptStart: "",
                    excerptEnd: "",
                    keptCharacterCount: safe.count,
                    fullSanitizedCharacterCount: fullCount,
                    truncated: false,
                    escapedBody: AgentSessionLinkMessageEnvelope.escaped(safe)
                )
            }
            // Read exposes a byte-bounded prefix. Never recover tail text outside that prefix.
            // Keep the first min(400, available) Characters and the intersection of the final
            // min(200, N - min(400, N)) Characters with that same prefix. If Read removed the
            // entire tail, <end> is empty and K honestly counts only the retained head.
            let start = String(safe.prefix(400))
            let tailOffset = max(min(400, fullCount), fullCount - 200)
            let end = String(safe.dropFirst(tailOffset))
            let displayable = AgentDisplayableText.hasDisplayableBody(start) || AgentDisplayableText.hasDisplayableBody(end)
            return Content(
                text: displayable ? start + end : nil,
                excerptStart: start,
                excerptEnd: end,
                keptCharacterCount: start.count + end.count,
                fullSanitizedCharacterCount: fullCount,
                truncated: true,
                escapedBody: "<start>\(AgentSessionLinkMessageEnvelope.escaped(start))</start><end>\(AgentSessionLinkMessageEnvelope.escaped(end))</end>"
            )
        }

        package init(
            text: String?,
            excerptStart: String,
            excerptEnd: String,
            keptCharacterCount: Int,
            fullSanitizedCharacterCount: Int,
            truncated: Bool,
            escapedBody: String
        ) {
            self.text = text
            self.excerptStart = excerptStart
            self.excerptEnd = excerptEnd
            self.keptCharacterCount = keptCharacterCount
            self.fullSanitizedCharacterCount = fullSanitizedCharacterCount
            self.truncated = truncated
            self.escapedBody = escapedBody
        }
    }

    package struct Record: Hashable {
        package let ordinal: UInt64
        package let itemID: UUID
        package var sourcePosition: Int?
        package var contentVersion: UUID
        package let messageTimestamp: Date
        package var content: Content?
        package var isDeleted = false

        package init(
            ordinal: UInt64,
            itemID: UUID,
            sourcePosition: Int? = nil,
            contentVersion: UUID,
            messageTimestamp: Date,
            content: Content? = nil,
            isDeleted: Bool = false
        ) {
            self.ordinal = ordinal
            self.itemID = itemID
            self.sourcePosition = sourcePosition
            self.contentVersion = contentVersion
            self.messageTimestamp = messageTimestamp
            self.content = content
            self.isDeleted = isDeleted
        }
    }

    package struct Snapshot: Hashable {
        package let epoch: UUID
        package let revision: UInt64
        package let producedThrough: UInt64
        package let droppedThrough: UInt64
        package let records: [Record]

        package init(
            epoch: UUID,
            revision: UInt64,
            producedThrough: UInt64,
            droppedThrough: UInt64,
            records: [Record]
        ) {
            self.epoch = epoch
            self.revision = revision
            self.producedThrough = producedThrough
            self.droppedThrough = droppedThrough
            self.records = records
        }
    }

    package struct Seed {
        package struct Row {
            package let itemID: UUID
            package let timestamp: Date
            package let content: Content

            package init(
                itemID: UUID,
                timestamp: Date,
                content: Content
            ) {
                self.itemID = itemID
                self.timestamp = timestamp
                self.content = content
            }
        }

        package var trackedIDs: Set<UUID> = []
        package var trackedRows: [UUID: Content] = [:]
        package var totalCount: UInt64 = 0

        package init(
            trackedIDs: Set<UUID> = [],
            trackedRows: [UUID: Content] = [:],
            totalCount: UInt64 = 0,
            rows: [Row] = []
        ) {
            self.trackedIDs = trackedIDs
            self.trackedRows = trackedRows
            self.totalCount = totalCount
            self.rows = rows
        }

        package var rows: [Row] = []
    }

    /// Collects a complete seed for either install mode, without redacting rows that neither can use.
    package struct SeedBuilder {
        private struct Candidate {
            let itemID: UUID
            let timestamp: Date
            let text: String
            let ordinal: UInt64
        }

        private let trackedIDs: Set<UUID>
        private var tracked: [UUID: Candidate] = [:]
        private var suffix: [Candidate] = []
        private var totalCount: UInt64 = 0

        package init(trackedIDs: Set<UUID>) {
            self.trackedIDs = trackedIDs
        }

        package mutating func append(_ request: AgentTranscriptRequestAnchor) {
            guard isEligibleUserInput(origin: request.userInputOrigin, hasNonLocalProvenance: request.hasNonLocalProvenance) else { return }
            totalCount += 1
            let candidate = Candidate(itemID: request.id, timestamp: request.timestamp, text: request.text, ordinal: totalCount)
            if trackedIDs.contains(request.id) {
                tracked[request.id] = candidate
            }
            if suffix.count == capacity {
                suffix.removeFirst()
            }
            suffix.append(candidate)
        }

        package func makeSeed(recordProjectedBytes: ((Int) -> Void)? = nil) -> Seed {
            func project(_ candidate: Candidate) -> Content {
                recordProjectedBytes?(candidate.text.utf8.count)
                return Content.projectEligibleText(candidate.text)
            }

            let rows = suffix.map { Seed.Row(itemID: $0.itemID, timestamp: $0.timestamp, content: project($0)) }
            let droppedCount = totalCount - UInt64(rows.count)
            let trackedRows = tracked.mapValues { candidate in
                // IDs can repeat; reuse only the projection for this exact occurrence.
                if candidate.ordinal > droppedCount {
                    return rows[Int(candidate.ordinal - droppedCount - 1)].content
                }
                return project(candidate)
            }
            return Seed(trackedIDs: trackedIDs, trackedRows: trackedRows, totalCount: totalCount, rows: rows)
        }
    }

    package private(set) var epoch = UUID()
    package private(set) var revision: UInt64 = 0
    package private(set) var producedThrough: UInt64 = 0
    package private(set) var droppedThrough: UInt64 = 0
    package private(set) var records: [Record] = []
    package private(set) var needsStructuralSeed = false

    package init() {}

    package var snapshot: Snapshot? {
        guard !needsStructuralSeed else { return nil }
        return Snapshot(
            epoch: epoch,
            revision: revision,
            producedThrough: producedThrough,
            droppedThrough: droppedThrough,
            records: records
        )
    }

    package mutating func invalidateStructure() {
        epoch = UUID()
        revision &+= 1
        records.removeAll()
        producedThrough = 0
        droppedThrough = 0
        needsStructuralSeed = true
    }

    /// A structural seed is baseline-only. Reconciliation never allocates a fresh producer event.
    package mutating func install(_ seed: Seed) {
        if needsStructuralSeed {
            producedThrough = seed.totalCount
            droppedThrough = seed.totalCount - UInt64(seed.rows.count)
            records = seed.rows.enumerated().map { offset, row in
                Record(
                    ordinal: droppedThrough + UInt64(offset) + 1,
                    itemID: row.itemID,
                    sourcePosition: nil,
                    contentVersion: UUID(),
                    messageTimestamp: row.timestamp,
                    content: row.content
                )
            }
            needsStructuralSeed = false
            revision &+= 1
            return
        }
        // The canonical transcript can change without a source revision. Compare identities, not
        // order: settlement order need not equal append/timestamp order. A seed's bounded suffix can
        // exclude older records; only absence from a complete seed proves deletion.
        // Seed rows can repeat an item ID (see SeedBuilder.makeSeed); the latest occurrence wins,
        // matching how SeedBuilder records tracked candidates.
        let byID = Dictionary(seed.rows.map { ($0.itemID, $0) }, uniquingKeysWith: { _, last in last })
        for index in records.indices {
            let record = records[index]
            guard !record.isDeleted else { continue }
            if let row = byID[record.itemID] {
                updateContent(row.content, at: index)
            } else if seed.trackedIDs.contains(record.itemID) || seed.totalCount <= UInt64(Self.capacity) {
                updateContent(seed.trackedRows[record.itemID], at: index)
            }
        }
    }

    /// Nil identifies an exact producer settlement retained only in the canonical transcript.
    package mutating func settle(_ item: AgentChatItem, at sourcePosition: Int?) {
        guard !needsStructuralSeed, let content = Content.project(item) else { return }
        if let index = records.firstIndex(where: { $0.itemID == item.id }) {
            guard !records[index].isDeleted else { return }
            records[index].sourcePosition = sourcePosition
            updateContent(content, at: index)
            return
        }
        guard producedThrough < UInt64.max else {
            invalidateStructure()
            return
        }
        producedThrough += 1
        records.append(Record(
            ordinal: producedThrough,
            itemID: item.id,
            sourcePosition: sourcePosition,
            contentVersion: UUID(),
            messageTimestamp: item.timestamp,
            content: content
        ))
        if records.count > Self.capacity { droppedThrough = records.removeFirst().ordinal }
        revision &+= 1
    }

    /// Mutable working-suffix pruning is not deletion from the canonical retained transcript.
    /// Its seed already owns content/deletion reconciliation; only source positions change here.
    package mutating func reconcileWorkingPositions(_ positions: [UUID: Int]) {
        for index in records.indices {
            records[index].sourcePosition = records[index].isDeleted ? nil : positions[records[index].itemID]
        }
    }

    package mutating func replace(_ item: AgentChatItem, at position: Int) {
        for index in records.indices where records[index].sourcePosition == position || records[index].itemID == item.id {
            guard !records[index].isDeleted else { continue }
            let sameID = records[index].itemID == item.id
            if !sameID { records[index].isDeleted = true }
            records[index].sourcePosition = sameID ? position : nil
            updateContent(sameID ? Content.project(item) : nil, at: index)
        }
    }

    package mutating func remove(at position: Int, itemID: UUID) {
        for index in records.indices {
            if records[index].sourcePosition == position || records[index].itemID == itemID {
                records[index].sourcePosition = nil
                records[index].isDeleted = true
                updateContent(nil, at: index)
            } else if let old = records[index].sourcePosition, old > position {
                records[index].sourcePosition = old - 1
            }
        }
    }

    /// Tombstone tracked items a committed batch dropped, matched by identity only. Unlike
    /// `remove(at:itemID:)`, no positions shift here — the batch reconciler recomputes every
    /// surviving record's position immediately afterwards, so positional matching would only
    /// risk deleting a survivor whose position had already moved.
    package mutating func markDeleted(_ itemIDs: Set<UUID>) {
        for index in records.indices where !records[index].isDeleted && itemIDs.contains(records[index].itemID) {
            records[index].sourcePosition = nil
            records[index].isDeleted = true
            updateContent(nil, at: index)
        }
    }

    private mutating func updateContent(_ content: Content?, at index: Int) {
        guard records[index].content != content else { return }
        records[index].content = content
        records[index].contentVersion = UUID()
        revision &+= 1
    }
}
