import Combine
import CoreServices
import Dispatch
import Foundation
import RepoPromptCodeMapCore
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore
#if DEBUG
    import CryptoKit
#endif

package enum WorkspaceFileTreePresentationMode: String {
    case none
    case selected
    case full
    case folders
    case auto

    package init(fileTreeOption: FileTreeOption) {
        switch fileTreeOption {
        case .none:
            self = .none
        case .selected:
            self = .selected
        case .files:
            self = .full
        case .auto:
            self = .auto
        }
    }
}

typealias WorkspaceFileTreeSnapshotMode = WorkspaceFileTreePresentationMode

package struct WorkspaceBoundedFolderExpansionResult: Equatable {
    package let files: [WorkspaceFileRecord]
    package let handled: Bool
    let displayPath: String?
    let issue: PathResolutionIssue?
    package let didExceedLimit: Bool
    package let visitedUniqueFileCount: Int
}

package struct WorkspaceBoundedCodeStructureFileResolution: Equatable {
    package let files: [WorkspaceFileRecord]
    package let didExceedLimit: Bool
    package let visitedUniqueFileCount: Int
}

package struct WorkspaceFileTreePresentationRequest {
    private let selectedFileIDs: Set<UUID>
    let mode: WorkspaceFileTreePresentationMode
    let filePathDisplay: FilePathDisplay
    let onlyIncludeRootsWithSelectedFiles: Bool
    let includeLegend: Bool
    let showCodeMapMarkers: Bool
    let rootScope: WorkspaceLookupRootScope
    let startPath: String?
    let maxDepth: Int?

    package init(
        mode: WorkspaceFileTreePresentationMode,
        filePathDisplay: FilePathDisplay,
        onlyIncludeRootsWithSelectedFiles: Bool,
        includeLegend: Bool,
        showCodeMapMarkers: Bool = true,
        rootScope: WorkspaceLookupRootScope = .allLoaded,
        startPath: String? = nil,
        maxDepth: Int? = nil
    ) {
        selectedFileIDs = []
        self.mode = mode
        self.filePathDisplay = filePathDisplay
        self.onlyIncludeRootsWithSelectedFiles = onlyIncludeRootsWithSelectedFiles
        self.includeLegend = includeLegend
        self.showCodeMapMarkers = showCodeMapMarkers
        self.rootScope = rootScope
        self.startPath = startPath
        self.maxDepth = maxDepth
    }
}

package typealias WorkspaceFileTreeSnapshotRequest = WorkspaceFileTreePresentationRequest

package enum WorkspaceFileCatalogMaterializationResult: Equatable {
    case materialized(WorkspaceFileRecord)
    case ineligible(CatalogRegularFileIneligibilityReason)

    package var file: WorkspaceFileRecord? {
        if case let .materialized(file) = self { return file }
        return nil
    }

    var ineligibilityReason: CatalogRegularFileIneligibilityReason? {
        if case let .ineligible(reason) = self { return reason }
        return nil
    }
}

enum WorkspaceExplicitFileMaterializationResult: Equatable {
    case materialized(WorkspaceFileRecord)
    case noCandidate
    case blocked
    case ambiguous
    case unavailable
}

enum WorkspaceExplicitCatalogFileLookupResult: Equatable {
    case matched(WorkspaceFileRecord)
    case noCandidate
    case blocked
    case ambiguous
}

package struct WorkspaceDisplayRootRefsSnapshot: Equatable {
    package let visibleRoots: [WorkspaceRootRef]
    package let allRoots: [WorkspaceRootRef]
}

final class WorkspaceSessionRootLifetimeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    func advance() {
        lock.lock()
        generation &+= 1
        lock.unlock()
    }

    func snapshot(physicalRootPaths: [String]) -> WorkspaceSessionRootLifetimeSnapshot {
        lock.lock()
        let capturedGeneration = generation
        lock.unlock()
        return WorkspaceSessionRootLifetimeSnapshot(
            clock: self,
            generation: capturedGeneration,
            physicalRootPaths: physicalRootPaths
        )
    }

    func performIfGenerationCurrent(
        generation expectedGeneration: UInt64,
        operation: () -> Void
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration else { return false }
        operation()
        return true
    }
}

package struct WorkspaceSessionRootLifetimeSnapshot: @unchecked Sendable {
    fileprivate let clock: WorkspaceSessionRootLifetimeClock
    fileprivate let generation: UInt64
    fileprivate let physicalRootPaths: [String]

    package func isGenerationCurrent() -> Bool {
        clock.performIfGenerationCurrent(
            generation: generation,
            operation: {}
        )
    }

    package func isCurrent() async -> Bool {
        let physicalRootPaths = physicalRootPaths
        let rootsExist = await Task.detached(priority: .userInitiated) {
            physicalRootPaths.allSatisfy { path in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            }
        }.value
        guard rootsExist else { return false }
        return isGenerationCurrent()
    }

    @discardableResult
    package func performIfGenerationCurrent(_ operation: () -> Void) -> Bool {
        clock.performIfGenerationCurrent(
            generation: generation,
            operation: operation
        )
    }
}

package enum WorkspaceAppliedIngressWaitError: Error, Equatable {
    case timedOut
}

/// An edit's original-file read reached its pre-write deadline while checking root freshness.
/// Thrown only from that read, so no mutation can have started.
package struct WorkspaceSeededAuthorityWaitTimeout: Error, Equatable {
    package init() {}
}

extension WorkspaceAppliedIngressWaitError: LocalizedError {
    package var errorDescription: String? {
        switch self {
        case .timedOut:
            "Workspace freshness timed out before pending file-system ingress was applied."
        }
    }
}

enum WorkspaceFileContextStoreError: Error, Equatable {
    case rootNotLoaded(UUID)
    case exactFileNamespaceMissingRoot(UUID)
    case exactFileNamespaceMissingAlias(UUID)
    case storeDeallocated
    case rootAlreadyLoadedWithDifferentKind(
        path: String,
        existingKind: WorkspaceRootKind,
        requestedKind: WorkspaceRootKind
    )
    case rootLoadInFlightWithDifferentKind(
        path: String,
        existingKind: WorkspaceRootKind,
        requestedKind: WorkspaceRootKind
    )
    case rootAlreadyLoadedWithDifferentConfiguration(String)
    case rootLoadInFlightWithDifferentConfiguration(String)
    case catalogMaterializationFailed(String)
}

extension WorkspaceFileContextStoreError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case let .rootNotLoaded(id):
            "Workspace root is not loaded: \(id)."
        case let .exactFileNamespaceMissingRoot(id):
            "Exact file namespace does not contain workspace root: \(id)."
        case let .exactFileNamespaceMissingAlias(id):
            "Exact file namespace does not contain a canonical alias for client root: \(id)."
        case .storeDeallocated:
            "Workspace file context store was deallocated."
        case let .rootAlreadyLoadedWithDifferentKind(path, existingKind, requestedKind):
            "Workspace root is already loaded with kind \(existingKind) (requested \(requestedKind)): \(path)."
        case let .rootLoadInFlightWithDifferentKind(path, existingKind, requestedKind):
            "Workspace root load is already in flight with kind \(existingKind) (requested \(requestedKind)): \(path)."
        case let .rootAlreadyLoadedWithDifferentConfiguration(path):
            "Workspace root is already loaded with a different configuration: \(path)."
        case let .rootLoadInFlightWithDifferentConfiguration(path):
            "Workspace root load is already in flight with a different configuration: \(path)."
        case let .catalogMaterializationFailed(message):
            message
        }
    }
}
