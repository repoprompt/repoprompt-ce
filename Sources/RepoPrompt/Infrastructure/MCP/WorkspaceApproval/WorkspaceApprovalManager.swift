//
//  WorkspaceApprovalManager.swift
//  RepoPrompt
//
//  Created by RepoPrompt – Workspace MCP approval integration
//

import AppKit
import Foundation
import Observation
import RepoPromptDomainRuntime

/// AppKit presenter and compatibility-policy façade for the domain mutation approval broker.
/// Queueing, timeout, cancellation, and late-response authority are AppKit-free and runtime-owned.
@MainActor
@Observable
public final class WorkspaceApprovalManager {
    public static let shared = WorkspaceApprovalManager()
    static let approvalBudgetSeconds = 300

    public private(set) var pendingRequest: WorkspaceApprovalRequest?
    /// Window that should present `pendingRequest`, or `nil` to present app-wide.
    /// Resolved once at presentation time so a request targeting a window that is
    /// no longer live still reaches a window that can answer it.
    public private(set) var presentedTargetWindowID: Int?
    public var isApprovalOverlayVisible: Bool = false
    public private(set) var settings: WorkspaceApprovalSettings

    private static let settingsKey = "workspace.approvalSettings"
    @ObservationIgnored private let broker = AppDomainRuntimeComposition.shared.runtime.mutationApprovalBroker
    @ObservationIgnored private var requestsByID: [UUID: WorkspaceApprovalRequest] = [:]
    @ObservationIgnored private var outstandingRequestIDs: Set<UUID> = []
    @ObservationIgnored private var presenterRegistered = false

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode(WorkspaceApprovalSettings.self, from: data)
        {
            settings = decoded
        } else {
            settings = WorkspaceApprovalSettings()
        }
    }

    public func requestApproval(for request: WorkspaceApprovalRequest) async -> WorkspaceApprovalResult {
        let allowsStandingApproval = request.operation.allowsStandingApproval
        if allowsStandingApproval, settings.shouldAutoApprove(operation: request.operation, clientID: request.clientID) {
            updatePolicyLastUsed(clientID: request.clientID)
            return .approved(alwaysAllow: false)
        }
        guard !Task.isCancelled else { return .denied }

        await ensurePresenterRegistered()
        requestsByID[request.id] = request
        outstandingRequestIDs.insert(request.id)
        defer {
            requestsByID.removeValue(forKey: request.id)
            outstandingRequestIDs.remove(request.id)
        }

        let result = await broker.request(DomainMutationApprovalRequest(
            id: request.id,
            principalSummary: request.clientID,
            toolName: allowsStandingApproval ? "manage_workspaces" : "session_admin",
            action: request.operation.rawValue,
            risk: request.operation.riskLevel.domainRisk,
            summary: request.summary,
            windowID: request.windowID,
            deadline: (allowsStandingApproval ? Date() : request.timestamp)
                .addingTimeInterval(TimeInterval(Self.approvalBudgetSeconds)),
            allowsStandingApproval: allowsStandingApproval
        ))
        switch result {
        case let .approved(alwaysAllow):
            if alwaysAllow, allowsStandingApproval {
                addAutoApproval(clientID: request.clientID, operation: request.operation)
            }
            return .approved(alwaysAllow: alwaysAllow)
        case .timeout:
            return .timeout
        case .denied, .cancelled, .presenterUnavailable:
            return .denied
        }
    }

    public func cancelPending(requestID: UUID) {
        clearPresentedRequestIfMatching(requestID)
        requestsByID.removeValue(forKey: requestID)
        outstandingRequestIDs.remove(requestID)
        Task { await broker.cancel(requestID: requestID) }
    }

    /// The overlay and keyboard actions must agree on which window is blocked.
    func presentedRequest(inWindowID windowID: Int) -> WorkspaceApprovalRequest? {
        guard isApprovalOverlayVisible,
              WorkspaceApprovalPresentationPolicy.shouldPresent(
                  targetWindowID: presentedTargetWindowID,
                  inWindowID: windowID
              )
        else { return nil }
        return pendingRequest
    }

    public func resolveApproval(
        requestID: UUID,
        respondingWindowID: Int,
        allow: Bool,
        alwaysAllow: Bool = false
    ) {
        guard pendingRequest?.id == requestID,
              WorkspaceApprovalPresentationPolicy.shouldPresent(
                  targetWindowID: presentedTargetWindowID,
                  inWindowID: respondingWindowID
              )
        else { return }
        clearPresentedRequestIfMatching(requestID)
        Task {
            await broker.resolve(
                requestID: requestID,
                approved: allow,
                alwaysAllow: alwaysAllow
            )
        }
    }

    public func cancelAllPending() {
        let ids = outstandingRequestIDs
        requestsByID.removeAll()
        outstandingRequestIDs.removeAll()
        pendingRequest = nil
        presentedTargetWindowID = nil
        isApprovalOverlayVisible = false
        guard !ids.isEmpty else { return }
        Task { await broker.cancel(requestIDs: ids) }
    }

    public func cancelPending(forWindowID windowID: Int) {
        let ids = Set(requestsByID.values.compactMap { request in
            request.windowID == windowID ? request.id : nil
        })
        for id in ids {
            requestsByID.removeValue(forKey: id)
            outstandingRequestIDs.remove(id)
            clearPresentedRequestIfMatching(id)
        }
        guard !ids.isEmpty else { return }
        Task { await broker.cancel(requestIDs: ids) }
    }

    public func addAutoApproval(clientID: String, operation: WorkspaceApprovalOperation) {
        let storageKey = matchingPolicyKeys(for: clientID).first ?? clientID
        var policy = settings.clientPolicies[storageKey] ?? WorkspaceApprovalClientPolicy(clientID: storageKey)
        policy.allowedOperations.insert(operation)
        policy.lastUsedAt = Date()
        settings.clientPolicies[storageKey] = policy
        saveSettings()
    }

    public func removeAutoApproval(clientID: String, operation: WorkspaceApprovalOperation) {
        let keys = matchingPolicyKeys(for: clientID)
        guard !keys.isEmpty else { return }
        for key in keys {
            guard var policy = settings.clientPolicies[key] else { continue }
            policy.allowedOperations.remove(operation)
            if policy.allowedOperations.isEmpty {
                settings.clientPolicies.removeValue(forKey: key)
            } else {
                settings.clientPolicies[key] = policy
            }
        }
        saveSettings()
    }

    public func removeAllAutoApprovals(for clientID: String) {
        for key in matchingPolicyKeys(for: clientID) {
            settings.clientPolicies.removeValue(forKey: key)
        }
        saveSettings()
    }

    public func setAutoApproveAll(_ enabled: Bool) {
        settings.autoApproveAll = enabled
        saveSettings()
    }

    public func setAutoApproveOperation(_ operation: WorkspaceApprovalOperation, enabled: Bool) {
        if enabled {
            settings.autoApproveOperations.insert(operation)
        } else {
            settings.autoApproveOperations.remove(operation)
        }
        saveSettings()
    }

    public var trustedClients: [WorkspaceApprovalClientPolicy] {
        Array(settings.clientPolicies.values).sorted { $0.clientID < $1.clientID }
    }

    private func ensurePresenterRegistered() async {
        guard !presenterRegistered else { return }
        presenterRegistered = true
        let manager = self
        await broker.registerPresenter(DomainMutationApprovalPresenter(
            present: { request in
                await manager.presentDomainApproval(request)
            },
            dismiss: { requestID in
                await manager.dismissDomainApproval(requestID)
            }
        ))
    }

    private func presentDomainApproval(_ request: DomainMutationApprovalRequest) -> Bool {
        guard let appRequest = requestsByID[request.id] else { return false }
        let target = livePresentationTarget(for: appRequest.windowID)
        if !appRequest.operation.allowsStandingApproval {
            guard let target, target == appRequest.windowID else { return false }
        }
        pendingRequest = appRequest
        presentedTargetWindowID = target
        isApprovalOverlayVisible = true
        bringWindowToFront(windowID: appRequest.windowID)
        if !NSApp.isActive {
            NSApp.requestUserAttention(.criticalRequest)
        }
        return true
    }

    private func dismissDomainApproval(_ requestID: UUID) {
        clearPresentedRequestIfMatching(requestID)
    }

    private func clearPresentedRequestIfMatching(_ requestID: UUID) {
        guard pendingRequest?.id == requestID else { return }
        pendingRequest = nil
        presentedTargetWindowID = nil
        isApprovalOverlayVisible = false
    }

    private func updatePolicyLastUsed(clientID: String) {
        for key in matchingPolicyKeys(for: clientID) {
            guard var policy = settings.clientPolicies[key] else { continue }
            policy.lastUsedAt = Date()
            settings.clientPolicies[key] = policy
        }
        saveSettings()
    }

    private func matchingPolicyKeys(for clientID: String) -> [String] {
        let exactMatches = settings.clientPolicies.keys.filter { $0 == clientID }
        let familyMatches = settings.clientPolicies.keys
            .filter { $0 != clientID && MCPClientIdentity.matches($0, clientID) }
            .sorted()
        return exactMatches + familyMatches
    }

    private func saveSettings() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: Self.settingsKey)
    }

    /// A targeted request is only scoped to its window while that window is live.
    /// Otherwise it falls back to app-wide presentation rather than waiting for the
    /// broker deadline with no overlay anywhere.
    private func livePresentationTarget(for windowID: Int?) -> Int? {
        guard let windowID else { return nil }
        let isLive = WindowStatesManager.shared.allWindows.contains { $0.windowID == windowID }
        return isLive ? windowID : nil
    }

    private func bringWindowToFront(windowID: Int?) {
        if let windowID,
           let windowState = WindowStatesManager.shared.allWindows.first(where: { $0.windowID == windowID }),
           let nsWindow = windowState.nsWindow
        {
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            if nsWindow.isMiniaturized {
                nsWindow.deminiaturize(nil)
            }
            nsWindow.makeKeyAndOrderFront(nil)
        } else if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    #if DEBUG
        public func observePendingRequestForTesting(
            requestID: UUID,
            onPresented: @escaping @MainActor () -> Void
        ) -> (@MainActor () -> Void) {
            @MainActor
            final class ObservationState {
                var active = true
            }
            let observationState = ObservationState()
            func arm() {
                guard observationState.active else { return }
                if pendingRequest?.id == requestID {
                    observationState.active = false
                    onPresented()
                    return
                }
                withObservationTracking {
                    _ = pendingRequest
                } onChange: {
                    Task { @MainActor in
                        arm()
                    }
                }
            }
            arm()
            return { observationState.active = false }
        }
    #endif
}

private extension WorkspaceApprovalRiskLevel {
    var domainRisk: DomainMutationApprovalRisk {
        switch self {
        case .low: .low
        case .medium: .medium
        case .high: .high
        }
    }
}

public extension WorkspaceApprovalManager {
    func requestCreateWorkspaceApproval(
        clientID: String,
        workspaceName: String,
        windowID: Int?
    ) async -> WorkspaceApprovalResult {
        await requestApproval(for: WorkspaceApprovalRequest(
            clientID: clientID,
            operation: .createWorkspace,
            workspaceName: workspaceName,
            windowID: windowID
        ))
    }

    func requestDeleteWorkspaceApproval(
        clientID: String,
        workspaceName: String,
        workspaceID: UUID,
        windowID: Int?
    ) async -> WorkspaceApprovalResult {
        await requestApproval(for: WorkspaceApprovalRequest(
            clientID: clientID,
            operation: .deleteWorkspace,
            workspaceName: workspaceName,
            workspaceID: workspaceID,
            windowID: windowID
        ))
    }

    func requestAddFolderApproval(
        clientID: String,
        folderPath: String,
        workspaceName: String,
        workspaceID: UUID,
        windowID: Int?
    ) async -> WorkspaceApprovalResult {
        await requestApproval(for: WorkspaceApprovalRequest(
            clientID: clientID,
            operation: .addFolder,
            workspaceName: workspaceName,
            workspaceID: workspaceID,
            folderPath: folderPath,
            windowID: windowID
        ))
    }

    func requestRemoveFolderApproval(
        clientID: String,
        folderPath: String,
        workspaceName: String,
        workspaceID: UUID,
        windowID: Int?
    ) async -> WorkspaceApprovalResult {
        await requestApproval(for: WorkspaceApprovalRequest(
            clientID: clientID,
            operation: .removeFolder,
            workspaceName: workspaceName,
            workspaceID: workspaceID,
            folderPath: folderPath,
            windowID: windowID
        ))
    }
}
