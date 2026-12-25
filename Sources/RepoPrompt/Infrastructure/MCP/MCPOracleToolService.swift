import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

@MainActor
enum MCPOracleToolService {
    typealias ChatSendOperation = @Sendable () async throws -> [String: Value]
    typealias ExportOracleResponse = @MainActor @Sendable (OracleExportRequest) async throws -> OracleExportFile

    static func validateChatLog(_ args: [String: Value]) throws {
        let allowedArgs: Set = ["chat_id", "limit", "include_user", "page"]
        let unsupported = args.keys
            .filter { !$0.hasPrefix("_") && !allowedArgs.contains($0) }
            .sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams(
                "oracle_chat_log only accepts: chat_id, limit, include_user, page. Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }

        if let limitValue = args["limit"] {
            guard case .int = limitValue else {
                throw MCPError.invalidParams("limit must be an integer")
            }
        }
        if let includeUserValue = args["include_user"] {
            guard case .bool = includeUserValue else {
                throw MCPError.invalidParams("include_user must be a boolean")
            }
        }
        try validateExplicitChatID(args)
        _ = try OracleLogPage.parseReadRequest(args, headless: false)
    }

    static func exportSettledOracleResponse(
        _ reply: [String: Value], export: ExportOracleResponse, request: OracleExportRequest
    ) async throws -> [String: Value] {
        var result = reply
        let cancellationNotice = Value.string(
            "Oracle export cancelled; output may remain. Recover the settled result using the returned lane chat IDs."
        )
        if Task.isCancelled, request.groupResult != nil {
            result["oracle_export_error"] = cancellationNotice
            return result
        }
        do {
            let export = try await export(request)
            result["oracle_export_path"] = .string(export.path)
            result["oracle_export_instruction"] = .string(export.instruction)
        } catch is CancellationError {
            guard request.groupResult != nil else { throw CancellationError() }
            result["oracle_export_error"] = cancellationNotice
        } catch let failure as MCPFileToolAuthorityFailure {
            // A revoked caller cannot receive a settled response or recovery handles.
            throw failure
        } catch {
            // Export may have written output before failing. Keep response truth and
            // recovery handles without exposing arbitrary exporter error details.
            result["oracle_export_error"] = .string(
                "Oracle export failed; output may remain. Recover the settled result using the returned chat IDs."
            )
        }
        return result
    }

    static func decodeOracleGroupResultForExport(_ result: [String: Value]) throws -> OracleGroupResult? {
        guard result["oracle_group_id"] != nil else { return nil }
        do {
            let data = try JSONEncoder().encode(result)
            return try JSONDecoder().decode(OracleGroupResult.self, from: data)
        } catch {
            throw MCPError.internalError(
                "Oracle returned an invalid grouped result for export: \(error.localizedDescription)"
            )
        }
    }

    static func parseExportResponseFlag(_ args: [String: Value]) throws -> Bool {
        guard let value = args["export_response"] else { return false }
        guard let boolValue = value.boolValue else {
            throw MCPError.invalidParams("export_response must be a boolean")
        }
        return boolValue
    }

    private static let oracleArgumentNames = [
        "message", "mode", "chat_id", "new_chat", "model", OracleAdditionalOraclesContract.argumentName, OracleAttachmentContract.argumentName, "export_response"
    ]

    /// The deprecated `images` alias is accepted but deliberately not listed, so the error steers
    /// callers to `attachments`.
    private static let acceptedOracleArgumentNames = Set(oracleArgumentNames + [
        OracleAttachmentContract.legacyImagesArgumentName
    ])

    static func validateOracleArguments(toolName: String, args: [String: Value]) throws {
        let unsupported = args.keys
            .filter { !$0.hasPrefix("_") && !acceptedOracleArgumentNames.contains($0) }
            .sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams(
                "\(toolName) only accepts: \(oracleArgumentNames.joined(separator: ", ")). Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }
    }

    static func parseOracleModelOverride(_ value: Value?) throws -> String? {
        guard let value else { return nil }
        guard case let .string(raw) = value else {
            throw MCPError.invalidParams("model must be a string")
        }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              normalized.count <= OracleRosterContract.maximumModelIdentifierLength
        else {
            throw MCPError.invalidParams(
                "model must be non-empty and at most \(OracleRosterContract.maximumModelIdentifierLength) characters"
            )
        }
        return normalized
    }

    static func validateCommonOracleArgs(_ args: [String: Value]) throws {
        let message = (args["message"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            throw MCPError.invalidParams("message cannot be empty")
        }

        let modeRaw = args["mode"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "chat"
        guard ["chat", "plan", "review"].contains(modeRaw) else {
            throw MCPError.invalidParams("Invalid mode: \(modeRaw). Valid modes: chat, plan, review")
        }

        try validateExplicitChatID(args)
        if let newChatValue = args["new_chat"], newChatValue.boolValue == nil {
            throw MCPError.invalidParams("new_chat must be a boolean")
        }
    }

    private static func validateExplicitChatID(_ args: [String: Value]) throws {
        if let chatIDValue = args["chat_id"] {
            guard let chatIDRaw = chatIDValue.stringValue else {
                throw MCPError.invalidParams("chat_id must be a string")
            }
            guard !chatIDRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MCPError.invalidParams("chat_id cannot be empty when provided")
            }
        }
    }

    static func loadOracleImages(_ requests: [OracleAttachmentRequest], store: WorkspaceFileContextStore, lookupContext: WorkspaceLookupContext, sessionAttachmentPaths: [String]) async throws -> [OracleAttachment] {
        guard !requests.isEmpty else { return [] }
        let storeRoots = await store.rootRefs(scope: lookupContext.rootScope)
        let representedPhysicalPaths = Set(storeRoots.map(\.standardizedFullPath))
        let namespace = lookupContext.exactFileNamespace(storeRoots: storeRoots)

        // Pure in-memory projection: merge every represented binding's logical aliases under
        // its physical root. Root capture itself runs off the main actor inside
        // deriveAuthorityDetached, and a root that fails to capture is isolated so it only
        // fails the image requests that actually resolve under it.
        var physicalRootOrder: [String] = []
        var logicalRootsByPhysicalPath: [String: [String]] = [:]
        for binding in namespace.rootBindings
            where representedPhysicalPaths.contains(binding.lookupRoot.standardizedFullPath)
        {
            let physicalRootPath = binding.lookupRoot.standardizedFullPath
            if logicalRootsByPhysicalPath[physicalRootPath] == nil {
                physicalRootOrder.append(physicalRootPath)
                logicalRootsByPhysicalPath[physicalRootPath] = []
            }
            for logicalRootPath in [physicalRootPath] + binding.clientRoots.map(\.standardizedFullPath)
                where !(logicalRootsByPhysicalPath[physicalRootPath] ?? []).contains(logicalRootPath)
            {
                logicalRootsByPhysicalPath[physicalRootPath]?.append(logicalRootPath)
            }
        }
        let rootSpecs = physicalRootOrder.map {
            OracleImageRootSpec(
                physicalRootPath: $0,
                logicalRootPaths: logicalRootsByPhysicalPath[$0] ?? [$0]
            )
        }
        do {
            let authority = try await OracleAttachmentLoader.deriveAuthorityDetached(
                rootSpecs: rootSpecs,
                sessionAttachmentPaths: sessionAttachmentPaths
            )
            return try await OracleAttachmentLoader.loadDetached(
                requests: requests,
                authority: authority
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
    }
}
