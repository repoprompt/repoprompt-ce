import Foundation
import RepoPromptDomainRuntime
import RepoPromptWorkspaceContext

package struct OracleExportFile: Equatable {
    package let path: String
    package let instruction: String

    package init(path: String, instruction: String) {
        self.path = path
        self.instruction = instruction
    }
}

package struct OracleExportDestination: Equatable {
    package let workspaceID: UUID
    package let windowID: Int
    package let tabID: UUID?
    /// Logical/canonical primary root returned to the bound child.
    package let primaryRootPath: String
    /// Frozen logical-to-physical scope used for disk I/O and read-back verification.
    package let lookupContext: WorkspaceLookupContext

    package init(
        workspaceID: UUID,
        windowID: Int,
        tabID: UUID?,
        primaryRootPath: String,
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) {
        self.workspaceID = workspaceID
        self.windowID = windowID
        self.tabID = tabID
        self.primaryRootPath = primaryRootPath
        self.lookupContext = lookupContext
    }
}

package struct OracleExportRequest {
    package let sourceTool: String
    package let mode: String
    package let message: String
    package let chatID: String?
    package let response: String?
    package let groupResult: OracleGroupResult?
    package let reconciliationGuidance: String?
    package let destination: OracleExportDestination?

    package init(
        sourceTool: String,
        mode: String,
        message: String,
        chatID: String?,
        response: String?,
        groupResult: OracleGroupResult? = nil,
        reconciliationGuidance: String? = nil,
        destination: OracleExportDestination? = nil
    ) {
        self.sourceTool = sourceTool
        self.mode = mode
        self.message = message
        self.chatID = chatID
        self.response = response
        self.groupResult = groupResult
        self.reconciliationGuidance = reconciliationGuidance
        self.destination = destination
    }
}

package enum AgentOracleExport {
    package static func instruction(path: String, oracleLaneCount: Int? = nil) -> String {
        let pathLiteral = jsonStringLiteral(path)
        let base = """
        Read the Oracle export with `read_file` using `{"path": \(pathLiteral)}`. Use this exact absolute `path` value verbatim without shortening or rewriting it, and use the file as planning context for this task.
        """
        guard let requirement = OracleGroupDeliveryContract.exportReadingRequirement(laneCount: oracleLaneCount ?? 0) else {
            return base
        }
        return base + " " + requirement
    }

    private static func jsonStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let literal = String(data: data, encoding: .utf8)
        else {
            return "\"\(value)\""
        }
        return literal
    }

    package static func oracleMarkdown(request: OracleExportRequest, exportedAt _: Date = Date()) -> String {
        let title = switch request.mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "plan":
            "# Oracle Plan"
        case "review":
            "# Oracle Review"
        default:
            "# Oracle Response"
        }
        if let groupResult = request.groupResult {
            return "\(title)\n\n\(groupMarkdown(groupResult, reconciliationGuidance: request.reconciliationGuidance))"
        }
        let response: String = if let responseText = request.response,
                                  !responseText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            responseText
        } else {
            "_No response text was returned._"
        }
        return "\(title)\n\n\(response)"
    }

    private static func groupMarkdown(_ result: OracleGroupResult, reconciliationGuidance: String?) -> String {
        let lanes = result.oracleResults.sorted { $0.laneIndex < $1.laneIndex }
        var sections = [
            """
            ## Oracle group
            - Group ID: `\(result.groupID.rawValue.uuidString)`
            - Status: `\(result.status.rawValue)`
            - Oracle count: \(result.oracleCount)
            """
        ]
        if !result.warnings.isEmpty {
            sections.append(
                (["## Warnings"] + result.warnings.map { "- `\($0.code)`: \($0.message)" })
                    .joined(separator: "\n")
            )
        }
        if let preamble = OracleGroupDeliveryContract.preamble(lanes: lanes.map { lane in
            OracleGroupDeliveryContract.Lane(
                laneIndex: lane.laneIndex,
                modelID: lane.executionProfile?.modelID ?? lane.modelID,
                chatID: lane.chatID,
                status: lane.status.rawValue,
                response: lane.response,
                partialResponse: lane.error?.partialResponse
            )
        }, reconciliationGuidance: reconciliationGuidance) {
            sections.append(preamble)
        }
        sections.append("## Oracle results")
        sections.append(contentsOf: lanes.map(laneMarkdown))
        if let endMarker = OracleGroupDeliveryContract.endMarker(laneCount: lanes.count) {
            sections.append(endMarker)
        }
        return sections.joined(separator: "\n\n")
    }

    private static func laneMarkdown(_ lane: OracleLaneResult) -> String {
        let label = OracleRosterContract.displayLabel(laneIndex: lane.laneIndex)
        let heading = lane.role == .primary ? "### \(label) (Primary)" : "### \(label)"
        var lines = [
            heading,
            "- Lane index: \(lane.laneIndex)",
            "- Role: `\(lane.role.rawValue)`",
            "- Chat ID: `\(lane.chatID)`",
            "- Provider: \(metadata(lane.providerID))",
            "- Model: \(metadata(lane.modelID))",
            "- Status: `\(lane.status.rawValue)`"
        ]
        if let profile = lane.executionProfile {
            lines.append("- Execution provider: `\(profile.providerID)`")
            lines.append("- Execution model: `\(profile.modelID)`")
            if let effort = profile.effectiveReasoningEffort {
                lines.append("- Effective reasoning effort: `\(effort)`")
            }
        }
        if let response = lane.response {
            lines.append("")
            lines.append("#### Response")
            lines.append("")
            lines.append(response)
        }
        if let error = lane.error {
            if let partialResponse = error.partialResponse {
                lines.append("")
                lines.append("#### Partial response")
                lines.append("")
                lines.append(partialResponse)
            }
            lines.append("")
            lines.append("#### Error")
            lines.append("- Code: `\(error.code)`")
            lines.append("- Message: \(error.message)")
        }
        return lines.joined(separator: "\n")
    }

    private static func metadata(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "_Not specified._" }
        return "`\(value)`"
    }
}
