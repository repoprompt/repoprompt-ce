import Foundation
import RepoPromptInstrumentation

package struct WorkspaceSaveSource: Equatable, Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    package let rawValue: String

    package init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    package init(stringLiteral value: StringLiteralType) {
        rawValue = value
    }

    package var description: String {
        rawValue
    }

    package static let pollTimer = WorkspaceSaveSource("pollTimer")
    package static let pollAndSaveState = WorkspaceSaveSource("pollAndSaveState")
    package static let pollAndSaveStateAsync = WorkspaceSaveSource("pollAndSaveStateAsync")
    package static let workspaceSwitchSaveState = WorkspaceSaveSource("workspaceSwitchSaveState")
    package static let workspaceFilesDebouncedSelectionSave = WorkspaceSaveSource("workspaceFilesDebouncedSelectionSave")
    package static let saveWorkspaceAsync = WorkspaceSaveSource("saveWorkspaceAsync")
    package static let createWorkspace = WorkspaceSaveSource("createWorkspace")
    package static let renameWorkspace = WorkspaceSaveSource("renameWorkspace")
    package static let setWorkspaceHidden = WorkspaceSaveSource("setWorkspaceHidden")
    package static let setWorkspaceHiddenFromSnapshot = WorkspaceSaveSource("setWorkspaceHiddenFromSnapshot")
    package static let setWorkspaceColor = WorkspaceSaveSource("setWorkspaceColor")
    package static let consolidatedWorkspaceRestore = WorkspaceSaveSource("consolidatedWorkspaceRestore")
    package static let rootRelocate = WorkspaceSaveSource("rootRelocate")
    package static let rootReorder = WorkspaceSaveSource("rootReorder")
    package static let rootRemove = WorkspaceSaveSource("rootRemove")
    package static let rootAdd = WorkspaceSaveSource("rootAdd")
    package static let applyPreset = WorkspaceSaveSource("applyPreset")
    package static let createPreset = WorkspaceSaveSource("createPreset")
    package static let createPresetWithPaths = WorkspaceSaveSource("createPresetWithPaths")
    package static let saveCurrentPreset = WorkspaceSaveSource("saveCurrentPreset")
    package static let savePresetShortcut = WorkspaceSaveSource("savePresetShortcut")
    package static let deletePreset = WorkspaceSaveSource("deletePreset")
    package static let renamePreset = WorkspaceSaveSource("renamePreset")
    package static let reorderPresets = WorkspaceSaveSource("reorderPresets")
    package static let updatePromptText = WorkspaceSaveSource("updatePromptText")
    package static let updateSelectedMetaPromptIDs = WorkspaceSaveSource("updateSelectedMetaPromptIDs")
    package static let clearActiveAgentSessionIDReferences = WorkspaceSaveSource("clearActiveAgentSessionIDReferences")
    package static let duplicateCleanupPreSwitch = WorkspaceSaveSource("duplicateCleanupPreSwitch")
    package static let duplicateCleanupCanonicalMerge = WorkspaceSaveSource("duplicateCleanupCanonicalMerge")
    package static let duplicateCleanupRetireDuplicate = WorkspaceSaveSource("duplicateCleanupRetireDuplicate")
    package static let createDefaultWorkspace = WorkspaceSaveSource("createDefaultWorkspace")
    package static let normalizationWriteback = WorkspaceSaveSource("normalizationWriteback")
    package static let refreshWorkspace = WorkspaceSaveSource("refreshWorkspace")
    package static let mcpTabContextEndOfRun = WorkspaceSaveSource("mcpTabContextEndOfRun")
    /// Finishes this presentation's own interrupted save during Agent admission (#1089).
    package static let agentAdmissionOwnedWorkingConvergence = WorkspaceSaveSource("agentAdmissionOwnedWorkingConvergence")
    package static let agentSessionLifecycleAdmission = WorkspaceSaveSource("agentSessionLifecycleAdmission")
    #if DEBUG
        /// DEBUG diagnostics/fixture save attribution for workspace selection fixture apply flows.
        package static let debugWorkspaceSelectionFixtureApply = WorkspaceSaveSource("debugWorkspaceSelectionFixtureApply")
    #endif
    package static let directUnknown = WorkspaceSaveSource("directUnknown")
}

package struct WorkspaceSaveOwner: Equatable, Hashable {
    package let windowID: Int?
    package let managerID: UUID?

    package static let none = WorkspaceSaveOwner(windowID: nil, managerID: nil)

    package init(
        windowID: Int?,
        managerID: UUID?
    ) {
        self.windowID = windowID
        self.managerID = managerID
    }
}

package struct WorkspaceTabSelectionKey: Hashable {
    package let workspaceID: UUID
    package let tabID: UUID

    package init(
        workspaceID: UUID,
        tabID: UUID
    ) {
        self.workspaceID = workspaceID
        self.tabID = tabID
    }
}

package struct WorkspaceSaveSelectionSummary: Equatable {
    package let tabID: UUID?
    package let signature: String?
    package let selectedPaths: Int
    package let sliceFiles: Int
    package let sliceRanges: Int
    package let codemapAutoEnabled: Bool

    package init(tabID: UUID?, selection: StoredSelection?) {
        self.tabID = tabID
        selectedPaths = selection?.selectedPaths.count ?? 0
        sliceFiles = selection?.slices.count ?? 0
        sliceRanges = selection?.slices.values.reduce(0) { $0 + $1.count } ?? 0
        codemapAutoEnabled = selection?.codemapAutoEnabled ?? true
        #if DEBUG
            signature = selection.map { WorkspaceSelectionDebugSignature.signature(for: $0) }
        #else
            signature = nil
        #endif
    }

    package func fields(prefix: String = "selection") -> [String: String] {
        var result: [String: String] = [
            "\(prefix)TabID": tabID.map { String($0.uuidString.prefix(8)) } ?? "<none>",
            "\(prefix)SelectedPaths": "\(selectedPaths)",
            "\(prefix)SliceFiles": "\(sliceFiles)",
            "\(prefix)SliceRanges": "\(sliceRanges)",
            "\(prefix)CodemapAutoEnabled": "\(codemapAutoEnabled)"
        ]
        if let signature {
            result["\(prefix)Signature"] = signature
        }
        return result
    }
}

package struct WorkspaceSavePayloadMetadata: Equatable {
    package let payloadID: UUID
    package let source: WorkspaceSaveSource
    package let owner: WorkspaceSaveOwner
    package let workspaceID: UUID
    package let workspaceName: String
    package let workspaceDateModified: Date
    package let activeTabID: UUID?
    package let activeSelectionRevision: UInt64
    package let activeSelection: StoredSelection?
    package let selectionSummary: WorkspaceSaveSelectionSummary
    package let createdAt: Date

    package init(
        payloadID: UUID = UUID(),
        source: WorkspaceSaveSource,
        owner: WorkspaceSaveOwner,
        workspaceID: UUID,
        workspaceName: String,
        workspaceDateModified: Date,
        activeTabID: UUID?,
        activeSelectionRevision: UInt64,
        activeSelection: StoredSelection?,
        createdAt: Date = Date()
    ) {
        self.payloadID = payloadID
        self.source = source
        self.owner = owner
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.workspaceDateModified = workspaceDateModified
        self.activeTabID = activeTabID
        self.activeSelectionRevision = activeSelectionRevision
        self.activeSelection = activeSelection
        selectionSummary = WorkspaceSaveSelectionSummary(tabID: activeTabID, selection: activeSelection)
        self.createdAt = createdAt
    }

    package var selectionKey: WorkspaceTabSelectionKey? {
        guard let activeTabID else { return nil }
        return WorkspaceTabSelectionKey(workspaceID: workspaceID, tabID: activeTabID)
    }
}

package struct WorkspaceSaveTracer {
    package let restorePerfRecorder: any WorkspaceRestorePerfRecording

    package func event(
        _ name: String,
        metadata: WorkspaceSavePayloadMetadata?,
        url: URL? = nil,
        extra fields: [String: String] = [:]
    ) {
        #if DEBUG
            guard restorePerfRecorder.isEnabled else { return }
            var payload = fields
            if let metadata {
                payload.merge(baseFields(for: metadata)) { current, _ in current }
            }
            if let url {
                payload["url"] = url.lastPathComponent
            }
            restorePerfRecorder.event(name, fields: payload)
        #endif
    }

    package func capture(
        metadata: WorkspaceSavePayloadMetadata,
        url: URL? = nil,
        liveUI: StoredSelection?,
        stored: StoredSelection?,
        canonical: StoredSelection?,
        chosenOwner: WorkspaceSelectionSaveOwner
    ) {
        #if DEBUG
            var fields: [String: String] = ["chosenOwner": chosenOwner.rawValue]
            fields.merge(WorkspaceSaveSelectionSummary(tabID: metadata.activeTabID, selection: liveUI).fields(prefix: "liveUI")) { current, _ in current }
            fields.merge(WorkspaceSaveSelectionSummary(tabID: metadata.activeTabID, selection: stored).fields(prefix: "stored")) { current, _ in current }
            fields.merge(WorkspaceSaveSelectionSummary(tabID: metadata.activeTabID, selection: canonical).fields(prefix: "canonical")) { current, _ in current }
            event("workspaceSave.capture", metadata: metadata, url: url, extra: fields)
        #endif
    }

    #if DEBUG
        private func baseFields(for metadata: WorkspaceSavePayloadMetadata) -> [String: String] {
            var fields: [String: String] = [
                "payloadID": restorePerfRecorder.shortID(metadata.payloadID),
                "source": metadata.source.rawValue,
                "windowID": metadata.owner.windowID.map(String.init) ?? "<none>",
                "managerID": metadata.owner.managerID.map { restorePerfRecorder.shortID($0) } ?? "<none>",
                "workspaceID": restorePerfRecorder.shortID(metadata.workspaceID),
                "workspaceName": metadata.workspaceName,
                "workspaceDateModified": String(format: "%.6f", metadata.workspaceDateModified.timeIntervalSince1970),
                "activeTabID": metadata.activeTabID.map { restorePerfRecorder.shortID($0) } ?? "<none>",
                "activeSelectionRevision": "\(metadata.activeSelectionRevision)",
                "createdAt": String(format: "%.6f", metadata.createdAt.timeIntervalSince1970)
            ]
            fields.merge(metadata.selectionSummary.fields()) { current, _ in current }
            return fields
        }
    #endif

    package init(
        restorePerfRecorder: any WorkspaceRestorePerfRecording
    ) {
        self.restorePerfRecorder = restorePerfRecorder
    }
}

package enum WorkspaceSelectionSaveOwner: String, Equatable {
    case canonicalCoordinator
    case storedComposeTab
    case legacyLiveUI
}

package struct WorkspaceSelectionForSaveDecision: Equatable {
    package let selection: StoredSelection
    package let owner: WorkspaceSelectionSaveOwner

    package init(
        selection: StoredSelection,
        owner: WorkspaceSelectionSaveOwner
    ) {
        self.selection = selection
        self.owner = owner
    }
}
