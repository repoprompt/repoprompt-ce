import Foundation

public enum AgentsMapDirectSend {
    public static let method = "repoprompt/agents-map/direct-send"
    public static let clientName = "RepoPrompt Agents Map CLI"
    public static let maximumRequestBytes = 16 * 1024
    public static let maximumTextBytes = 8 * 1024

    public enum ValidationError: Error {
        case invalidRequest
        case unsupportedVersion
    }

    public struct Lookup: Codable, Hashable, Sendable {
        public let sessionID: UUID
        public let workspaceID: UUID?
        public let tabID: UUID?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case sessionID = "session_id"
            case workspaceID = "workspace_id"
            case tabID = "tab_id"
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            sessionID = try box.decode(UUID.self, forKey: .sessionID)
            workspaceID = try box.contains(.workspaceID) ? box.decode(UUID.self, forKey: .workspaceID) : nil
            tabID = try box.contains(.tabID) ? box.decode(UUID.self, forKey: .tabID) : nil
        }
    }

    public struct Target: Codable, Hashable, Sendable {
        public let windowID: Int
        public let workspaceID: UUID
        public let tabID: UUID
        public let sessionID: UUID
        public let appEpoch: UUID
        public let persistentBindingGeneration: UUID
        public let bindingTransitionGeneration: String

        enum CodingKeys: String, CodingKey, CaseIterable {
            case windowID = "window_id"
            case workspaceID = "workspace_id"
            case tabID = "tab_id"
            case sessionID = "session_id"
            case appEpoch = "app_epoch"
            case persistentBindingGeneration = "persistent_binding_generation"
            case bindingTransitionGeneration = "binding_transition_generation"
        }

        public init(
            windowID: Int, workspaceID: UUID, tabID: UUID, sessionID: UUID, appEpoch: UUID,
            persistentBindingGeneration: UUID, bindingTransitionGeneration: UInt64
        ) throws {
            guard windowID > 0, UInt64(windowID) <= 9_007_199_254_740_991 else {
                throw ValidationError.invalidRequest
            }
            self.windowID = windowID
            self.workspaceID = workspaceID
            self.tabID = tabID
            self.sessionID = sessionID
            self.appEpoch = appEpoch
            self.persistentBindingGeneration = persistentBindingGeneration
            self.bindingTransitionGeneration = String(bindingTransitionGeneration)
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            let raw = try box.decode(String.self, forKey: .bindingTransitionGeneration)
            guard let generation = UInt64(raw), String(generation) == raw else {
                throw ValidationError.invalidRequest
            }
            try self.init(
                windowID: box.decode(Int.self, forKey: .windowID),
                workspaceID: box.decode(UUID.self, forKey: .workspaceID),
                tabID: box.decode(UUID.self, forKey: .tabID),
                sessionID: box.decode(UUID.self, forKey: .sessionID),
                appEpoch: box.decode(UUID.self, forKey: .appEpoch),
                persistentBindingGeneration: box.decode(UUID.self, forKey: .persistentBindingGeneration),
                bindingTransitionGeneration: generation
            )
        }
    }

    public enum Request: Codable, Hashable, Sendable {
        case resolve(Lookup)
        case submit(id: UUID, target: Target, text: String)
        case receipt(id: UUID, appEpoch: UUID)

        private enum Operation: String, Codable {
            case resolve, submit, receipt
        }

        private enum Key: String, CodingKey, CaseIterable {
            case version, op, target, text
            case requestID = "request_id"
            case appEpoch = "app_epoch"
        }

        public static func decodeDocument(_ data: Data) throws -> Self {
            guard data.count <= maximumRequestBytes, String(data: data, encoding: .utf8) != nil else {
                throw ValidationError.invalidRequest
            }
            return try JSONDecoder().decode(Self.self, from: data)
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(Key.self)
            guard try box.decode(Int.self, forKey: .version) == 1 else {
                throw ValidationError.unsupportedVersion
            }
            let keys = Set(box.allKeys)
            switch try box.decode(Operation.self, forKey: .op) {
            case .resolve:
                guard keys == [.version, .op, .target] else { throw ValidationError.invalidRequest }
                self = try .resolve(box.decode(Lookup.self, forKey: .target))
            case .submit:
                guard keys == [.version, .op, .requestID, .target, .text] else {
                    throw ValidationError.invalidRequest
                }
                let text = try box.decode(String.self, forKey: .text)
                guard text.utf8.count <= maximumTextBytes,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    throw ValidationError.invalidRequest
                }
                self = try .submit(
                    id: box.decode(UUID.self, forKey: .requestID),
                    target: box.decode(Target.self, forKey: .target),
                    text: text
                )
            case .receipt:
                guard keys == [.version, .op, .requestID, .appEpoch] else {
                    throw ValidationError.invalidRequest
                }
                self = try .receipt(
                    id: box.decode(UUID.self, forKey: .requestID),
                    appEpoch: box.decode(UUID.self, forKey: .appEpoch)
                )
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var box = encoder.container(keyedBy: Key.self)
            try box.encode(1, forKey: .version)
            switch self {
            case let .resolve(target):
                try box.encode(Operation.resolve, forKey: .op)
                try box.encode(target, forKey: .target)
            case let .submit(id, target, text):
                try box.encode(Operation.submit, forKey: .op)
                try box.encode(id, forKey: .requestID)
                try box.encode(target, forKey: .target)
                try box.encode(text, forKey: .text)
            case let .receipt(id, epoch):
                try box.encode(Operation.receipt, forKey: .op)
                try box.encode(id, forKey: .requestID)
                try box.encode(epoch, forKey: .appEpoch)
            }
        }
    }
}

/// Additive wire channel; the Agents Map v1 request decoder remains unchanged.
public enum ExternalClientSend {
    public static let method = "repoprompt/external-client/send"
    public static let clientName = "RepoPrompt External Client CLI"
    public static let maximumLabelBytes = 128
    public static let maximumContextBytes = 2 * 1024
    public typealias Response = AgentsMapDirectSend.Response

    public static func isValidLabel(_ label: String) -> Bool {
        label.utf8.count <= maximumLabelBytes
            && !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !label.unicodeScalars.contains { scalar in
                let value = scalar.value
                return value <= 0x1F || (0x7F ... 0x9F).contains(value)
                    || CharacterSet.newlines.contains(scalar)
                    || value == 0x061C || value == 0x200E || value == 0x200F
                    || (0x202A ... 0x202E).contains(value) || (0x2066 ... 0x2069).contains(value)
            }
    }

    public static func isValidContext(_ context: String) -> Bool {
        context.utf8.count <= maximumContextBytes
            && !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && context.unicodeScalars.allSatisfy { scalar in
                let value = scalar.value
                return value == 9 || value == 10 || value == 13 || (0x20 ... 0xD7FF).contains(value)
                    || (0xE000 ... 0xFFFD).contains(value) || (0x10000 ... 0x10FFFF).contains(value)
            }
    }

    public enum Request: Codable, Hashable, Sendable {
        case resolve(AgentsMapDirectSend.Lookup)
        case submit(id: UUID, target: AgentsMapDirectSend.Target, message: String, clientLabel: String?, context: String?)
        case receipt(id: UUID, appEpoch: UUID)

        private enum Key: String, CodingKey, CaseIterable {
            case version, op, target, message, context
            case requestID = "request_id"
            case appEpoch = "app_epoch"
            case clientLabel = "client_label"
        }

        public static func decodeDocument(_ data: Data) throws -> Self {
            guard data.count <= AgentsMapDirectSend.maximumRequestBytes, String(data: data, encoding: .utf8) != nil else {
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
            return try JSONDecoder().decode(Self.self, from: data)
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(Key.self)
            guard try box.decode(Int.self, forKey: .version) == 1 else {
                throw AgentsMapDirectSend.ValidationError.unsupportedVersion
            }
            let keys = Set(box.allKeys)
            switch try box.decode(String.self, forKey: .op) {
            case "resolve" where keys == [.version, .op, .target]:
                self = try .resolve(box.decode(AgentsMapDirectSend.Lookup.self, forKey: .target))
            case "receipt" where keys == [.version, .op, .requestID, .appEpoch]:
                self = try .receipt(id: box.decode(UUID.self, forKey: .requestID), appEpoch: box.decode(UUID.self, forKey: .appEpoch))
            case "submit" where keys.subtracting([.clientLabel, .context]) == [.version, .op, .requestID, .target, .message]:
                let message = try box.decode(String.self, forKey: .message)
                let label = try box.contains(.clientLabel) ? box.decode(String.self, forKey: .clientLabel) : nil
                let context = try box.contains(.context) ? box.decode(String.self, forKey: .context) : nil
                guard message.utf8.count <= AgentsMapDirectSend.maximumTextBytes,
                      !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      label.map(ExternalClientSend.isValidLabel) != false,
                      context.map(ExternalClientSend.isValidContext) != false
                else {
                    throw AgentsMapDirectSend.ValidationError.invalidRequest
                }
                self = try .submit(id: box.decode(UUID.self, forKey: .requestID), target: box.decode(AgentsMapDirectSend.Target.self, forKey: .target), message: message, clientLabel: label, context: context)
            default:
                throw AgentsMapDirectSend.ValidationError.invalidRequest
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var box = encoder.container(keyedBy: Key.self)
            try box.encode(1, forKey: .version)
            switch self {
            case let .resolve(lookup):
                try box.encode("resolve", forKey: .op)
                try box.encode(lookup, forKey: .target)
            case let .receipt(id, epoch):
                try box.encode("receipt", forKey: .op)
                try box.encode(id, forKey: .requestID)
                try box.encode(epoch, forKey: .appEpoch)
            case let .submit(id, target, message, label, context):
                try box.encode("submit", forKey: .op)
                try box.encode(id, forKey: .requestID)
                try box.encode(target, forKey: .target)
                try box.encode(message, forKey: .message)
                try box.encodeIfPresent(label, forKey: .clientLabel)
                try box.encodeIfPresent(context, forKey: .context)
            }
        }

        /// Shared response identity; never used to decode generic submissions.
        public var legacyIdentity: AgentsMapDirectSend.Request {
            switch self {
            case let .resolve(lookup): .resolve(lookup)
            case let .receipt(id, epoch): .receipt(id: id, appEpoch: epoch)
            case let .submit(id, target, message, _, _): .submit(id: id, target: target, text: message)
            }
        }
    }
}

private struct AgentsMapWireKey: CodingKey {
    let stringValue: String
    var intValue: Int? {
        nil
    }

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue _: Int) {
        nil
    }
}

private extension Decoder {
    func strictContainer<Key: CodingKey & CaseIterable>(_: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let raw = try container(keyedBy: AgentsMapWireKey.self)
        let allowed = Set(Key.allCases.map(\.stringValue))
        guard raw.allKeys.allSatisfy({ allowed.contains($0.stringValue) }) else {
            throw AgentsMapDirectSend.ValidationError.invalidRequest
        }
        return try container(keyedBy: Key.self)
    }
}

public extension AgentsMapDirectSend {
    enum Status: String, Codable, Hashable, Sendable {
        case ready, sent, queued, busy, error
        case needsApproval = "needs_approval"
        case closedOrMissing = "closed_or_missing"
    }

    struct Reason: Codable, Hashable, Sendable {
        public enum Code: String, Codable, Hashable, Sendable {
            case protectedPrompt = "protected_prompt"
            case providerReview = "provider_review"
            case connectionApprovalRequired = "connection_approval_required"
            case targetUnavailable = "target_unavailable"
            case targetChanged = "target_changed"
            case ambiguousTarget = "ambiguous_target"
            case targetNotResident = "target_not_resident"
            case workspaceNotActive = "workspace_not_active"
            case windowToolsDisabled = "window_tools_disabled"
            case epochMismatch = "epoch_mismatch"
            case notSendable = "not_sendable"
            case ledgerFull = "ledger_full"
            case unauthorized
            case invalidRequest = "invalid_request"
            case unsupportedVersion = "unsupported_version"
            case appUnavailable = "app_unavailable"
            case connectionDenied = "connection_denied"
            case unsupportedMethod = "unsupported_method"
            case transportNotSent = "transport_not_sent"
            case keyConflict = "key_conflict"
            case inProgress = "in_progress"
            case receiptUnavailable = "receipt_unavailable"
            case persistenceFailed = "persistence_failed"
            case dispatchFailed = "dispatch_failed"
            case outcomeUnknown = "outcome_unknown"
        }

        public let code: Code
        public let acceptanceUnknown: Bool

        enum CodingKeys: String, CodingKey, CaseIterable {
            case code
            case acceptanceUnknown = "acceptance_unknown"
        }

        public init(_ code: Code, acceptanceUnknown: Bool = false) {
            self.code = code
            self.acceptanceUnknown = acceptanceUnknown
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            code = try box.decode(Code.self, forKey: .code)
            acceptanceUnknown = try box.decode(Bool.self, forKey: .acceptanceUnknown)
        }
    }

    enum Response: Codable, Hashable, Sendable {
        case resolve(status: Status, target: Target?, reason: Reason?)
        case receipt(
            id: UUID?, status: Status, accepted: Bool, persisted: Bool, dispatched: Bool,
            transcriptItemID: String?, target: Target?, reason: Reason?
        )

        private enum Key: String, CodingKey, CaseIterable {
            case version, status, target, reason, accepted, persisted, dispatched
            case requestID = "request_id"
            case transcriptItemID = "transcript_item_id"
        }

        public init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(Key.self)
            guard try box.decode(Int.self, forKey: .version) == 1 else {
                throw ValidationError.unsupportedVersion
            }
            let status = try box.decode(Status.self, forKey: .status)
            let target = try box.decode(Target?.self, forKey: .target)
            let reason = try box.decode(Reason?.self, forKey: .reason)
            if box.contains(.requestID) {
                guard Set(box.allKeys) == Set(Key.allCases), status != .ready else {
                    throw ValidationError.invalidRequest
                }
                self = try .receipt(
                    id: box.decode(UUID?.self, forKey: .requestID), status: status,
                    accepted: box.decode(Bool.self, forKey: .accepted),
                    persisted: box.decode(Bool.self, forKey: .persisted),
                    dispatched: box.decode(Bool.self, forKey: .dispatched),
                    transcriptItemID: box.decode(String?.self, forKey: .transcriptItemID),
                    target: target, reason: reason
                )
            } else {
                guard Set(box.allKeys) == [.version, .status, .target, .reason],
                      status != .sent, status != .queued, (status == .ready) == (target != nil)
                else {
                    throw ValidationError.invalidRequest
                }
                self = .resolve(status: status, target: target, reason: reason)
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var box = encoder.container(keyedBy: Key.self)
            try box.encode(1, forKey: .version)
            switch self {
            case let .resolve(status, target, reason):
                try box.encode(status, forKey: .status)
                try box.encode(target, forKey: .target)
                try box.encode(reason, forKey: .reason)
            case let .receipt(id, status, accepted, persisted, dispatched, transcriptItemID, target, reason):
                try box.encode(id, forKey: .requestID)
                try box.encode(status, forKey: .status)
                try box.encode(accepted, forKey: .accepted)
                try box.encode(persisted, forKey: .persisted)
                try box.encode(dispatched, forKey: .dispatched)
                try box.encode(transcriptItemID, forKey: .transcriptItemID)
                try box.encode(target, forKey: .target)
                try box.encode(reason, forKey: .reason)
            }
        }
    }
}
