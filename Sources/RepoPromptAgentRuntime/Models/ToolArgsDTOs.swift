import Foundation

package enum ToolArgsDTOs {
    package struct ReadFileArgs: Decodable {
        package let path: String?
        package let startLine: Int?
        package let limit: Int?

        package init(
            path: String?,
            startLine: Int?,
            limit: Int?
        ) {
            self.path = path
            self.startLine = startLine
            self.limit = limit
        }
    }

    package struct NativeReadArgs: Decodable {
        package let path: String?
        package let filePath: String?
        package let offset: Int?
        package let limit: Int?

        package enum CodingKeys: String, CodingKey {
            case path
            case filePath = "file_path"
            case offset
            case limit
        }

        package init(
            path: String?,
            filePath: String?,
            offset: Int?,
            limit: Int?
        ) {
            self.path = path
            self.filePath = filePath
            self.offset = offset
            self.limit = limit
        }
    }

    package struct FileSearchArgs: Decodable {
        package struct Filter: Decodable {
            package let paths: [String]?

            package init(
                paths: [String]?
            ) {
                self.paths = paths
            }
        }

        package let pattern: String?
        package let mode: String?
        package let maxResults: Int?
        package let path: String?
        package let filter: Filter?

        package var scopePaths: [String] {
            if let paths = filter?.paths, !paths.isEmpty { return paths }
            if let path, !path.isEmpty { return [path] }
            return []
        }

        package init(
            pattern: String?,
            mode: String?,
            maxResults: Int?,
            path: String?,
            filter: Filter?
        ) {
            self.pattern = pattern
            self.mode = mode
            self.maxResults = maxResults
            self.path = path
            self.filter = filter
        }
    }

    package struct ApplyEditsArgs: Decodable {
        package let path: String?
        package let search: String?
        package let replace: String?
        package let rewrite: String?

        package init(
            path: String?,
            search: String?,
            replace: String?,
            rewrite: String?
        ) {
            self.path = path
            self.search = search
            self.replace = replace
            self.rewrite = rewrite
        }
    }

    package struct ApplyPatchArgs: Decodable {
        package let path: String?
        package let paths: [String]?
        package let changeCount: Int?

        package enum CodingKeys: String, CodingKey {
            case path
            case paths
            case changeCount = "change_count"
        }

        package init(
            path: String?,
            paths: [String]?,
            changeCount: Int?
        ) {
            self.path = path
            self.paths = paths
            self.changeCount = changeCount
        }
    }

    package struct FileTreeArgs: Decodable {
        package let path: String?
        package let type: String?
        package let mode: String?
        package let maxDepth: Int?

        package init(
            path: String?,
            type: String?,
            mode: String?,
            maxDepth: Int?
        ) {
            self.path = path
            self.type = type
            self.mode = mode
            self.maxDepth = maxDepth
        }
    }

    package struct FileActionsArgs: Decodable {
        package let action: String?
        package let path: String?
        package let newPath: String?

        package enum CodingKeys: String, CodingKey {
            case action
            case path
            case newPath = "new_path"
        }

        package init(
            action: String?,
            path: String?,
            newPath: String?
        ) {
            self.action = action
            self.path = path
            self.newPath = newPath
        }
    }

    package struct CodeStructureArgs: Decodable {
        package let paths: [String]?
        package let expand: String?
        package let depth: Int?
        package let signatures: Bool?
        package let size: String?

        package init(
            paths: [String]?,
            expand: String?,
            depth: Int?,
            signatures: Bool?,
            size: String?
        ) {
            self.paths = paths
            self.expand = expand
            self.depth = depth
            self.signatures = signatures
            self.size = size
        }
    }

    package struct ManageSelectionArgs: Decodable {
        package let op: String?
        package let view: String?
        package let mode: String?

        package init(
            op: String?,
            view: String?,
            mode: String?
        ) {
            self.op = op
            self.view = view
            self.mode = mode
        }
    }

    package struct WorkspaceContextArgs: Decodable {
        package let include: [String]?

        package init(
            include: [String]?
        ) {
            self.include = include
        }
    }

    package struct PromptArgs: Decodable {
        package let op: String?
        package let path: String?
        package let text: String?
        package let preset: String?
        package let copyPreset: String?

        package enum CodingKeys: String, CodingKey {
            case op
            case path
            case text
            case preset
            case copyPreset = "copy_preset"
        }

        package init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            op = try container.decodeIfPresent(String.self, forKey: .op)
            path = try container.decodeIfPresent(String.self, forKey: .path)
            text = try container.decodeIfPresent(String.self, forKey: .text)
            preset = Self.decodeSelector(from: container, key: .preset)
            copyPreset = Self.decodeSelector(from: container, key: .copyPreset)
        }

        private static func decodeSelector(
            from container: KeyedDecodingContainer<CodingKeys>,
            key: CodingKeys
        ) -> String? {
            if let value = try? container.decode(String.self, forKey: key),
               !value.isEmpty
            {
                return value
            }
            if let object = try? container.decode([String: String].self, forKey: key) {
                return object["name"] ?? object["kind"] ?? object["id"]
            }
            return nil
        }
    }

    package struct AskOracleArgs: Decodable {
        package let message: String?
        package let mode: String?
        package let chatID: String?
        package let newChat: Bool?

        package enum CodingKeys: String, CodingKey {
            case message
            case mode
            case chatID = "chat_id"
            case newChat = "new_chat"
        }

        package init(
            message: String?,
            mode: String?,
            chatID: String?,
            newChat: Bool?
        ) {
            self.message = message
            self.mode = mode
            self.chatID = chatID
            self.newChat = newChat
        }
    }

    package struct ChatsArgs: Decodable {
        package let action: String?
        package let chatID: String?
        package let limit: Int?

        package enum CodingKeys: String, CodingKey {
            case action
            case chatID = "chat_id"
            case limit
        }

        package init(
            action: String?,
            chatID: String?,
            limit: Int?
        ) {
            self.action = action
            self.chatID = chatID
            self.limit = limit
        }
    }

    package struct BindContextArgs: Decodable {
        package let op: String?
        package let windowID: Int?
        package let contextID: String?

        package enum CodingKeys: String, CodingKey {
            case op
            case windowID = "window_id"
            case contextID = "context_id"
        }

        package init(
            op: String?,
            windowID: Int?,
            contextID: String?
        ) {
            self.op = op
            self.windowID = windowID
            self.contextID = contextID
        }
    }

    package struct ManageWorkspacesArgs: Decodable {
        package let action: String?
        package let workspace: String?
        package let name: String?
        package let tab: String?
        package let windowID: Int?

        package enum CodingKeys: String, CodingKey {
            case action
            case workspace
            case name
            case tab
            case windowID = "window_id"
        }

        package init(
            action: String?,
            workspace: String?,
            name: String?,
            tab: String?,
            windowID: Int?
        ) {
            self.action = action
            self.workspace = workspace
            self.name = name
            self.tab = tab
            self.windowID = windowID
        }
    }

    package struct GitArgs: Decodable {
        package let op: String?
        package let compare: String?
        package let detail: String?
        package let repoRoot: String?

        package enum CodingKeys: String, CodingKey {
            case op
            case compare
            case detail
            case repoRoot = "repo_root"
        }

        package init(
            op: String?,
            compare: String?,
            detail: String?,
            repoRoot: String?
        ) {
            self.op = op
            self.compare = compare
            self.detail = detail
            self.repoRoot = repoRoot
        }
    }

    // MARK: - Agent Control DTOs

    package struct AgentRunArgs: Decodable {
        package let op: String?
        package let message: String?
        package let sessionID: String?
        package let sessionName: String?
        package let agent: String?
        package let model: String?
        package let workflowID: String?
        package let workflowName: String?
        package let reasoningEffort: String?
        package let interactionID: String?
        package let response: String?
        package let decision: String?
        package let reason: String?
        package let amendment: String?
        package let detach: Bool?
        package let timeout: Double?
        package let wait: Bool?
        package let timeoutSeconds: Double?

        package enum CodingKeys: String, CodingKey {
            case op
            case message
            case sessionID = "sessionId"
            case sessionName
            case agent
            case model
            case workflowID = "workflowId"
            case workflowName
            case reasoningEffort
            case interactionID = "interactionId"
            case response
            case decision
            case reason
            case amendment
            case detach
            case timeout
            case wait
            case timeoutSeconds
        }

        package init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            op = try container.decodeIfPresent(String.self, forKey: .op)
            message = try container.decodeIfPresent(String.self, forKey: .message)
            sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
            sessionName = try container.decodeIfPresent(String.self, forKey: .sessionName)
            agent = try container.decodeIfPresent(String.self, forKey: .agent)
            model = try container.decodeIfPresent(String.self, forKey: .model)
            workflowID = try container.decodeIfPresent(String.self, forKey: .workflowID)
            workflowName = try container.decodeIfPresent(String.self, forKey: .workflowName)
            reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
            interactionID = try container.decodeIfPresent(String.self, forKey: .interactionID)
            response = try container.decodeIfPresent(String.self, forKey: .response)
            decision = try container.decodeIfPresent(String.self, forKey: .decision)
            reason = try container.decodeIfPresent(String.self, forKey: .reason)
            amendment = try container.decodeIfPresent(String.self, forKey: .amendment)
            detach = try ToolArgsDTOs.decodeBool(from: container, forKey: .detach)
            timeout = try ToolArgsDTOs.decodeDouble(from: container, forKey: .timeout)
            wait = try ToolArgsDTOs.decodeBool(from: container, forKey: .wait)
            timeoutSeconds = try ToolArgsDTOs.decodeDouble(from: container, forKey: .timeoutSeconds)
        }
    }

    package struct AgentExploreArgs: Decodable {
        package let op: String?
        package let message: String?
        package let messages: [String]?
        package let sessionID: String?
        package let sessionIDs: [String]?
        package let detach: Bool?
        package let timeout: Double?

        package enum CodingKeys: String, CodingKey {
            case op
            case message
            case messages
            case sessionID = "sessionId"
            case sessionIDs = "sessionIds"
            case detach
            case timeout
        }

        package init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            op = try container.decodeIfPresent(String.self, forKey: .op)
            message = try container.decodeIfPresent(String.self, forKey: .message)
            messages = try container.decodeIfPresent([String].self, forKey: .messages)
            sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
            sessionIDs = try container.decodeIfPresent([String].self, forKey: .sessionIDs)
            detach = try ToolArgsDTOs.decodeBool(from: container, forKey: .detach)
            timeout = try ToolArgsDTOs.decodeDouble(from: container, forKey: .timeout)
        }
    }

    package struct AgentManageArgs: Decodable {
        package let op: String?
        package let sessionID: String?
        package let sessionName: String?
        package let agent: String?
        package let model: String?
        package let limit: Int?
        package let name: String?
        package let state: String?
        package let offset: Int?
        package let rolesOnly: Bool?

        package enum CodingKeys: String, CodingKey {
            case op
            case sessionID = "session_id"
            case sessionName = "session_name"
            case agent
            case model
            case limit
            case name
            case state
            case offset
            case rolesOnly = "roles_only"
        }

        package init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            op = try container.decodeIfPresent(String.self, forKey: .op)
            sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
            sessionName = try container.decodeIfPresent(String.self, forKey: .sessionName)
            agent = try container.decodeIfPresent(String.self, forKey: .agent)
            model = try container.decodeIfPresent(String.self, forKey: .model)
            limit = try container.decodeIfPresent(Int.self, forKey: .limit)
            name = try container.decodeIfPresent(String.self, forKey: .name)
            state = try container.decodeIfPresent(String.self, forKey: .state)
            offset = try container.decodeIfPresent(Int.self, forKey: .offset)
            rolesOnly = try ToolArgsDTOs.decodeBool(from: container, forKey: .rolesOnly)
        }
    }

    private static func decodeDouble<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) throws -> Double? {
        if let value = try container.decodeIfPresent(Double.self, forKey: key) {
            return value
        }
        if let value = try container.decodeIfPresent(Int.self, forKey: key) {
            return Double(value)
        }
        if let value = try container.decodeIfPresent(String.self, forKey: key) {
            return Double(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func decodeBool<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) throws -> Bool? {
        if let value = try container.decodeIfPresent(Bool.self, forKey: key) {
            return value
        }
        if let value = try container.decodeIfPresent(Int.self, forKey: key) {
            return value != 0
        }
        if let value = try container.decodeIfPresent(String.self, forKey: key) {
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                return true
            case "false", "0", "no":
                return false
            default:
                return nil
            }
        }
        return nil
    }
}
