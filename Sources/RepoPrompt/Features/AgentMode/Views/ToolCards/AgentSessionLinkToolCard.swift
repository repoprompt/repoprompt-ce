import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import SwiftUI

/// Descriptive transcript data only. Never resolve opaque cursors through the execution runtime.
struct AgentSessionLinkCardPresentation: Equatable {
    let operation: String
    let firstSessionID: UUID?
    let targetCount: Int
    let laneName: String?

    var jumpSessionID: UUID? {
        targetCount == 1 ? firstSessionID : nil
    }

    func subtitle(displayName: String? = nil) -> String {
        if let firstSessionID {
            let name = Self.nonempty(displayName) ?? laneName ?? AgentMonitorSessionIDFormatter.short(firstSessionID)
            return targetCount > 1 ? "\(operation) · \(name) (+\(targetCount - 1))" : "\(operation) · \(name)"
        }
        if targetCount > 1 {
            return "\(operation) · \(targetCount) lanes"
        }
        if let laneName {
            return "\(operation) · \(laneName)"
        }
        return operation
    }

    static func build(argsJSON: String?, resultJSON: String? = nil, toolIsError: Bool? = nil) -> Self? {
        guard let args = ToolJSON.rawObject(from: argsJSON),
              let operation = nonempty(args["op"] as? String)?.lowercased()
        else { return nil }

        let targetOps: Set = [
            "wait", "send", "steer", "poll", "read", "respond", "stop", "compact",
            "snooze_auto_wake", "retire_lane", "set_model", "cancel_pending_send"
        ]
        let isCreate = operation == "create_lane"
        let isTargetOp = targetOps.contains(operation)
        var firstID: UUID?
        var count = 0
        var laneName: String?
        if operation == "request_attention" {
            firstID = uuid(args["observer_session_id"])
            count = firstID == nil ? 0 : 1
        } else if isCreate {
            laneName = nonempty(args["session_name"] as? String)
        }

        var allowsReceiptTarget = isCreate
        if isTargetOp {
            let targets = targetReferences(in: args, isWait: operation == "wait")
            firstID = targets.first ?? nil
            count = targets.count
            // A cursor-only wait can identify its target in the completed receipt. For a
            // non-fan-out operation, the receipt can also restore an omitted explicit ID.
            allowsReceiptTarget = (
                operation == "wait" && count == 1 && firstID == nil
                    && (args["session_ids"] == nil || args["session_ids"] is NSNull)
                    && (args["cursors"] as? [String])?.first.flatMap(nonempty) != nil
            )
                || (operation != "wait" && operation != "poll" && count == 0)
        }

        if allowsReceiptTarget, toolIsError != true,
           let result = ToolJSON.structuredResultObject(from: resultJSON),
           let resultID = receiptTargetID(operation: operation, result: result, resultJSON: resultJSON, toolIsError: toolIsError)
        {
            firstID = resultID
            count = 1
            if isCreate {
                laneName = nonempty(result["session_name"] as? String) ?? laneName
            }
        }

        return Self(operation: operation, firstSessionID: firstID, targetCount: count, laneName: laneName)
    }

    private static func targetReferences(in args: [String: Any], isWait: Bool) -> [UUID?] {
        var explicit: [UUID?] = []
        if let single = args["session_id"], !(single is NSNull), (single as? String).map({ nonempty($0) != nil }) ?? true {
            explicit.append(uuid(single))
        }
        let hasSingle = !explicit.isEmpty
        let hasMany = args["session_ids"].map { !($0 is NSNull) } ?? false
        explicit.append(contentsOf: selectorEntries(args["session_ids"]).map(uuid))
        let explicitIDs = Set(explicit.compactMap(\.self))
        let hasValidExplicitTargets = hasSingle != hasMany && !explicitIDs.isEmpty && explicitIDs.count == explicit.count

        // A wait's explicit selectors define its target set. Opaque cursor strings are
        // membership-checked by the runtime, not resolved by this presentation.
        var targets = explicit
        for entry in selectorEntries(args["cursors"]) {
            if isWait, hasValidExplicitTargets, nonempty(entry as? String) != nil {
                continue
            }
            let record = entry as? [String: Any]
            let id = uuid(record?["session_id"])
            if let id, nonempty(record?["cursor"] as? String) != nil {
                if !explicitIDs.contains(id) {
                    targets.append(id)
                }
            } else {
                targets.append(nil)
            }
        }
        return targets
    }

    private static func selectorEntries(_ value: Any?) -> [Any] {
        guard let value, !(value is NSNull) else { return [] }
        return value as? [Any] ?? [NSNull()]
    }

    private static func receiptTargetID(operation: String, result: [String: Any], resultJSON: String?, toolIsError: Bool?) -> UUID? {
        let status = ToolResultStatusResolver.resolve(toolIsError: toolIsError, raw: resultJSON, fallback: .neutral)
        let receiptStatus = ToolResultStatusResolver.resolve(
            toolIsError: toolIsError,
            raw: ToolJSON.preferredStructuredResultJSON(from: resultJSON),
            fallback: .neutral
        )
        let isFailure = status == .failure || receiptStatus == .failure
        if operation == "wait", let rows = result["targets"] as? [[String: Any]] {
            // Cursor-only waits use the array receipt even for one target. A timeout can
            // carry a valid row; neither the trigger ID nor nested transcript data is a target.
            guard rows.count == 1,
                  result["unavailable_session_ids"] == nil || (result["unavailable_session_ids"] as? [Any])?.isEmpty == true,
                  !isFailure || result["result"] as? String == "timeout"
            else { return nil }
            return uuid(rows[0]["session_id"])
        }
        guard result["targets"] == nil, !isFailure else { return nil }
        return uuid(result["session_id"])
    }

    private static func uuid(_ value: Any?) -> UUID? {
        nonempty(value as? String).flatMap(UUID.init(uuidString:))
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

extension EnvironmentValues {
    @Entry var agentSessionLinkPresentationVM: AgentModeViewModel? = nil
}

struct AgentSessionLinkToolCard: View {
    let item: AgentChatItem
    var showRunScopedToolCancel = false
    var cancelActiveToolsAction: (() -> Void)?

    @Environment(\.agentSessionLinkPresentationVM) private var viewModel
    // Preserve the disclosure identity of the previous generic result card.
    @AgentTranscriptDisclosure("UnknownToolResultCard") private var isExpanded = false
    @State private var nameSnapshot: NameSnapshot?

    private struct NameSnapshot: Equatable {
        let sessionID: UUID
        let name: String?
    }

    var body: some View {
        let presentation = AgentSessionLinkCardPresentation.build(
            argsJSON: item.toolArgsJSON,
            resultJSON: item.toolResultJSON,
            toolIsError: item.toolIsError
        )
        let firstID = presentation?.firstSessionID
        // The observed snapshot invalidates this card; always display the settled name.
        let _ = nameSnapshot
        let name = lookupName(firstID)
        let subtitle = presentation?.subtitle(displayName: name)
        let target = presentation?.jumpSessionID
        let title = toolDisplayName(for: normalizedToolCardName(item.toolName) ?? item.toolName)

        Group {
            if item.kind == .toolCall {
                ToolCallCard(
                    item: item,
                    title: title,
                    subtitle: subtitle,
                    oracleOpenContext: nil,
                    showRunScopedToolCancel: showRunScopedToolCancel,
                    cancelActiveToolsAction: cancelActiveToolsAction,
                    sessionLinkTarget: target
                )
            } else if presentation != nil {
                ToolCardContainer(
                    iconName: toolIcon(for: item.toolName),
                    iconColor: ToolCardAccentResolver.color(for: item.toolName),
                    title: title,
                    subtitle: subtitle,
                    status: ToolResultStatusResolver.resolve(toolIsError: item.toolIsError, raw: item.toolResultJSON, fallback: .neutral),
                    item: item,
                    headerTrailingView: target.map { target in
                        AnyView(HStack(spacing: 6) {
                            AgentSessionLinkJumpButton(sessionID: target)
                            MessageTimestampText(date: item.timestamp)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary.opacity(0.7))
                        })
                    },
                    isExpanded: $isExpanded
                )
            } else {
                UnknownToolResultCard(item: item, title: title)
            }
        }
        .onChange(of: firstID, initial: true) { _, id in
            refreshName(id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentSessionLinkOverseerProjectionDidChange, object: viewModel)) { _ in
            guard viewModel != nil else { return }
            refreshName(firstID)
        }
    }

    private func lookupName(_ id: UUID?) -> String? {
        guard let id else { return nil }
        return viewModel?.sidebarCreatorDisplayNames[id]
    }

    private func refreshName(_ id: UUID?) {
        let updated = id.map { NameSnapshot(sessionID: $0, name: lookupName($0)) }
        if nameSnapshot != updated {
            nameSnapshot = updated
        }
    }
}

struct AgentSessionLinkJumpButton: View {
    let sessionID: UUID
    @Environment(\.navigateToLoadedAgentSession) private var navigateToLoadedAgentSession
    @State private var isOpening = false

    var body: some View {
        Button {
            guard !isOpening else { return }
            isOpening = true
            Task {
                defer { isOpening = false }
                await navigateToLoadedAgentSession(sessionID)
            }
        } label: {
            Label("Open", systemImage: "arrow.up.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .fixedSize()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverTooltip("Open session \(sessionID.uuidString)")
        .accessibilityLabel("Open linked agent session")
        .disabled(isOpening)
    }
}
