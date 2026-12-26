import AppKit
import Observation
import RepoPromptDomainRuntime
import SwiftUI

@MainActor
@Observable
final class AppOversightConfirmation {
    typealias Operation = AgentOversightDeepLinkOperation
    typealias Candidate = AgentSessionLinkEndpointCandidate
    typealias Endpoint = DomainAgentSessionLinkEndpointIdentity
    typealias Reference = DomainAgentSessionLinkReference

    struct Row: Identifiable {
        let operation: Operation
        let observer: Candidate?
        let target: Candidate?
        var observerWorkspace: String?
        var targetWorkspace: String?
        var reference: Reference?
        var warnsOfMutualLink = false
        var status: String?
        var id: Operation.Pair {
            operation.pair
        }

        func eligibilityIssue() -> String? {
            guard let observer, let target else {
                return "A session is unloaded, closing, or ambiguous. Open both sessions and try again."
            }
            if let failure = AgentSessionLinkEndpointEligibility.targetResolveFailure(for: observer, permitsChildTarget: true)
                ?? AgentSessionLinkEndpointEligibility.targetResolveFailure(
                    for: target, observerSessionID: observer.sessionID, permitsChildTarget: operation.action == .unlink
                )
            {
                return failure.uiMessage
            }
            guard observer.restorationReadiness.isAuthoritative, target.restorationReadiness.isAuthoritative else {
                return "Both sessions must finish loading before oversight can change."
            }
            if operation.action == .link {
                return AgentSessionLinkEndpointEligibility.addDisabledReason(
                    observer.eligibilityInput, roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
                )
            }
            return nil
        }
    }

    private(set) var rows: [Row] = []
    private(set) var requestID = UUID()
    private(set) var applying = false
    @ObservationIgnored private let resolve: (Set<UUID>, Bool) -> [UUID: [Candidate]]
    @ObservationIgnored private let workspaceName: (Candidate) -> String?
    @ObservationIgnored private let authority: DomainAgentSessionLinkAuthority
    @ObservationIgnored private let bridge: AgentSessionLinkRuntimeBridge
    @ObservationIgnored private lazy var panel: NSPanel = makePanel()
    @ObservationIgnored private var pendingPreview: (operations: [Operation], showPanel: Bool)?

    convenience init(manager: WindowStatesManager) {
        let workspaceName: (Candidate) -> String? = { candidate in
            guard let window = manager.modelRoutingWindow(withID: candidate.windowID) else { return nil }
            return window.workspaceManager.workspace(withID: candidate.workspaceID)?.name
        }
        self.init(
            resolve: { manager.sessionLinkHost.agentSessionLinkCandidates(forSessionIDs: $0, includeLocation: $1) },
            workspaceName: workspaceName,
            authority: AgentSessionLinkRuntimeBridge.sharedLinkAuthority,
            bridge: AgentSessionLinkRuntimeBridge.shared
        )
    }

    init(
        resolve: @escaping (Set<UUID>, Bool) -> [UUID: [Candidate]],
        workspaceName: @escaping (Candidate) -> String? = { _ in nil },
        authority: DomainAgentSessionLinkAuthority,
        bridge: AgentSessionLinkRuntimeBridge
    ) {
        self.resolve = resolve
        self.workspaceName = workspaceName
        self.authority = authority
        self.bridge = bridge
    }

    private func reference(_ observer: Endpoint, _ target: Endpoint) async -> Reference? {
        await authority.activeLinkReference(observer: observer, target: target)
    }

    func present(_ operations: [Operation], showPanel: Bool) async {
        if applying {
            // Keep confirmed results visible until execution settles; only the newest request waits.
            pendingPreview = (operations, showPanel)
            return
        }
        let id = UUID()
        requestID = id
        rows = []
        let candidates = resolve(Set(operations.flatMap { [$0.pair.observer, $0.pair.target] }), true)
        var preview: [Row] = []
        for operation in operations {
            let pair = operation.pair
            var row = Row(operation: operation, observer: Self.unique(candidates[pair.observer]), target: Self.unique(candidates[pair.target]))
            row.observerWorkspace = row.observer.flatMap(workspaceName)
            row.targetWorkspace = row.target.flatMap(workspaceName)
            row.status = row.eligibilityIssue()
            if let observer = row.observer?.domainEndpoint, let target = row.target?.domainEndpoint {
                row.reference = await reference(observer, target)
                row.warnsOfMutualLink = await reference(target, observer) != nil
                guard id == requestID else { return }
                if row.status == nil {
                    if operation.action == .link, row.reference != nil {
                        row.status = "Already linked."
                    }
                    if operation.action == .unlink, row.reference == nil {
                        row.status = "Not linked."
                    }
                }
            }
            preview.append(row)
        }
        let adding = Set(preview.filter { $0.operation.action == .link && $0.status == nil }.map(\.id))
        for index in preview.indices where preview[index].operation.action == .link && adding.contains(preview[index].id.reverse) {
            preview[index].warnsOfMutualLink = true
        }
        rows = preview
        if showPanel {
            panel.orderFrontRegardless()
        }
    }

    func confirm(_ id: UUID) async {
        guard requestID == id, !applying, rows.contains(where: { $0.status == nil }) else { return }
        applying = true
        let preview = rows
        for (index, row) in preview.enumerated() where row.status == nil {
            let status = await applyConfirmed(row)
            rows[index].status = status
        }
        applying = false
        if let pendingPreview {
            self.pendingPreview = nil
            await present(pendingPreview.operations, showPanel: pendingPreview.showPanel)
        }
    }

    private func applyConfirmed(_ row: Row) async -> String {
        guard let observer = row.observer?.domainEndpoint, let target = row.target?.domainEndpoint else {
            return "A session changed or closed. Open the request again."
        }
        let current = await reference(observer, target)
        if row.operation.action == .link, !row.warnsOfMutualLink, await reference(target, observer) != nil {
            return "A reverse link appeared. Open the request again to review it."
        }
        let candidates = resolve([observer.sessionID, target.sessionID], false)
        let fresh = Row(
            operation: row.operation,
            observer: Self.unique(candidates[observer.sessionID]), target: Self.unique(candidates[target.sessionID])
        )
        guard fresh.observer?.domainEndpoint == observer, fresh.target?.domainEndpoint == target else {
            return "A session changed or closed. Open the request again."
        }
        if let issue = fresh.eligibilityIssue() {
            return issue
        }
        guard current == row.reference else { return "The link changed. Open the request again." }
        switch row.operation.action {
        case .link:
            let result = await bridge.addMonitorLink(observerEndpoint: observer, targetEndpoint: target)
            if case .alreadyLinked = result {
                return "Already linked."
            }
            return result.failureMessage ?? "Linked."
        case .unlink:
            guard let current else { return "Not linked." }
            let result = await bridge.stopMonitorLink(
                observerEndpoint: observer, targetEndpoint: target, expectedReference: current
            )
            return result.failureMessage ?? (result == .stopped ? "Unlinked." : "Not linked.")
        }
    }

    private static func unique(_ candidates: [Candidate]?) -> Candidate? {
        guard let candidates, candidates.count == 1 else { return nil }
        return candidates.first
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 360),
            styleMask: [.titled, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = "Review Oversight Changes"
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: AppOversightConfirmationView(model: self) { [weak self] in
            guard let self, !applying else { return }
            requestID = UUID()
            rows = []
            self.panel.orderOut(nil)
        })
        panel.center()
        return panel
    }
}

private struct AppOversightConfirmationView: View {
    let model: AppOversightConfirmation
    let dismiss: () -> Void

    var body: some View {
        let id = model.requestID
        let canConfirm = model.rows.contains { $0.status == nil }
        VStack(alignment: .leading, spacing: 12) {
            Text("New links grant managed oversight. Auto-wake follows the observer’s settings.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.operation.action == .link ? "Link" : "Unlink").font(.headline)
                            HStack {
                                endpoint(row.observer, workspace: row.observerWorkspace, id: row.id.observer)
                                Text("→").accessibilityLabel("oversees")
                                endpoint(row.target, workspace: row.targetWorkspace, id: row.id.target)
                            }
                            if row.warnsOfMutualLink {
                                Label(
                                    row.operation.action == .unlink && row.reference == nil ? "Reverse oversight link" : "Mutual oversight",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .font(.caption.bold()).foregroundStyle(.orange)
                            }
                            if let status = row.status {
                                Text(status).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                }
            }
            HStack {
                if model.applying {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(canConfirm ? "Cancel" : "Close", action: dismiss).disabled(model.applying)
                Button("Confirm") { Task { await model.confirm(id) } }
                    .id(id)
                    .disabled(!canConfirm || model.applying)
            }
        }
        .padding(16)
        .frame(width: 500, height: 360)
    }

    private func endpoint(_ candidate: AppOversightConfirmation.Candidate?, workspace: String?, id: UUID) -> some View {
        VStack(alignment: .leading) {
            Text(verbatim: candidate?.resolvedDisplayName ?? id.uuidString).lineLimit(1)
            if candidate != nil {
                Text(verbatim: String(id.uuidString.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if let location = workspace ?? candidate?.locationLabel {
                Text(verbatim: location).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
