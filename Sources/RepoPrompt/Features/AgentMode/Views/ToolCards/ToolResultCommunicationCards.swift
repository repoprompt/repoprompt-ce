import Foundation
import RepoPromptDomainRuntime
import SwiftUI

func oracleToolResultPopoverUserInfo(
    item: AgentChatItem,
    openContext: AgentOracleOpenContext?
) -> [AnyHashable: Any]? {
    let chatID = AgentOracleAuthoritativeChatIDPolicy.extract(fromSerializedJSON: item.toolResultJSON)
    return AgentOracleToolRouting.operationPopoverUserInfo(
        openContext: openContext,
        chatID: chatID
    )
}

@MainActor
func agentOraclePopoverAction(userInfo: [AnyHashable: Any]?) -> (() -> Void)? {
    guard let userInfo else { return nil }
    return {
        NotificationCenter.default.post(name: .showAgentOraclePopover, object: nil, userInfo: userInfo)
    }
}

struct ChatSendResultCard: View {
    let item: AgentChatItem
    let oracleOpenContext: AgentOracleOpenContext?
    @AgentTranscriptDisclosure("ChatSendResultCard") private var isExpanded = false

    private var isOracleTool: Bool {
        let toolName = (normalizedToolCardName(item.toolName) ?? "").lowercased()
        return toolName == "ask_oracle" || toolName == "oracle_send"
    }

    private var dto: ToolResultDTOs.ChatSendDTO? {
        ToolJSON.decode(ToolResultDTOs.ChatSendDTO.self, from: item.toolResultJSON)
    }

    private var laneCoverage: OracleLaneCoverage? {
        isOracleTool ? OracleLaneCoverage(lanes: dto?.oracleResults, oracleCount: dto?.oracleCount) : nil
    }

    /// Compact summary showing mode and a small amount of result context
    private var summary: String {
        guard let dto else { return "" }
        var parts: [String] = []
        if let mode = dto.mode { parts.append(mode) }
        if let laneCoverage {
            parts.append(laneCoverage.summaryText)
        } else if let chatID = dto.chatID, !chatID.isEmpty, parts.isEmpty || dto.diffs?.isEmpty != false {
            parts.append(chatID)
        }
        if let diffs = dto.diffs, !diffs.isEmpty {
            parts.append("\(diffs.count) diffs")
        }
        return parts.joined(separator: " • ")
    }

    var status: ToolCardStatus {
        if isOracleTool, dto?.status == "partial_failure" { return .warning }
        if item.toolIsError == true { return .failure }
        if let dto {
            if let errors = dto.errors, !errors.isEmpty { return .failure }
            // A failed primary determines the canonical group outcome even when
            // additional lanes completed. Coverage still supplies the subtitle.
            if isOracleTool, dto.status == "failed" { return .failure }
            if let coverageStatus = laneCoverage?.cardStatus { return coverageStatus }
            // Invalid lane identities suppress the fraction, not the group's known warning.
            if isOracleTool, dto.status == "partial_failure" || dto.status == "warning" { return .warning }
            if dto.response == nil || dto.response?.isEmpty == true,
               let diffs = dto.diffs,
               !diffs.isEmpty
            {
                return .warning
            }
            return .success
        }
        return ToolResultStatusResolver.resolve(toolIsError: item.toolIsError, raw: item.toolResultJSON, fallback: .neutral)
    }

    var body: some View {
        let userInfo = oracleToolResultPopoverUserInfo(item: item, openContext: oracleOpenContext)
        let action = agentOraclePopoverAction(userInfo: userInfo)
        if let action {
            StaticToolCardContainer(
                iconName: toolIcon(for: item.toolName),
                iconColor: ToolCardAccentResolver.color(for: item.toolName),
                title: isOracleTool ? "Oracle" : "Chat",
                subtitle: summary,
                status: status,
                timestamp: item.timestamp,
                headerInteraction: .tap(action)
            ) {
                EmptyView()
            }
        } else {
            ToolCardContainer(
                iconName: toolIcon(for: item.toolName),
                iconColor: ToolCardAccentResolver.color(for: item.toolName),
                title: isOracleTool ? "Oracle" : "Chat",
                subtitle: summary.isEmpty ? storageStatusSubtitle(for: item) : summary,
                status: status,
                item: item,
                isExpanded: $isExpanded
            )
        }
    }
}

struct ChatsResultCard: View {
    let item: AgentChatItem
    @AgentTranscriptDisclosure("ChatsResultCard") private var isExpanded = false

    private var dto: ChatsReplyDTO? {
        ToolJSON.decode(ChatsReplyDTO.self, from: item.toolResultJSON)
    }

    private var detailText: String? {
        if let chats = dto?.chats, !chats.isEmpty {
            let visible = chats.prefix(2).compactMap { chat -> String? in
                let trimmed = chat.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed?.isEmpty == false ? trimmed : chat.id
            }
            guard !visible.isEmpty else { return nil }
            var parts = visible
            if chats.count > visible.count {
                parts.append("(+\(chats.count - visible.count) more)")
            }
            return parts.joined(separator: " • ")
        }
        return nil
    }

    private var summary: String {
        if let dto {
            if dto.action?.lowercased() == "log" {
                let chatID = dto.chatID ?? "chat"
                let messageCount = dto.messages?.count ?? 0
                return "\(chatID) • \(messageCount) messages"
            }
            if let count = dto.chats?.count {
                return "\(count) chats"
            }
        }
        if let action = ToolJSON.decodeArgs(ToolArgsDTOs.ChatsArgs.self, from: item.toolArgsJSON)?.action,
           !action.isEmpty
        {
            return action
        }
        return ""
    }

    private var status: ToolCardStatus {
        if item.toolIsError == true { return .failure }
        if let dto {
            if dto.action?.lowercased() == "log" {
                return .success
            }
            if dto.chats != nil {
                return .success
            }
        }
        return ToolResultStatusResolver.resolve(toolIsError: item.toolIsError, raw: item.toolResultJSON, fallback: .neutral)
    }

    var body: some View {
        let normalizedName = normalizedToolCardName(item.toolName)?.lowercased()
        let title = (normalizedName == "oracle_chat_log") ? "Oracle Log" : "Chats"
        ToolCardContainer(
            iconName: toolIcon(for: item.toolName),
            iconColor: ToolCardAccentResolver.color(for: item.toolName),
            title: title,
            detailText: nil,
            subtitle: inlineToolCardSummary(summary, detailText),
            status: status,
            item: item,
            isExpanded: $isExpanded
        )
    }
}

struct ListModelsResultCard: View {
    let item: AgentChatItem
    @AgentTranscriptDisclosure("ListModelsResultCard") private var isExpanded = false

    private var dto: ToolResultDTOs.ListModelsReply? {
        ToolJSON.decode(ToolResultDTOs.ListModelsReply.self, from: item.toolResultJSON)
    }

    private var detailText: String? {
        guard let models = dto?.models, !models.isEmpty else { return nil }
        let visible = models.prefix(2).map(\.name)
        var parts = visible
        if models.count > visible.count {
            parts.append("(+\(models.count - visible.count) more)")
        }
        return parts.joined(separator: " • ")
    }

    private var summary: String {
        guard let dto else { return "" }
        return "\(dto.total) models"
    }

    private var status: ToolCardStatus {
        if item.toolIsError == true { return .failure }
        if let dto {
            return dto.total > 0 ? .success : .neutral
        }
        return ToolResultStatusResolver.resolve(toolIsError: item.toolIsError, raw: item.toolResultJSON, fallback: .neutral)
    }

    var body: some View {
        ToolCardContainer(
            iconName: toolIcon(for: item.toolName),
            iconColor: ToolCardAccentResolver.color(for: item.toolName),
            title: "Models",
            detailText: nil,
            subtitle: inlineToolCardSummary(summary, detailText),
            status: status,
            item: item,
            isExpanded: $isExpanded
        )
    }
}

struct ManageWorkspacesResultCard: View {
    let item: AgentChatItem
    @AgentTranscriptDisclosure("ManageWorkspacesResultCard") private var isExpanded = false

    private var dto: ManageWorkspacesResponse? {
        ToolJSON.decode(ManageWorkspacesResponse.self, from: item.toolResultJSON)
    }

    private var detailText: String? {
        guard let dto else { return nil }
        if let workspaces = dto.workspaces, !workspaces.isEmpty {
            let visible = workspaces.prefix(2).map(\.name)
            var parts = visible
            if workspaces.count > visible.count {
                parts.append("(+\(workspaces.count - visible.count) more)")
            }
            return parts.joined(separator: " • ")
        }
        if let tabs = dto.tabs, !tabs.isEmpty {
            let visible = tabs.prefix(2).map(\.name)
            var parts = visible
            if tabs.count > visible.count {
                parts.append("(+\(tabs.count - visible.count) more)")
            }
            return parts.joined(separator: " • ")
        }
        return nil
    }

    private var headerStatusText: String? {
        nil
    }

    private var summary: String {
        if let dto {
            var parts: [String] = [dto.action]
            if let workspaces = dto.workspaces {
                parts.append("\(workspaces.count) workspaces")
            }
            if let tabs = dto.tabs {
                parts.append("\(tabs.count) tabs")
            }
            if let windowID = dto.windowID {
                parts.append("window \(windowID)")
            }
            if let closedWindowID = dto.closedWindowID {
                parts.append("closed \(closedWindowID)")
            }
            return parts.joined(separator: " • ")
        }
        if let action = ToolJSON.decodeArgs(ToolArgsDTOs.ManageWorkspacesArgs.self, from: item.toolArgsJSON)?.action {
            return action
        }
        return ""
    }

    private var status: ToolCardStatus {
        if item.toolIsError == true { return .failure }
        if let dto, let status = dto.status, let mapped = ToolResultStatusResolver.mapStatusWord(status) {
            return mapped
        }
        return ToolResultStatusResolver.resolve(toolIsError: item.toolIsError, raw: item.toolResultJSON, fallback: .neutral)
    }

    var body: some View {
        ToolCardContainer(
            iconName: toolIcon(for: item.toolName),
            iconColor: ToolCardAccentResolver.color(for: item.toolName),
            title: "Workspaces",
            detailText: nil,
            subtitle: inlineToolCardSummary(summary, detailText),
            status: status,
            item: item,
            isExpanded: $isExpanded
        )
    }
}

private struct ChatsReplyDTO: Decodable {
    let action: String?
    let chats: [ChatSummaryDTO]?
    let chatID: String?
    let messages: [ChatMessageDTO]?

    enum CodingKeys: String, CodingKey {
        case action
        case chats
        case chatID = "chat_id"
        case messages
    }
}

private struct ChatSummaryDTO: Decodable {
    let id: String?
    let name: String?
    let messageCount: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case messageCount = "message_count"
    }
}

private struct ChatMessageDTO: Decodable {}
