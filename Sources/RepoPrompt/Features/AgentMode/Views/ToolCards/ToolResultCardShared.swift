import Foundation

func toolResultHasPayload(_ item: AgentChatItem) -> Bool {
    toolResultHasPayload(raw: item.toolResultJSON, object: ToolJSON.rawObject(from: item.toolResultJSON))
}

/// Whether a tool card has either a full result payload OR inspectable arguments/summary metadata
/// so the user can always click to inspect what was run even after storage compaction.
func toolResultHasInspectableContent(_ item: AgentChatItem) -> Bool {
    if toolResultHasPayload(item) {
        return true
    }
    if let args = item.toolArgsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !args.isEmpty {
        return true
    }
    if storageStatusSubtitle(for: item) != nil {
        return true
    }
    return false
}

/// A stored render summary can accompany a full result. Only the retention flag
/// makes it nonexpandable. Plain-text results need no JSON wrapper to expand.
func toolResultHasPayload(raw: String?, object: [String: Any]?) -> Bool {
    if let object { return ToolRawJSON.bool(object, key: "summary_only") != true }
    return raw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
}

func toolResultIsSummaryOnly(_ item: AgentChatItem) -> Bool {
    guard let object = ToolJSON.rawObject(from: item.toolResultJSON) else {
        return false
    }
    return ToolRawJSON.bool(object, key: "summary_only") == true
}

func inlineToolCardSummary(_ primary: String?, _ secondary: String?) -> String? {
    let parts = [primary, secondary]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    guard !parts.isEmpty else { return nil }
    return parts.joined(separator: " • ")
}

struct StoredToolCardPresentation: Equatable {
    let title: String?
    let subtitle: String?
    let detailText: String?
    let status: ToolCardStatus?

    var inlineSubtitle: String? {
        inlineToolCardSummary(subtitle, detailText)
    }

    static func fromSummaryOnly(raw: String?) -> StoredToolCardPresentation? {
        guard let object = ToolJSON.rawObject(from: raw),
              ToolRawJSON.bool(object, key: "summary_only") == true
        else {
            return nil
        }
        let legacyFallback = legacyFallback(from: object, raw: raw)
        if let renderSummary = AgentToolCardRenderSummary(summaryOnlyObject: object) {
            let renderStatus = ToolCardStatus.fromRenderStatus(renderSummary.status)
            if renderSummary.inlineSummaryText != nil {
                return StoredToolCardPresentation(
                    title: renderSummary.title,
                    subtitle: renderSummary.subtitle,
                    detailText: renderSummary.detailText,
                    status: renderStatus
                )
            }
            if let legacyFallback {
                return StoredToolCardPresentation(
                    title: renderSummary.title,
                    subtitle: legacyFallback.subtitle,
                    detailText: legacyFallback.detailText,
                    status: renderStatus
                )
            }
            return StoredToolCardPresentation(
                title: renderSummary.title,
                subtitle: nil,
                detailText: nil,
                status: renderStatus
            )
        }
        return legacyFallback
    }

    private static func legacyFallback(from object: [String: Any], raw: String?) -> StoredToolCardPresentation? {
        guard let subtitle = legacyToolCardSummary(from: object) else { return nil }
        return StoredToolCardPresentation(
            title: nil,
            subtitle: subtitle,
            detailText: nil,
            status: ToolResultStatusResolver.resolve(toolIsError: nil, raw: raw, fallback: .neutral)
        )
    }
}

extension ToolCardStatus {
    static func fromRenderStatus(_ status: AgentToolCardRenderStatus) -> ToolCardStatus {
        switch status {
        case .neutral:
            .neutral
        case .success:
            .success
        case .warning:
            .warning
        case .failure:
            .failure
        case .running:
            .running
        }
    }
}

func storageStatusSubtitle(for item: AgentChatItem) -> String? {
    guard let object = ToolJSON.rawObject(from: item.toolResultJSON),
          ToolRawJSON.bool(object, key: "summary_only") == true
    else {
        return nil
    }
    if let inlineSubtitle = StoredToolCardPresentation.fromSummaryOnly(raw: item.toolResultJSON)?.inlineSubtitle {
        return inlineSubtitle
    }
    return legacyToolCardSummary(from: object)
}

private func legacyToolCardSummary(from object: [String: Any]) -> String? {
    for key in ["summary_text", "summaryText", "status"] {
        if let text = ToolRawJSON.string(object, key: key)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
    }
    return nil
}

func nonEmptyToolCardSummary(_ summary: String?, fallbackStatusFor item: AgentChatItem) -> String? {
    if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
        return summary
    }
    return storageStatusSubtitle(for: item)
}
