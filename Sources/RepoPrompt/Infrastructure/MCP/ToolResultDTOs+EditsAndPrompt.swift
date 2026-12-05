import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension ToolResultDTOs {
    // MARK: - Apply Edits

    /// Compact summary returned by edit tools.
    ///
    /// Fields:
    /// - totalLinesChanged – sum of absolute line deltas across all committed chunks.
    /// - totalChunks       – number of diff chunks applied.
    struct EditSummary: Codable, Equatable {
        let status: String // "success", "partial", "failed", "no_change"
        let editsRequested: Int
        let editsApplied: Int
        let addedLines: Int?
        let deletedLines: Int?
        let totalLinesChanged: Int?
        let totalChunks: Int?
        let results: [EditOutcome]? // Provided by diff generator utilities
        let unifiedDiff: String?
        let cardUnifiedDiff: String?
        var displayUnifiedDiff: String? {
            [cardUnifiedDiff, unifiedDiff].compactMap(\.self).first { !$0.isEmpty }
        }

        // Extra context – used for friendlier UI and fallback reporting
        let note: String?
        let fileCreated: Bool?
        let fileOverwritten: Bool?
        let reviewStatus: String?
        let rejectionReason: String?
        let requiresUserApproval: Bool?
        let errorMessage: String?
        let errorCode: String?
        let retryable: Bool?
        let retryAfterMilliseconds: Int?
        let suggestion: String?
        let operationID: String?
        let mutationState: String?
        let freshness: String?

        init(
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
        struct Change: Codable, Equatable {
            let path: String
            let kind: String
            let movePath: String?
            let diff: String

            private enum CodingKeys: String, CodingKey {
                case path
                case kind
                case movePath = "move_path"
                case diff
            }
        }

        let status: String
        let changes: [Change]
        let output: String?
        let changeCount: Int
        let summaryOnly: Bool?

        private enum CodingKeys: String, CodingKey {
            case status
            case changes
            case output
            case changeCount = "change_count"
            case summaryOnly = "summary_only"
        }
    }

    // MARK: - Cursor Native Edit

    struct CursorNativeEditSummary: Decodable, Equatable {
        struct Content: Decodable, Equatable {
            let type: String?
            let path: String?
            let oldText: String?
            let newText: String?
            let unifiedDiff: String?
            let oldTextTruncated: Bool?
            let newTextTruncated: Bool?
            let diffTruncated: Bool?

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

            init(from decoder: Decoder) throws {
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
        }

        let status: String?
        let acpStatus: String?
        let kind: String?
        let title: String?
        let content: [Content]?
        let changeCount: Int?
        let summaryOnly: Bool?

        private enum CodingKeys: String, CodingKey {
            case status
            case acpStatus = "acp_status"
            case kind
            case title
            case content
            case changeCount = "change_count"
            case summaryOnly = "summary_only"
        }
    }

    // MARK: - Chat Send

    struct ChatSendDTO: Codable, Equatable {
        struct Diff: Codable, Equatable {
            let path: String
            let patch: String
        }

        struct OracleLaneErrorDTO: Codable, Equatable {
            let code: String
            let message: String
            let partialResponse: String?

            private enum CodingKeys: String, CodingKey {
                case code
                case message
                case partialResponse = "partial_response"
            }
        }

        struct OracleLaneDTO: Codable, Equatable {
            struct ExecutionProfileDTO: Codable, Equatable {
                let providerID: String
                let modelID: String
                let effectiveReasoningEffort: String?

                private enum CodingKeys: String, CodingKey {
                    case providerID = "provider_id"
                    case modelID = "model_id"
                    case effectiveReasoningEffort = "effective_reasoning_effort"
                }
            }

            let laneIndex: Int
            let role: String
            let chatID: String
            let providerID: String?
            let modelID: String
            let status: String
            let executionProfile: ExecutionProfileDTO?
            let response: String?
            let error: OracleLaneErrorDTO?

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
        }

        struct OracleWarningDTO: Codable, Equatable {
            let code: String
            let message: String
        }

        let chatID: String?
        let mode: String?
        let response: String?
        let diffs: [Diff]?
        let errors: [String]?
        let oracleGroupID: String?
        let oracleReconciliationGuidance: String?
        let status: String?
        let oracleCount: Int?
        let oracleResults: [OracleLaneDTO]?
        let warnings: [OracleWarningDTO]?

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

        init(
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

        init(from decoder: Decoder) throws {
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

        func encode(to encoder: Encoder) throws {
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
        let tabID: String?
        let status: String?
        let prompt: String?
        let fileCount: Int?
        let totalTokens: Int?
        let selection: String?
        let responseType: String?
        let plan: ChatSendDTO?
        let review: ChatSendDTO?
        let followUpHint: String?
        let message: String?
        let summary: String?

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

        init(from decoder: Decoder) throws {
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
    }

    // MARK: - Models

    struct SupportedModesInfo: Codable, Equatable {
        let chat: Bool
        let plan: Bool
        let review: Bool
    }

    struct ModelInfo: Codable, Equatable {
        let id: String
        let name: String
        let description: String?
        let supportedModes: SupportedModesInfo?

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case description
            case supportedModes = "supported_modes"
        }
    }

    struct ListModelsReply: Codable, Equatable {
        let models: [ModelInfo]
        let total: Int
    }

    // MARK: - File Actions

    struct FileActionReply: Codable, Equatable {
        let status: String // "ok" or error/other statuses
        let action: String // "create", "delete", "move"
        let path: String
        let newPath: String? // present for move/rename
        let warning: String?
        let operationID: String?
        let mutationState: String?
        let freshness: String?
        let errorMessage: String?
        let errorCode: String?
        let retryable: Bool?
        let retryAfterMilliseconds: Int?
        let suggestion: String?

        init(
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
        let id: String // UUID string
        let name: String
        let kind: String? // CopyPresetKind.rawValue
        let isBuiltIn: Bool

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case kind
            case isBuiltIn = "is_built_in"
        }
    }

    /// Full preset listing with configuration details
    struct CopyPresetListItemDTO: Codable, Equatable {
        let preset: CopyPresetDescriptorDTO
        let description: String?
        let icon: String?

        // Raw preset fields (may be nil meaning "uses workspace/UI defaults")
        let includeFiles: Bool?
        let includeUserPrompt: Bool?
        let includeMetaPrompts: Bool?
        let includeFileTree: Bool?
        let fileTreeMode: String? // "auto"|"full"|"selected"|"none"|nil
        let codeMapUsage: String? // "auto"|"complete"|"selected"|"none"|nil
        let gitInclusion: String? // "none"|"selected"|"complete"|nil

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
    }

    /// Active vs effective preset context (for override scenarios)
    struct CopyPresetContextDTO: Codable, Equatable {
        let active: CopyPresetDescriptorDTO
        let effective: CopyPresetDescriptorDTO // equals active if no override
        let isOverridden: Bool

        private enum CodingKeys: String, CodingKey {
            case active
            case effective
            case isOverridden = "is_overridden"
        }
    }

    /// Summary of how selection would render under a copy preset
    struct CopyPresetProjectionSummaryDTO: Codable, Equatable {
        let codeMapUsage: String
        let includesFiles: Bool
        let totalTokens: Int

        private enum CodingKeys: String, CodingKey {
            case codeMapUsage = "codemap_usage"
            case includesFiles = "includes_files"
            case totalTokens = "total_tokens"
        }
    }

    // MARK: - Unified prompt + selection + context (codemaps-first)

    struct TokenAccountingDTO: Codable, Equatable {
        let status: String
        let source: String
        let refreshPending: Bool
        let incompleteComponents: [String]?

        init(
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
        let total: Int
        let files: Int
        let prompt: Int?
        let fileTree: Int?
        let meta: Int?
        let git: Int?
        let other: Int?
        /// Token count from full files and slices (excludes codemaps)
        let filesContent: Int?
        /// Token count from codemaps only
        let codemaps: Int?

        init(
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
        let prompt: String
        let lines: Int

        // Preset information
        let copyPresetName: String?
        let chatPresetName: String?
        let chatMode: String? // "chat", "plan", "review"

        // Configuration breakdown (what's included in the prompt)
        let includesFiles: Bool?
        let includesFileTree: Bool?
        let includesCodemaps: Bool?
        let includesGitDiff: Bool?
        let includesUserPrompt: Bool?
        let includesMetaPrompts: Bool?
        let includesStoredPrompts: Bool?

        // Detailed settings
        let fileTreeMode: String? // "auto", "full", "selected", "none"
        let codeMapUsage: String? // "none", "auto", "complete", "selected"
        let gitInclusion: String? // "none", "selected", "complete"

        // Token counts
        let effectiveTokens: Int? // Tokens for the actual prompt being sent
        let fullFilesTokens: Int? // Tokens if full files were included

        // Codemap details (when codemaps are included)
        let codeMapFileCount: Int? // Number of files with codemaps
        let codeMapTokens: Int? // Tokens consumed by codemaps
        let codeMapFiles: [String]? // List of file paths with codemaps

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
    }

    // MARK: - Prompt Export

    struct PromptExportReply: Codable, Equatable {
        let path: String
        let tokens: Int
        let bytes: Int
        let files: [SelectedFileInfo]
        /// The copy preset used for this export (if overridden or for informational purposes)
        let copyPreset: CopyPresetDescriptorDTO?

        private enum CodingKeys: String, CodingKey {
            case path
            case tokens
            case bytes
            case files
            case copyPreset = "copy_preset"
        }
    }

    /// Reply for list_presets operation
    struct PresetsListReply: Codable, Equatable {
        let presets: [CopyPresetListItemDTO]
    }

    /// Envelope for prompt tool results (discriminated by `op` field)
    struct PromptToolEnvelope: Codable, Equatable {
        let op: String
        let prompt: PromptReply?
        let export: PromptExportReply?
        let presetsList: PresetsListReply?
        let selectedPreset: CopyPresetDescriptorDTO?

        private enum CodingKeys: String, CodingKey {
            case op
            case prompt
            case export
            case presetsList = "presets_list"
            case selectedPreset = "selected_preset"
        }

        static func forPrompt(_ reply: PromptReply, op: String) -> PromptToolEnvelope {
            PromptToolEnvelope(op: op, prompt: reply, export: nil, presetsList: nil, selectedPreset: nil)
        }

        static func forExport(_ reply: PromptExportReply) -> PromptToolEnvelope {
            PromptToolEnvelope(op: "export", prompt: nil, export: reply, presetsList: nil, selectedPreset: nil)
        }

        static func forPresetsList(_ presets: [CopyPresetListItemDTO]) -> PromptToolEnvelope {
            PromptToolEnvelope(op: "list_presets", prompt: nil, export: nil, presetsList: PresetsListReply(presets: presets), selectedPreset: nil)
        }

        static func forSelectPreset(_ preset: CopyPresetDescriptorDTO) -> PromptToolEnvelope {
            PromptToolEnvelope(op: "select_preset", prompt: nil, export: nil, presetsList: nil, selectedPreset: preset)
        }
    }

    /// Unified prompt-context payload for `workspace_context`
    struct PromptContextDTO: Codable, Equatable {
        let prompt: String
        let selection: SelectedFilesReply?
        /// When requested, raw content blocks (from selected files)
        let fileBlocks: [String]?
        /// When requested (default), the codemap aggregation + unmapped files
        let codeStructure: SelectedCodeStructureDTO?
        /// Optional selected file tree
        let fileTree: FileTreeDTO?
        /// Optional token stats (normalized/agent view - always includes codemaps)
        let tokenStats: TokenStats?
        /// Token stats matching user's copy preset settings (codemaps may be disabled)
        let userTokenStats: TokenStats?
        /// Explains why tokenStats and userTokenStats differ (e.g., codemap settings)
        let tokenStatsNote: String?
        /// Cache freshness and pending refresh state for token fields.
        let tokenAccounting: TokenAccountingDTO?
        /// Active and effective copy preset information (when override is used)
        let copyPreset: CopyPresetContextDTO?
        /// Available copy presets (when include contains "presets")
        let copyPresets: [CopyPresetListItemDTO]?
        /// Active logical→effective worktree scope for filesystem-derived context.
        let worktreeScope: WorktreeScopeDTO?

        init(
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

extension ToolResultDTOs.TokenStats {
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
