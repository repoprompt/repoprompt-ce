import Foundation
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Holds direct references
struct FileHierarchyIndex {
    struct OwnedDescendantPathsResult {
        let folderPaths: Set<String>
        let filePaths: Set<String>
        let usedFallbackGlobalScan: Bool
        let scanInvocationCount: Int
    }

    // Store file & folder ViewModels by canonical path and store-backed identity.
    var filesByFullPath: [String: FileViewModel] = [:]
    var foldersByFullPath: [String: FolderViewModel] = [:]
    var filesByID: [UUID: FileViewModel] = [:]
    var foldersByID: [UUID: FolderViewModel] = [:]
    var filePathsByRoot: [String: Set<String>] = [:]
    var folderPathsByRoot: [String: Set<String>] = [:]

    mutating func clearAll() {
        filesByFullPath.removeAll()
        foldersByFullPath.removeAll()
        filesByID.removeAll()
        foldersByID.removeAll()
        filePathsByRoot.removeAll()
        folderPathsByRoot.removeAll()
    }

    private static func removePath(
        _ path: String,
        from ownership: inout [String: Set<String>],
        rootKey: String,
        preserveEmptyEntry: Bool = false
    ) {
        guard ownership[rootKey] != nil else { return }
        ownership[rootKey, default: []].remove(path)
        guard ownership[rootKey]?.isEmpty == true else { return }
        if preserveEmptyEntry {
            ownership[rootKey] = []
        } else {
            ownership.removeValue(forKey: rootKey)
        }
    }

    mutating func insertFolder(_ folder: FolderViewModel, rootKey: String? = nil) {
        let ownerRootKey = rootKey.map(StandardizedPath.absolute) ?? StandardizedPath.absolute(folder.rootPath)
        insertFolder(folder, standardizedOwnerRootKey: ownerRootKey)
    }

    mutating func insertFolder(_ folder: FolderViewModel, standardizedOwnerRootKey ownerRootKey: String) {
        let path = folder.standardizedFullPath
        if let existing = foldersByFullPath.updateValue(folder, forKey: path) {
            if foldersByID[existing.id] === existing {
                foldersByID.removeValue(forKey: existing.id)
            }
            let previousRootKey = StandardizedPath.absolute(existing.rootPath)
            if previousRootKey != ownerRootKey {
                Self.removePath(path, from: &folderPathsByRoot, rootKey: previousRootKey)
            }
        }
        foldersByID[folder.id] = folder
        folderPathsByRoot[ownerRootKey, default: []].insert(path)
        if path == ownerRootKey {
            _ = filePathsByRoot[ownerRootKey, default: []]
        }
    }

    mutating func rekeyFolder(_ folder: FolderViewModel, from oldID: UUID) {
        if foldersByID[oldID] === folder {
            foldersByID.removeValue(forKey: oldID)
        }
        foldersByID[folder.id] = folder
    }

    @discardableResult
    mutating func removeFolder(forKey path: String, expectedRootKey: String? = nil) -> FolderViewModel? {
        let standardizedPath = StandardizedPath.absolute(path)
        let removed = foldersByFullPath.removeValue(forKey: standardizedPath)
        if let removed, foldersByID[removed.id] === removed {
            foldersByID.removeValue(forKey: removed.id)
        }
        let ownerRootKey = removed.map { StandardizedPath.absolute($0.rootPath) }
            ?? expectedRootKey.map(StandardizedPath.absolute)
        if let ownerRootKey {
            Self.removePath(standardizedPath, from: &folderPathsByRoot, rootKey: ownerRootKey)
        }
        return removed
    }

    mutating func insertFile(_ file: FileViewModel, rootKey: String? = nil) {
        let ownerRootKey = rootKey.map(StandardizedPath.absolute) ?? file.standardizedRootFolderPath
        insertFile(file, standardizedOwnerRootKey: ownerRootKey)
    }

    mutating func insertFile(_ file: FileViewModel, standardizedOwnerRootKey ownerRootKey: String) {
        let path = file.standardizedFullPath
        if let existing = filesByFullPath.updateValue(file, forKey: path) {
            if filesByID[existing.id] === existing {
                filesByID.removeValue(forKey: existing.id)
            }
            let previousRootKey = existing.standardizedRootFolderPath
            if previousRootKey != ownerRootKey {
                Self.removePath(path, from: &filePathsByRoot, rootKey: previousRootKey)
            }
        }
        filesByID[file.id] = file
        filePathsByRoot[ownerRootKey, default: []].insert(path)
    }

    @discardableResult
    mutating func removeFile(forKey path: String, expectedRootKey: String? = nil) -> FileViewModel? {
        let standardizedPath = StandardizedPath.absolute(path)
        let removed = filesByFullPath.removeValue(forKey: standardizedPath)
        if let removed, filesByID[removed.id] === removed {
            filesByID.removeValue(forKey: removed.id)
        }
        let ownerRootKey = removed?.standardizedRootFolderPath
            ?? expectedRootKey.map(StandardizedPath.absolute)
        if let ownerRootKey {
            let preserveEmptyEntry = folderPathsByRoot[ownerRootKey] != nil
            Self.removePath(
                standardizedPath,
                from: &filePathsByRoot,
                rootKey: ownerRootKey,
                preserveEmptyEntry: preserveEmptyEntry
            )
        }
        return removed
    }

    mutating func removeOwnedEntries(
        forRootKey rootKey: String,
        folderPaths: Set<String>,
        filePaths: Set<String>
    ) {
        folderPathsByRoot.removeValue(forKey: rootKey)
        filePathsByRoot.removeValue(forKey: rootKey)
        for folderPath in folderPaths {
            if let removed = foldersByFullPath.removeValue(forKey: folderPath),
               foldersByID[removed.id] === removed
            {
                foldersByID.removeValue(forKey: removed.id)
            }
        }
        for filePath in filePaths {
            if let removed = filesByFullPath.removeValue(forKey: filePath),
               filesByID[removed.id] === removed
            {
                filesByID.removeValue(forKey: removed.id)
            }
        }
    }

    /// The removed paths are standardized full paths absent from the materialized tree.
    func hasIndexedPaths(inRemovedFolders removedFolderPaths: Set<String>, rootKey: String) -> Bool {
        guard !removedFolderPaths.isEmpty else { return false }
        if removedFolderPaths.contains(where: { foldersByFullPath[$0] != nil }) {
            return true
        }
        let matcher = RemovedFolderPathMatcher(removedFolderPaths: removedFolderPaths)
        let standardizedRootKey = StandardizedPath.absolute(rootKey)
        if let ownedFilePaths = filePathsByRoot[standardizedRootKey] {
            return ownedFilePaths.contains { matcher.containsPathEqualToOrInsideRemovedFolder($0) }
        }
        return filesByFullPath.values.contains { file in
            file.standardizedRootFolderPath == standardizedRootKey
                && matcher.containsPathEqualToOrInsideRemovedFolder(file.standardizedFullPath)
        }
    }

    func ownedDescendantPaths(
        forRootKey rootKey: String,
        underFolderPaths folderPaths: Set<String>
    ) -> OwnedDescendantPathsResult {
        let standardizedRootKey = StandardizedPath.absolute(rootKey)
        let standardizedFolderPaths = Set(folderPaths.map { StandardizedPath.absolute($0) })
        guard !standardizedFolderPaths.isEmpty else {
            return OwnedDescendantPathsResult(
                folderPaths: [],
                filePaths: [],
                usedFallbackGlobalScan: false,
                scanInvocationCount: 0
            )
        }

        let matcher = RemovedFolderPathMatcher(removedFolderPaths: standardizedFolderPaths)
        let folderCandidates: Set<String>
        let fileCandidates: Set<String>
        let usedFallbackGlobalScan: Bool

        if let ownedFolderPaths = folderPathsByRoot[standardizedRootKey] {
            folderCandidates = ownedFolderPaths
            if let ownedFilePaths = filePathsByRoot[standardizedRootKey] {
                fileCandidates = ownedFilePaths
                usedFallbackGlobalScan = false
            } else {
                fileCandidates = Set(filesByFullPath.keys)
                usedFallbackGlobalScan = true
            }
        } else {
            folderCandidates = Set(foldersByFullPath.keys)
            fileCandidates = Set(filesByFullPath.keys)
            usedFallbackGlobalScan = true
        }

        let descendantFolderPaths = Set(folderCandidates.lazy.filter {
            matcher.containsPathEqualToOrInsideRemovedFolder($0)
        })
        let descendantFilePaths = Set(fileCandidates.lazy.filter {
            matcher.containsPathEqualToOrInsideRemovedFolder($0)
        })

        return OwnedDescendantPathsResult(
            folderPaths: descendantFolderPaths,
            filePaths: descendantFilePaths,
            usedFallbackGlobalScan: usedFallbackGlobalScan,
            scanInvocationCount: 1
        )
    }

    func ownedDescendantPaths(
        forRootKey rootKey: String,
        underFolderPath folderPath: String
    ) -> (folderPaths: Set<String>, filePaths: Set<String>, usedFallbackGlobalScan: Bool) {
        let result = ownedDescendantPaths(
            forRootKey: rootKey,
            underFolderPaths: [folderPath]
        )
        return (
            folderPaths: result.folderPaths,
            filePaths: result.filePaths,
            usedFallbackGlobalScan: result.usedFallbackGlobalScan
        )
    }

    mutating func removeSubtreeEntries(
        forRootKey rootKey: String,
        folderPaths: Set<String>,
        filePaths: Set<String>
    ) {
        let standardizedRootKey = StandardizedPath.absolute(rootKey)
        if var ownedFolderPaths = folderPathsByRoot[standardizedRootKey] {
            ownedFolderPaths.subtract(folderPaths)
            folderPathsByRoot[standardizedRootKey] = ownedFolderPaths
        }
        let preserveEmptyFileEntry = folderPathsByRoot[standardizedRootKey] != nil
        if var ownedFilePaths = filePathsByRoot[standardizedRootKey] {
            ownedFilePaths.subtract(filePaths)
            if ownedFilePaths.isEmpty, !preserveEmptyFileEntry {
                filePathsByRoot.removeValue(forKey: standardizedRootKey)
            } else {
                filePathsByRoot[standardizedRootKey] = ownedFilePaths
            }
        } else if preserveEmptyFileEntry {
            filePathsByRoot[standardizedRootKey] = []
        }
        for folderPath in folderPaths {
            if let removed = foldersByFullPath.removeValue(forKey: folderPath),
               foldersByID[removed.id] === removed
            {
                foldersByID.removeValue(forKey: removed.id)
            }
        }
        for filePath in filePaths {
            if let removed = filesByFullPath.removeValue(forKey: filePath),
               filesByID[removed.id] === removed
            {
                filesByID.removeValue(forKey: removed.id)
            }
        }
    }
}

struct RootCleanupPlan {
    let rootKey: String
    let folderPaths: Set<String>
    let filePaths: Set<String>
    let usedFallbackGlobalScan: Bool
}

struct WorkspaceRootShellPersistenceKey: Hashable {
    let workspaceID: UUID?
    let standardizedRootPath: String
    let kind: WorkspaceRootKind
}

struct RootShellAttachment {
    let folder: FolderViewModel
    let didAppend: Bool
}
