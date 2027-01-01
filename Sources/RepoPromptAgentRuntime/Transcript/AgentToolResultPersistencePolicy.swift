import Foundation
import RepoPromptDomainRuntime

package struct AgentSanitizedToolResult: Equatable {
    package let text: String
    package let resultJSON: String?
    package let toolIsError: Bool?
    package let persistedStatusWord: String
    package let transcriptStatus: AgentTranscriptToolStatus
    package let summaryOnly: Bool
    package let processID: String?
    package let exitCode: Int?
    package let preservesRawPayload: Bool

    package var shouldRetainEphemeralRawPayload: Bool {
        !preservesRawPayload && summaryOnly
    }

    package init(
        text: String,
        resultJSON: String?,
        toolIsError: Bool?,
        persistedStatusWord: String,
        transcriptStatus: AgentTranscriptToolStatus,
        summaryOnly: Bool,
        processID: String?,
        exitCode: Int?,
        preservesRawPayload: Bool
    ) {
        self.text = text
        self.resultJSON = resultJSON
        self.toolIsError = toolIsError
        self.persistedStatusWord = persistedStatusWord
        self.transcriptStatus = transcriptStatus
        self.summaryOnly = summaryOnly
        self.processID = processID
        self.exitCode = exitCode
        self.preservesRawPayload = preservesRawPayload
    }
}

package struct AgentSanitizedTranscriptMetrics: Equatable {
    package let transcript: AgentTranscript
    package let sanitizedActivityCount: Int
    package let reusedTurnCount: Int

    package init(
        transcript: AgentTranscript,
        sanitizedActivityCount: Int,
        reusedTurnCount: Int
    ) {
        self.transcript = transcript
        self.sanitizedActivityCount = sanitizedActivityCount
        self.reusedTurnCount = reusedTurnCount
    }
}

package struct AgentPersistedToolResultSummary: Equatable {
    package let resultJSON: String
    package let statusWord: String
    package let transcriptStatus: AgentTranscriptToolStatus
    package let toolIsError: Bool?
    package let processID: String?
    package let exitCode: Int?
    package let summaryText: String
    package let summaryOnly: Bool

    package init(
        resultJSON: String,
        statusWord: String,
        transcriptStatus: AgentTranscriptToolStatus,
        toolIsError: Bool?,
        processID: String?,
        exitCode: Int?,
        summaryText: String,
        summaryOnly: Bool
    ) {
        self.resultJSON = resultJSON
        self.statusWord = statusWord
        self.transcriptStatus = transcriptStatus
        self.toolIsError = toolIsError
        self.processID = processID
        self.exitCode = exitCode
        self.summaryText = summaryText
        self.summaryOnly = summaryOnly
    }
}

package struct AgentToolResultRetentionInspection: Equatable {
    package let isToolResult: Bool
    package let summaryOnly: Bool?
    package let preservesRawPayload: Bool?
    package let retainsEphemeralRawPayload: Bool
    package let retainedPayload: String?
    package let rawPayloadByteCount: Int
    package let persistedPayloadByteCount: Int?

    package init(
        isToolResult: Bool,
        summaryOnly: Bool?,
        preservesRawPayload: Bool?,
        retainsEphemeralRawPayload: Bool,
        retainedPayload: String?,
        rawPayloadByteCount: Int,
        persistedPayloadByteCount: Int?
    ) {
        self.isToolResult = isToolResult
        self.summaryOnly = summaryOnly
        self.preservesRawPayload = preservesRawPayload
        self.retainsEphemeralRawPayload = retainsEphemeralRawPayload
        self.retainedPayload = retainedPayload
        self.rawPayloadByteCount = rawPayloadByteCount
        self.persistedPayloadByteCount = persistedPayloadByteCount
    }
}

package enum AgentToolResultSanitizationPurpose {
    case runtimePresentation
    case persistentStorage
}

/// Durable tool-result persistence for every ACP provider. The `cursorACP*` symbols are
/// named for the first provider that used them; recognition is content-based on the
/// canonical `acp_status` payload produced by `ACPToolUpdateResultAdapter`, so Cursor,
/// Grok Build, and future ACP providers share this policy.
package enum AgentToolResultPersistencePolicy {
    package static let maxPersistedToolSummaryBytes = 2048
    private static let cursorACPPersistedDiffBytesLimit = 1200
    private static let cursorACPFallbackPersistedDiffBytesLimit = 600
    private static let cursorACPGeneratedDiffInputBytesLimit = AgentToolDiffLimits.generatedDiffInputBytesLimit
    private static let cursorACPGeneratedDiffInputLineLimit = AgentToolDiffLimits.generatedDiffInputLineLimit
    private static let promptExportFileMetadataLimit = 12

    package static func sanitizeItem(_ item: AgentChatItem) -> AgentChatItem {
        guard let sanitized = sanitizedToolResult(for: item) else { return item }
        var updated = item
        updated.text = sanitized.text
        updated.toolResultJSON = sanitized.resultJSON
        updated.toolIsError = sanitized.toolIsError
        return updated
    }

    package static func sanitizedToolResult(
        for item: AgentChatItem,
        toolExecution: AgentTranscriptToolExecution? = nil,
        context: AgentToolResultProcessingContext? = nil
    ) -> AgentSanitizedToolResult? {
        guard item.kind == .toolResult else { return nil }
        let normalizedToolName = normalizedToolName(item.toolName)
        let rawResultJSON = item.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preservedText = rawResultJSON?.isEmpty == false ? rawResultJSON! : item.text
        if normalizedToolName == "ask_user" || normalizedToolName == "ask_user_question" {
            let execution = toolExecution ?? AgentTranscriptToolNormalizer.toolExecution(for: item, context: context)
            let status = execution?.status ?? AgentTranscriptToolNormalizer.status(for: item, context: context)
            let statusWord = AgentTranscriptToolStatusSemantics.persistedStatusWord(from: status)
            return AgentSanitizedToolResult(
                text: preservedText,
                resultJSON: item.toolResultJSON,
                toolIsError: item.toolIsError,
                persistedStatusWord: statusWord,
                transcriptStatus: status,
                summaryOnly: false,
                processID: execution?.processID,
                exitCode: execution?.exitCode,
                preservesRawPayload: true
            )
        }

        if normalizedToolName == "agent_run" || normalizedToolName == "agent_explore" {
            let rawObject = jsonObject(from: rawResultJSON, context: context)
            let statusWord = normalizedAgentRunStatusWord(AgentToolResultProcessingContext.stringValue(rawObject, keys: ["status"])) ?? "unknown"
            let transcriptStatus = transcriptStatusForAgentRunStatusWord(statusWord)
            let summaryJSON = agentRunSummaryJSON(normalizedToolName: normalizedToolName, statusWord: statusWord, rawObject: rawObject)
            let text = summaryJSON ?? minimalResultJSON(statusWord: statusWord)
            return AgentSanitizedToolResult(
                text: text,
                resultJSON: summaryJSON ?? minimalResultJSON(statusWord: statusWord),
                toolIsError: item.toolIsError,
                persistedStatusWord: statusWord,
                transcriptStatus: transcriptStatus,
                summaryOnly: true,
                processID: nil,
                exitCode: nil,
                preservesRawPayload: false
            )
        }

        let execution = toolExecution ?? AgentTranscriptToolNormalizer.toolExecution(for: item, context: context)
        func executionStatusWord(
            rawObject: [String: Any]?,
            precomputedBashMetadata: BashToolResultParser.Metadata? = nil
        ) -> String {
            if normalizedToolName != "bash", let executionStatus = execution?.status, executionStatus != .unknown {
                return AgentTranscriptToolStatusSemantics.persistedStatusWord(from: executionStatus)
            }
            return derivedStatusWord(
                normalizedToolName: normalizedToolName, rawResultJSON: rawResultJSON,
                rawObject: rawObject, executionStatus: execution?.status,
                toolIsError: item.toolIsError, context: context,
                precomputedBashMetadata: precomputedBashMetadata
            )
        }
        if normalizedToolName == "prompt",
           let rawObject = jsonObject(from: rawResultJSON, context: context),
           let promptExportJSON = promptExportMetadataJSON(rawObject: rawObject)
        {
            let statusWord = executionStatusWord(rawObject: rawObject)
            let status = AgentTranscriptToolStatusSemantics.transcriptStatus(fromNormalizedStatusWord: statusWord)
            return AgentSanitizedToolResult(
                text: promptExportJSON,
                resultJSON: promptExportJSON,
                toolIsError: persistedToolIsError(
                    normalizedToolName: normalizedToolName,
                    status: status,
                    original: item.toolIsError
                ),
                persistedStatusWord: statusWord,
                transcriptStatus: status,
                summaryOnly: false,
                processID: execution?.processID,
                exitCode: execution?.exitCode,
                preservesRawPayload: true
            )
        }

        let requiresStructuredSummaryDetails = normalizedToolName == "apply_edits"
            || normalizedToolName == "apply_patch"
            || normalizedToolName == "agent_run"
            || normalizedToolName == "agent_explore"
            || normalizedToolName == "agent_manage"
            || normalizedToolName == "ask_oracle"
            || normalizedToolName == "oracle_chat_log"
            || normalizedToolName == "oracle_send"
            || normalizedToolName == "context_builder"
        // Exact byte search: Foundation's `StringProtocol.contains` walks grapheme
        // clusters and costs seconds per multi-megabyte payload on every sanitation
        // pass (REPOPROMPT-1D1 / -78 / -1D7 / -1DB).
        let looksLikeCursorACPPayload = rawResultJSON.map { containsUTF8Literal($0, "\"acp_status\"") } == true
        let needsRawObjectFallbacks =
            requiresStructuredSummaryDetails
                || looksLikeCursorACPPayload
                || (normalizedToolName != "bash" && execution == nil)
                || (normalizedToolName != "bash" && execution?.status == .unknown)
                || (normalizedToolName != "bash" && execution?.processID == nil)
                || (normalizedToolName != "bash" && execution?.exitCode == nil)
        let rawObject = needsRawObjectFallbacks ? jsonObject(from: rawResultJSON, context: context) : nil
        let shouldParseBashMetadata = normalizedToolName == "bash"
        let bashMetadata = shouldParseBashMetadata
            ? BashToolResultParser.parseMetadata(raw: rawResultJSON, context: context)
            : nil
        let statusWord: String = {
            if ["ask_oracle", "oracle_chat_log"].contains(normalizedToolName ?? ""),
               AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(rawObject), rawObject?["oracle_results"] == nil
            {
                return item.toolIsError == true ? "failed" : "completed"
            }
            return executionStatusWord(rawObject: rawObject, precomputedBashMetadata: bashMetadata)
        }()
        let status = AgentTranscriptToolStatusSemantics.transcriptStatus(fromNormalizedStatusWord: statusWord)
        let rawOutputObject = rawObject?["rawOutput"] as? [String: Any]
        let processID = execution?.processID
            ?? bashMetadata?.processID
            ?? AgentToolResultProcessingContext.stringValue(rawObject, keys: ["processId", "process_id"])
            ?? AgentToolResultProcessingContext.stringValue(rawOutputObject, keys: ["processId", "process_id"])
            ?? bashTextProcessID(from: rawResultJSON, context: context)
        let exitCode = execution?.exitCode
            ?? bashMetadata?.exitCode
            ?? AgentToolResultProcessingContext.intValue(rawObject, keys: ["exitCode", "exit_code", "code"])
            ?? AgentToolResultProcessingContext.intValue(rawOutputObject, keys: ["exitCode", "exit_code", "code"])
            ?? bashTextExitCode(from: rawResultJSON, context: context)
        let summaryJSON = sanitizedSummaryJSON(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: processID,
            exitCode: exitCode,
            rawObject: rawObject,
            argsJSON: item.toolArgsJSON,
            context: context
        )
        let persistedToolIsError = persistedToolIsError(
            normalizedToolName: normalizedToolName,
            status: status,
            original: item.toolIsError
        )
        let text = summaryJSON ?? minimalResultJSON(statusWord: statusWord)
        return AgentSanitizedToolResult(
            text: text,
            resultJSON: summaryJSON ?? minimalResultJSON(statusWord: statusWord),
            toolIsError: persistedToolIsError,
            persistedStatusWord: statusWord,
            transcriptStatus: status,
            summaryOnly: true,
            processID: processID,
            exitCode: exitCode,
            preservesRawPayload: false
        )
    }

    package static func inspectRetention(
        for item: AgentChatItem,
        toolExecution: AgentTranscriptToolExecution? = nil,
        context: AgentToolResultProcessingContext? = nil
    ) -> AgentToolResultRetentionInspection {
        let raw = item.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard item.kind == .toolResult else {
            return AgentToolResultRetentionInspection(
                isToolResult: false,
                summaryOnly: nil,
                preservesRawPayload: nil,
                retainsEphemeralRawPayload: false,
                retainedPayload: nil,
                rawPayloadByteCount: raw.utf8.count,
                persistedPayloadByteCount: nil
            )
        }
        guard let sanitized = sanitizedToolResult(for: item, toolExecution: toolExecution, context: context) else {
            return AgentToolResultRetentionInspection(
                isToolResult: true,
                summaryOnly: nil,
                preservesRawPayload: nil,
                retainsEphemeralRawPayload: false,
                retainedPayload: nil,
                rawPayloadByteCount: raw.utf8.count,
                persistedPayloadByteCount: nil
            )
        }
        let persisted = sanitized.resultJSON?.trimmingCharacters(in: .whitespacesAndNewlines)
        let retainedPayload: String? = {
            guard sanitized.shouldRetainEphemeralRawPayload,
                  !raw.isEmpty,
                  raw != (persisted ?? "")
            else {
                return nil
            }
            return raw
        }()
        return AgentToolResultRetentionInspection(
            isToolResult: true,
            summaryOnly: sanitized.summaryOnly,
            preservesRawPayload: sanitized.preservesRawPayload,
            retainsEphemeralRawPayload: retainedPayload != nil,
            retainedPayload: retainedPayload,
            rawPayloadByteCount: raw.utf8.count,
            persistedPayloadByteCount: persisted?.utf8.count
        )
    }

    package static func retainedEphemeralRawPayload(
        for item: AgentChatItem,
        toolExecution: AgentTranscriptToolExecution? = nil,
        context: AgentToolResultProcessingContext? = nil
    ) -> String? {
        inspectRetention(for: item, toolExecution: toolExecution, context: context).retainedPayload
    }

    package static func shouldRetainEphemeralRawPayload(for item: AgentChatItem) -> Bool {
        retainedEphemeralRawPayload(for: item) != nil
    }

    package static func persistedToolResultSummary(
        for item: AgentChatItem,
        toolExecution: AgentTranscriptToolExecution? = nil,
        rawResultTextFallback: String? = nil,
        context: AgentToolResultProcessingContext? = nil
    ) -> AgentPersistedToolResultSummary? {
        guard item.kind == .toolResult else { return nil }
        let generatedExecution = toolExecution ?? AgentTranscriptToolNormalizer.toolExecution(for: item, context: context)
        let normalizedToolName = normalizedToolName(generatedExecution?.toolName ?? item.toolName)
        let rawCandidates = storageRawPayloadCandidates(
            executionResultJSON: generatedExecution?.resultJSON,
            itemResultJSON: item.toolResultJSON,
            textFallback: rawResultTextFallback ?? item.text
        )
        var sourceItem = item
        if let rawPayload = firstStorageRawPayload(from: rawCandidates) {
            sourceItem.toolResultJSON = rawPayload
            sourceItem.text = rawPayload
        }
        let sanitized = sanitizedToolResult(
            for: sourceItem,
            toolExecution: generatedExecution,
            context: context
        )
        let transcriptStatus = sanitized?.transcriptStatus
            ?? generatedExecution?.status
            ?? AgentTranscriptToolNormalizer.status(for: sourceItem, context: context)
        let statusWord = sanitized?.persistedStatusWord
            ?? AgentTranscriptToolStatusSemantics.persistedStatusWord(from: transcriptStatus)
        let processID = storageSafeMetadataString(sanitized?.processID ?? generatedExecution?.processID)
        let exitCode = sanitized?.exitCode ?? generatedExecution?.exitCode
        let renderSummary = storageSafeRenderSummary(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            rawResultJSONCandidates: rawCandidates,
            argsJSON: sourceItem.toolArgsJSON ?? generatedExecution?.argsJSON,
            context: context,
            allowExistingSummaryOnly: generatedExecution?.summaryOnly == true
        )
        let summaryText = renderSummary?.inlineSummaryText ?? storageSafeSummaryText(
            normalizedToolName: normalizedToolName,
            toolName: generatedExecution?.toolName ?? item.toolName,
            status: transcriptStatus,
            rawResultJSONCandidates: rawCandidates,
            argsJSON: sourceItem.toolArgsJSON,
            context: context
        )
        let fallbackWithMetadata = minimalResultJSON(
            statusWord: statusWord,
            normalizedToolName: normalizedToolName,
            processID: processID,
            exitCode: exitCode,
            summaryText: summaryText,
            renderSummary: renderSummary
        )
        let cursorACPStructuredSummary = storageSafeCursorACPStructuredSummary(
            sanitized?.resultJSON,
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: processID,
            exitCode: exitCode,
            context: context
        )
        // ask_user args are dropped from storage below, and its card shows only questions and
        // answers, so keep a bounded record of both in the persisted result.
        let askUserExchangeSummary: String? = {
            guard normalizedToolName == "ask_user" || normalizedToolName == "ask_user_question" else { return nil }
            return AgentAskUserTranscriptExchange.decode(
                argsJSON: sourceItem.toolArgsJSON ?? generatedExecution?.argsJSON,
                resultJSON: sourceItem.toolResultJSON
            )?.persistedResultJSON(
                statusWord: statusWord,
                summaryText: summaryText,
                byteBudget: maxPersistedToolSummaryBytes
            )
        }()
        let allowedStructuredSummary: String? = {
            let allowedTools: Set = [
                "apply_edits",
                "ask_oracle",
                "oracle_send",
                "context_builder"
            ]
            guard let normalizedToolName,
                  let resultJSON = sanitized?.resultJSON,
                  !exceedsPersistedToolSummaryBudget(resultJSON)
            else {
                return nil
            }
            if allowedTools.contains(normalizedToolName) {
                return resultJSON
            }
            if normalizedToolName == "agent_manage",
               let object = jsonObject(from: resultJSON, context: context),
               let countSummary = agentManageCountSummaryJSON(statusWord: statusWord, rawObject: object),
               !exceedsPersistedToolSummaryBudget(countSummary)
            {
                return countSummary
            }
            return nil
        }()
        let promptExportStructuredMetadata: String? = {
            guard normalizedToolName == "prompt",
                  let resultJSON = sanitized?.resultJSON,
                  sanitized?.summaryOnly == false,
                  !exceedsPersistedToolSummaryBudget(resultJSON)
            else {
                return nil
            }
            return resultJSON
        }()
        let resultJSON = promptExportStructuredMetadata
            ?? askUserExchangeSummary
            ?? cursorACPStructuredSummary
            ?? allowedStructuredSummary
            ?? (
                exceedsPersistedToolSummaryBudget(fallbackWithMetadata)
                    ? minimalResultJSON(statusWord: statusWord, normalizedToolName: normalizedToolName)
                    : fallbackWithMetadata
            )
        return AgentPersistedToolResultSummary(
            resultJSON: resultJSON,
            statusWord: statusWord,
            transcriptStatus: transcriptStatus,
            toolIsError: sanitized?.toolIsError ?? generatedExecution?.toolIsError ?? item.toolIsError,
            processID: processID,
            exitCode: exitCode,
            summaryText: summaryText,
            summaryOnly: promptExportStructuredMetadata == nil
        )
    }

    private static func storageRawPayloadCandidates(
        executionResultJSON: String?,
        itemResultJSON: String?,
        textFallback: String?
    ) -> [String?] {
        [executionResultJSON, itemResultJSON, textFallback]
    }

    private static func firstStorageRawPayload(from candidates: [String?]) -> String? {
        for candidate in candidates {
            guard let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }
            return value
        }
        return nil
    }

    private static func promptExportMetadataJSON(rawObject: [String: Any]) -> String? {
        guard trimmedStorageString(AgentToolResultProcessingContext.stringValue(rawObject, keys: ["op"]))?.lowercased() == "export",
              let rawExport = rawObject["export"] as? [String: Any],
              let path = storageSafeMetadataString(AgentToolResultProcessingContext.stringValue(rawExport, keys: ["path"])),
              let tokens = AgentToolResultProcessingContext.intValue(rawExport, keys: ["tokens"]),
              let bytes = AgentToolResultProcessingContext.intValue(rawExport, keys: ["bytes"])
        else { return nil }

        let coreExportObject: [String: Any] = [
            "path": path,
            "tokens": tokens,
            "bytes": bytes
        ]
        let cappedFiles = promptExportFileMetadata(rawExport["files"] as? [[String: Any]], limit: promptExportFileMetadataLimit)
        let copyPreset = promptExportCopyPresetMetadata(rawExport["copy_preset"] as? [String: Any])
        let reducedCopyPreset = copyPreset.map { promptExportCopyPresetMetadataWithoutKind($0) }
        var candidates: [([String: Any], [[String: Any]])] = []
        if let copyPreset {
            var exportObject = coreExportObject
            exportObject["copy_preset"] = copyPreset
            candidates.append((exportObject, cappedFiles))
            candidates.append((exportObject, []))
        }
        if let reducedCopyPreset {
            var exportObject = coreExportObject
            exportObject["copy_preset"] = reducedCopyPreset
            candidates.append((exportObject, []))
        }
        candidates.append((coreExportObject, cappedFiles))
        candidates.append((coreExportObject, []))

        for (exportObject, files) in candidates {
            guard let json = promptExportMetadataJSONString(exportObject: exportObject, files: files),
                  !exceedsPersistedToolSummaryBudget(json) else { continue }
            return json
        }
        return nil
    }

    private static func promptExportMetadataJSONString(
        exportObject: [String: Any],
        files: [[String: Any]]
    ) -> String? {
        var exportObject = exportObject
        exportObject["files"] = files
        return jsonString(from: [
            "op": "export",
            "export": exportObject
        ])
    }

    private static func promptExportCopyPresetMetadata(_ rawCopyPreset: [String: Any]?) -> [String: Any]? {
        guard let rawCopyPreset,
              let id = storageSafeMetadataString(AgentToolResultProcessingContext.stringValue(rawCopyPreset, keys: ["id"])),
              let name = storageSafeMetadataString(AgentToolResultProcessingContext.stringValue(rawCopyPreset, keys: ["name"])),
              let isBuiltIn = AgentToolResultProcessingContext.boolValue(rawCopyPreset, keys: ["is_built_in", "isBuiltIn"])
        else { return nil }
        var copyPreset: [String: Any] = [
            "id": id,
            "name": name,
            "is_built_in": isBuiltIn
        ]
        if let kind = storageSafeMetadataString(AgentToolResultProcessingContext.stringValue(rawCopyPreset, keys: ["kind"])) {
            copyPreset["kind"] = kind
        }
        return copyPreset
    }

    private static func promptExportCopyPresetMetadataWithoutKind(_ copyPreset: [String: Any]) -> [String: Any] {
        var reduced = copyPreset
        reduced.removeValue(forKey: "kind")
        return reduced
    }

    private static func promptExportFileMetadata(_ rawFiles: [[String: Any]]?, limit: Int) -> [[String: Any]] {
        guard let rawFiles, limit > 0 else { return [] }
        return rawFiles.prefix(limit).compactMap { rawFile in
            guard let path = storageSafeMetadataString(AgentToolResultProcessingContext.stringValue(rawFile, keys: ["path"])),
                  let tokens = AgentToolResultProcessingContext.intValue(rawFile, keys: ["tokens"])
            else { return nil }
            var file: [String: Any] = [
                "path": path,
                "tokens": tokens,
                "render_mode": storageSafeMetadataString(AgentToolResultProcessingContext.stringValue(rawFile, keys: ["render_mode", "renderMode"])) ?? "unknown",
                "is_auto": AgentToolResultProcessingContext.boolValue(rawFile, keys: ["is_auto", "isAuto"]) ?? false
            ]
            if let codemapOrigin = storageSafeMetadataString(AgentToolResultProcessingContext.stringValue(rawFile, keys: ["codemap_origin", "codemapOrigin"])) {
                file["codemap_origin"] = codemapOrigin
            }
            if let pathWithinRoot = storageSafeMetadataString(AgentToolResultProcessingContext.stringValue(rawFile, keys: ["path_within_root", "pathWithinRoot"])) {
                file["path_within_root"] = pathWithinRoot
            }
            return file
        }
    }

    private static func storageSafeCursorACPStructuredSummary(
        _ resultJSON: String?,
        normalizedToolName: String?,
        statusWord: String,
        processID: String?,
        exitCode: Int?,
        context: AgentToolResultProcessingContext?
    ) -> String? {
        guard let resultJSON = resultJSON?.trimmingCharacters(in: .whitespacesAndNewlines),
              !resultJSON.isEmpty,
              let object = jsonObject(from: resultJSON, context: context),
              AgentToolResultProcessingContext.stringValue(object, keys: ["acp_status"]) != nil
        else { return nil }
        if AgentToolResultProcessingContext.boolValue(object, keys: ["summary_only", "summaryOnly"]) == true,
           !exceedsPersistedToolSummaryBudget(resultJSON)
        {
            return resultJSON
        }
        return cursorACPSummaryJSON(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: processID,
            exitCode: exitCode,
            rawObject: object
        )
    }

    package static func sanitizeTranscriptForPersistence(_ transcript: AgentTranscript) -> AgentTranscript {
        sanitizeTranscriptForPersistenceWithMetrics(transcript).transcript
    }

    /// - Parameter context: Leave `nil` or supply a context created with
    ///   `cachesToolExecutions: false`. A context with execution caching enabled can
    ///   hand a repeated activity ID a cached execution derived from another activity.
    package static func sanitizeTranscriptForPersistenceWithMetrics(
        _ transcript: AgentTranscript,
        context: AgentToolResultProcessingContext? = nil
    ) -> AgentSanitizedTranscriptMetrics {
        sanitizeTranscriptWithMetrics(
            transcript,
            previousSanitizedTranscript: nil,
            reusablePrefixTurnCount: nil,
            preservedVisibleToolResultRowIDs: [],
            // A fresh per-pass context memoizes repeated JSON parses within this single
            // snapshot walk. Item-ID execution caching stays disabled so a repeated ID
            // cannot hand one activity a cached execution derived from another.
            context: context ?? AgentToolResultProcessingContext(cachesToolExecutions: false),
            purpose: .persistentStorage
        )
    }

    package static func sanitizeTranscriptWithMetrics(
        _ transcript: AgentTranscript,
        previousSanitizedTranscript: AgentTranscript? = nil,
        reusablePrefixTurnCount: Int? = nil,
        trustedReusablePrefixTurnCount: Int? = nil,
        trustedIncrementalFinalTurnStartSequenceIndex: Int? = nil,
        preservedVisibleToolResultRowIDs: Set<UUID>? = nil,
        context: AgentToolResultProcessingContext? = nil,
        purpose: AgentToolResultSanitizationPurpose = .runtimePresentation
    ) -> AgentSanitizedTranscriptMetrics {
        let reusedTurnCount: Int = switch purpose {
        case .runtimePresentation:
            if let trustedReusablePrefixTurnCount,
               trustedReusablePrefixTurnCount > 0,
               let previousSanitizedTranscript,
               transcript.turns.count >= trustedReusablePrefixTurnCount,
               previousSanitizedTranscript.turns.count >= trustedReusablePrefixTurnCount,
               transcript.turns[trustedReusablePrefixTurnCount - 1].id
               == previousSanitizedTranscript.turns[trustedReusablePrefixTurnCount - 1].id
            {
                trustedReusablePrefixTurnCount
            } else {
                validatedReusablePrefixTurnCount(
                    in: transcript,
                    previousSanitizedTranscript: previousSanitizedTranscript,
                    requestedPrefixTurnCount: reusablePrefixTurnCount
                )
            }
        case .persistentStorage:
            0
        }
        if purpose == .runtimePresentation,
           let trustedIncrementalFinalTurnStartSequenceIndex,
           let previousSanitizedTranscript,
           transcript.turns.count == previousSanitizedTranscript.turns.count,
           reusedTurnCount == max(0, transcript.turns.count - 1),
           let currentFinalTurn = transcript.turns.last,
           let previousFinalTurn = previousSanitizedTranscript.turns.last,
           currentFinalTurn.id == previousFinalTurn.id
        {
            var sanitizedTranscript = transcript
            if let sanitizedActivityCount = sanitizeFinalTurnIncrementally(
                &sanitizedTranscript.turns[sanitizedTranscript.turns.count - 1],
                previousSanitizedTurn: previousFinalTurn,
                startingAtSequenceIndex: trustedIncrementalFinalTurnStartSequenceIndex,
                preservedVisibleToolResultRowIDs: preservedVisibleToolResultRowIDs ?? [],
                context: context
            ) {
                return AgentSanitizedTranscriptMetrics(
                    transcript: sanitizedTranscript,
                    sanitizedActivityCount: sanitizedActivityCount,
                    reusedTurnCount: reusedTurnCount
                )
            }
        }
        let containsSanitizableActivities: Bool = switch purpose {
        case .runtimePresentation:
            containsToolResultActivities(in: transcript)
        case .persistentStorage:
            containsToolExecutionActivities(in: transcript)
        }
        guard containsSanitizableActivities else {
            return AgentSanitizedTranscriptMetrics(
                transcript: transcript,
                sanitizedActivityCount: 0,
                reusedTurnCount: reusedTurnCount
            )
        }
        let preservedRowIDs: Set<UUID> = switch purpose {
        case .runtimePresentation:
            // The Agent Mode VM projection path stays sanitized and visible cards
            // read retained raw payloads from the ephemeral map at render time.
            // Some pipeline callers may still preserve explicit visible row IDs.
            preservedVisibleToolResultRowIDs ?? []
        case .persistentStorage:
            []
        }
        var sanitizedTranscript = transcript
        if reusedTurnCount > 0, let previousSanitizedTranscript {
            sanitizedTranscript.turns.replaceSubrange(
                0 ..< reusedTurnCount,
                with: previousSanitizedTranscript.turns.prefix(reusedTurnCount)
            )
        }
        var sanitizedActivityCount = 0
        for turnIndex in sanitizedTranscript.turns.indices where turnIndex >= reusedTurnCount {
            if purpose == .persistentStorage,
               let cached = persistedTurnSanitizationCache.lookup(sanitizedTranscript.turns[turnIndex])
            {
                sanitizedTranscript.turns[turnIndex] = cached.sanitizedTurn
                sanitizedActivityCount += cached.sanitizedActivityCount
                continue
            }
            let inputTurn = purpose == .persistentStorage ? sanitizedTranscript.turns[turnIndex] : nil
            let turnSanitizedCount = sanitizeTurn(
                &sanitizedTranscript.turns[turnIndex],
                preservedVisibleToolResultRowIDs: preservedRowIDs,
                context: context,
                purpose: purpose
            )
            sanitizedActivityCount += turnSanitizedCount
            if let inputTurn {
                persistedTurnSanitizationCache.store(
                    inputTurn: inputTurn,
                    sanitizedTurn: sanitizedTranscript.turns[turnIndex],
                    sanitizedActivityCount: turnSanitizedCount
                )
            }
        }
        return AgentSanitizedTranscriptMetrics(
            transcript: sanitizedTranscript,
            sanitizedActivityCount: sanitizedActivityCount,
            reusedTurnCount: reusedTurnCount
        )
    }

    private static func sanitizeFinalTurnIncrementally(
        _ turn: inout AgentTranscriptTurn,
        previousSanitizedTurn: AgentTranscriptTurn,
        startingAtSequenceIndex: Int,
        preservedVisibleToolResultRowIDs: Set<UUID>,
        context: AgentToolResultProcessingContext?
    ) -> Int? {
        guard turn.request?.id == previousSanitizedTurn.request?.id,
              turn.responseSpans.count == previousSanitizedTurn.responseSpans.count
        else {
            return nil
        }

        var updatedTurn = turn
        var reachedChangedSuffix = false
        var sanitizedActivityCount = 0

        for spanIndex in updatedTurn.responseSpans.indices {
            let currentSpan = turn.responseSpans[spanIndex]
            let previousSpan = previousSanitizedTurn.responseSpans[spanIndex]
            guard currentSpan.id == previousSpan.id else { return nil }

            if !reachedChangedSuffix {
                let changedActivityIndex = lowerBoundActivityIndex(
                    in: currentSpan.activities,
                    sequenceIndex: startingAtSequenceIndex
                )
                if changedActivityIndex == currentSpan.activities.count {
                    guard currentSpan.activities.count == previousSpan.activities.count,
                          currentSpan.activities.first?.id == previousSpan.activities.first?.id,
                          currentSpan.activities.last?.id == previousSpan.activities.last?.id
                    else {
                        return nil
                    }
                    updatedTurn.responseSpans[spanIndex].activities = previousSpan.activities
                    continue
                }

                guard changedActivityIndex <= previousSpan.activities.count else { return nil }
                if changedActivityIndex > 0 {
                    guard currentSpan.activities[changedActivityIndex - 1].id
                        == previousSpan.activities[changedActivityIndex - 1].id
                    else {
                        return nil
                    }
                }

                var mergedActivities = previousSpan.activities
                mergedActivities.replaceSubrange(
                    changedActivityIndex ..< mergedActivities.count,
                    with: currentSpan.activities[changedActivityIndex...]
                )
                updatedTurn.responseSpans[spanIndex].activities = mergedActivities
                sanitizedActivityCount += sanitizeActivities(
                    in: &updatedTurn.responseSpans[spanIndex],
                    startingAt: changedActivityIndex,
                    preservedVisibleToolResultRowIDs: preservedVisibleToolResultRowIDs,
                    context: context,
                    purpose: .runtimePresentation
                )
                reachedChangedSuffix = true
                continue
            }

            sanitizedActivityCount += sanitizeActivities(
                in: &updatedTurn.responseSpans[spanIndex],
                startingAt: 0,
                preservedVisibleToolResultRowIDs: preservedVisibleToolResultRowIDs,
                context: context,
                purpose: .runtimePresentation
            )
        }

        guard reachedChangedSuffix else { return nil }
        turn = updatedTurn
        return sanitizedActivityCount
    }

    private static func lowerBoundActivityIndex(
        in activities: [AgentTranscriptActivity],
        sequenceIndex: Int
    ) -> Int {
        var lowerBound = activities.startIndex
        var upperBound = activities.endIndex
        while lowerBound < upperBound {
            let midpoint = lowerBound + (upperBound - lowerBound) / 2
            if activities[midpoint].sequenceIndex < sequenceIndex {
                lowerBound = midpoint + 1
            } else {
                upperBound = midpoint
            }
        }
        return lowerBound
    }

    private static func validatedReusablePrefixTurnCount(
        in transcript: AgentTranscript,
        previousSanitizedTranscript: AgentTranscript?,
        requestedPrefixTurnCount: Int?
    ) -> Int {
        guard let previousSanitizedTranscript else { return 0 }
        let availablePrefixTurnCount = min(transcript.turns.count, previousSanitizedTranscript.turns.count)
        guard availablePrefixTurnCount > 0 else { return 0 }
        let candidatePrefixTurnCount = min(requestedPrefixTurnCount ?? availablePrefixTurnCount, availablePrefixTurnCount)
        guard candidatePrefixTurnCount > 0 else { return 0 }
        var reusableTurnCount = 0
        for index in 0 ..< candidatePrefixTurnCount {
            let currentTurn = transcript.turns[index]
            let previousTurn = previousSanitizedTranscript.turns[index]
            guard currentTurn == previousTurn else {
                break
            }
            reusableTurnCount += 1
        }
        return reusableTurnCount
    }

    private static func containsToolResultActivities(in transcript: AgentTranscript) -> Bool {
        for turn in transcript.turns {
            for span in turn.responseSpans {
                if span.activities.contains(where: { $0.itemKind == .toolResult }) {
                    return true
                }
            }
        }
        return false
    }

    private static func containsToolExecutionActivities(in transcript: AgentTranscript) -> Bool {
        for turn in transcript.turns {
            for span in turn.responseSpans {
                if span.activities.contains(where: { $0.toolExecution != nil || $0.itemKind == .toolCall || $0.itemKind == .toolResult }) {
                    return true
                }
            }
        }
        return false
    }

    @discardableResult
    private static func sanitizeTurn(
        _ turn: inout AgentTranscriptTurn,
        preservedVisibleToolResultRowIDs: Set<UUID>,
        context: AgentToolResultProcessingContext?,
        purpose: AgentToolResultSanitizationPurpose
    ) -> Int {
        var sanitizedActivityCount = 0
        for spanIndex in turn.responseSpans.indices {
            sanitizedActivityCount += sanitizeActivities(
                in: &turn.responseSpans[spanIndex],
                startingAt: 0,
                preservedVisibleToolResultRowIDs: preservedVisibleToolResultRowIDs,
                context: context,
                purpose: purpose
            )
        }
        return sanitizedActivityCount
    }

    private static func sanitizeActivities(
        in span: inout AgentTranscriptProviderResponseSpan,
        startingAt startIndex: Int,
        preservedVisibleToolResultRowIDs: Set<UUID>,
        context: AgentToolResultProcessingContext?,
        purpose: AgentToolResultSanitizationPurpose
    ) -> Int {
        guard startIndex < span.activities.count else { return 0 }
        var sanitizedActivityCount = 0
        var spanDidMutate = false
        for activityIndex in startIndex ..< span.activities.count {
            var activity = span.activities[activityIndex]
            let didNormalizeToolIdentity = normalizeToolIdentity(&activity, context: context)
            let didSanitize: Bool = switch purpose {
            case .runtimePresentation:
                sanitizeRuntimeActivity(
                    &activity,
                    preservedVisibleToolResultRowIDs: preservedVisibleToolResultRowIDs,
                    context: context
                )
            case .persistentStorage:
                sanitizePersistentStorageActivity(&activity, context: context)
            }
            guard didNormalizeToolIdentity || didSanitize else { continue }
            span.activities[activityIndex] = activity
            spanDidMutate = true
            sanitizedActivityCount += 1
        }
        if spanDidMutate {
            span.fullRenderGroupedHistoryCache = nil
        }
        return sanitizedActivityCount
    }

    private static func normalizeToolIdentity(
        _ activity: inout AgentTranscriptActivity,
        context: AgentToolResultProcessingContext?
    ) -> Bool {
        guard activity.itemKind == .toolCall || activity.itemKind == .toolResult else { return false }
        let originalActivity = activity
        let sourceItem = activity.toItem()
        let execution = activity.toolExecution ?? AgentTranscriptToolNormalizer.toolExecution(for: sourceItem, context: context)
        guard var updatedExecution = execution else { return false }
        let rawToolName = updatedExecution.toolName ?? sourceItem.toolName
        if let normalizedToolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(rawToolName),
           !normalizedToolName.isEmpty
        {
            updatedExecution.toolName = normalizedToolName
        }
        if let pathSignal = AgentTranscriptToolVisibilityPolicy.pathSignal(fromPathLikeToolName: rawToolName),
           !updatedExecution.keyPaths.contains(pathSignal)
        {
            updatedExecution.keyPaths.insert(pathSignal, at: 0)
        }
        activity.toolExecution = updatedExecution
        context?.storeToolExecution(updatedExecution, for: activity.id)
        return activity != originalActivity
    }

    private static func sanitizeRuntimeActivity(
        _ activity: inout AgentTranscriptActivity,
        preservedVisibleToolResultRowIDs: Set<UUID>,
        context: AgentToolResultProcessingContext?
    ) -> Bool {
        guard activity.itemKind == .toolResult else { return false }
        guard !preservedVisibleToolResultRowIDs.contains(activity.id) else { return false }
        let item = activity.toItem()
        guard let sanitized = sanitizedToolResult(for: item, toolExecution: activity.toolExecution, context: context) else { return false }
        let generatedExecution = activity.toolExecution ?? AgentTranscriptToolNormalizer.toolExecution(for: item, context: context)
        guard var updatedExecution = generatedExecution else { return false }
        updatedExecution.resultJSON = sanitized.resultJSON
        updatedExecution.toolIsError = sanitized.toolIsError
        updatedExecution.status = sanitized.transcriptStatus
        updatedExecution.summaryOnly = sanitized.summaryOnly
        updatedExecution.processID = sanitized.processID
        updatedExecution.exitCode = sanitized.exitCode
        context?.storeToolExecution(updatedExecution, for: activity.id)
        activity.text = sanitized.text
        activity.toolExecution = updatedExecution
        return true
    }

    private static func sanitizePersistentStorageActivity(
        _ activity: inout AgentTranscriptActivity,
        context: AgentToolResultProcessingContext?
    ) -> Bool {
        guard activity.toolExecution != nil || activity.itemKind == .toolCall || activity.itemKind == .toolResult else { return false }
        let item = activity.toItem()
        let generatedExecution = activity.toolExecution ?? AgentTranscriptToolNormalizer.toolExecution(for: item, context: context)
        guard var updatedExecution = generatedExecution else { return false }
        let originalActivity = activity
        let normalizedToolName = normalizedToolName(updatedExecution.toolName ?? item.toolName)
        var persistentSummaryOnly = true

        if activity.itemKind == .toolResult,
           let persistedSummary = persistedToolResultSummary(
               for: item,
               toolExecution: updatedExecution,
               rawResultTextFallback: activity.text,
               context: context
           )
        {
            updatedExecution.resultJSON = persistedSummary.resultJSON
            updatedExecution.toolIsError = persistedSummary.toolIsError
            updatedExecution.status = persistedSummary.transcriptStatus
            updatedExecution.processID = persistedSummary.processID
            updatedExecution.exitCode = persistedSummary.exitCode
            updatedExecution.summaryText = persistedSummary.summaryText
            persistentSummaryOnly = persistedSummary.summaryOnly
            activity.text = persistedSummary.resultJSON
        } else if activity.itemKind == .toolResult {
            let statusWord = AgentTranscriptToolStatusSemantics.persistedStatusWord(from: updatedExecution.status)
            let summaryText = storageSafeSummaryText(
                normalizedToolName: normalizedToolName,
                toolName: updatedExecution.toolName ?? item.toolName,
                status: updatedExecution.status,
                rawResultJSONCandidates: [updatedExecution.resultJSON, item.toolResultJSON, activity.text],
                argsJSON: item.toolArgsJSON,
                context: context
            )
            let renderSummary = storageSafeRenderSummary(
                normalizedToolName: normalizedToolName,
                statusWord: statusWord,
                rawResultJSONCandidates: [updatedExecution.resultJSON, item.toolResultJSON, activity.text],
                argsJSON: item.toolArgsJSON ?? updatedExecution.argsJSON,
                context: context,
                allowExistingSummaryOnly: updatedExecution.summaryOnly
            )
            let minimalJSON = minimalResultJSON(
                statusWord: statusWord,
                normalizedToolName: normalizedToolName,
                processID: storageSafeMetadataString(updatedExecution.processID),
                exitCode: updatedExecution.exitCode,
                summaryText: renderSummary?.inlineSummaryText ?? summaryText,
                renderSummary: renderSummary
            )
            updatedExecution.resultJSON = minimalJSON
            updatedExecution.summaryText = summaryText
            activity.text = minimalJSON
        } else {
            updatedExecution.resultJSON = nil
            updatedExecution.summaryText = storageSafeSummaryText(
                normalizedToolName: normalizedToolName,
                toolName: updatedExecution.toolName ?? item.toolName,
                status: updatedExecution.status,
                rawResultJSONCandidates: [],
                argsJSON: nil,
                context: context
            )
            activity.text = sanitizedToolCallText(toolName: updatedExecution.toolName ?? item.toolName)
        }

        updatedExecution.argsJSON = nil
        updatedExecution.summaryOnly = persistentSummaryOnly
        updatedExecution.keyPaths = []
        enforcePersistentPayloadCap(
            activity: &activity,
            execution: &updatedExecution,
            normalizedToolName: normalizedToolName
        )
        activity.toolExecution = updatedExecution
        context?.storeToolExecution(updatedExecution, for: activity.id)
        return activity != originalActivity
    }

    private static func enforcePersistentPayloadCap(
        activity: inout AgentTranscriptActivity,
        execution: inout AgentTranscriptToolExecution,
        normalizedToolName: String?
    ) {
        execution.processID = storageSafeMetadataString(execution.processID)
        execution.summaryText = smallStorageSummaryText(execution.summaryText)
        if exceedsCommittedMetadataLimit(execution.toolName) {
            execution.toolName = storageSafeMetadataString(normalizedToolName) ?? "tool"
        }

        let statusWord = AgentTranscriptToolStatusSemantics.persistedStatusWord(from: execution.status)
        let fallbackWithMetadata = minimalResultJSON(
            statusWord: statusWord,
            normalizedToolName: normalizedToolName,
            processID: execution.processID,
            exitCode: execution.exitCode,
            summaryText: execution.summaryText
        )
        let fallbackJSON = exceedsPersistedToolSummaryBudget(fallbackWithMetadata)
            ? minimalResultJSON(statusWord: statusWord, normalizedToolName: normalizedToolName)
            : fallbackWithMetadata

        if exceedsPersistedToolSummaryBudget(activity.text) {
            activity.text = fallbackJSON
        }
        if let resultJSON = execution.resultJSON,
           exceedsPersistedToolSummaryBudget(resultJSON)
        {
            execution.resultJSON = fallbackJSON
            if activity.itemKind == .toolResult {
                activity.text = fallbackJSON
            }
        }
        if let argsJSON = execution.argsJSON,
           exceedsPersistedToolSummaryBudget(argsJSON)
        {
            execution.argsJSON = nil
        }
        if let summaryText = execution.summaryText,
           exceedsPersistedToolSummaryBudget(summaryText)
        {
            execution.summaryText = smallStorageSummaryText(summaryText)
        }
    }

    private static func storageSafeMetadataString(_ value: String?) -> String? {
        guard let value = trimmedStorageString(value) else { return nil }
        return value.utf8.count <= 512 ? value : nil
    }

    private static func exceedsCommittedMetadataLimit(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.utf8.count > 512
    }

    private static func exceedsPersistedToolSummaryBudget(_ value: String) -> Bool {
        value.utf8.count > maxPersistedToolSummaryBytes
    }

    package static func sanitizedToolCallText(toolName: String?) -> String {
        let name = toolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else { return "Using tool" }
        return "Using tool: \(name)"
    }

    package static func storageSafeSummaryText(toolName: String?, status: AgentTranscriptToolStatus) -> String {
        storageSafeSummaryText(
            normalizedToolName: normalizedToolName(toolName),
            toolName: toolName,
            status: status,
            rawResultJSONCandidates: [],
            argsJSON: nil,
            context: nil
        )
    }

    private static func storageSafeSummaryText(
        normalizedToolName: String?,
        toolName: String?,
        status: AgentTranscriptToolStatus,
        rawResultJSONCandidates: [String?],
        argsJSON: String?,
        context: AgentToolResultProcessingContext?
    ) -> String {
        let statusWord = AgentTranscriptToolStatusSemantics.persistedStatusWord(from: status)
        if let renderSummary = storageSafeRenderSummary(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            rawResultJSONCandidates: rawResultJSONCandidates,
            argsJSON: argsJSON,
            context: context,
            allowExistingSummaryOnly: false
        ), let inlineSummary = renderSummary.inlineSummaryText {
            return inlineSummary
        }
        if normalizedToolName == "git" {
            let argsObject = jsonObject(from: argsJSON, context: context)
            for rawResultJSON in rawResultJSONCandidates {
                guard let summary = gitStorageSummaryText(
                    rawObject: jsonObject(from: rawResultJSON, context: context),
                    argsObject: argsObject
                ) else { continue }
                return summary
            }
            if let summary = gitStorageSummaryText(rawObject: nil, argsObject: argsObject) {
                return summary
            }
        }
        let name = toolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (name?.isEmpty == false) ? name ?? "tool" : "tool"
        return "\(displayName) • \(status.rawValue)"
    }

    package static func minimalResultJSON(
        statusWord: String,
        normalizedToolName: String? = nil,
        processID: String? = nil,
        exitCode: Int? = nil,
        summaryText: String? = nil,
        renderSummary: AgentToolCardRenderSummary? = nil
    ) -> String {
        var object = minimalResultObject(
            statusWord: statusWord,
            normalizedToolName: normalizedToolName,
            processID: processID,
            exitCode: exitCode,
            summaryText: summaryText,
            renderSummary: renderSummary
        )
        if let json = jsonString(from: object), !exceedsPersistedToolSummaryBudget(json) {
            return json
        }
        if let renderSummary, renderSummary.detailText != nil {
            let shortened = renderSummary.withoutDetailText()
            object = minimalResultObject(
                statusWord: statusWord,
                normalizedToolName: normalizedToolName,
                processID: processID,
                exitCode: exitCode,
                summaryText: shortened.inlineSummaryText ?? summaryText,
                renderSummary: shortened
            )
            if let json = jsonString(from: object), !exceedsPersistedToolSummaryBudget(json) {
                return json
            }
        }
        object = minimalResultObject(
            statusWord: statusWord,
            normalizedToolName: normalizedToolName,
            processID: processID,
            exitCode: exitCode,
            summaryText: summaryText,
            renderSummary: nil
        )
        if let json = jsonString(from: object), !exceedsPersistedToolSummaryBudget(json) {
            return json
        }
        object = minimalResultObject(
            statusWord: statusWord,
            normalizedToolName: normalizedToolName,
            processID: processID,
            exitCode: exitCode,
            summaryText: nil,
            renderSummary: nil
        )
        return jsonString(from: object) ?? #"{"status":"unknown","summary_only":true}"#
    }

    private static func minimalResultObject(
        statusWord: String,
        normalizedToolName: String?,
        processID: String?,
        exitCode: Int?,
        summaryText: String?,
        renderSummary: AgentToolCardRenderSummary?
    ) -> [String: Any] {
        var object = genericSummaryObject(normalizedToolName: normalizedToolName, statusWord: statusWord, processID: processID, exitCode: exitCode)
        if let summaryText = smallStorageSummaryText(summaryText) {
            object["summary_text"] = summaryText
        }
        if let renderSummary {
            object["render_summary"] = renderSummary.dictionary
        }
        return object
    }

    private static func gitStorageSummaryText(rawObject: [String: Any]?, argsObject: [String: Any]?) -> String? {
        if let existingSummary = existingGitSummaryOnlyText(rawObject) {
            return existingSummary
        }
        if AgentToolResultProcessingContext.boolValue(rawObject, keys: ["summary_only", "summaryOnly"]) == true {
            return nil
        }
        guard rawObject != nil || argsObject != nil else { return nil }
        let op = trimmedStorageString(AgentToolResultProcessingContext.stringValue(rawObject, keys: ["op"]))
            ?? trimmedStorageString(AgentToolResultProcessingContext.stringValue(argsObject, keys: ["op"]))
            ?? "git"
        let subtitle: String
        let detailText: String?
        switch op.lowercased() {
        case "status":
            subtitle = joinStorageSummary(op, AgentToolCardRenderSummaryBuilder.gitStatusPrimarySummary(rawObject: rawObject))
            detailText = AgentToolCardRenderSummaryBuilder.gitStatusDetailText(rawObject: rawObject)
        case "diff":
            subtitle = joinStorageSummary(op, AgentToolCardRenderSummaryBuilder.gitPreferredDiffSummary(rawObject: rawObject))
            detailText = AgentToolCardRenderSummaryBuilder.gitDiffDetailText(rawObject: rawObject, argsObject: argsObject, branchKeys: ["worktree_branch"])
        case "log":
            subtitle = joinStorageSummary(op, AgentToolCardRenderSummaryBuilder.gitLogSummary(rawObject: rawObject) ?? AgentToolCardRenderSummaryBuilder.gitRepoCountText(rawObject: rawObject))
            detailText = nil
        case "show":
            subtitle = joinStorageSummary(op, AgentToolCardRenderSummaryBuilder.gitShowSummary(rawObject: rawObject) ?? AgentToolCardRenderSummaryBuilder.gitRepoCountText(rawObject: rawObject))
            detailText = nil
        case "blame":
            subtitle = joinStorageSummary(op, AgentToolCardRenderSummaryBuilder.gitBlameSummary(rawObject: rawObject) ?? AgentToolCardRenderSummaryBuilder.gitRepoCountText(rawObject: rawObject))
            detailText = nil
        default:
            subtitle = joinStorageSummary(op, AgentToolCardRenderSummaryBuilder.gitPreferredDiffSummary(rawObject: rawObject) ?? AgentToolCardRenderSummaryBuilder.gitRepoCountText(rawObject: rawObject))
            detailText = nil
        }
        return inlineStorageSummary(subtitle, detailText)
    }

    private static func storageSafeRenderSummary(
        normalizedToolName: String?,
        statusWord: String,
        rawResultJSONCandidates: [String?],
        argsJSON: String?,
        context: AgentToolResultProcessingContext?,
        allowExistingSummaryOnly: Bool = false
    ) -> AgentToolCardRenderSummary? {
        let argsObject = jsonObject(from: argsJSON, context: context)
        for rawResultJSON in rawResultJSONCandidates {
            let rawObject = jsonObject(from: rawResultJSON, context: context)
            guard rawObject != nil else { continue }
            if let summary = AgentToolCardRenderSummaryBuilder.build(
                normalizedToolName: normalizedToolName,
                statusWord: statusWord,
                rawObject: rawObject,
                argsObject: argsObject,
                allowExistingSummaryOnly: allowExistingSummaryOnly
            ) {
                return summary
            }
        }
        return AgentToolCardRenderSummaryBuilder.build(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            rawObject: nil,
            argsObject: argsObject,
            allowExistingSummaryOnly: false
        )
    }

    private static func existingGitSummaryOnlyText(_ rawObject: [String: Any]?) -> String? {
        guard AgentToolResultProcessingContext.boolValue(rawObject, keys: ["summary_only", "summaryOnly"]) == true else { return nil }
        return smallStorageSummaryText(AgentToolResultProcessingContext.stringValue(rawObject, keys: ["summary_text", "summaryText"]))
    }

    private static func inlineStorageSummary(_ primary: String?, _ secondary: String?) -> String? {
        let parts = [primary, secondary]
            .compactMap { trimmedStorageString($0) }
        guard !parts.isEmpty else { return nil }
        return smallStorageSummaryText(parts.joined(separator: " • "))
    }

    private static func joinStorageSummary(_ lhs: String, _ rhs: String?) -> String {
        guard let rhs = trimmedStorageString(rhs) else { return lhs }
        return "\(lhs) • \(rhs)"
    }

    private static func smallStorageSummaryText(_ text: String?) -> String? {
        guard let text = trimmedStorageString(text) else { return nil }
        if text.count <= 240 { return text }
        let prefix = text.prefix(237).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? nil : prefix + "…"
    }

    private static func trimmedStorageString(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    package static func normalizedToolName(_ raw: String?) -> String? {
        AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(raw)
    }

    private static func derivedStatusWord(
        normalizedToolName: String?,
        rawResultJSON: String?,
        rawObject: [String: Any]?,
        executionStatus: AgentTranscriptToolStatus?,
        toolIsError: Bool?,
        context: AgentToolResultProcessingContext?,
        precomputedBashMetadata: BashToolResultParser.Metadata? = nil
    ) -> String {
        if normalizedToolName == "bash" {
            let metadata = precomputedBashMetadata
                ?? BashToolResultParser.parseMetadata(raw: rawResultJSON, context: context)
            if let statusWord = AgentTranscriptToolStatusSemantics.normalizedBashStatusWord(
                metadata: metadata,
                rawObject: rawObject
            ) {
                return statusWord
            }
            if let bashTextStatus = bashTextStatus(from: rawResultJSON, context: context) {
                return bashTextStatus
            }
        }
        if let rawStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(
            AgentToolResultProcessingContext.stringValue(rawObject, keys: ["status", "result", "outcome", "state", "subtype"])
        ) {
            return rawStatus
        }
        if let executionStatus, executionStatus != .unknown {
            return AgentTranscriptToolStatusSemantics.persistedStatusWord(from: executionStatus)
        }
        if let toolIsError {
            return toolIsError ? "failed" : "success"
        }
        return "unknown"
    }

    private static func persistedToolIsError(
        normalizedToolName: String?,
        status: AgentTranscriptToolStatus,
        original: Bool?
    ) -> Bool? {
        if normalizedToolName == "bash" {
            return status == .running ? false : nil
        }
        if let original {
            return original
        }
        switch status {
        case .failed, .cancelled:
            return true
        case .success:
            return false
        default:
            return nil
        }
    }

    private static func sanitizedSummaryJSON(
        normalizedToolName: String?,
        statusWord: String,
        processID: String?,
        exitCode: Int?,
        rawObject: [String: Any]?,
        argsJSON: String?,
        context: AgentToolResultProcessingContext?
    ) -> String? {
        let allowExistingRenderSummary = AgentToolResultProcessingContext.boolValue(rawObject, keys: ["summary_only", "summaryOnly"]) == true
        if let renderSummary = AgentToolCardRenderSummaryBuilder.build(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            rawObject: rawObject,
            argsObject: jsonObject(from: argsJSON, context: context),
            allowExistingSummaryOnly: allowExistingRenderSummary
        ) {
            return minimalResultJSON(
                statusWord: statusWord,
                normalizedToolName: normalizedToolName,
                processID: processID,
                exitCode: exitCode,
                summaryText: renderSummary.inlineSummaryText,
                renderSummary: renderSummary
            )
        }
        if normalizedToolName == "context_builder",
           let rawOutput = rawObject?["rawOutput"] as? [String: Any]
        {
            return contextBuilderSummaryJSON(
                statusWord: statusWord,
                rawObject: rawOutput
            )
        }
        if let cursorSummaryJSON = cursorACPSummaryJSON(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: processID,
            exitCode: exitCode,
            rawObject: rawObject
        ) {
            return cursorSummaryJSON
        }
        switch normalizedToolName {
        case "apply_edits":
            return applyEditsSummaryJSON(
                statusWord: statusWord,
                rawObject: rawObject
            )
        case "apply_patch":
            return applyPatchSummaryJSON(
                statusWord: statusWord,
                rawObject: rawObject,
                argsJSON: argsJSON,
                context: context
            )
        case "bash":
            return bashSummaryJSON(
                statusWord: statusWord,
                processID: processID,
                exitCode: exitCode
            )
        case "agent_run", "agent_explore":
            return agentRunSummaryJSON(normalizedToolName: normalizedToolName, statusWord: statusWord, rawObject: rawObject)
        case "agent_manage":
            return agentManageSummaryJSON(statusWord: statusWord, rawObject: rawObject)
        case "oracle_chat_log" where AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(rawObject):
            return backgroundOracleSummaryJSON(normalizedToolName: normalizedToolName, statusWord: statusWord, rawObject: rawObject)
        case "ask_oracle", "oracle_send":
            return oracleChatSummaryJSON(
                normalizedToolName: normalizedToolName,
                statusWord: statusWord,
                rawObject: rawObject
            )
        case "context_builder":
            return contextBuilderSummaryJSON(
                statusWord: statusWord,
                rawObject: rawObject
            )
        default:
            return genericSummaryJSON(
                normalizedToolName: normalizedToolName,
                statusWord: statusWord,
                processID: processID,
                exitCode: exitCode
            )
        }
    }

    private static func genericSummaryJSON(
        normalizedToolName: String?,
        statusWord: String,
        processID: String?,
        exitCode: Int?
    ) -> String? {
        jsonString(from: genericSummaryObject(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: processID,
            exitCode: exitCode
        ))
    }

    private static func genericSummaryObject(
        normalizedToolName: String?,
        statusWord: String,
        processID: String?,
        exitCode: Int?
    ) -> [String: Any] {
        var object: [String: Any] = [
            "status": statusWord,
            "summary_only": true
        ]
        if normalizedToolName == "bash" {
            object["type"] = "commandExecution"
        }
        if let processID, !processID.isEmpty {
            object["processId"] = processID
        }
        if let exitCode {
            object["exitCode"] = exitCode
        }
        return object
    }

    private static func bashSummaryJSON(
        statusWord: String,
        processID: String?,
        exitCode: Int?
    ) -> String? {
        jsonString(from: genericSummaryObject(
            normalizedToolName: "bash",
            statusWord: statusWord,
            processID: processID,
            exitCode: exitCode
        ))
    }

    private static func applyEditsSummaryJSON(
        statusWord: String,
        rawObject: [String: Any]?
    ) -> String? {
        var object = genericSummaryObject(
            normalizedToolName: "apply_edits",
            statusWord: statusWord,
            processID: nil,
            exitCode: nil
        )
        if let editsRequested = AgentToolResultProcessingContext.intValue(rawObject, keys: ["edits_requested"]) {
            object["edits_requested"] = editsRequested
        }
        if let editsApplied = AgentToolResultProcessingContext.intValue(rawObject, keys: ["edits_applied"]) {
            object["edits_applied"] = editsApplied
        }
        if let totalLinesChanged = AgentToolResultProcessingContext.intValue(rawObject, keys: ["total_lines_changed"]) {
            object["total_lines_changed"] = totalLinesChanged
        }
        if let fileCreated = AgentToolResultProcessingContext.boolValue(rawObject, keys: ["file_created"]) {
            object["file_created"] = fileCreated
        }
        if let fileOverwritten = AgentToolResultProcessingContext.boolValue(rawObject, keys: ["file_overwritten"]) {
            object["file_overwritten"] = fileOverwritten
        }
        if let reviewStatus = AgentToolResultProcessingContext.stringValue(rawObject, keys: ["review_status"]),
           !reviewStatus.isEmpty
        {
            object["review_status"] = reviewStatus
        }
        if let requiresUserApproval = AgentToolResultProcessingContext.boolValue(rawObject, keys: ["requires_user_approval"]) {
            object["requires_user_approval"] = requiresUserApproval
        }
        if let note = smallStringValue(rawObject, keys: ["note"]) {
            object["note"] = note
        }
        if let rejectionReason = smallStringValue(rawObject, keys: ["rejection_reason"]) {
            object["rejection_reason"] = rejectionReason
        }
        return jsonString(from: object)
    }

    private static func applyPatchSummaryJSON(
        statusWord: String,
        rawObject: [String: Any]?,
        argsJSON: String?,
        context: AgentToolResultProcessingContext?
    ) -> String? {
        var object = genericSummaryObject(
            normalizedToolName: "apply_patch",
            statusWord: statusWord,
            processID: nil,
            exitCode: nil
        )
        let changes = summarizedPatchChanges(from: rawObject)
        object["changes"] = changes
        if let changeCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["change_count"]) {
            object["change_count"] = max(changeCount, changes.count)
        } else if let argCount = AgentToolResultProcessingContext.intValue(jsonObject(from: argsJSON, context: context), keys: ["change_count"]) {
            object["change_count"] = max(argCount, changes.count)
        } else {
            object["change_count"] = changes.count
        }
        return jsonString(from: object)
    }

    private static func summarizedPatchChanges(from rawObject: [String: Any]?) -> [[String: Any]] {
        guard let rawChanges = rawObject?["changes"] as? [[String: Any]] else { return [] }
        return rawChanges.compactMap { change in
            guard let path = AgentToolResultProcessingContext.stringValue(change, keys: ["path"]),
                  !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                return nil
            }
            var summarized: [String: Any] = [
                "path": path,
                "kind": AgentToolResultProcessingContext.stringValue(change, keys: ["kind"]) ?? "update",
                "diff": ""
            ]
            if let movePath = AgentToolResultProcessingContext.stringValue(change, keys: ["move_path", "movePath"]),
               !movePath.isEmpty
            {
                summarized["move_path"] = movePath
            }
            return summarized
        }
    }

    private static func cursorACPSummaryJSON(
        normalizedToolName: String?,
        statusWord: String,
        processID: String?,
        exitCode: Int?,
        rawObject: [String: Any]?
    ) -> String? {
        guard let rawObject,
              AgentToolResultProcessingContext.stringValue(rawObject, keys: ["acp_status"]) != nil
        else { return nil }

        let isEdit = normalizedToolName == "edit"
        var object = cursorACPBaseSummaryObject(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: processID,
            exitCode: exitCode,
            rawObject: rawObject
        )
        if let content = cursorACPContentSummary(
            from: rawObject,
            isEdit: isEdit,
            diffLimit: cursorACPPersistedDiffBytesLimit
        ), !content.isEmpty {
            object["content"] = content
            if isEdit {
                object["change_count"] = content.count
            }
        }
        if let rawOutput = cursorACPRawOutputSummary(from: rawObject["rawOutput"]) {
            object["rawOutput"] = rawOutput
        }
        if let json = jsonString(from: object), !exceedsPersistedToolSummaryBudget(json) {
            return json
        }
        guard isEdit,
              let compactContent = cursorACPContentSummary(
                  from: rawObject,
                  isEdit: true,
                  diffLimit: cursorACPFallbackPersistedDiffBytesLimit
              ), !compactContent.isEmpty
        else { return nil }
        object["content"] = compactContent
        object["change_count"] = compactContent.count
        return jsonString(from: object).flatMap { exceedsPersistedToolSummaryBudget($0) ? nil : $0 }
    }

    private static func cursorACPBaseSummaryObject(
        normalizedToolName: String?,
        statusWord: String,
        processID: String?,
        exitCode: Int?,
        rawObject: [String: Any]
    ) -> [String: Any] {
        var object = genericSummaryObject(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: processID,
            exitCode: exitCode
        )
        if let acpStatus = smallStringValue(rawObject, keys: ["acp_status"]) {
            object["acp_status"] = acpStatus
        }
        if let kind = smallStringValue(rawObject, keys: ["kind"]) {
            object["kind"] = kind
        }
        if let title = smallStringValue(rawObject, keys: ["title"]) {
            object["title"] = title
        }
        if normalizedToolName == "ask_oracle" || normalizedToolName == "oracle_send",
           let chatID = smallStringValue(rawObject, keys: ["chat_id", "chatID"])
        {
            object["chat_id"] = chatID
        }
        return object
    }

    private static func cursorACPContentSummary(
        from rawObject: [String: Any],
        isEdit: Bool,
        diffLimit: Int
    ) -> [[String: Any]]? {
        guard let rawContent = rawObject["content"] as? [[String: Any]] else { return nil }
        let summaries: [[String: Any]] = rawContent.compactMap { entry in
            let type = AgentToolResultProcessingContext.stringValue(entry, keys: ["type"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = AgentToolResultProcessingContext.stringValue(entry, keys: ["path"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard type?.isEmpty == false || path?.isEmpty == false else { return nil }
            return isEdit
                ? cursorACPEditContentSummary(entry: entry, type: type, path: path, diffLimit: diffLimit)
                : cursorACPNonEditContentSummary(entry: entry, type: type, path: path)
        }
        return summaries.isEmpty ? nil : summaries
    }

    private static func cursorACPEditContentSummary(
        entry: [String: Any],
        type: String?,
        path: String?,
        diffLimit: Int
    ) -> [String: Any]? {
        var summary: [String: Any] = [:]
        if let type, !type.isEmpty { summary["type"] = type }
        if let path, !path.isEmpty { summary["path"] = path }
        if let oldTextTruncated = AgentToolResultProcessingContext.boolValue(entry, keys: ["oldText_truncated", "old_text_truncated", "oldTextTruncated"]) {
            summary["oldText_truncated"] = oldTextTruncated
        }
        if let newTextTruncated = AgentToolResultProcessingContext.boolValue(entry, keys: ["newText_truncated", "new_text_truncated", "newTextTruncated"]) {
            summary["newText_truncated"] = newTextTruncated
        }
        if let diffTruncated = AgentToolResultProcessingContext.boolValue(entry, keys: ["diff_truncated", "diffTruncated"]) {
            summary["diff_truncated"] = diffTruncated
        }
        if let existingDiff = AgentToolResultProcessingContext.stringValue(entry, keys: ["unified_diff", "card_unified_diff"]),
           let clipped = clippedCursorACPString(existingDiff, limit: diffLimit)
        {
            summary["unified_diff"] = clipped.value
            if clipped.wasTruncated {
                summary["diff_truncated"] = true
            }
            return summary.isEmpty ? nil : summary
        }
        if let path, !path.isEmpty,
           let oldText = AgentToolResultProcessingContext.stringValue(entry, keys: ["oldText", "old_text"]),
           let newText = AgentToolResultProcessingContext.stringValue(entry, keys: ["newText", "new_text"])
        {
            copyCursorACPStringMetrics(from: entry, key: "oldText", into: &summary)
            copyCursorACPStringMetrics(from: entry, key: "newText", into: &summary)
            guard shouldGenerateCursorACPDiff(oldText: oldText, newText: newText) else {
                summary["diff_truncated"] = true
                return summary.isEmpty ? nil : summary
            }
            guard let diff = cursorACPUnifiedDiff(path: path, oldText: oldText, newText: newText),
                  let clipped = clippedCursorACPString(diff, limit: diffLimit) else { return summary.isEmpty ? nil : summary }
            summary["unified_diff"] = clipped.value
            if clipped.wasTruncated {
                summary["diff_truncated"] = true
            }
        }
        return summary.isEmpty ? nil : summary
    }

    private static func cursorACPNonEditContentSummary(
        entry: [String: Any],
        type: String?,
        path: String?
    ) -> [String: Any]? {
        var summary: [String: Any] = [:]
        if let type, !type.isEmpty { summary["type"] = type }
        if let path, !path.isEmpty { summary["path"] = path }
        for key in ["text", "content", "output", "oldText", "newText"] {
            copyCursorACPStringMetrics(from: entry, key: key, into: &summary)
        }
        return summary.isEmpty ? nil : summary
    }

    private static func shouldGenerateCursorACPDiff(oldText: String, newText: String) -> Bool {
        let totalBytes = oldText.utf8.count + newText.utf8.count
        guard totalBytes <= cursorACPGeneratedDiffInputBytesLimit else { return false }
        let totalLines = oldText.split(separator: "\n", omittingEmptySubsequences: false).count
            + newText.split(separator: "\n", omittingEmptySubsequences: false).count
        return totalLines <= cursorACPGeneratedDiffInputLineLimit
    }

    private static func cursorACPUnifiedDiff(path: String, oldText: String, newText: String) -> String? {
        let oldLines = String.splitContentPreservingLineEndings(oldText).0
        let newLines = String.splitContentPreservingLineEndings(newText).0
        let chunks = UnifiedDiffGenerator.diffChunks(
            oldLines: oldLines,
            newLines: newLines,
            context: 2
        )
        let diff = UnifiedDiffGenerator.build(filePath: path, chunks: chunks, context: 2)
        let trimmed = diff.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : diff
    }

    private static func cursorACPRawOutputSummary(from rawOutput: Any?) -> [String: Any]? {
        guard let rawOutput = rawOutput as? [String: Any], !rawOutput.isEmpty else { return nil }
        var summary: [String: Any] = [:]
        for key in ["success", "truncated", "totalFiles", "exitCode", "code", "stdoutSanitized"] {
            if let value = rawOutput[key], value is Bool || value is NSNumber || value is Int || value is Double {
                summary[key] = value
            }
        }
        for key in ["stdout", "stderr", "content", "output"] {
            copyCursorACPStringMetrics(from: rawOutput, key: key, into: &summary)
            copyExistingCursorACPStringMetrics(from: rawOutput, key: key, into: &summary)
        }
        for key in ["error", "errorMessage", "message"] {
            copyClippedCursorACPString(from: rawOutput, key: key, into: &summary)
        }
        return summary.isEmpty ? nil : summary
    }

    private static func copyCursorACPStringMetrics(
        from object: [String: Any],
        key: String,
        into summary: inout [String: Any]
    ) {
        guard let raw = AgentToolResultProcessingContext.stringValue(object, keys: [key]),
              !raw.isEmpty else { return }
        summary["\(key)_bytes"] = raw.utf8.count
        summary["\(key)_line_count"] = raw.isEmpty ? 0 : raw.split(separator: "\n", omittingEmptySubsequences: false).count
        if AgentToolResultProcessingContext.boolValue(object, keys: ["\(key)_truncated", "\(key)Truncated"]) == true {
            summary["\(key)_truncated"] = true
        }
    }

    private static func copyExistingCursorACPStringMetrics(
        from object: [String: Any],
        key: String,
        into summary: inout [String: Any]
    ) {
        if let bytes = AgentToolResultProcessingContext.intValue(object, keys: ["\(key)_bytes", "\(key)Bytes"]) {
            summary["\(key)_bytes"] = bytes
        }
        if let lineCount = AgentToolResultProcessingContext.intValue(object, keys: ["\(key)_line_count", "\(key)LineCount"]) {
            summary["\(key)_line_count"] = lineCount
        }
        if AgentToolResultProcessingContext.boolValue(object, keys: ["\(key)_truncated", "\(key)Truncated"]) == true {
            summary["\(key)_truncated"] = true
        }
    }

    private static func copyClippedCursorACPString(
        from object: [String: Any],
        key: String,
        into summary: inout [String: Any]
    ) {
        guard let raw = AgentToolResultProcessingContext.stringValue(object, keys: [key]),
              let clipped = clippedCursorACPString(raw) else { return }
        summary[key] = clipped.value
        if clipped.wasTruncated {
            summary["\(key)_truncated"] = true
        }
    }

    private static func clippedCursorACPString(_ raw: String, limit: Int = 600) -> (value: String, wasTruncated: Bool)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > limit else { return (trimmed, false) }
        let prefix = trimmed.prefix(limit).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? nil : (prefix + "…", true)
    }

    private static func agentRunSummaryJSON(
        normalizedToolName: String?,
        statusWord: String,
        rawObject: [String: Any]?
    ) -> String? {
        var object = genericSummaryObject(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: nil,
            exitCode: nil
        )
        if let rawObject {
            if let reason = smallStringValue(rawObject, keys: ["reason"]) {
                object["reason"] = reason
            }
            if let note = smallStringValue(rawObject, keys: ["note"]) {
                object["note"] = note
            }
            if let op = smallStringValue(rawObject, keys: ["op"]) {
                object["op"] = op
            }
            if let statusText = smallStringValue(rawObject, keys: ["status_text"]) {
                object["status_text"] = statusText
            }
            if let assistantText = smallStringValue(rawObject, keys: ["assistant_text"]) {
                object["assistant_text"] = assistantText
            }
            if let transcriptItemCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["transcript_item_count"]) {
                object["transcript_item_count"] = transcriptItemCount
            }
            if let workflowID = smallStringValue(rawObject, keys: ["workflow_id"]) {
                object["workflow_id"] = workflowID
            }
            if let workflowName = smallStringValue(rawObject, keys: ["workflow_name"]) {
                object["workflow_name"] = workflowName
            }
            if let session = rawObject["session"] as? [String: Any] {
                var sessionObject: [String: Any] = [:]
                if let id = AgentToolResultProcessingContext.stringValue(session, keys: ["id"]), !id.isEmpty {
                    sessionObject["id"] = id
                }
                if let name = smallStringValue(session, keys: ["name"]) {
                    sessionObject["name"] = name
                }
                if !sessionObject.isEmpty {
                    object["session"] = sessionObject
                }
            }
            if let sessionID = AgentToolResultProcessingContext.stringValue(rawObject, keys: ["session_id"])
                ?? AgentToolResultProcessingContext.stringValue(rawObject["session"] as? [String: Any], keys: ["id"]),
                !sessionID.isEmpty
            {
                object["session_id"] = sessionID
            }
            if let agent = rawObject["agent"] as? [String: Any] {
                var agentObject = agentIdentitySummary(agent)
                if let reasoningEffort = smallStringValue(agent, keys: ["reasoning_effort"]) {
                    agentObject["reasoning_effort"] = reasoningEffort
                }
                if !agentObject.isEmpty {
                    object["agent"] = agentObject
                }
            }
            if let interaction = rawObject["interaction"] as? [String: Any] {
                var interactionObject: [String: Any] = [:]
                if let id = AgentToolResultProcessingContext.stringValue(interaction, keys: ["id"]), !id.isEmpty {
                    interactionObject["id"] = id
                }
                if let kind = smallStringValue(interaction, keys: ["kind"]) {
                    interactionObject["kind"] = kind
                }
                if let responseType = smallStringValue(interaction, keys: ["response_type"]) {
                    interactionObject["response_type"] = responseType
                }
                if let prompt = smallStringValue(interaction, keys: ["prompt"]) {
                    interactionObject["prompt"] = prompt
                }
                if !interactionObject.isEmpty {
                    object["interaction"] = interactionObject
                }
            }
            if let meta = rawObject["_meta"] as? [String: Any],
               let delivery = smallStringValue(meta, keys: ["delivery"])
            {
                object["_meta"] = ["delivery": delivery]
            }
        }
        return jsonString(from: object)
    }

    private static func agentIdentitySummary(_ agent: [String: Any]) -> [String: Any] {
        var object: [String: Any] = [:]
        if let id = AgentToolResultProcessingContext.stringValue(agent, keys: ["id"]), !id.isEmpty { object["id"] = id }
        if let name = smallStringValue(agent, keys: ["name"]) { object["name"] = name }
        if let model = smallStringValue(agent, keys: ["model"]) { object["model"] = model }
        return object
    }

    private static func agentManageSummaryJSON(
        statusWord: String,
        rawObject: [String: Any]?
    ) -> String? {
        var object = genericSummaryObject(
            normalizedToolName: "agent_manage",
            statusWord: statusWord,
            processID: nil,
            exitCode: nil
        )
        if let rawObject {
            if let name = smallStringValue(rawObject, keys: ["name"]) {
                object["name"] = name
            }
            if let sessionID = AgentToolResultProcessingContext.stringValue(rawObject, keys: ["session_id"]), !sessionID.isEmpty {
                object["session_id"] = sessionID
            }
            if let returnedTurnCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["returned_turn_count"]) {
                object["returned_turn_count"] = returnedTurnCount
            }
            if let totalTurns = AgentToolResultProcessingContext.intValue(rawObject, keys: ["total_turns"]) {
                object["total_turns"] = totalTurns
            }
            if let agent = rawObject["agent"] as? [String: Any] {
                let agentObject = agentIdentitySummary(agent)
                if !agentObject.isEmpty {
                    object["agent"] = agentObject
                }
            } else if let agent = smallStringValue(rawObject, keys: ["agent"]) {
                object["agent"] = agent
            }
            if let agents = rawObject["agents"] as? [[String: Any]] {
                object["agents"] = agents.prefix(10).map { agent in
                    var summary: [String: Any] = [:]
                    if let name = smallStringValue(agent, keys: ["name", "id"]) { summary["name"] = name }
                    if let available = AgentToolResultProcessingContext.boolValue(agent, keys: ["available"]) { summary["available"] = available }
                    return summary
                }
            }
            if let sessions = rawObject["sessions"] as? [[String: Any]] {
                object["sessions"] = sessions.prefix(10).map { session in
                    var summary: [String: Any] = [:]
                    if let name = smallStringValue(session, keys: ["name"]) { summary["name"] = name }
                    if let state = smallStringValue(session, keys: ["state"]) { summary["state"] = state }
                    if let agent = session["agent"] as? [String: Any] {
                        var agentSummary: [String: Any] = [:]
                        if let id = smallStringValue(agent, keys: ["id"]) { agentSummary["id"] = id }
                        if let name = smallStringValue(agent, keys: ["name"]) { agentSummary["name"] = name }
                        if !agentSummary.isEmpty { summary["agent"] = agentSummary }
                    } else if let agent = smallStringValue(session, keys: ["agent"]) {
                        summary["agent"] = agent
                    }
                    return summary
                }
            }
            if let deletedCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["deleted_count", "deletedCount"])
                ?? (rawObject["deleted_sessions"] as? [Any])?.count
                ?? (rawObject["deletedSessions"] as? [Any])?.count
            {
                object["deleted_count"] = deletedCount
            }
            if let skippedCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["skipped_count", "skippedCount"])
                ?? (rawObject["skipped_sessions"] as? [Any])?.count
                ?? (rawObject["skippedSessions"] as? [Any])?.count
            {
                object["skipped_count"] = skippedCount
            }
            if let deletedCount = object["deleted_count"] as? Int,
               let skippedCount = object["skipped_count"] as? Int
            {
                object["summary_text"] = "\(deletedCount) deleted, \(skippedCount) skipped"
            } else if let deletedCount = object["deleted_count"] as? Int {
                object["summary_text"] = "\(deletedCount) deleted"
            } else if let skippedCount = object["skipped_count"] as? Int {
                object["summary_text"] = "\(skippedCount) skipped"
            }
            if let workflows = rawObject["workflows"] as? [[String: Any]] {
                object["workflows"] = workflows.prefix(10).map { workflow in
                    var summary: [String: Any] = [:]
                    if let name = smallStringValue(workflow, keys: ["name", "id"]) { summary["name"] = name }
                    return summary
                }
            }
        }
        return jsonString(from: object)
    }

    private static func agentManageCountSummaryJSON(
        statusWord: String,
        rawObject: [String: Any]?
    ) -> String? {
        let deletedCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["deleted_count", "deletedCount"])
        let skippedCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["skipped_count", "skippedCount"])
        guard deletedCount != nil || skippedCount != nil else { return nil }
        var object = genericSummaryObject(
            normalizedToolName: "agent_manage",
            statusWord: statusWord,
            processID: nil,
            exitCode: nil
        )
        if let deletedCount {
            object["deleted_count"] = deletedCount
        }
        if let skippedCount {
            object["skipped_count"] = skippedCount
        }
        if let deletedCount, let skippedCount {
            object["summary_text"] = "\(deletedCount) deleted, \(skippedCount) skipped"
        } else if let deletedCount {
            object["summary_text"] = "\(deletedCount) deleted"
        } else if let skippedCount {
            object["summary_text"] = "\(skippedCount) skipped"
        }
        return jsonString(from: object)
    }

    private static func contextBuilderSummaryJSON(
        statusWord: String,
        rawObject: [String: Any]?
    ) -> String? {
        var object = genericSummaryObject(
            normalizedToolName: "context_builder",
            statusWord: statusWord,
            processID: nil,
            exitCode: nil
        )
        guard let rawObject else { return jsonString(from: object) }

        if let contextID = smallStringValue(rawObject, keys: ["context_id", "tab_id", "tabID"]) {
            object["context_id"] = contextID
        }
        let responseType = smallStringValue(rawObject, keys: ["response_type", "responseType"])
        if let responseType {
            object["response_type"] = responseType
        }

        if let branch = ContextBuilderFollowUpBranch.select(responseType: responseType),
           let rawReply = rawObject[branch.rawValue] as? [String: Any],
           let reply = boundedContextBuilderReply(rawReply)
        {
            object[branch.rawValue] = reply
            if let digest = oracleGroupDigest(from: rawReply) {
                var withDigest = object
                withDigest[branch.rawValue] = reply.merging(digest) { current, _ in current }
                if let json = jsonString(from: withDigest), !exceedsPersistedToolSummaryBudget(json) {
                    return json
                }
            }
        }

        guard let json = jsonString(from: object), !exceedsPersistedToolSummaryBudget(json) else {
            return minimalResultJSON(statusWord: statusWord, normalizedToolName: "context_builder")
        }
        return json
    }

    /// Bounded multi-lane Oracle group facts (no lane responses) so archived cards
    /// can still show lane coverage. Returns nil for single-lane results.
    package static func oracleGroupDigest(from rawObject: [String: Any]?) -> [String: Any]? {
        guard let rawObject,
              let rawLanes = rawObject["oracle_results"] as? [[String: Any]],
              let oracleCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["oracle_count"]),
              oracleCount == rawLanes.count,
              rawLanes.count > 1,
              rawLanes.count <= 8
        else { return nil }
        var lanes: [[String: Any]] = []
        var seenIndices = Set<Int>()
        for rawLane in rawLanes {
            guard let laneIndex = AgentToolResultProcessingContext.intValue(rawLane, keys: ["lane_index"]),
                  (0 ..< oracleCount).contains(laneIndex),
                  seenIndices.insert(laneIndex).inserted,
                  let role = smallStringValue(rawLane, keys: ["role"]),
                  role == (laneIndex == 0 ? "primary" : "additional"),
                  let chatID = smallStringValue(rawLane, keys: ["chat_id"]),
                  let modelID = smallStringValue(rawLane, keys: ["model_id"]),
                  let status = smallStringValue(rawLane, keys: ["status"])
            else { return nil }
            var lane: [String: Any] = [
                "lane_index": laneIndex,
                "role": role,
                "chat_id": chatID,
                "model_id": modelID,
                "status": status
            ]
            if let rawProfile = rawLane["execution_profile"] as? [String: Any],
               let profileProvider = smallStringValue(rawProfile, keys: ["provider_id"]),
               let profileModel = smallStringValue(rawProfile, keys: ["model_id"])
            {
                lane["execution_profile"] = ["provider_id": profileProvider, "model_id": profileModel]
            }
            if let rawError = rawLane["error"] as? [String: Any],
               let code = smallStringValue(rawError, keys: ["code"])
            {
                let message = trimmedStorageString(AgentToolResultProcessingContext.stringValue(rawError, keys: ["message"])) ?? code
                var boundedMessage = message.count <= 96 ? message : String(message.prefix(95)) + "…"
                if OracleLaneError.indicatesTimeout(code: code, message: message),
                   !OracleLaneError.indicatesTimeout(code: code, message: boundedMessage)
                {
                    boundedMessage = "Timed out: " + String(message.prefix(84)) + "…"
                }
                lane["error"] = ["code": code, "message": boundedMessage]
            }
            lanes.append(lane)
        }
        var digest: [String: Any] = [
            "oracle_count": oracleCount,
            "oracle_results": lanes
        ]
        if let groupID = smallStringValue(rawObject, keys: ["oracle_group_id"]) {
            digest["oracle_group_id"] = groupID
        }
        if let groupStatus = smallStringValue(rawObject, keys: ["status"]) {
            digest["status"] = groupStatus
        }
        return digest
    }

    private static func boundedContextBuilderReply(_ rawReply: [String: Any]?) -> [String: Any]? {
        guard let rawReply,
              let chatID = smallStringValue(rawReply, keys: ["chat_id", "chatID"])
        else { return nil }
        var reply: [String: Any] = ["chat_id": chatID]
        if let mode = smallStringValue(rawReply, keys: ["mode"]) {
            reply["mode"] = mode
        }
        return reply
    }

    private static func backgroundOracleSummaryJSON(normalizedToolName: String?, statusWord: String, rawObject: [String: Any]?) -> String? {
        var object = genericSummaryObject(normalizedToolName: normalizedToolName, statusWord: statusWord, processID: nil, exitCode: nil)
        guard let rawObject else { return jsonString(from: object) }
        // Full identifiers precede optional detail. Never retain answers or a discovery manifest.
        for key in ["oracle_group_id", "oracle_turn_id", "context_id", "agent_session_id", "agent_run_id"] {
            if let value = rawObject[key] as? String, value.count == 36, UUID(uuidString: value) != nil { object[key] = value }
        }
        for key in ["chat_id", "status", "code", "mode", "backend", "scope"] {
            if let value = smallStringValue(rawObject, keys: [key]) { object[key] = value }
        }
        for key in ["oracle_count", "count", "open_count", "answer_ready_count", "retention_limit"] {
            if let value = AgentToolResultProcessingContext.intValue(rawObject, keys: [key]) { object[key] = value }
        }
        if let truncated = rawObject["history_truncated"] as? Bool { object["history_truncated"] = truncated }
        if let lanes = rawObject["lanes"] as? [[String: Any]] ?? rawObject["oracle_results"] as? [[String: Any]], lanes.count <= 5 {
            let summaries = lanes.map { lane in lane.filter { ["lane_index", "chat_id", "status", "answer_ready", "partial", "truncated"].contains($0.key) } }
            var detailed = object
            detailed["lanes"] = summaries
            if let json = jsonString(from: detailed), !exceedsPersistedToolSummaryBudget(json) { return json }
        }
        return jsonString(from: object)
    }

    private static func oracleChatSummaryJSON(
        normalizedToolName: String?,
        statusWord: String,
        rawObject: [String: Any]?
    ) -> String? {
        if AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(rawObject) {
            return backgroundOracleSummaryJSON(normalizedToolName: normalizedToolName, statusWord: statusWord, rawObject: rawObject)
        }
        var object = genericSummaryObject(
            normalizedToolName: normalizedToolName,
            statusWord: statusWord,
            processID: nil,
            exitCode: nil
        )
        guard let rawObject else { return jsonString(from: object) }
        if let chatID = smallStringValue(rawObject, keys: ["chat_id", "chatID"]) {
            object["chat_id"] = chatID
        }
        if let mode = smallStringValue(rawObject, keys: ["mode"]) {
            object["mode"] = mode
        }
        let diffCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["diff_count", "diffCount"])
            ?? (rawObject["diffs"] as? [Any])?.count
            ?? (rawObject["patches"] as? [Any])?.count
        if let diffCount {
            object["diff_count"] = diffCount
        }
        if let response = AgentToolResultProcessingContext.stringValue(rawObject, keys: ["response"]),
           !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            object["has_response"] = true
        } else if let hasResponse = AgentToolResultProcessingContext.boolValue(rawObject, keys: ["has_response", "hasResponse"]) {
            object["has_response"] = hasResponse
        }
        let rawErrors = rawObject["errors"] as? [Any] ?? []
        if !rawErrors.isEmpty {
            object["error_count"] = rawErrors.count
        } else if let errorCount = AgentToolResultProcessingContext.intValue(rawObject, keys: ["error_count", "errorCount"]) {
            object["error_count"] = errorCount
        }
        if let summaryText = oracleChatSummaryText(from: object) {
            object["summary_text"] = summaryText
        }
        if AgentToolResultProcessingContext.stringValue(rawObject, keys: ["status"]) == "partial_failure" {
            // Keep the canonical incomplete group outcome even if lane detail exceeds the budget.
            object["status"] = "partial_failure"
        }
        if let digest = oracleGroupDigest(from: rawObject) {
            var withDigest = object
            withDigest["oracle_count"] = digest["oracle_count"]
            withDigest["oracle_results"] = digest["oracle_results"]
            withDigest["oracle_group_id"] = digest["oracle_group_id"]
            if let json = jsonString(from: withDigest), !exceedsPersistedToolSummaryBudget(json) {
                return json
            }
        }
        if let json = jsonString(from: object), !exceedsPersistedToolSummaryBudget(json) {
            return json
        }
        return minimalResultJSON(
            statusWord: statusWord,
            normalizedToolName: normalizedToolName,
            summaryText: object["summary_text"] as? String
        )
    }

    private static func oracleChatSummaryText(from object: [String: Any]) -> String? {
        var parts: [String] = []
        if let mode = AgentToolResultProcessingContext.stringValue(object, keys: ["mode"]), !mode.isEmpty {
            parts.append(mode)
        }
        let diffCount = AgentToolResultProcessingContext.intValue(object, keys: ["diff_count", "diffCount"])
        if let chatID = AgentToolResultProcessingContext.stringValue(object, keys: ["chat_id", "chatID"]),
           !chatID.isEmpty,
           parts.isEmpty || (diffCount ?? 0) == 0
        {
            parts.append(chatID)
        }
        if let diffCount, diffCount > 0 {
            parts.append("\(diffCount) \(diffCount == 1 ? "diff" : "diffs")")
        }
        if parts.isEmpty,
           let errorCount = AgentToolResultProcessingContext.intValue(object, keys: ["error_count", "errorCount"]),
           errorCount > 0
        {
            parts.append("\(errorCount) \(errorCount == 1 ? "error" : "errors")")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " • ")
    }

    private static func normalizedAgentRunStatusWord(_ raw: String?) -> String? {
        guard let normalized = AgentTranscriptToolStatusSemantics.normalizedStatusWord(raw) else {
            return nil
        }
        switch normalized {
        case "success":
            return "completed"
        case "running", "waiting_for_input", "completed", "failed", "cancelled", "expired":
            return normalized
        default:
            return nil
        }
    }

    private static func transcriptStatusForAgentRunStatusWord(_ statusWord: String) -> AgentTranscriptToolStatus {
        switch statusWord {
        case "running":
            .running
        case "waiting_for_input":
            .warning
        case "completed":
            .success
        case "failed":
            .failed
        case "cancelled":
            .cancelled
        case "expired":
            .warning
        default:
            .unknown
        }
    }

    private static func smallStringValue(_ object: [String: Any]?, keys: [String]) -> String? {
        guard let value = AgentToolResultProcessingContext.stringValue(object, keys: keys)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty,
            value.count <= 240
        else {
            return nil
        }
        return value
    }

    private static let bashProcessIDRegex = try! NSRegularExpression(
        pattern: #"process\s+running\s+with\s+session\s+id\s+([^\s]+)"#,
        options: [.caseInsensitive]
    )
    private static let bashExitCodeRegex = try! NSRegularExpression(
        pattern: #"process\s+completed\s+with\s+exit\s+code\s+(-?[0-9]+)"#,
        options: [.caseInsensitive]
    )

    private static func bashTextProcessID(from raw: String?, context: AgentToolResultProcessingContext? = nil) -> String? {
        captureFirstGroup(
            in: raw,
            regex: bashProcessIDRegex,
            context: context
        )
    }

    private static func bashTextExitCode(from raw: String?, context: AgentToolResultProcessingContext? = nil) -> Int? {
        guard let captured = captureFirstGroup(
            in: raw,
            regex: bashExitCodeRegex,
            context: context
        ) else {
            return nil
        }
        return Int(captured)
    }

    private static func bashTextStatus(from raw: String?, context: AgentToolResultProcessingContext? = nil) -> String? {
        guard let raw, !raw.isEmpty else {
            return nil
        }
        if containsASCIIFoldedUTF8Literal(raw, "process running with session id")
            || containsASCIIFoldedUTF8Literal(raw, "\"status\":\"running\"")
            || containsASCIIFoldedUTF8Literal(raw, "\"status\": \"running\"")
        {
            return "running"
        }
        if let exitCode = bashTextExitCode(from: raw, context: context) {
            return exitCode == 0 ? "success" : "failed"
        }
        if containsASCIIFoldedUTF8Literal(raw, "stdin is closed for this session") {
            return "failed"
        }
        return nil
    }

    /// Zero-allocation case-insensitive ASCII search over UTF-8 bytes so multi-megabyte
    /// bash logs never allocate a full `String.lowercased()` copy during sanitization.
    private static func containsASCIIFoldedUTF8Literal(_ text: String, _ lowercaseASCIINeedle: StaticString) -> Bool {
        let needleCount = lowercaseASCIINeedle.utf8CodeUnitCount
        guard needleCount > 0 else { return true }
        guard text.utf8.count >= needleCount else { return false }
        let needleBase = lowercaseASCIINeedle.utf8Start
        let firstNeedle = needleBase[0]

        @inline(__always)
        func asciiLower(_ byte: UInt8) -> UInt8 {
            (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
        }

        if let fastResult = text.utf8.withContiguousStorageIfAvailable({ haystack -> Bool in
            guard let haystackBase = haystack.baseAddress, haystack.count >= needleCount else { return false }
            let limit = haystack.count - needleCount
            var i = 0
            while i <= limit {
                if asciiLower(haystackBase[i]) == firstNeedle {
                    var matched = true
                    var j = 1
                    while j < needleCount {
                        if asciiLower(haystackBase[i + j]) != needleBase[j] {
                            matched = false
                            break
                        }
                        j += 1
                    }
                    if matched { return true }
                }
                i += 1
            }
            return false
        }) {
            return fastResult
        }

        let utf8 = text.utf8
        var idx = utf8.startIndex
        let end = utf8.index(utf8.endIndex, offsetBy: -needleCount)
        while idx <= end {
            if asciiLower(utf8[idx]) == firstNeedle {
                var probe = utf8.index(after: idx)
                var j = 1
                var matched = true
                while j < needleCount {
                    if asciiLower(utf8[probe]) != needleBase[j] {
                        matched = false
                        break
                    }
                    probe = utf8.index(after: probe)
                    j += 1
                }
                if matched { return true }
            }
            if idx == end { break }
            idx = utf8.index(after: idx)
        }
        return false
    }

    private static func captureFirstGroup(
        in text: String?,
        regex: NSRegularExpression,
        context: AgentToolResultProcessingContext?
    ) -> String? {
        context?.recordRegexCapture()
        return capturedLivenessMarker(in: text, regex: regex)
    }

    // MARK: - Bounded payload scanning

    /// Byte budget scanned from each end of a raw tool payload when looking for the
    /// plain-text liveness markers (`process running with session id …`,
    /// `process completed with exit code …`). The limit matches the window
    /// `BashToolResultParser` already applies to the same markers, so a marker within
    /// 32 KB of either end is still found while a multi-megabyte payload no longer
    /// pays a full ICU regex pass on every sanitation (REPOPROMPT-1D2 / -1D9).
    /// Unlike that parser — which measures Characters and joins its two windows with
    /// a newline — these windows are measured in UTF-8 bytes and searched separately,
    /// and a capture that ends exactly at the head cut is rejected rather than
    /// reported truncated.
    package static let livenessMarkerScanByteLimit = 32768

    package struct LivenessScanWindow: Equatable {
        package let text: String
        /// The window stops before the payload ends, so a capture that runs up to the
        /// window's end may have lost trailing characters to the cut.
        package let isTruncatedAtEnd: Bool

        package init(
            text: String,
            isTruncatedAtEnd: Bool
        ) {
            self.text = text
            self.isTruncatedAtEnd = isTruncatedAtEnd
        }
    }

    /// The windows scanned for liveness markers, in scan order: the whole payload
    /// when it is at most twice `byteLimit` bytes, otherwise its first and last
    /// `byteLimit` bytes (cut at scalar boundaries). The windows are searched
    /// separately — never joined — so a match cannot be synthesised across the gap.
    package static func livenessScanWindows(
        for text: String,
        byteLimit: Int = livenessMarkerScanByteLimit
    ) -> [LivenessScanWindow] {
        let utf8 = text.utf8
        guard byteLimit > 0, utf8.count > byteLimit * 2 else {
            return [LivenessScanWindow(text: text, isTruncatedAtEnd: false)]
        }
        let headEnd = utf8.index(utf8.startIndex, offsetBy: byteLimit)
        let tailStart = utf8.index(utf8.endIndex, offsetBy: -byteLimit)
        return [
            LivenessScanWindow(text: String(text[..<headEnd]), isTruncatedAtEnd: true),
            LivenessScanWindow(text: String(text[tailStart...]), isTruncatedAtEnd: false)
        ]
    }

    /// First capture group of `regex` in the bounded scan windows of `text`, head
    /// window first. For payloads within the byte budget this is the plain
    /// whole-input `firstMatch`.
    package static func capturedLivenessMarker(in text: String?, regex: NSRegularExpression) -> String? {
        guard let text, !text.isEmpty else {
            return nil
        }
        for window in livenessScanWindows(for: text) {
            if let captured = captureFirstGroup(in: window, regex: regex) {
                return captured
            }
        }
        return nil
    }

    private static func captureFirstGroup(in window: LivenessScanWindow, regex: NSRegularExpression) -> String? {
        let text = window.text
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1
        else {
            return nil
        }
        let groupRange = match.range(at: 1)
        guard groupRange.location != NSNotFound else {
            return nil
        }
        // A capture reaching the end of a truncated head window may be cut short
        // (`exit code 12|345`); reject it rather than report a truncated value.
        if window.isTruncatedAtEnd, NSMaxRange(groupRange) >= range.length {
            return nil
        }
        guard let swiftRange = Range(groupRange, in: text) else {
            return nil
        }
        let captured = String(text[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return captured.isEmpty ? nil : captured
    }

    /// Exact UTF-8 substring test for an ASCII literal. Linear with a small constant
    /// (libc `memmem`), unlike Foundation's grapheme-walking `contains`.
    package static func containsUTF8Literal(_ text: String, _ literal: String) -> Bool {
        var haystack = text
        var needle = literal
        return haystack.withUTF8 { haystackBytes in
            needle.withUTF8 { needleBytes in
                guard let needleBase = needleBytes.baseAddress, !needleBytes.isEmpty else { return true }
                guard let haystackBase = haystackBytes.baseAddress, haystackBytes.count >= needleBytes.count else { return false }
                return memmem(haystackBase, haystackBytes.count, needleBase, needleBytes.count) != nil
            }
        }
    }

    private static func jsonObject(from raw: String?, context: AgentToolResultProcessingContext? = nil) -> [String: Any]? {
        if let context {
            return context.jsonObject(from: raw)
        }
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json
    }

    private static let persistedTurnSanitizationCache = PersistedTurnSanitizationCache()

    /// Bounded LRU cache of persistence-sanitized turns keyed by `turn.id` and verified by
    /// exact `Equatable` comparison on the input turn. Repeated auto-saves of multi-turn
    /// sessions reuse already-sanitized historical turns in O(1) while capping retained bytes.
    private final class PersistedTurnSanitizationCache: @unchecked Sendable {
        struct CachedTurn {
            let inputTurn: AgentTranscriptTurn
            let sanitizedTurn: AgentTranscriptTurn
            let sanitizedActivityCount: Int
            var accessSequence: UInt64
        }

        private let lock = NSLock()
        private let maxEntries = 64
        private let maxTurnUTF8Bytes = 131_072
        private var entries: [UUID: CachedTurn] = [:]
        private var accessCounter: UInt64 = 0

        func lookup(_ turn: AgentTranscriptTurn) -> (sanitizedTurn: AgentTranscriptTurn, sanitizedActivityCount: Int)? {
            guard hasToolActivities(turn) else { return nil }
            lock.lock()
            defer { lock.unlock() }
            guard var entry = entries[turn.id], entry.inputTurn == turn else {
                return nil
            }
            accessCounter &+= 1
            entry.accessSequence = accessCounter
            entries[turn.id] = entry
            return (entry.sanitizedTurn, entry.sanitizedActivityCount)
        }

        func store(
            inputTurn: AgentTranscriptTurn,
            sanitizedTurn: AgentTranscriptTurn,
            sanitizedActivityCount: Int
        ) {
            guard hasToolActivities(inputTurn),
                  estimatedPayloadBytes(inputTurn) <= maxTurnUTF8Bytes
            else {
                return
            }
            lock.lock()
            defer { lock.unlock() }
            accessCounter &+= 1
            entries[inputTurn.id] = CachedTurn(
                inputTurn: inputTurn,
                sanitizedTurn: sanitizedTurn,
                sanitizedActivityCount: sanitizedActivityCount,
                accessSequence: accessCounter
            )
            if entries.count > maxEntries,
               let lruID = entries.min(by: { $0.value.accessSequence < $1.value.accessSequence })?.key
            {
                entries.removeValue(forKey: lruID)
            }
        }

        private func hasToolActivities(_ turn: AgentTranscriptTurn) -> Bool {
            for span in turn.responseSpans {
                if span.activities.contains(where: { $0.toolExecution != nil || $0.itemKind == .toolCall || $0.itemKind == .toolResult }) {
                    return true
                }
            }
            return false
        }

        private func estimatedPayloadBytes(_ turn: AgentTranscriptTurn) -> Int {
            var total = turn.request?.text.utf8.count ?? 0
            for span in turn.responseSpans {
                for activity in span.activities {
                    total += activity.text.utf8.count
                    total += activity.toolExecution?.argsJSON?.utf8.count ?? 0
                    total += activity.toolExecution?.resultJSON?.utf8.count ?? 0
                    if total > maxTurnUTF8Bytes {
                        return total
                    }
                }
            }
            return total
        }
    }

    private static func jsonString(from object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return string
    }
}
