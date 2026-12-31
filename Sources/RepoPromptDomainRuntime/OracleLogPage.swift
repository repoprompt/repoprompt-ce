import Foundation
import MCP

/// Contract, locator validation, discovery batching, and pure UTF-8 byte paging for `oracle_chat_log`.
package enum OracleLogPage {
    package static let minMaxBytes = 4
    package static let defaultMaxBytes = 6144
    package static let maxEncodedJSONStringBytes = 8192
    package static let maxMCPResponseEnvelopeBytes = 9216
    package static let maxLocatorBytes = 256
    package static let defaultDiscoveryLimit = 8
    package static let maxDiscoveryLimit = 50
    package static let locatorVersion = "v1"

    package enum Role: String, Equatable, Hashable, Sendable {
        case user
        case assistant
    }

    package enum SourceKind: String, Equatable, Hashable, Sendable {
        case text
        case response
        case partialResponse = "partial_response"
        case answer
        case savedText = "saved_text"
    }

    package enum LocatorKind: String, Equatable, Hashable, Sendable {
        case appStandaloneRow = "ar"
        case appGroupRow = "gr"
        case appGroupTurnResult = "gt"
        case appBackgroundStandalone = "bs"
        case appBackgroundGroup = "bg"
        case headlessSingleRow = "hs"
        case headlessGroupUser = "hu"
        case headlessGroupAssistant = "hg"
        case appStandaloneDiscovery = "da"
        case appGroupDiscovery = "dg"
        case headlessSingleDiscovery = "dh"
        case headlessGroupDiscovery = "dj"

        package var isDiscovery: Bool {
            switch self {
            case .appStandaloneDiscovery, .appGroupDiscovery, .headlessSingleDiscovery, .headlessGroupDiscovery:
                true
            default:
                false
            }
        }

        package var isGroup: Bool {
            switch self {
            case .appGroupRow, .appGroupTurnResult, .appBackgroundGroup, .headlessGroupUser, .headlessGroupAssistant, .appGroupDiscovery, .headlessGroupDiscovery:
                true
            default:
                false
            }
        }
    }

    package struct BodyLocator: Equatable, Hashable, Sendable {
        package let kind: LocatorKind
        package let groupID: UUID?
        package let laneIndex: Int?
        package let itemUUID: UUID
        package let digest: String

        package var rawValue: String {
            if let groupID, let laneIndex {
                "\(OracleLogPage.locatorVersion).\(kind.rawValue).\(groupID.uuidString).\(laneIndex).\(itemUUID.uuidString).\(digest)"
            } else {
                "\(OracleLogPage.locatorVersion).\(kind.rawValue).\(itemUUID.uuidString).\(digest)"
            }
        }
    }

    package struct DiscoveryLocator: Equatable, Hashable, Sendable {
        package let kind: LocatorKind
        package let groupID: UUID?
        package let laneIndex: Int?
        package let firstKind: LocatorKind
        package let firstItemUUID: UUID
        package let startRow: Int
        package let remainingCount: Int
        package let digest: String

        package var rawValue: String {
            if let groupID, let laneIndex {
                "\(OracleLogPage.locatorVersion).\(kind.rawValue).\(groupID.uuidString).\(laneIndex).\(firstKind.rawValue).\(firstItemUUID.uuidString).\(startRow).\(remainingCount).\(digest)"
            } else {
                "\(OracleLogPage.locatorVersion).\(kind.rawValue).\(firstKind.rawValue).\(firstItemUUID.uuidString).\(startRow).\(remainingCount).\(digest)"
            }
        }
    }

    package enum ParsedLocator: Equatable, Hashable, Sendable {
        case body(BodyLocator)
        case discovery(DiscoveryLocator)
    }

    package enum ReadRequest: Equatable, Sendable {
        case discover(limit: Int)
        case discoverContinue(DiscoveryLocator)
        case slice(locator: BodyLocator, offset: Int, maxBytes: Int, explicitMaxBytes: Bool)
    }

    package enum CollectRequest: Equatable, Sendable {
        case discover
        case slice(locator: BodyLocator?, offset: Int, maxBytes: Int, explicitMaxBytes: Bool)
    }

    package enum ActionIndexKey: Equatable, Hashable, Sendable {
        case row(Int)
        case laneIndex(Int)

        var fieldName: String {
            switch self {
            case .row: "row"
            case .laneIndex: "lane_index"
            }
        }

        var value: Int {
            switch self {
            case let .row(n), let .laneIndex(n): n
            }
        }
    }

    package struct ActionEntry: Equatable, Sendable {
        package let index: ActionIndexKey
        package let role: Role
        package let source: SourceKind
        package let totalBytes: Int
        package let nextActionArguments: [String: Value]

        package init(
            index: ActionIndexKey,
            role: Role,
            source: SourceKind,
            totalBytes: Int,
            nextActionArguments: [String: Value]
        ) {
            self.index = index
            self.role = role
            self.source = source
            self.totalBytes = totalBytes
            self.nextActionArguments = nextActionArguments
        }

        package func toValue() -> Value {
            .object([
                index.fieldName: .int(index.value),
                "role": .string(role.rawValue),
                "source": .string(source.rawValue),
                "total_bytes": .int(totalBytes),
                "next_action": .object([
                    "tool": .string(MCPWindowToolName.oracleChatLog),
                    "arguments": .object(nextActionArguments)
                ])
            ])
        }
    }

    package struct DiscoveryItem: Equatable, Sendable {
        package let locator: BodyLocator
        package let role: Role
        package let source: SourceKind
        package let totalBytes: Int
        package let nextActionArguments: [String: Value]

        package init(
            locator: BodyLocator,
            role: Role,
            source: SourceKind,
            totalBytes: Int,
            nextActionArguments: [String: Value]
        ) {
            self.locator = locator
            self.role = role
            self.source = source
            self.totalBytes = totalBytes
            self.nextActionArguments = nextActionArguments
        }
    }

    package static func schemaProperty() -> Value {
        .object([
            "type": .string("object"),
            "description": .string("Optional local byte paging: pass {} to discover recoverable sources, or {id, offset, max_bytes?} to read one UTF-8 byte slice (4–6144 bytes, default 6144)."),
            "additionalProperties": .bool(false),
            "properties": .object([
                "id": .object([
                    "type": .string("string"),
                    "maxLength": .int(maxLocatorBytes)
                ]),
                "offset": .object([
                    "type": .string("integer"),
                    "minimum": .int(0)
                ]),
                "max_bytes": .object([
                    "type": .string("integer"),
                    "minimum": .int(minMaxBytes),
                    "maximum": .int(defaultMaxBytes)
                ])
            ])
        ])
    }

    // MARK: - Digests & Locators

    package static func contentDigest(_ text: String) -> String {
        DomainContentDigest.sha256(Data(text.utf8))
    }

    private static func bindingDigest(_ parts: [String]) -> String {
        var encoded = Data()
        for part in parts {
            let utf8 = part.utf8
            encoded.append(contentsOf: "\(utf8.count):".utf8)
            encoded.append(contentsOf: utf8)
            encoded.append(0x7C) // '|'
        }
        return DomainContentDigest.sha256(encoded)
    }

    package static func makeAppStandaloneRowLocator(
        chatID: UUID,
        rowID: UUID,
        role: Role,
        text: String,
        outcome: String = "completed"
    ) -> BodyLocator {
        let digest = bindingDigest([
            locatorVersion, LocatorKind.appStandaloneRow.rawValue,
            chatID.uuidString, rowID.uuidString,
            role.rawValue, SourceKind.text.rawValue, outcome, contentDigest(text)
        ])
        return BodyLocator(kind: .appStandaloneRow, groupID: nil, laneIndex: nil, itemUUID: rowID, digest: digest)
    }

    package static func makeAppGroupRowLocator(
        groupID: UUID,
        laneIndex: Int,
        memberID: UUID,
        publicChatID: String,
        rowID: UUID,
        role: Role,
        text: String,
        outcome: String = "completed"
    ) -> BodyLocator {
        let digest = bindingDigest([
            locatorVersion, LocatorKind.appGroupRow.rawValue,
            groupID.uuidString, String(laneIndex), memberID.uuidString, publicChatID,
            rowID.uuidString, role.rawValue, SourceKind.text.rawValue, outcome, contentDigest(text)
        ])
        return BodyLocator(kind: .appGroupRow, groupID: groupID, laneIndex: laneIndex, itemUUID: rowID, digest: digest)
    }

    package static func makeAppGroupTurnResultLocator(
        groupID: UUID,
        laneIndex: Int,
        memberID: UUID,
        publicChatID: String,
        turnID: UUID,
        source: SourceKind,
        outcome: String,
        text: String
    ) -> BodyLocator {
        let digest = bindingDigest([
            locatorVersion, LocatorKind.appGroupTurnResult.rawValue,
            groupID.uuidString, String(laneIndex), memberID.uuidString, publicChatID,
            turnID.uuidString, Role.assistant.rawValue, source.rawValue, outcome, contentDigest(text)
        ])
        return BodyLocator(kind: .appGroupTurnResult, groupID: groupID, laneIndex: laneIndex, itemUUID: turnID, digest: digest)
    }

    package static func makeAppBackgroundStandaloneLocator(
        chatID: UUID,
        turnID: UUID,
        source: SourceKind,
        outcome: String,
        text: String
    ) -> BodyLocator {
        let digest = bindingDigest([
            locatorVersion, LocatorKind.appBackgroundStandalone.rawValue,
            chatID.uuidString, turnID.uuidString,
            Role.assistant.rawValue, source.rawValue, outcome, contentDigest(text)
        ])
        return BodyLocator(kind: .appBackgroundStandalone, groupID: nil, laneIndex: nil, itemUUID: turnID, digest: digest)
    }

    package static func makeAppBackgroundGroupLocator(
        groupID: UUID,
        laneIndex: Int,
        memberID: UUID,
        publicChatID: String,
        turnID: UUID,
        source: SourceKind,
        outcome: String,
        text: String
    ) -> BodyLocator {
        let digest = bindingDigest([
            locatorVersion, LocatorKind.appBackgroundGroup.rawValue,
            groupID.uuidString, String(laneIndex), memberID.uuidString, publicChatID,
            turnID.uuidString, Role.assistant.rawValue, source.rawValue, outcome, contentDigest(text)
        ])
        return BodyLocator(kind: .appBackgroundGroup, groupID: groupID, laneIndex: laneIndex, itemUUID: turnID, digest: digest)
    }

    package static func makeHeadlessSingleRowLocator(
        chatID: UUID,
        rowID: UUID,
        role: Role,
        text: String,
        outcome: String = "completed"
    ) -> BodyLocator {
        let digest = bindingDigest([
            locatorVersion, LocatorKind.headlessSingleRow.rawValue,
            chatID.uuidString, rowID.uuidString,
            role.rawValue, SourceKind.text.rawValue, outcome, contentDigest(text)
        ])
        return BodyLocator(kind: .headlessSingleRow, groupID: nil, laneIndex: nil, itemUUID: rowID, digest: digest)
    }

    package static func makeHeadlessGroupTurnLocator(
        owner: OracleConversationOwner,
        groupID: UUID,
        laneIndex: Int,
        memberID: UUID,
        publicChatID: String,
        turnID: UUID,
        role: Role,
        source: SourceKind,
        outcome: String,
        text: String
    ) -> BodyLocator {
        let kind: LocatorKind = role == .user ? .headlessGroupUser : .headlessGroupAssistant
        let digest = bindingDigest([
            locatorVersion, kind.rawValue,
            owner.kind, owner.identifier,
            groupID.uuidString, String(laneIndex), memberID.uuidString, publicChatID,
            turnID.uuidString, role.rawValue, source.rawValue, outcome, contentDigest(text)
        ])
        return BodyLocator(kind: kind, groupID: groupID, laneIndex: laneIndex, itemUUID: turnID, digest: digest)
    }

    package static func makeDiscoveryLocator(
        kind: LocatorKind,
        chatBinding: [String],
        includeUser: Bool,
        groupID: UUID? = nil,
        laneIndex: Int? = nil,
        startRow: Int,
        remainingLocators: [BodyLocator]
    ) -> DiscoveryLocator {
        precondition(kind.isDiscovery && !remainingLocators.isEmpty)
        let first = remainingLocators[0]
        var parts = [
            locatorVersion,
            kind.rawValue,
            includeUser ? "1" : "0",
            String(startRow),
            String(remainingLocators.count),
            first.kind.rawValue,
            first.itemUUID.uuidString
        ]
        parts.append(contentsOf: chatBinding)
        parts.append(contentsOf: remainingLocators.map(\.rawValue))
        let digest = bindingDigest(parts)
        return DiscoveryLocator(
            kind: kind,
            groupID: groupID,
            laneIndex: laneIndex,
            firstKind: first.kind,
            firstItemUUID: first.itemUUID,
            startRow: startRow,
            remainingCount: remainingLocators.count,
            digest: digest
        )
    }

    package static func parseLocator(_ raw: String) throws -> ParsedLocator {
        guard !raw.isEmpty,
              raw.utf8.count <= maxLocatorBytes,
              raw.utf8.allSatisfy({ byte in
                  (byte >= 0x30 && byte <= 0x39) // 0-9
                      || (byte >= 0x41 && byte <= 0x5A) // A-Z
                      || (byte >= 0x61 && byte <= 0x7A) // a-z
                      || byte == 0x2D // '-'
                      || byte == 0x2E // '.'
              })
        else {
            throw MCPError.invalidParams("Invalid page.id locator.")
        }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4,
              parts[0] == locatorVersion,
              let kind = LocatorKind(rawValue: parts[1])
        else {
            throw MCPError.invalidParams("Invalid page.id locator.")
        }

        if kind.isDiscovery {
            let parsed: DiscoveryLocator
            if kind.isGroup {
                guard parts.count == 9,
                      let groupID = canonicalUUID(parts[2]),
                      let laneIndex = strictNonNegativeInt(parts[3]),
                      let firstKind = LocatorKind(rawValue: parts[4]), !firstKind.isDiscovery,
                      let firstItemUUID = canonicalUUID(parts[5]),
                      let startRow = strictNonNegativeInt(parts[6]),
                      let remainingCount = strictNonNegativeInt(parts[7]),
                      remainingCount >= 1,
                      remainingCount <= maxDiscoveryLimit,
                      startRow <= maxDiscoveryLimit - remainingCount,
                      isCanonicalSHA256Hex(parts[8])
                else {
                    throw MCPError.invalidParams("Invalid page.id discovery locator.")
                }
                parsed = DiscoveryLocator(
                    kind: kind, groupID: groupID, laneIndex: laneIndex,
                    firstKind: firstKind, firstItemUUID: firstItemUUID,
                    startRow: startRow, remainingCount: remainingCount, digest: parts[8]
                )
            } else {
                guard parts.count == 7,
                      let firstKind = LocatorKind(rawValue: parts[2]), !firstKind.isDiscovery,
                      let firstItemUUID = canonicalUUID(parts[3]),
                      let startRow = strictNonNegativeInt(parts[4]),
                      let remainingCount = strictNonNegativeInt(parts[5]),
                      remainingCount >= 1,
                      remainingCount <= maxDiscoveryLimit,
                      startRow <= maxDiscoveryLimit - remainingCount,
                      isCanonicalSHA256Hex(parts[6])
                else {
                    throw MCPError.invalidParams("Invalid page.id discovery locator.")
                }
                parsed = DiscoveryLocator(
                    kind: kind, groupID: nil, laneIndex: nil,
                    firstKind: firstKind, firstItemUUID: firstItemUUID,
                    startRow: startRow, remainingCount: remainingCount, digest: parts[6]
                )
            }
            guard parsed.rawValue == raw else {
                throw MCPError.invalidParams("Invalid page.id discovery locator.")
            }
            return .discovery(parsed)
        } else {
            let parsed: BodyLocator
            if kind.isGroup {
                guard parts.count == 6,
                      let groupID = canonicalUUID(parts[2]),
                      let laneIndex = strictNonNegativeInt(parts[3]),
                      let itemUUID = canonicalUUID(parts[4]),
                      isCanonicalSHA256Hex(parts[5])
                else {
                    throw MCPError.invalidParams("Invalid page.id locator.")
                }
                parsed = BodyLocator(
                    kind: kind, groupID: groupID, laneIndex: laneIndex,
                    itemUUID: itemUUID, digest: parts[5]
                )
            } else {
                guard parts.count == 4,
                      let itemUUID = canonicalUUID(parts[2]),
                      isCanonicalSHA256Hex(parts[3])
                else {
                    throw MCPError.invalidParams("Invalid page.id locator.")
                }
                parsed = BodyLocator(
                    kind: kind, groupID: nil, laneIndex: nil,
                    itemUUID: itemUUID, digest: parts[3]
                )
            }
            guard parsed.rawValue == raw else {
                throw MCPError.invalidParams("Invalid page.id locator.")
            }
            return .body(parsed)
        }
    }

    // MARK: - Strict Request Parsing

    package static func parseReadRequest(
        _ args: [String: Value],
        headless: Bool
    ) throws -> ReadRequest? {
        guard let pageValue = args["page"] else { return nil }
        if args["include_finished"] != nil {
            throw MCPError.invalidParams("include_finished cannot be used with page.")
        }
        if args["oracle_group_id"] != nil || args["oracle_turn_id"] != nil {
            throw MCPError.invalidParams("oracle_group_id and oracle_turn_id require op=\"collect\".")
        }
        let pageObj = try validatedPageObject(pageValue)
        if pageObj.isEmpty {
            let limit: Int
            if let limitValue = args["limit"] {
                guard case let .int(rawLimit) = limitValue else {
                    throw MCPError.invalidParams("limit must be an integer.")
                }
                limit = min(max(rawLimit, 1), maxDiscoveryLimit)
            } else {
                limit = defaultDiscoveryLimit
            }
            return .discover(limit: limit)
        }

        if args["limit"] != nil {
            throw MCPError.invalidParams("limit is only accepted on initial read discovery (page:{}).")
        }
        guard let idValue = pageObj["id"], case let .string(rawID) = idValue else {
            throw MCPError.invalidParams("page.id must be a valid locator string.")
        }
        guard let offsetValue = pageObj["offset"], case let .int(offset) = offsetValue, offset >= 0 else {
            throw MCPError.invalidParams("page.offset must be a non-negative integer.")
        }
        guard let chatIDValue = args["chat_id"], case let .string(rawChatID) = chatIDValue,
              !rawChatID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw MCPError.invalidParams("Pinned read paging requires chat_id.")
        }
        let chatID = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)

        switch try parseLocator(rawID) {
        case let .discovery(locator):
            let allowed: Set<LocatorKind> = headless
                ? [.headlessSingleDiscovery, .headlessGroupDiscovery]
                : [.appStandaloneDiscovery, .appGroupDiscovery]
            guard allowed.contains(locator.kind) else {
                throw MCPError.invalidParams("page.id locator kind is not valid for this read route.")
            }
            guard offset == 0 else {
                throw MCPError.invalidParams("Discovery continuation requires page.offset == 0.")
            }
            guard pageObj["max_bytes"] == nil else {
                throw MCPError.invalidParams("page.max_bytes is not allowed on discovery continuation.")
            }
            if !locator.kind.isGroup {
                guard canonicalUUID(chatID) != nil || (chatID.count == 36 && UUID(uuidString: chatID) != nil) else {
                    throw MCPError.invalidParams("Standalone discovery continuation requires full chat_id UUID.")
                }
            }
            return .discoverContinue(locator)

        case let .body(locator):
            let allowed: Set<LocatorKind> = headless
                ? [.headlessSingleRow, .headlessGroupUser, .headlessGroupAssistant]
                : [.appStandaloneRow, .appGroupRow, .appGroupTurnResult]
            guard allowed.contains(locator.kind) else {
                throw MCPError.invalidParams("page.id locator kind is not valid for this read route.")
            }
            if !locator.kind.isGroup {
                guard chatID.count == 36, UUID(uuidString: chatID) != nil else {
                    throw MCPError.invalidParams("Standalone paged read requires full chat_id UUID.")
                }
            }
            let (maxBytes, explicitMaxBytes) = try parseMaxBytes(pageObj["max_bytes"])
            return .slice(locator: locator, offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes)
        }
    }

    package static func parseCollectRequest(
        args: [String: Value],
        groupID: OracleGroupID?,
        turnID: OracleTurnID?,
        chatID: String?,
        singleChatID: UUID?
    ) throws -> CollectRequest? {
        guard let pageValue = args["page"] else { return nil }
        if args["include_finished"] != nil {
            throw MCPError.invalidParams("include_finished cannot be used with page.")
        }
        if args["limit"] != nil || args["include_user"] != nil {
            throw MCPError.invalidParams("limit and include_user are not accepted on op=\"collect\".")
        }
        let isTargetedGroup = groupID != nil && turnID != nil
            && !OracleBackgroundContract.isStandaloneTurnID(turnID!.rawValue)
        let isTargetedSingle = groupID == nil && singleChatID != nil && turnID != nil
            && OracleBackgroundContract.isStandaloneTurnID(turnID!.rawValue)
        guard isTargetedGroup || isTargetedSingle else {
            throw MCPError.invalidParams(
                "Paged collect requires full single chat_id UUID and standalone oracle_turn_id, or oracle_group_id and oracle_turn_id."
            )
        }
        if isTargetedSingle, chatID == nil {
            throw MCPError.invalidParams("Paged standalone collect requires full chat_id UUID.")
        }

        let pageObj = try validatedPageObject(pageValue)
        if pageObj.isEmpty {
            return .discover
        }

        guard let offsetValue = pageObj["offset"], case let .int(offset) = offsetValue, offset >= 0 else {
            throw MCPError.invalidParams("page.offset must be a non-negative integer.")
        }
        let (maxBytes, explicitMaxBytes) = try parseMaxBytes(pageObj["max_bytes"])

        if let idValue = pageObj["id"] {
            guard case let .string(rawID) = idValue else {
                throw MCPError.invalidParams("page.id must be a valid locator string.")
            }
            guard case let .body(locator) = try parseLocator(rawID) else {
                throw MCPError.invalidParams("page.id locator kind is not valid for op=\"collect\".")
            }
            if isTargetedGroup {
                guard locator.kind == .appBackgroundGroup,
                      locator.groupID == groupID?.rawValue,
                      locator.itemUUID == turnID?.rawValue
                else {
                    throw MCPError.invalidParams("page.id conflicts with oracle_group_id or oracle_turn_id.")
                }
            } else {
                guard locator.kind == .appBackgroundStandalone,
                      locator.itemUUID == turnID?.rawValue
                else {
                    throw MCPError.invalidParams("page.id conflicts with standalone oracle_turn_id.")
                }
            }
            return .slice(locator: locator, offset: offset, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes)
        }

        guard offset == 0 else {
            throw MCPError.invalidParams("Omitting page.id on collect is allowed only when page.offset == 0.")
        }
        return .slice(locator: nil, offset: 0, maxBytes: maxBytes, explicitMaxBytes: explicitMaxBytes)
    }

    private static func validatedPageObject(_ value: Value) throws -> [String: Value] {
        guard case let .object(obj) = value else {
            throw MCPError.invalidParams("page must be an object.")
        }
        let allowedKeys: Set<String> = ["id", "offset", "max_bytes"]
        for (key, fieldValue) in obj {
            guard allowedKeys.contains(key) else {
                throw MCPError.invalidParams("Unsupported page key: \(key).")
            }
            if case .null = fieldValue {
                throw MCPError.invalidParams("page.\(key) cannot be null.")
            }
        }
        return obj
    }

    private static func parseMaxBytes(_ value: Value?) throws -> (Int, Bool) {
        guard let value else { return (defaultMaxBytes, false) }
        guard case let .int(raw) = value, raw >= minMaxBytes, raw <= defaultMaxBytes else {
            throw MCPError.invalidParams("page.max_bytes must be an integer between \(minMaxBytes) and \(defaultMaxBytes).")
        }
        return (raw, true)
    }

    // MARK: - Pure UTF-8 Slicer & Bounded Envelope Builder

    package static func encodeCompactJSON(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }

    /// Exact byte size of `compactJSON` encoded as a JSON string (outer quotes + worst-case Layer-2 escaping).
    package static func encodedJSONStringByteCount(_ compactJSON: String) -> Int {
        guard let data = try? JSONEncoder().encode(compactJSON) else {
            return Int.max
        }
        return data.count
    }

    package static func sliceBody(
        text: String,
        locator: BodyLocator,
        role: Role,
        source: SourceKind,
        outcome: String,
        offset: Int,
        maxBytes: Int,
        explicitMaxBytes: Bool,
        baseFields: [String: Value],
        extraPageFields: [String: Value] = [:],
        nextActionBaseArguments: [String: Value]
    ) throws -> [String: Value] {
        guard maxBytes >= minMaxBytes, maxBytes <= defaultMaxBytes else {
            throw MCPError.invalidParams("page.max_bytes must be between \(minMaxBytes) and \(defaultMaxBytes).")
        }
        let utf8 = text.utf8
        let total = utf8.count
        guard offset >= 0, offset <= total else {
            throw MCPError.invalidParams("page.offset \(offset) is out of range 0...\(total).")
        }

        func makeResponse(sliceText: String, returnedBytes: Int, isEOF: Bool) -> [String: Value] {
            var pageObj: [String: Value] = [
                "id": .string(locator.rawValue),
                "offset": .int(offset),
                "returned_bytes": .int(returnedBytes),
                "total_bytes": .int(total),
                "role": .string(role.rawValue),
                "source": .string(source.rawValue),
                "outcome": .string(outcome)
            ]
            for (k, v) in extraPageFields {
                pageObj[k] = v
            }
            var result = baseFields
            result["page"] = .object(pageObj)
            result["text"] = .string(sliceText)
            if isEOF {
                result["next_action"] = .null
            } else {
                var nextPage: [String: Value] = [
                    "id": .string(locator.rawValue),
                    "offset": .int(offset + returnedBytes)
                ]
                if explicitMaxBytes {
                    nextPage["max_bytes"] = .int(maxBytes)
                }
                var nextArgs = nextActionBaseArguments
                nextArgs["page"] = .object(nextPage)
                result["next_action"] = .object([
                    "tool": .string(MCPWindowToolName.oracleChatLog),
                    "arguments": .object(nextArgs)
                ])
            }
            return result
        }

        func fits(_ candidate: [String: Value]) -> Bool {
            encodedJSONStringByteCount(encodeCompactJSON(.object(candidate))) <= maxEncodedJSONStringBytes
        }

        if offset == total {
            let eof = makeResponse(sliceText: "", returnedBytes: 0, isEOF: true)
            guard fits(eof) else {
                throw MCPError.invalidParams("Paged response envelope exceeds maximum size.")
            }
            return eof
        }

        let startIndex = utf8.index(utf8.startIndex, offsetBy: offset)
        if (utf8[startIndex] & 0xC0) == 0x80 {
            throw MCPError.invalidParams("page.offset \(offset) splits a UTF-8 scalar.")
        }

        let remaining = total - offset
        let sourceCap = min(maxBytes, remaining)

        func alignedEndLength(upTo requested: Int) -> Int {
            guard requested > 0 else { return 0 }
            let clamped = min(requested, remaining)
            if clamped == remaining { return remaining }
            var endIdx = utf8.index(startIndex, offsetBy: clamped)
            var length = clamped
            while length > 0, (utf8[endIdx] & 0xC0) == 0x80 {
                endIdx = utf8.index(before: endIdx)
                length -= 1
            }
            return length
        }

        func extractSlice(length: Int) throws -> String {
            let endIdx = utf8.index(startIndex, offsetBy: length)
            guard let slice = String(utf8[startIndex ..< endIdx]),
                  slice.utf8.count == length
            else {
                throw MCPError.invalidParams("Failed to slice UTF-8 scalar boundary.")
            }
            return slice
        }

        // If the entire remainder fits within the source byte budget, try the null EOF action first.
        if sourceCap == remaining {
            let fullSlice = try extractSlice(length: remaining)
            let eofCandidate = makeResponse(sliceText: fullSlice, returnedBytes: remaining, isEOF: true)
            if fits(eofCandidate) {
                return eofCandidate
            }
        }

        // Reserve a real continuation and binary-search the largest scalar-aligned prefix that fits.
        let maxNonEOFLength = sourceCap == remaining ? remaining - 1 : sourceCap
        guard maxNonEOFLength >= 1 else {
            throw MCPError.invalidParams("Paged response envelope exceeds maximum size.")
        }

        var lo = 1
        var hi = maxNonEOFLength
        var bestResponse: [String: Value]?
        var bestLength = 0

        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let aligned = alignedEndLength(upTo: mid)
            if aligned == 0 {
                lo = mid + 1
                continue
            }
            let slice = try extractSlice(length: aligned)
            let candidate = makeResponse(sliceText: slice, returnedBytes: aligned, isEOF: false)
            if fits(candidate) {
                if aligned > bestLength {
                    bestLength = aligned
                    bestResponse = candidate
                }
                lo = mid + 1
            } else {
                hi = min(mid - 1, aligned - 1)
            }
        }

        guard let finalResponse = bestResponse, bestLength > 0 else {
            throw MCPError.invalidParams("Paged response envelope exceeds maximum size.")
        }
        return finalResponse
    }

    package static func verifyCompactEnvelopeFits(_ fields: [String: Value]) throws {
        guard encodedJSONStringByteCount(encodeCompactJSON(.object(fields))) <= maxEncodedJSONStringBytes else {
            throw MCPError.invalidParams("Paged discovery envelope exceeds maximum size.")
        }
    }

    package static func buildDiscoveryResponse(
        items: [DiscoveryItem],
        startRow: Int,
        baseFields: [String: Value],
        extraPageFields: [String: Value] = [:],
        continuationBaseArguments: [String: Value],
        makeContinuationLocator: (_ remaining: ArraySlice<DiscoveryItem>, _ nextStartRow: Int) -> DiscoveryLocator
    ) throws -> [String: Value] {
        guard startRow >= 0,
              items.count <= maxDiscoveryLimit,
              startRow <= maxDiscoveryLimit - items.count
        else {
            throw MCPError.invalidParams("Paged discovery window exceeds maximum size.")
        }
        func makeResponse(count: Int, continuation: DiscoveryLocator?) -> [String: Value] {
            let actions = items.prefix(count).enumerated().map { offset, item in
                ActionEntry(
                    index: .row(startRow + offset),
                    role: item.role,
                    source: item.source,
                    totalBytes: item.totalBytes,
                    nextActionArguments: item.nextActionArguments
                ).toValue()
            }
            var pageObj: [String: Value] = ["actions": .array(actions)]
            for (k, v) in extraPageFields {
                pageObj[k] = v
            }
            var result = baseFields
            result["page"] = .object(pageObj)
            if let continuation {
                var nextArgs = continuationBaseArguments
                nextArgs["page"] = .object([
                    "id": .string(continuation.rawValue),
                    "offset": .int(0)
                ])
                result["next_action"] = .object([
                    "tool": .string(MCPWindowToolName.oracleChatLog),
                    "arguments": .object(nextArgs)
                ])
            } else {
                result["next_action"] = .null
            }
            return result
        }

        func fits(_ candidate: [String: Value]) -> Bool {
            encodedJSONStringByteCount(encodeCompactJSON(.object(candidate))) <= maxEncodedJSONStringBytes
        }

        let complete = makeResponse(count: items.count, continuation: nil)
        if items.isEmpty || fits(complete) {
            guard fits(complete) else {
                throw MCPError.invalidParams("Paged discovery envelope exceeds maximum size.")
            }
            return complete
        }

        var lo = 1
        var hi = items.count - 1
        var best: [String: Value]?
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let remaining = items[mid...]
            let continuation = makeContinuationLocator(remaining, startRow + mid)
            let candidate = makeResponse(count: mid, continuation: continuation)
            if fits(candidate) {
                best = candidate
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }

        guard let best else {
            throw MCPError.invalidParams("Paged discovery envelope exceeds maximum size.")
        }
        return best
    }

    // MARK: - Action Inspection & Filtering

    package static func filterActions(
        in value: Value,
        allowOperation: (_ op: String) -> Bool
    ) -> Value {
        guard case var .object(obj) = value else { return value }
        if let rawActions = obj["actions"]?.arrayValue {
            let kept = rawActions.filter { action in
                let op = action.objectValue?["next_action"]?.objectValue?["arguments"]?.objectValue?["op"]?.stringValue ?? "read"
                return allowOperation(op)
            }
            if kept.isEmpty {
                obj.removeValue(forKey: "actions")
            } else {
                obj["actions"] = .array(kept)
            }
        }
        for nestedKey in ["plan", "review"] {
            if let nested = obj[nestedKey], case .object = nested {
                obj[nestedKey] = filterActions(in: nested, allowOperation: allowOperation)
            }
        }
        return .object(obj)
    }

    package static func stripActions(from value: Value) -> Value {
        filterActions(in: value, allowOperation: { _ in false })
    }

    // MARK: - Strict Primitives

    private static func canonicalUUID(_ raw: String) -> UUID? {
        guard raw.count == 36, let uuid = UUID(uuidString: raw), uuid.uuidString == raw else {
            return nil
        }
        return uuid
    }

    private static func strictNonNegativeInt(_ raw: String) -> Int? {
        guard !raw.isEmpty,
              raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let value = Int(raw),
              value >= 0,
              String(value) == raw
        else {
            return nil
        }
        return value
    }

    private static func isCanonicalSHA256Hex(_ raw: String) -> Bool {
        raw.utf8.count == 64 && raw.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }
}
