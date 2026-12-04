import CryptoKit
import Foundation

package struct CodexHookUTF8Identity: Hashable {
    package let bytes: [UInt8]

    package init(_ value: String) {
        bytes = Array(value.utf8)
    }

    package func lexicographicallyPrecedes(_ other: Self) -> Bool {
        bytes.lexicographicallyPrecedes(other.bytes)
    }
}

package struct CodexHookSelectionIdentity: Hashable {
    package let key: CodexHookUTF8Identity
    package let hash: CodexHookUTF8Identity

    package init(
        key: CodexHookUTF8Identity,
        hash: CodexHookUTF8Identity
    ) {
        self.key = key
        self.hash = hash
    }
}

package struct CodexHookInventoryIdentity: Hashable {
    package let executionCWD: CodexHookUTF8Identity
    package let hooks: [CodexHookMetadataIdentity]
    package let warnings: [CodexHookUTF8Identity]

    package init(
        executionCWD: CodexHookUTF8Identity,
        hooks: [CodexHookMetadataIdentity],
        warnings: [CodexHookUTF8Identity]
    ) {
        self.executionCWD = executionCWD
        self.hooks = hooks
        self.warnings = warnings
    }
}

package struct CodexHookMetadataIdentity: Hashable {
    package let eventName: CodexHookUTF8Identity
    package let source: CodexHookUTF8Identity
    package let sourcePath: CodexHookUTF8Identity
    package let selection: CodexHookSelectionIdentity
    package let enabled: Bool
    package let handlerType: CodexHookUTF8Identity
    package let trustStatus: CodexHookTrustStatus
    package let commandOrHandler: CodexHookUTF8Identity?

    package init(
        eventName: CodexHookUTF8Identity,
        source: CodexHookUTF8Identity,
        sourcePath: CodexHookUTF8Identity,
        selection: CodexHookSelectionIdentity,
        enabled: Bool,
        handlerType: CodexHookUTF8Identity,
        trustStatus: CodexHookTrustStatus,
        commandOrHandler: CodexHookUTF8Identity?
    ) {
        self.eventName = eventName
        self.source = source
        self.sourcePath = sourcePath
        self.selection = selection
        self.enabled = enabled
        self.handlerType = handlerType
        self.trustStatus = trustStatus
        self.commandOrHandler = commandOrHandler
    }
}

package enum CodexHookTrustStatus: String, Hashable {
    case managed
    case untrusted
    case trusted
    case modified

    package init(protocolValue: String) throws {
        guard let value = Self(rawValue: protocolValue) else {
            throw CodexHookTrustError.malformedListResponse
        }
        self = value
    }

    package var isResolved: Bool {
        self == .trusted || self == .managed
    }
}

package struct CodexHookMetadata: Hashable {
    package let eventName: String
    package let source: String
    package let sourcePath: String
    package let key: String
    package let currentHash: String
    package let enabled: Bool
    package let handlerType: String
    package let trustStatus: CodexHookTrustStatus
    package let commandOrHandler: String?

    package init(
        eventName: String,
        source: String,
        sourcePath: String,
        key: String,
        currentHash: String,
        enabled: Bool,
        handlerType: String,
        trustStatus: CodexHookTrustStatus,
        commandOrHandler: String?
    ) throws {
        guard !eventName.isBlank,
              !source.isBlank,
              !sourcePath.isBlank,
              !key.isBlank,
              !currentHash.isBlank,
              !handlerType.isBlank
        else {
            throw CodexHookTrustError.malformedListResponse
        }
        self.eventName = eventName
        self.source = source
        self.sourcePath = sourcePath
        self.key = key
        self.currentHash = currentHash
        self.enabled = enabled
        self.handlerType = handlerType
        self.trustStatus = trustStatus
        self.commandOrHandler = commandOrHandler
    }

    package var keyIdentity: CodexHookUTF8Identity {
        CodexHookUTF8Identity(key)
    }

    package var hashIdentity: CodexHookUTF8Identity {
        CodexHookUTF8Identity(currentHash)
    }

    package var selectionIdentity: CodexHookSelectionIdentity {
        CodexHookSelectionIdentity(key: keyIdentity, hash: hashIdentity)
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.metadataIdentity == rhs.metadataIdentity
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(metadataIdentity)
    }

    package var metadataIdentity: CodexHookMetadataIdentity {
        CodexHookMetadataIdentity(
            eventName: CodexHookUTF8Identity(eventName),
            source: CodexHookUTF8Identity(source),
            sourcePath: CodexHookUTF8Identity(sourcePath),
            selection: selectionIdentity,
            enabled: enabled,
            handlerType: CodexHookUTF8Identity(handlerType),
            trustStatus: trustStatus,
            commandOrHandler: commandOrHandler.map(CodexHookUTF8Identity.init)
        )
    }
}

package struct CodexHookInventory: Hashable {
    private static let maxHookCount = 4096
    private static let maxDiagnosticCount = 1024
    private static let maxFieldUTF8Bytes = 256 * 1024
    private static let maxInventoryUTF8Bytes = 4 * 1024 * 1024

    package let executionCWD: String
    package let hooks: [CodexHookMetadata]
    package let warnings: [String]

    package init(
        executionCWD: String,
        hooks: [CodexHookMetadata],
        warnings: [String] = []
    ) throws {
        let standardizedCWD = Self.standardizedPath(executionCWD)
        guard !standardizedCWD.isBlank else {
            throw CodexHookTrustError.malformedListResponse
        }

        var uniqueHooks: [CodexHookMetadata] = []
        for hook in hooks {
            if let existing = uniqueHooks.first(where: { $0.key == hook.key }) {
                guard existing.keyIdentity == hook.keyIdentity,
                      existing.metadataIdentity == hook.metadataIdentity
                else {
                    throw CodexHookTrustError.malformedListResponse
                }
                continue
            }
            uniqueHooks.append(hook)
        }

        self.executionCWD = standardizedCWD
        self.hooks = uniqueHooks.sorted {
            if $0.keyIdentity == $1.keyIdentity {
                return $0.hashIdentity.lexicographicallyPrecedes($1.hashIdentity)
            }
            return $0.keyIdentity.lexicographicallyPrecedes($1.keyIdentity)
        }
        self.warnings = warnings
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inventoryIdentity == rhs.inventoryIdentity
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(inventoryIdentity)
    }

    package var inventoryIdentity: CodexHookInventoryIdentity {
        CodexHookInventoryIdentity(
            executionCWD: CodexHookUTF8Identity(executionCWD),
            hooks: hooks.map(\.metadataIdentity),
            warnings: warnings.map(CodexHookUTF8Identity.init)
        )
    }

    package var projectHooks: [CodexHookMetadata] {
        hooks.filter { $0.source == "project" }
    }

    package var unresolvedProjectHooks: [CodexHookMetadata] {
        projectHooks.filter { !$0.trustStatus.isResolved }
    }

    package func validatesUnresolvedProjectHooks(
        for candidates: [CodexHookTrustCandidate]
    ) -> Bool {
        guard !candidates.isEmpty else { return false }
        var selectedKeys = Set<CodexHookUTF8Identity>()
        for candidate in candidates {
            guard candidate.isValid,
                  selectedKeys.insert(candidate.keyIdentity).inserted,
                  let hook = unresolvedProjectHooks.first(where: { $0.keyIdentity == candidate.keyIdentity }),
                  hook.hashIdentity == candidate.hashIdentity
            else {
                return false
            }
        }
        return true
    }

    package func verifies(_ candidates: [CodexHookTrustCandidate]) -> Bool {
        candidates.allSatisfy { candidate in
            projectHooks.contains {
                $0.selectionIdentity == candidate.selectionIdentity && $0.trustStatus.isResolved
            }
        }
    }

    package var fingerprint: String {
        var data = Data()
        Self.appendLengthPrefixed(executionCWD, to: &data)
        for hook in hooks {
            Self.appendLengthPrefixed(hook.key, to: &data)
            Self.appendLengthPrefixed(hook.currentHash, to: &data)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    package static func decode(result: [String: Any], executionCWD: String) throws -> Self {
        guard executionCWD.utf8.count <= maxFieldUTF8Bytes,
              let entries = result["data"] as? [[String: Any]],
              entries.count == 1,
              let entry = entries.first,
              let rawEntryCWD = entry["cwd"] as? String,
              !rawEntryCWD.isBlank,
              rawEntryCWD.utf8.count <= maxFieldUTF8Bytes
        else {
            throw CodexHookTrustError.malformedListResponse
        }

        let standardizedExpectedCWD = standardizedPath(executionCWD)
        guard !standardizedExpectedCWD.isBlank,
              standardizedPath(rawEntryCWD) == standardizedExpectedCWD,
              let rawHooks = entry["hooks"] as? [[String: Any]],
              let errors = entry["errors"] as? [String],
              let warnings = entry["warnings"] as? [String]
        else {
            throw CodexHookTrustError.malformedListResponse
        }

        guard rawHooks.count <= maxHookCount,
              errors.count <= maxDiagnosticCount,
              warnings.count <= maxDiagnosticCount
        else {
            throw CodexHookTrustError.malformedListResponse
        }

        var inventoryUTF8Bytes = 0
        try addInventoryUTF8Bytes(rawEntryCWD, total: &inventoryUTF8Bytes)
        for error in errors {
            try addInventoryUTF8Bytes(error, total: &inventoryUTF8Bytes)
        }
        for warning in warnings {
            try addInventoryUTF8Bytes(warning, total: &inventoryUTF8Bytes)
        }

        guard errors.isEmpty else {
            throw CodexHookTrustError.discoveryFailed(cwdErrors: errors)
        }
        let hooks = try rawHooks.map(Self.decodeHook)
        for hook in hooks {
            var fields = [
                hook.eventName,
                hook.source,
                hook.sourcePath,
                hook.key,
                hook.currentHash,
                hook.handlerType
            ]
            if let commandOrHandler = hook.commandOrHandler {
                fields.append(commandOrHandler)
            }
            for field in fields {
                try addInventoryUTF8Bytes(field, total: &inventoryUTF8Bytes)
            }
        }
        return try Self(
            executionCWD: standardizedExpectedCWD,
            hooks: hooks,
            warnings: warnings
        )
    }

    private static func addInventoryUTF8Bytes(
        _ value: String,
        total: inout Int
    ) throws {
        let count = value.utf8.count
        guard count <= maxFieldUTF8Bytes,
              total <= maxInventoryUTF8Bytes - count
        else {
            throw CodexHookTrustError.malformedListResponse
        }
        total += count
    }

    private static func decodeHook(_ raw: [String: Any]) throws -> CodexHookMetadata {
        guard let eventName = raw["eventName"] as? String,
              let source = raw["source"] as? String,
              let sourcePath = raw["sourcePath"] as? String,
              let key = raw["key"] as? String,
              let currentHash = raw["currentHash"] as? String,
              let enabled = raw["enabled"] as? Bool,
              let rawTrustStatus = raw["trustStatus"] as? String,
              let handlerType = raw["handlerType"] as? String
        else {
            throw CodexHookTrustError.malformedListResponse
        }

        let command: String?
        if let rawCommand = raw["command"] {
            if rawCommand is NSNull {
                command = nil
            } else if let rawCommand = rawCommand as? String {
                command = rawCommand
            } else {
                throw CodexHookTrustError.malformedListResponse
            }
        } else {
            command = nil
        }

        return try CodexHookMetadata(
            eventName: eventName,
            source: source,
            sourcePath: sourcePath,
            key: key,
            currentHash: currentHash,
            enabled: enabled,
            handlerType: handlerType,
            trustStatus: CodexHookTrustStatus(protocolValue: rawTrustStatus),
            commandOrHandler: command
        )
    }

    private static func standardizedPath(_ path: String) -> String {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func appendLengthPrefixed(_ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        var length = UInt64(bytes.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(bytes)
    }
}

package struct CodexHookTrustCandidate: Hashable {
    package let key: String
    package let currentHash: String

    package var keyIdentity: CodexHookUTF8Identity {
        CodexHookUTF8Identity(key)
    }

    package var hashIdentity: CodexHookUTF8Identity {
        CodexHookUTF8Identity(currentHash)
    }

    package var selectionIdentity: CodexHookSelectionIdentity {
        CodexHookSelectionIdentity(key: keyIdentity, hash: hashIdentity)
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selectionIdentity == rhs.selectionIdentity
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(selectionIdentity)
    }

    package var isValid: Bool {
        !key.isBlank && !currentHash.isBlank
    }

    package init(
        key: String,
        currentHash: String
    ) {
        self.key = key
        self.currentHash = currentHash
    }
}

package enum CodexHookTrustError: Error, LocalizedError {
    case unsupportedMethod(method: String)
    case malformedListResponse
    case discoveryFailed(cwdErrors: [String])
    case inventoryChanged(replacement: CodexHookInventory)
    case batchWriteFailed
    case postWriteVerificationFailed(latest: CodexHookInventory?)
    case cancelled

    package var errorDescription: String? {
        switch self {
        case let .unsupportedMethod(method):
            "Codex does not support the required \(method) hook-trust operation. Update Codex and retry."
        case .malformedListResponse:
            "Codex hook discovery returned an invalid result. Retry hook discovery."
        case let .discoveryFailed(cwdErrors):
            "Codex reported \(cwdErrors.count) hook discovery error(s). Review the project hook configuration and retry."
        case .inventoryChanged:
            "The project hook inventory changed before approval. Review the refreshed inventory and retry."
        case .batchWriteFailed:
            "Codex could not persist hook trust. Retry approval."
        case .postWriteVerificationFailed:
            "Codex could not verify hook trust after writing it. Review the current inventory and retry."
        case .cancelled:
            "The Codex hook-trust operation was cancelled. Retry when ready."
        }
    }
}

private extension String {
    var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
