import Foundation
import RepoPromptFoundation
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
#if DEBUG || EDIT_FLOW_PERF
    import os
#endif

#if DEBUG
    var workspaceFilesDebugLoggingEnabled = false
    func workspaceFilesDebugLog(_ message: @autoclosure () -> String) {
        guard workspaceFilesDebugLoggingEnabled else { return }
        print("[WorkspaceFilesVM] \(message())")
    }
#else
    func workspaceFilesDebugLog(_ message: @autoclosure () -> String) {}
#endif

enum WorkspaceFilesExitPerf {
    #if DEBUG || EDIT_FLOW_PERF
        typealias State = OSSignpostIntervalState
        static let signposter = OSSignposter(subsystem: "com.repoprompt.workspace", category: "exit-perf")
        static var isEnabled: Bool {
            UserDefaults.standard.bool(forKey: "enableWorkspaceExitPerfSignposts")
        }

        static func begin(_ name: StaticString) -> State? {
            guard isEnabled else { return nil }
            return signposter.beginInterval(name)
        }

        static func end(_ name: StaticString, _ state: State?) {
            guard isEnabled, let state else { return }
            signposter.endInterval(name, state)
        }
    #else
        struct State {}
        static var isEnabled: Bool {
            false
        }

        static func begin(_ name: StaticString) -> State? {
            nil
        }

        static func end(_ name: StaticString, _ state: State?) {}
    #endif
}

typealias RemovedFolderPathMatcher = RepoPromptWorkspaceCore.RemovedFolderPathMatcher

enum WorkspaceRootShellError: LocalizedError {
    case conflictingRootShell(path: String, existingID: UUID, incomingID: UUID)

    var errorDescription: String? {
        switch self {
        case let .conflictingRootShell(path, existingID, incomingID):
            "A root shell is already attached for \(path) with id \(existingID); cannot attach root id \(incomingID)."
        }
    }
}

struct RemovedFolderSubtree {
    let removedFolder: FolderViewModel
    let formerParentFolder: FolderViewModel?
    let removedFolderFullPath: String
}

struct IncrementalRemovedSubtreeCleanupOutcome {
    let succeeded: Bool
    let removedFolderCount: Int
    let removedFileCount: Int
    let usedFallbackGlobalScan: Bool
    let descendantLookupCount: Int
}

struct FileAdditionApplyOutcome {
    let file: FileViewModel
    let parentFolderForStateRecompute: FolderViewModel?
}

struct FolderTopologyApplyOutcome {
    let parentFolderForStateRecompute: FolderViewModel?
}

struct SliceRebaseSourceSnapshot {
    let text: String
    let modificationTime: Double
}

struct ReplaySliceRebaseRequest {
    let file: FileViewModel
    let relativePath: String
    let sourceSnapshot: SliceRebaseSourceSnapshot?
}

struct HiddenSessionSliceRebaseTarget {
    let identity: WorkspaceSelectionIdentity
    let logicalFullPath: String
    let agentSessionID: UUID
    let bindingFingerprint: String
    let physicalRootPaths: Set<String>
}

struct HiddenSessionSliceRebaseRequest {
    let rootID: UUID
    let rootLifetimeID: UUID
    let fileID: UUID
    let physicalRootPath: String
    let physicalFullPath: String
    let relativePath: String
    let sourceSnapshot: SliceRebaseSourceSnapshot?
    let targets: [HiddenSessionSliceRebaseTarget]
}

struct HiddenSessionRootLifetimeKey: Hashable {
    let rootID: UUID
    let rootLifetimeID: UUID
}

struct SlicePartitionRebaseCommit {
    let scope: PartitionScope
    let ranges: [LineRange]
    let anchors: [SliceAnchor]?
    let expectedStoredSlices: PartitionStore.StoredSlices
    let hiddenSessionTarget: HiddenSessionSliceRebaseTarget?
    let expectedLogicalRanges: [LineRange]?

    init(
        scope: PartitionScope,
        ranges: [LineRange],
        anchors: [SliceAnchor]?,
        expectedStoredSlices: PartitionStore.StoredSlices,
        hiddenSessionTarget: HiddenSessionSliceRebaseTarget? = nil,
        expectedLogicalRanges: [LineRange]? = nil
    ) {
        self.scope = scope
        self.ranges = ranges
        self.anchors = anchors
        self.expectedStoredSlices = expectedStoredSlices
        self.hiddenSessionTarget = hiddenSessionTarget
        self.expectedLogicalRanges = expectedLogicalRanges
    }
}

struct ReplayRootPassAccumulator {
    let rootKey: String
    var processedDigests: [WorkspaceFilesViewModel.FileSystemDeltaDigest] = []
    var topologyChanged = false
    var sliceRebasesByFullPath: [String: ReplaySliceRebaseRequest] = [:]
}

struct PathLocation {
    let rootPath: String
    let correctedPath: String
    let rootIdentifier: UUID?
}

extension PathLocation {
    var absolutePath: String {
        let stdRoot = (rootPath as NSString).standardizingPath
        if correctedPath.hasPrefix("/") {
            return (correctedPath as NSString).standardizingPath
        }
        return ((stdRoot as NSString).appendingPathComponent(correctedPath) as NSString).standardizingPath
    }
}

extension Array {
    func chunks(ofCount count: Int) -> [ArraySlice<Element>] {
        stride(from: 0, to: self.count, by: count).map {
            self[$0 ..< Swift.min($0 + count, self.count)]
        }
    }
}
