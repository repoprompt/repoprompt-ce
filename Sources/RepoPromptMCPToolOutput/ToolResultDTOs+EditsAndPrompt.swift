import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

package extension ToolResultDTOs {
    // MARK: - Apply Edits

    /// Compact summary returned by edit tools.
    ///
    /// Fields:
    /// - totalLinesChanged – sum of absolute line deltas across all committed chunks.
    /// - totalChunks       – number of diff chunks applied.
    struct EditSummary: Codable, Equatable {
        package let status: String // "success", "partial", "failed", "no_change"
        package let editsRequested: Int
        package let editsApplied: Int
        package let addedLines: Int?
        package let deletedLines: Int?
        package let totalLinesChanged: Int?
        package let totalChunks: Int?
        package let results: [EditOutcome]? // Provided by diff generator utilities
        package let unifiedDiff: String?
        package let cardUnifiedDiff: String?
        package var displayUnifiedDiff: String? {
            [cardUnifiedDiff, unifiedDiff].compactMap(\.self).first { !$0.isEmpty }
        }

        // Extra context – used for friendlier UI and fallback reporting
        package let note: String?
        package let fileCreated: Bool?
        package let fileOverwritten: Bool?
        package let reviewStatus: String?
        package let rejectionReason: String?
        package let requiresUserApproval: Bool?
        package let errorMessage: String?
        package let errorCode: String?
        package let retryable: Bool?
        package let retryAfterMilliseconds: Int?
        package let suggestion: String?
        package let operationID: String?
        package let mutationState: String?
        package let freshness: String?

        package init(
            status: String,
            editsRequested: Int,
            editsApplied: Int,
            addedLines: Int?,
            deletedLines: Int?,
            totalLinesChanged: Int?,
            totalChunks: Int?,
            results: [EditOutcome]?,
            unifiedDiff: String?,
            cardUnifiedDiff: String?,
            note: String?,
            fileCreated: Bool?,
            fileOverwritten: Bool?,
            reviewStatus: String?,
            rejectionReason: String?,
            requiresUserApproval: Bool?,
            errorMessage: String? = nil,
            errorCode: String? = nil,
            retryable: Bool? = nil,
            retryAfterMilliseconds: Int? = nil,
            suggestion: String? = nil,
            operationID: String? = nil,
            mutationState: String? = nil,
            freshness: String? = nil
        ) {
            self.status = status
            self.editsRequested = editsRequested
            self.editsApplied = editsApplied
            self.addedLines = addedLines
            self.deletedLines = deletedLines
            self.totalLinesChanged = totalLinesChanged
            self.totalChunks = totalChunks
            self.results = results
            self.unifiedDiff = unifiedDiff
            self.cardUnifiedDiff = cardUnifiedDiff
            self.note = note
            self.fileCreated = fileCreated
            self.fileOverwritten = fileOverwritten
            self.reviewStatus = reviewStatus
            self.rejectionReason = rejectionReason
            self.requiresUserApproval = requiresUserApproval
            self.errorMessage = errorMessage
            self.errorCode = errorCode
            self.retryable = retryable
            self.retryAfterMilliseconds = retryAfterMilliseconds
            self.suggestion = suggestion
            self.operationID = operationID
            self.mutationState = mutationState
            self.freshness = freshness
        }

        private enum CodingKeys: String, CodingKey {
            case status
            case editsRequested = "edits_requested"
            case editsApplied = "edits_applied"
            case addedLines = "added_lines"
            case deletedLines = "deleted_lines"
            case totalLinesChanged = "total_lines_changed"
            case totalChunks = "total_chunks"
            case results
            case unifiedDiff = "unified_diff"
            case cardUnifiedDiff = "card_unified_diff"
            case note
            case fileCreated = "file_created"
            case fileOverwritten = "file_overwritten"
            case reviewStatus = "review_status"
            case rejectionReason = "rejection_reason"
            case requiresUserApproval = "requires_user_approval"
            case errorMessage = "error"
            case errorCode = "error_code"
            case retryable
            case retryAfterMilliseconds = "retry_after_ms"
            case suggestion
            case operationID = "operation_id"
            case mutationState = "mutation_state"
            case freshness
        }
    }

    struct ApplyPatchSummary: Codable, Equatable {
        package struct Change: Codable, Equatable {
            package let path: String
            package let kind: String
            package let movePath: String?
            package let diff: String

            private enum CodingKeys: String, CodingKey {
                case path
                case kind
                case movePath = "move_path"
                case diff
            }

            package init(
                path: String,
                kind: String,
                movePath: String?,
                diff: String
            ) {
                self.path = path
                self.kind = kind
                self.movePath = movePath
                self.diff = diff
            }
        }

        package let status: String
        package let changes: [Change]
        package let output: String?
        package let changeCount: Int
        package let summaryOnly: Bool?

        private enum CodingKeys: String, CodingKey {
            case status
            case changes
            case output
            case changeCount = "change_count"
            case summaryOnly = "summary_only"
        }

        package init(
            status: String,
            changes: [Change],
            output: String?,
            changeCount: Int,
            summaryOnly: Bool?
        ) {
            self.status = status
            self.changes = changes
            self.output = output
            self.changeCount = changeCount
            self.summaryOnly = summaryOnly
        }
    }

    // MARK: - Cursor Native Edit

    struct CursorNativeEditSummary: Decodable, Equatable {
        package struct Content: Decodable, Equatable {
            package let type: String?
            package let path: String?
            package let oldText: String?
            package let newText: String?
            package let unifiedDiff: String?
            package let oldTextTruncated: Bool?
            package let newTextTruncated: Bool?
            package let diffTruncated: Bool?

            private enum CodingKeys: String, CodingKey {
                case type
                case path
                case oldText
                case newText
                case oldTextSnake = "old_text"
                case newTextSnake = "new_text"
                case unifiedDiff = "unified_diff"
                case cardUnifiedDiff = "card_unified_diff"
                case oldTextTruncated = "oldText_truncated"
                case newTextTruncated = "newText_truncated"
                case oldTextTruncatedSnake = "old_text_truncated"
                case newTextTruncatedSnake = "new_text_truncated"
                case oldTextTruncatedCamel = "oldTextTruncated"
                case newTextTruncatedCamel = "newTextTruncated"
                case diffTruncated = "diff_truncated"
                case diffTruncatedCamel = "diffTruncated"
            }

            package init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                type = try container.decodeIfPresent(String.self, forKey: .type)
                path = try container.decodeIfPresent(String.self, forKey: .path)
                oldText = try container.decodeIfPresent(String.self, forKey: .oldText)
                    ?? container.decodeIfPresent(String.self, forKey: .oldTextSnake)
                newText = try container.decodeIfPresent(String.self, forKey: .newText)
                    ?? container.decodeIfPresent(String.self, forKey: .newTextSnake)
                unifiedDiff = try container.decodeIfPresent(String.self, forKey: .unifiedDiff)
                    ?? container.decodeIfPresent(String.self, forKey: .cardUnifiedDiff)
                oldTextTruncated = try container.decodeIfPresent(Bool.self, forKey: .oldTextTruncated)
                    ?? container.decodeIfPresent(Bool.self, forKey: .oldTextTruncatedSnake)
                    ?? container.decodeIfPresent(Bool.self, forKey: .oldTextTruncatedCamel)
                newTextTruncated = try container.decodeIfPresent(Bool.self, forKey: .newTextTruncated)
                    ?? container.decodeIfPresent(Bool.self, forKey: .newTextTruncatedSnake)
                    ?? container.decodeIfPresent(Bool.self, forKey: .newTextTruncatedCamel)
                diffTruncated = try container.decodeIfPresent(Bool.self, forKey: .diffTruncated)
                    ?? container.decodeIfPresent(Bool.self, forKey: .diffTruncatedCamel)
            }

            package init(
                type: String?,
                path: String?,
                oldText: String?,
                newText: String?,
                unifiedDiff: String?,
                oldTextTruncated: Bool?,
                newTextTruncated: Bool?,
                diffTruncated: Bool?
            ) {
                self.type = type
                self.path = path
                self.oldText = oldText
                self.newText = newText
                self.unifiedDiff = unifiedDiff
                self.oldTextTruncated = oldTextTruncated
                self.newTextTruncated = newTextTruncated
                self.diffTruncated = diffTruncated
            }
        }

        package let status: String?
        package let acpStatus: String?
        package let kind: String?
        package let title: String?
        package let content: [Content]?
        package let changeCount: Int?
        package let summaryOnly: Bool?

        private enum CodingKeys: String, CodingKey {
            case status
            case acpStatus = "acp_status"
            case kind
            case title
            case content
            case changeCount = "change_count"
            case summaryOnly = "summary_only"
        }

        package init(
            status: String?,
            acpStatus: String?,
            kind: String?,
            title: String?,
            content: [Content]?,
            changeCount: Int?,
            summaryOnly: Bool?
        ) {
            self.status = status
            self.acpStatus = acpStatus
            self.kind = kind
            self.title = title
            self.content = content
            self.changeCount = changeCount
            self.summaryOnly = summaryOnly
        }
    }

    // MARK: - Chat Send

    struct ChatSendDTO: Codable, Equatable {
        package struct Diff: Codable, Equatable {
            package let path: String
            package let patch: String

            package init(
                path: String,
                patch: String
            ) {
                self.path = path
                self.patch = patch
            }
        }

        package struct OracleLaneErrorDTO: Codable, Equatable {
            package let code: String
            package let message: String
            package let partialResponse: String?

            private enum CodingKeys: String, CodingKey {
                case code
                case message
                case partialResponse = "partial_response"
            }

            package init(
                code: String,
                message: String,
                partialResponse: String?
            ) {
                self.code = code
                self.message = message
                self.partialResponse = partialResponse
            }
        }

        package struct OracleLaneDTO: Codable, Equatable {
            package struct ExecutionProfileDTO: Codable, Equatable {
                package let providerID: String
                package let modelID: String
                package let effectiveReasoningEffort: String?

                private enum CodingKeys: String, CodingKey {
                    case providerID = "provider_id"
                    case modelID = "model_id"
                    case effectiveReasoningEffort = "effective_reasoning_effort"
                }

                package init(
                    providerID: String,
                    modelID: String,
                    effectiveReasoningEffort: String?
                ) {
                    self.providerID = providerID
                    self.modelID = modelID
                    self.effectiveReasoningEffort = effectiveReasoningEffort
                }
            }

            package let laneIndex: Int
            package let role: String
            package let chatID: String
            package let providerID: String?
            package let modelID: String
            package let status: String
            package let executionProfile: ExecutionProfileDTO?
            package let response: String?
            package let error: OracleLaneErrorDTO?

            private enum CodingKeys: String, CodingKey {
                case laneIndex = "lane_index"
                case role
                case chatID = "chat_id"
                case providerID = "provider_id"
                case modelID = "model_id"
                case status
                case executionProfile = "execution_profile"
                case response
                case error
            }

            package init(
                laneIndex: Int,
                role: String,
                chatID: String,
                providerID: String?,
                modelID: String,
                status: String,
                executionProfile: ExecutionProfileDTO?,
                response: String?,
                error: OracleLaneErrorDTO?
            ) {
                self.laneIndex = laneIndex
                self.role = role
                self.chatID = chatID
                self.providerID = providerID
                self.modelID = modelID
                self.status = status
                self.executionProfile = executionProfile
                self.response = response
                self.error = error
            }
        }

        package struct OracleWarningDTO: Codable, Equatable {
            package let code: String
            package let message: String

            package init(
                code: String,
                message: String
            ) {
                self.code = code
                self.message = message
            }
        }

        package let chatID: String?
        package let mode: String?
        package let response: String?
        package let diffs: [Diff]?
        package let errors: [String]?
        package let oracleGroupID: String?
        package let oracleReconciliationGuidance: String?
        package let status: String?
        package let oracleCount: Int?
        package let oracleResults: [OracleLaneDTO]?
        package let warnings: [OracleWarningDTO]?

        private enum CodingKeys: String, CodingKey {
            case chatID = "chat_id"
            case mode
            case response
            case diffs
            case patches
            case errors
            case oracleGroupID = "oracle_group_id"
            case oracleReconciliationGuidance = "oracle_reconciliation_guidance"
            case status
            case oracleCount = "oracle_count"
            case oracleResults = "oracle_results"
            case warnings
        }

        package init(
            chatID: String?,
            mode: String?,
            response: String?,
            diffs: [Diff]?,
            errors: [String]?,
            oracleGroupID: String? = nil,
            oracleReconciliationGuidance: String? = nil,
            status: String? = nil,
            oracleCount: Int? = nil,
            oracleResults: [OracleLaneDTO]? = nil,
            warnings: [OracleWarningDTO]? = nil
        ) {
            self.chatID = chatID
            self.mode = mode
            self.response = response
            self.diffs = diffs
            self.errors = errors
            self.oracleGroupID = oracleGroupID
            self.oracleReconciliationGuidance = oracleReconciliationGuidance
            self.status = status
            self.oracleCount = oracleCount
            self.oracleResults = oracleResults
            self.warnings = warnings
        }

        package init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            chatID = try container.decodeIfPresent(String.self, forKey: .chatID)
            mode = try container.decodeIfPresent(String.self, forKey: .mode)
            response = try container.decodeIfPresent(String.self, forKey: .response)
            if let decodedDiffs = try container.decodeIfPresent([Diff].self, forKey: .diffs) {
                diffs = decodedDiffs
            } else {
                diffs = try container.decodeIfPresent([Diff].self, forKey: .patches)
            }
            errors = try container.decodeIfPresent([String].self, forKey: .errors)
            oracleGroupID = try container.decodeIfPresent(String.self, forKey: .oracleGroupID)
            oracleReconciliationGuidance = try container.decodeIfPresent(String.self, forKey: .oracleReconciliationGuidance)
            status = try container.decodeIfPresent(String.self, forKey: .status)
            oracleCount = try container.decodeIfPresent(Int.self, forKey: .oracleCount)
            oracleResults = try container.decodeIfPresent([OracleLaneDTO].self, forKey: .oracleResults)
            warnings = try container.decodeIfPresent([OracleWarningDTO].self, forKey: .warnings)
        }

        package func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(chatID, forKey: .chatID)
            try container.encodeIfPresent(mode, forKey: .mode)
            try container.encodeIfPresent(response, forKey: .response)
            try container.encodeIfPresent(diffs, forKey: .diffs)
            try container.encodeIfPresent(errors, forKey: .errors)
            try container.encodeIfPresent(oracleGroupID, forKey: .oracleGroupID)
            try container.encodeIfPresent(oracleReconciliationGuidance, forKey: .oracleReconciliationGuidance)
            try container.encodeIfPresent(status, forKey: .status)
            try container.encodeIfPresent(oracleCount, forKey: .oracleCount)
            try container.encodeIfPresent(oracleResults, forKey: .oracleResults)
            try container.encodeIfPresent(warnings, forKey: .warnings)
        }
    }

    // MARK: - Context Builder

    struct ContextBuilderDTO: Codable, Equatable {
        package let tabID: String?
        package let status: String?
        package let prompt: String?
        package let fileCount: Int?
        package let totalTokens: Int?
        package let selection: String?
        package let responseType: String?
        package let plan: ChatSendDTO?
        package let review: ChatSendDTO?
        package let followUpHint: String?
        package let message: String?
        package let summary: String?

        private enum CodingKeys: String, CodingKey {
            case tabID = "context_id"
            case status
            case prompt
            case fileCount = "file_count"
            case totalTokens = "total_tokens"
            case selection
            case responseType = "response_type"
            case plan
            case review
            case followUpHint = "follow_up_hint"
            case message
            case summary
        }

        private enum LegacyCodingKeys: String, CodingKey {
            case tabID = "tab_id"
        }

        package init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)

            tabID = try container.decodeIfPresent(String.self, forKey: .tabID)
                ?? legacyContainer.decodeIfPresent(String.self, forKey: .tabID)
            status = try container.decodeIfPresent(String.self, forKey: .status)
            prompt = try container.decodeIfPresent(String.self, forKey: .prompt)
            fileCount = try container.decodeIfPresent(Int.self, forKey: .fileCount)
            totalTokens = try container.decodeIfPresent(Int.self, forKey: .totalTokens)
            selection = try container.decodeIfPresent(String.self, forKey: .selection)
            responseType = try container.decodeIfPresent(String.self, forKey: .responseType)
            plan = try container.decodeIfPresent(ChatSendDTO.self, forKey: .plan)
            review = try container.decodeIfPresent(ChatSendDTO.self, forKey: .review)
            followUpHint = try container.decodeIfPresent(String.self, forKey: .followUpHint)
            message = try container.decodeIfPresent(String.self, forKey: .message)
            summary = try container.decodeIfPresent(String.self, forKey: .summary)
        }

        package init(
            tabID: String?,
            status: String?,
            prompt: String?,
            fileCount: Int?,
            totalTokens: Int?,
            selection: String?,
            responseType: String?,
            plan: ChatSendDTO?,
            review: ChatSendDTO?,
            followUpHint: String?,
            message: String?,
            summary: String?
        ) {
            self.tabID = tabID
            self.status = status
            self.prompt = prompt
            self.fileCount = fileCount
            self.totalTokens = totalTokens
            self.selection = selection
            self.responseType = responseType
            self.plan = plan
            self.review = review
            self.followUpHint = followUpHint
            self.message = message
            self.summary = summary
        }
    }

    // MARK: - Models

    struct SupportedModesInfo: Codable, Equatable {
        package let chat: Bool
        package let plan: Bool
        package let review: Bool

        package init(
            chat: Bool,
            plan: Bool,
            review: Bool
        ) {
            self.chat = chat
            self.plan = plan
            self.review = review
        }
    }

    struct ModelInfo: Codable, Equatable {
        package let id: String
        package let name: String
        package let description: String?
        package let supportedModes: SupportedModesInfo?

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case description
            case supportedModes = "supported_modes"
        }

        package init(
            id: String,
            name: String,
            description: String?,
            supportedModes: SupportedModesInfo?
        ) {
            self.id = id
            self.name = name
            self.description = description
            self.supportedModes = supportedModes
        }
    }

    struct ListModelsReply: Codable, Equatable {
        package let models: [ModelInfo]
        package let total: Int

        package init(
            models: [ModelInfo],
            total: Int
        ) {
            self.models = models
            self.total = total
        }
    }

    // MARK: - File Actions

    struct FileActionReply: Codable, Equatable {
        package let status: String // "ok" or error/other statuses
        package let action: String // "create", "delete", "move"
        package let path: String
        package let newPath: String? // present for move/rename
        package let warning: String?
        package let operationID: String?
        package let mutationState: String?
        package let freshness: String?
        package let errorMessage: String?
        package let errorCode: String?
        package let retryable: Bool?
        package let retryAfterMilliseconds: Int?
        package let suggestion: String?

        package init(
            status: String,
            action: String,
            path: String,
            newPath: String?,
            warning: String? = nil,
            operationID: String? = nil,
            mutationState: String? = nil,
            freshness: String? = nil,
            errorMessage: String? = nil,
            errorCode: String? = nil,
            retryable: Bool? = nil,
            retryAfterMilliseconds: Int? = nil,
            suggestion: String? = nil
        ) {
            self.status = status
            self.action = action
            self.path = path
            self.newPath = newPath
            self.warning = warning
            self.operationID = operationID
            self.mutationState = mutationState
            self.freshness = freshness
            self.errorMessage = errorMessage
            self.errorCode = errorCode
            self.retryable = retryable
            self.retryAfterMilliseconds = retryAfterMilliseconds
            self.suggestion = suggestion
        }

        private enum CodingKeys: String, CodingKey {
            case status
            case action
            case path
            case newPath = "new_path"
            case warning
            case operationID = "operation_id"
            case mutationState = "mutation_state"
            case freshness
            case errorMessage = "error"
            case errorCode = "error_code"
            case retryable
            case retryAfterMilliseconds = "retry_after_ms"
            case suggestion
        }
    }

    // MARK: - Copy Preset DTOs

    /// Compact identifier for a copy preset
    struct CopyPresetDescriptorDTO: Codable, Equatable {
        package let id: String // UUID string
        package let name: String
        package let kind: String? // CopyPresetKind.rawValue
        package let isBuiltIn: Bool

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case kind
            case isBuiltIn = "is_built_in"
        }

        package init(
            id: String,
            name: String,
            kind: String?,
            isBuiltIn: Bool
        ) {
            self.id = id
            self.name = name
            self.kind = kind
            self.isBuiltIn = isBuiltIn
        }
    }

    /// Full preset listing with configuration details
    struct CopyPresetListItemDTO: Codable, Equatable {
        package let preset: CopyPresetDescriptorDTO
        package let description: String?
        package let icon: String?

        // Raw preset fields (may be nil meaning "uses workspace/UI defaults")
        package let includeFiles: Bool?
        package let includeUserPrompt: Bool?
        package let includeMetaPrompts: Bool?
        package let includeFileTree: Bool?
        package let fileTreeMode: String? // "auto"|"full"|"selected"|"none"|nil
        package let codeMapUsage: String? // "auto"|"complete"|"selected"|"none"|nil
        package let gitInclusion: String? // "none"|"selected"|"complete"|nil

        private enum CodingKeys: String, CodingKey {
            case preset
            case description
            case icon
            case includeFiles = "include_files"
            case includeUserPrompt = "include_user_prompt"
            case includeMetaPrompts = "include_meta_prompts"
            case includeFileTree = "include_file_tree"
            case fileTreeMode = "file_tree_mode"
            case codeMapUsage = "codemap_usage"
            case gitInclusion = "git_inclusion"
        }

        package init(
            preset: CopyPresetDescriptorDTO,
            description: String?,
            icon: String?,
            includeFiles: Bool?,
            includeUserPrompt: Bool?,
            includeMetaPrompts: Bool?,
            includeFileTree: Bool?,
            fileTreeMode: String?,
            codeMapUsage: String?,
            gitInclusion: String?
        ) {
            self.preset = preset
            self.description = description
            self.icon = icon
            self.includeFiles = includeFiles
            self.includeUserPrompt = includeUserPrompt
            self.includeMetaPrompts = includeMetaPrompts
            self.includeFileTree = includeFileTree
            self.fileTreeMode = fileTreeMode
            self.codeMapUsage = codeMapUsage
            self.gitInclusion = gitInclusion
        }
    }

    /// Active vs effective preset context (for override scenarios)
    struct CopyPresetContextDTO: Codable, Equatable {
        package let active: CopyPresetDescriptorDTO
        package let effective: CopyPresetDescriptorDTO // equals active if no override
        package let isOverridden: Bool

        private enum CodingKeys: String, CodingKey {
            case active
            case effective
            case isOverridden = "is_overridden"
        }

        package init(
            active: CopyPresetDescriptorDTO,
            effective: CopyPresetDescriptorDTO,
            isOverridden: Bool
        ) {
            self.active = active
            self.effective = effective
            self.isOverridden = isOverridden
        }
    }

    /// Summary of how selection would render under a copy preset
    struct CopyPresetProjectionSummaryDTO: Codable, Equatable {
        package let codeMapUsage: String
        package let includesFiles: Bool
        package let totalTokens: Int

        private enum CodingKeys: String, CodingKey {
            case codeMapUsage = "codemap_usage"
            case includesFiles = "includes_files"
            case totalTokens = "total_tokens"
        }

        package init(
            codeMapUsage: String,
            includesFiles: Bool,
            totalTokens: Int
        ) {
            self.codeMapUsage = codeMapUsage
            self.includesFiles = includesFiles
            self.totalTokens = totalTokens
        }
    }

    // MARK: - Unified prompt + selection + context (codemaps-first)

    struct TokenAccountingDTO: Codable, Equatable {
        package let status: String
        package let source: String
        package let refreshPending: Bool
        package let incompleteComponents: [String]?

        package init(
            status: String,
            source: String,
            refreshPending: Bool,
            incompleteComponents: [String]? = nil
        ) {
            self.status = status
            self.source = source
            self.refreshPending = refreshPending
            self.incompleteComponents = incompleteComponents
        }

        private enum CodingKeys: String, CodingKey {
            case status
            case source
            case refreshPending = "refresh_pending"
            case incompleteComponents = "incomplete_components"
        }
    }

    struct TokenStats: Codable, Equatable {
        package let total: Int
        package let files: Int
        package let prompt: Int?
        package let fileTree: Int?
        package let meta: Int?
        package let git: Int?
        package let other: Int?
        /// Token count from full files and slices (excludes codemaps)
        package let filesContent: Int?
        /// Token count from codemaps only
        package let codemaps: Int?

        package init(
            total: Int,
            files: Int,
            prompt: Int? = nil,
            fileTree: Int? = nil,
            meta: Int? = nil,
            git: Int? = nil,
            other: Int? = nil,
            filesContent: Int? = nil,
            codemaps: Int? = nil
        ) {
            self.total = total
            self.files = files
            self.prompt = prompt
            self.fileTree = fileTree
            self.meta = meta
            self.git = git
            self.other = other
            self.filesContent = filesContent
            self.codemaps = codemaps
        }

        private enum CodingKeys: String, CodingKey {
            case total
            case files
            case prompt
            case fileTree = "file_tree"
            case meta
            case git
            case other
            case filesContent = "files_content"
            case codemaps
        }
    }

    // MARK: - Prompt (read/write)

    struct PromptReply: Codable, Equatable {
        package let prompt: String
        package let lines: Int

        // Preset information
        package let copyPresetName: String?
        package let chatPresetName: String?
        package let chatMode: String? // "chat", "plan", "review"

        // Configuration breakdown (what's included in the prompt)
        package let includesFiles: Bool?
        package let includesFileTree: Bool?
        package let includesCodemaps: Bool?
        package let includesGitDiff: Bool?
        package let includesUserPrompt: Bool?
        package let includesMetaPrompts: Bool?
        package let includesStoredPrompts: Bool?

        // Detailed settings
        package let fileTreeMode: String? // "auto", "full", "selected", "none"
        package let codeMapUsage: String? // "none", "auto", "complete", "selected"
        package let gitInclusion: String? // "none", "selected", "complete"

        // Token counts
        package let effectiveTokens: Int? // Tokens for the actual prompt being sent
        package let fullFilesTokens: Int? // Tokens if full files were included

        // Codemap details (when codemaps are included)
        package let codeMapFileCount: Int? // Number of files with codemaps
        package let codeMapTokens: Int? // Tokens consumed by codemaps
        package let codeMapFiles: [String]? // List of file paths with codemaps

        private enum CodingKeys: String, CodingKey {
            case prompt
            case lines
            case copyPresetName = "copy_preset_name"
            case chatPresetName = "chat_preset_name"
            case chatMode = "chat_mode"
            case includesFiles = "includes_files"
            case includesFileTree = "includes_file_tree"
            case includesCodemaps = "includes_codemaps"
            case includesGitDiff = "includes_git_diff"
            case includesUserPrompt = "includes_user_prompt"
            case includesMetaPrompts = "includes_meta_prompts"
            case includesStoredPrompts = "includes_stored_prompts"
            case fileTreeMode = "file_tree_mode"
            case codeMapUsage = "codemap_usage"
            case gitInclusion = "git_inclusion"
            case effectiveTokens = "effective_tokens"
            case fullFilesTokens = "full_files_tokens"
            case codeMapFileCount = "codemap_file_count"
            case codeMapTokens = "codemap_tokens"
            case codeMapFiles = "codemap_files"
        }

        package init(
            prompt: String,
            lines: Int,
            copyPresetName: String?,
            chatPresetName: String?,
            chatMode: String?,
            includesFiles: Bool?,
            includesFileTree: Bool?,
            includesCodemaps: Bool?,
            includesGitDiff: Bool?,
            includesUserPrompt: Bool?,
            includesMetaPrompts: Bool?,
            includesStoredPrompts: Bool?,
            fileTreeMode: String?,
            codeMapUsage: String?,
            gitInclusion: String?,
            effectiveTokens: Int?,
            fullFilesTokens: Int?,
            codeMapFileCount: Int?,
            codeMapTokens: Int?,
            codeMapFiles: [String]?
        ) {
            self.prompt = prompt
            self.lines = lines
            self.copyPresetName = copyPresetName
            self.chatPresetName = chatPresetName
            self.chatMode = chatMode
            self.includesFiles = includesFiles
            self.includesFileTree = includesFileTree
            self.includesCodemaps = includesCodemaps
            self.includesGitDiff = includesGitDiff
            self.includesUserPrompt = includesUserPrompt
            self.includesMetaPrompts = includesMetaPrompts
            self.includesStoredPrompts = includesStoredPrompts
            self.fileTreeMode = fileTreeMode
            self.codeMapUsage = codeMapUsage
            self.gitInclusion = gitInclusion
            self.effectiveTokens = effectiveTokens
            self.fullFilesTokens = fullFilesTokens
            self.codeMapFileCount = codeMapFileCount
            self.codeMapTokens = codeMapTokens
            self.codeMapFiles = codeMapFiles
        }
    }

    // MARK: - Prompt Export

    struct PromptExportReply: Codable, Equatable {
        package let path: String
        package let tokens: Int
        package let bytes: Int
        package let files: [SelectedFileInfo]
        /// The copy preset used for this export (if overridden or for informational purposes)
        package let copyPreset: CopyPresetDescriptorDTO?

        private enum CodingKeys: String, CodingKey {
            case path
            case tokens
            case bytes
            case files
            case copyPreset = "copy_preset"
        }

        package init(
            path: String,
            tokens: Int,
            bytes: Int,
            files: [SelectedFileInfo],
            copyPreset: CopyPresetDescriptorDTO?
        ) {
            self.path = path
            self.tokens = tokens
            self.bytes = bytes
            self.files = files
            self.copyPreset = copyPreset
        }
    }

    /// Reply for list_presets operation
    struct PresetsListReply: Codable, Equatable {
        package let presets: [CopyPresetListItemDTO]

        package init(
            presets: [CopyPresetListItemDTO]
        ) {
            self.presets = presets
        }
    }

    /// Envelope for prompt tool results (discriminated by `op` field)
    struct PromptToolEnvelope: Codable, Equatable {
        package let op: String
        package let prompt: PromptReply?
        package let export: PromptExportReply?
        package let presetsList: PresetsListReply?
        package let selectedPreset: CopyPresetDescriptorDTO?

        private enum CodingKeys: String, CodingKey {
            case op
            case prompt
            case export
            case presetsList = "presets_list"
            case selectedPreset = "selected_preset"
        }

        package static func forPrompt(_ reply: PromptReply, op: String) -> PromptToolEnvelope {
            PromptToolEnvelope(op: op, prompt: reply, export: nil, presetsList: nil, selectedPreset: nil)
        }

        package static func forExport(_ reply: PromptExportReply) -> PromptToolEnvelope {
            PromptToolEnvelope(op: "export", prompt: nil, export: reply, presetsList: nil, selectedPreset: nil)
        }

        package static func forPresetsList(_ presets: [CopyPresetListItemDTO]) -> PromptToolEnvelope {
            PromptToolEnvelope(op: "list_presets", prompt: nil, export: nil, presetsList: PresetsListReply(presets: presets), selectedPreset: nil)
        }

        package static func forSelectPreset(_ preset: CopyPresetDescriptorDTO) -> PromptToolEnvelope {
            PromptToolEnvelope(op: "select_preset", prompt: nil, export: nil, presetsList: nil, selectedPreset: preset)
        }

        package init(
            op: String,
            prompt: PromptReply?,
            export: PromptExportReply?,
            presetsList: PresetsListReply?,
            selectedPreset: CopyPresetDescriptorDTO?
        ) {
            self.op = op
            self.prompt = prompt
            self.export = export
            self.presetsList = presetsList
            self.selectedPreset = selectedPreset
        }
    }

    /// Unified prompt-context payload for `workspace_context`
    struct PromptContextDTO: Codable, Equatable {
        package let prompt: String
        package let selection: SelectedFilesReply?
        /// When requested, raw content blocks (from selected files)
        package let fileBlocks: [String]?
        /// When requested (default), the codemap aggregation + unmapped files
        package let codeStructure: SelectedCodeStructureDTO?
        /// Optional selected file tree
        package let fileTree: FileTreeDTO?
        /// Optional token stats (normalized/agent view - always includes codemaps)
        package let tokenStats: TokenStats?
        /// Token stats matching user's copy preset settings (codemaps may be disabled)
        package let userTokenStats: TokenStats?
        /// Explains why tokenStats and userTokenStats differ (e.g., codemap settings)
        package let tokenStatsNote: String?
        /// Cache freshness and pending refresh state for token fields.
        package let tokenAccounting: TokenAccountingDTO?
        /// Active and effective copy preset information (when override is used)
        package let copyPreset: CopyPresetContextDTO?
        /// Available copy presets (when include contains "presets")
        package let copyPresets: [CopyPresetListItemDTO]?
        /// Active logical→effective worktree scope for filesystem-derived context.
        package let worktreeScope: WorktreeScopeDTO?

        package init(
            prompt: String,
            selection: SelectedFilesReply?,
            fileBlocks: [String]?,
            codeStructure: SelectedCodeStructureDTO?,
            fileTree: FileTreeDTO?,
            tokenStats: TokenStats?,
            userTokenStats: TokenStats?,
            tokenStatsNote: String?,
            tokenAccounting: TokenAccountingDTO? = nil,
            copyPreset: CopyPresetContextDTO?,
            copyPresets: [CopyPresetListItemDTO]?,
            worktreeScope: WorktreeScopeDTO? = nil
        ) {
            self.prompt = prompt
            self.selection = selection
            self.fileBlocks = fileBlocks
            self.codeStructure = codeStructure
            self.fileTree = fileTree
            self.tokenStats = tokenStats
            self.userTokenStats = userTokenStats
            self.tokenStatsNote = tokenStatsNote
            self.tokenAccounting = tokenAccounting
            self.copyPreset = copyPreset
            self.copyPresets = copyPresets
            self.worktreeScope = worktreeScope
        }

        private enum CodingKeys: String, CodingKey {
            case prompt
            case selection
            case fileBlocks = "file_blocks"
            case codeStructure = "code_structure"
            case fileTree = "file_tree"
            case tokenStats = "token_stats"
            case userTokenStats = "user_token_stats"
            case tokenStatsNote = "token_stats_note"
            case tokenAccounting = "token_accounting"
            case copyPreset = "copy_preset"
            case copyPresets = "copy_presets"
            case worktreeScope = "worktree_scope"
        }
    }
}

package extension ToolResultDTOs.TokenStats {
    static func from(breakdown: TokenComponentBreakdown, files filesTokens: Int, content filesContentTokens: Int?, codemaps codemapsTokens: Int?) -> Self {
        let promptTokens = breakdown.promptDisplay
        let metaTokens = breakdown.instructions
        let treeTokens = breakdown.fileTree
        let gitTokens = breakdown.gitDiff
        let otherTokens = breakdown.other
        return .init(
            total: filesTokens + breakdown.totalNonFile,
            files: filesTokens,
            prompt: promptTokens > 0 ? promptTokens : nil,
            fileTree: treeTokens > 0 ? treeTokens : nil,
            meta: metaTokens > 0 ? metaTokens : nil,
            git: gitTokens > 0 ? gitTokens : nil,
            other: otherTokens > 0 ? otherTokens : nil,
            filesContent: filesContentTokens,
            codemaps: codemapsTokens
        )
    }
}
