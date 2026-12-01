import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceCore

package enum FileManagerError: Error, LocalizedError {
    case failedToLoadFolder(Error)
    case failedToLoadFile(Error)
    case fileSystemServiceNotFound
    case failedToLoadContent
    case fileSystemServiceNotFoundWithContext(String)

    package var errorDescription: String? {
        switch self {
        case let .failedToLoadFolder(err):
            "Failed to load folder: \(err.localizedDescription)"
        case let .failedToLoadFile(err):
            "Failed to load file: \(err.localizedDescription)"
        case .fileSystemServiceNotFound:
            "No matching workspace folder for the requested path."
        case .failedToLoadContent:
            "Failed to load content."
        case let .fileSystemServiceNotFoundWithContext(context):
            context
        }
    }
}

package enum WorkspaceFileCreatePathResolutionPolicy {
    case literalPreferredIfStronger
    case canonicalAliasFirst
}

package struct WorkspaceFileWriteDestination: Equatable {
    package let rootID: UUID
    package let relativePath: String
    package let absolutePath: String
}

package struct WorkspaceFileMutationWriteResult: Equatable {
    let diskSucceeded = true
    package let destination: WorkspaceFileWriteDestination
    let catalogResult: WorkspaceFileCatalogMaterializationResult?

    package var materializedFile: WorkspaceFileRecord? {
        catalogResult?.file
    }

    package var catalogIneligibility: CatalogRegularFileIneligibilityReason? {
        catalogResult?.ineligibilityReason
    }

    var catalogMaterialized: Bool {
        materializedFile != nil
    }
}

package struct WorkspaceFileMutationService {
    package let store: WorkspaceFileContextStore

    package init(store: WorkspaceFileContextStore) {
        self.store = store
    }

    package func resolveExactExistingFile(
        _ input: WorkspaceExactFileInput,
        namespace: WorkspaceExactFileNamespace
    ) async throws -> WorkspaceExactExistingFileResolution {
        try await store.resolveExactExistingWorkspaceFile(input, namespace: namespace)
    }

    package func exactExistingFile(
        _ userPath: String,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> WorkspaceFileRecord? {
        guard let input = try? WorkspaceExactFileInput.parse(userPath) else { return nil }
        let roots = await store.rootRefs(scope: rootScope)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        guard let resolution = try? await resolveExactExistingFile(input, namespace: namespace),
              case let .matched(match) = resolution
        else { return nil }
        return match.file
    }

    package func resolveExactExistingFileForMutation(
        _ userPath: String,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async throws -> WorkspaceFileRecord {
        let input: WorkspaceExactFileInput
        do {
            input = try WorkspaceExactFileInput.parse(userPath)
        } catch let issue as PathResolutionIssue {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                PathResolutionIssueRenderer.message(for: issue)
            )
        }
        let roots = await store.rootRefs(scope: rootScope)
        let namespace = WorkspaceExactFileNamespace.identity(roots: roots)
        switch try await resolveExactExistingFile(input, namespace: namespace) {
        case let .matched(match):
            return match.file
        case let .issue(issue):
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                PathResolutionIssueRenderer.message(for: issue)
            )
        case .directory:
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Path is a directory: \(userPath).")
        case .claimedMissing, .noCandidate:
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Unknown or unloaded path: \(userPath).")
        }
    }

    package func readText(
        file: WorkspaceFileRecord,
        authorityDeadline: MCPDomainAdmissionDeadline? = nil
    ) async throws -> String? {
        try await store.readContent(
            rootID: file.rootID,
            relativePath: file.standardizedRelativePath,
            authorityDeadline: authorityDeadline
        )
    }

    @discardableResult
    package func overwrite(
        file: WorkspaceFileRecord,
        content: String,
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = []
    ) async throws -> WorkspaceFileMutationWriteResult {
        try await MCPDomainMutationCommitContext.admitPhysicalTargets(
            [file.standardizedFullPath],
            rootMappings: mutationRootMappings
        )
        let result = try await store.editFile(rootID: file.rootID, relativePath: file.standardizedRelativePath, newContent: content)
        return WorkspaceFileMutationWriteResult(
            destination: .init(rootID: file.rootID, relativePath: file.standardizedRelativePath, absolutePath: file.standardizedFullPath),
            catalogResult: result
        )
    }

    @discardableResult
    package func overwriteIfUnchanged(
        file: WorkspaceFileRecord,
        content: String,
        expectedOriginalContent: String,
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = []
    ) async throws -> WorkspaceFileMutationWriteResult {
        try await MCPDomainMutationCommitContext.admitPhysicalTargets(
            [file.standardizedFullPath],
            rootMappings: mutationRootMappings
        )
        let result = try await store.editFile(
            rootID: file.rootID,
            relativePath: file.standardizedRelativePath,
            newContent: content,
            expectedOriginalContent: expectedOriginalContent
        )
        return WorkspaceFileMutationWriteResult(
            destination: .init(rootID: file.rootID, relativePath: file.standardizedRelativePath, absolutePath: file.standardizedFullPath),
            catalogResult: result
        )
    }

    func createFile(
        userPath: String,
        content: String,
        overwrite: Bool = false,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        selectedFileFullPaths: Set<String> = [],
        pathResolutionPolicy: WorkspaceFileCreatePathResolutionPolicy = .literalPreferredIfStronger,
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = []
    ) async throws -> WorkspaceFileRecord {
        let result = try await createFileWithPostcondition(
            userPath: userPath,
            content: content,
            overwrite: overwrite,
            rootScope: rootScope,
            selectedFileFullPaths: selectedFileFullPaths,
            pathResolutionPolicy: pathResolutionPolicy,
            mutationRootMappings: mutationRootMappings
        )
        if let file = result.materializedFile {
            return file
        }
        let reason = result.catalogIneligibility?.description ?? "no catalog record was returned"
        throw FileManagerError.fileSystemServiceNotFoundWithContext(
            "File creation succeeded on disk, but RepoPrompt did not add it to the workspace catalog: \(reason)."
        )
    }

    package func createFileWithPostcondition(
        userPath: String,
        content: String,
        overwrite: Bool = false,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        selectedFileFullPaths: Set<String> = [],
        pathResolutionPolicy: WorkspaceFileCreatePathResolutionPolicy = .literalPreferredIfStronger,
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = []
    ) async throws -> WorkspaceFileMutationWriteResult {
        guard await store.rootScopeAvailability(rootScope) == .available else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                "The session-bound workspace scope is unavailable. File creation stopped rather than using a replacement root."
            )
        }
        let roots = await store.rootRefs(scope: rootScope)
        let preflight: CreatePathPreflight.Result
        do {
            preflight = try CreatePathPreflight.validate(
                userPath: userPath,
                visibleRoots: roots,
                mode: .allowImplicitRootIfUnambiguous
            )
        } catch let error as CreatePathPreflight.Error {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(Self.message(for: error))
        }

        let standardizedInput = preflight.normalizedPath
        if preflight.isAbsolute {
            guard let absolute = resolvedAbsoluteCreateResult(for: standardizedInput, roots: roots) else {
                let rootsList = roots.map(\.name).joined(separator: ", ")
                throw FileManagerError.fileSystemServiceNotFoundWithContext(
                    "Could not resolve a destination within the current workspace for '\(userPath)'. Loaded roots: \(rootsList)."
                )
            }
            return try await createWithPostcondition(
                using: absolute,
                userPath: userPath,
                content: content,
                overwrite: overwrite,
                rootScope: rootScope,
                mutationRootMappings: mutationRootMappings,
                skipCatalogExistenceChecks: true
            )
        }

        if pathResolutionPolicy == .literalPreferredIfStronger,
           let literal = await resolvedLiteralCreateResult(for: standardizedInput, preflight: preflight, rootScope: rootScope)
        {
            return try await createWithPostcondition(
                using: literal,
                userPath: userPath,
                content: content,
                overwrite: overwrite,
                rootScope: rootScope,
                mutationRootMappings: mutationRootMappings
            )
        }

        if let folder = await exactExistingFolder(standardizedInput, rootScope: rootScope) {
            let displayPath = await displayPath(for: folder, rootScope: rootScope)
            throw FileManagerError.fileSystemServiceNotFoundWithContext("'\(displayPath)' resolves to a folder. Provide a file path.")
        }
        if !overwrite, let existing = await exactExistingFile(standardizedInput, rootScope: rootScope) {
            throw await FileManagerError.fileSystemServiceNotFoundWithContext("path already exists: \(displayPath(for: existing, rootScope: rootScope))")
        }

        let needsUnambiguousResolution =
            !preflight.isAbsolute &&
            preflight.aliasCheck == .notPrefixed &&
            roots.count > 1
        let resolutionMode: CreationResolutionMode = needsUnambiguousResolution ? .requireUnambiguous : .bestEffort
        guard let resolution = await store.resolveCreationPath(
            userPath: standardizedInput,
            rootScope: rootScope,
            selectedFileFullPaths: selectedFileFullPaths,
            mode: resolutionMode
        ) else {
            let rootsList = roots.map(\.name).joined(separator: ", ")
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                "Could not resolve a destination within the current workspace for '\(userPath)'. Loaded roots: \(rootsList)."
            )
        }

        switch resolution {
        case let .ambiguous(candidateRootPaths):
            let rootNames = candidateRootPaths.compactMap { path in
                roots.first { $0.standardizedFullPath == StandardizedPath.absolute(path) }?.name
            }
            let candidates = rootNames.isEmpty
                ? candidateRootPaths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
                : rootNames.joined(separator: ", ")
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                "Path '\(userPath)' could match multiple workspace roots: \(candidates). Please disambiguate using 'RootName/\(userPath)' or provide an absolute path."
            )
        case let .unique(result):
            return try await createWithPostcondition(
                using: result,
                userPath: userPath,
                content: content,
                overwrite: overwrite,
                rootScope: rootScope,
                mutationRootMappings: mutationRootMappings
            )
        }
    }

    private func createWithPostcondition(
        using result: FileCreationResult,
        userPath: String,
        content: String,
        overwrite: Bool,
        rootScope: WorkspaceLookupRootScope,
        mutationRootMappings: [DomainMutationPhysicalRootMapping],
        skipCatalogExistenceChecks: Bool = false
    ) async throws -> WorkspaceFileMutationWriteResult {
        guard await store.rootScopeAvailability(rootScope) == .available else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                "The session-bound workspace scope changed during path resolution. File creation stopped rather than using a replacement root."
            )
        }
        let rootPath = StandardizedPath.absolute(result.rootFolder.rootPath)
        guard let root = await store.rootRefs(scope: rootScope).first(where: { $0.standardizedFullPath == rootPath }) else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Internal error: computed creation root is not currently loaded.")
        }
        let relativePath = StandardizedPath.relative(result.componentsToCreate.joined(separator: "/"))
        let absolutePath = StandardizedPath.join(standardizedRoot: root.standardizedFullPath, standardizedRelativePath: relativePath)
        if !skipCatalogExistenceChecks {
            if let folder = await exactExistingFolder(absolutePath, rootScope: rootScope) {
                throw await FileManagerError.fileSystemServiceNotFoundWithContext("'\(displayPath(for: folder, rootScope: rootScope))' resolves to a folder. Provide a file path.")
            }
            if !overwrite, await exactExistingFile(absolutePath, rootScope: rootScope) != nil {
                throw FileManagerError.fileSystemServiceNotFoundWithContext("path already exists: \(userPath)")
            }
        }
        try await MCPDomainMutationCommitContext.admitPhysicalTargets(
            [absolutePath],
            rootMappings: mutationRootMappings
        )
        let result = try await store.createFile(
            rootID: root.id,
            relativePath: relativePath,
            content: content,
            overwrite: overwrite,
            validating: rootScope
        )
        return WorkspaceFileMutationWriteResult(
            destination: .init(rootID: root.id, relativePath: relativePath, absolutePath: absolutePath),
            catalogResult: result
        )
    }

    private func resolvedAbsoluteCreateResult(
        for standardizedInput: String,
        roots: [WorkspaceRootRef]
    ) -> FileCreationResult? {
        guard standardizedInput.hasPrefix("/"),
              let root = roots
              .filter({ StandardizedPath.isDescendant(standardizedInput, of: $0.standardizedFullPath) })
              .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
        else { return nil }

        let suffix: Substring = if root.standardizedFullPath == "/" {
            standardizedInput.dropFirst()
        } else {
            standardizedInput.dropFirst(root.standardizedFullPath.count)
        }
        let relativePath = StandardizedPath.relative(String(suffix))
        let components = relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return nil }
        return FileCreationResult(
            rootFolder: FrozenFolderRecord(
                name: root.name,
                relativePath: "",
                fullPath: root.standardizedFullPath,
                rootPath: root.standardizedFullPath
            ),
            componentsToCreate: components
        )
    }

    private func exactExistingFolder(
        _ userPath: String,
        rootScope: WorkspaceLookupRootScope
    ) async -> WorkspaceFolderRecord? {
        let trimmed = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard await store.exactPathResolutionIssue(for: trimmed, kind: .folder, rootScope: rootScope) == nil else { return nil }
        return await store.lookupPath(
            WorkspacePathLookupRequest(userPath: trimmed, profile: .moveSourceExact, rootScope: rootScope)
        )?.folder
    }

    private func resolvedLiteralCreateResult(
        for normalizedUserPath: String,
        preflight: CreatePathPreflight.Result,
        rootScope: WorkspaceLookupRootScope
    ) async -> FileCreationResult? {
        guard !preflight.isAbsolute else { return nil }
        guard case let .uniqueRoot(root, alias) = preflight.aliasCheck else { return nil }
        let aliasRelativePath = StandardizedPath.relative(alias)
        guard await store.folder(rootID: root.id, relativePath: aliasRelativePath) != nil else { return nil }

        let components = StandardizedPath.relative(normalizedUserPath).split(separator: "/").map(String.init)
        guard components.count >= 2 else { return nil }
        let remainderDirComponents = Array(components.dropFirst().dropLast())
        let aliasDepth = await deepestExistingFolderPrefixDepth(for: remainderDirComponents, rootID: root.id)
        let literalDepth = await 1 + deepestExistingFolderPrefixDepth(
            for: remainderDirComponents,
            rootID: root.id,
            baseRelativePath: aliasRelativePath
        )
        guard literalDepth > aliasDepth else { return nil }

        let literalComponents = [aliasRelativePath] + Array(components.dropFirst())
        return FileCreationResult(
            rootFolder: FrozenFolderRecord(name: root.name, relativePath: "", fullPath: root.standardizedFullPath, rootPath: root.standardizedFullPath),
            componentsToCreate: literalComponents
        )
    }

    private func deepestExistingFolderPrefixDepth(
        for components: [String],
        rootID: UUID,
        baseRelativePath: String = ""
    ) async -> Int {
        guard !components.isEmpty else { return 0 }
        var matchedDepth = 0
        var currentRelativePath = StandardizedPath.relative(baseRelativePath)
        for component in components {
            let nextRelativePath = currentRelativePath.isEmpty ? component : currentRelativePath + "/" + component
            guard await store.folder(rootID: rootID, relativePath: nextRelativePath) != nil else { break }
            matchedDepth += 1
            currentRelativePath = nextRelativePath
        }
        return matchedDepth
    }

    private func displayPath(for file: WorkspaceFileRecord, rootScope: WorkspaceLookupRootScope) async -> String {
        await ClientPathFormatter.displayAbsolutePath(fullPath: file.standardizedFullPath, visibleRoots: store.rootRefs(scope: rootScope))
    }

    private func displayPath(for folder: WorkspaceFolderRecord, rootScope: WorkspaceLookupRootScope) async -> String {
        await ClientPathFormatter.displayAbsolutePath(fullPath: folder.standardizedFullPath, visibleRoots: store.rootRefs(scope: rootScope))
    }

    private static func message(for error: CreatePathPreflight.Error) -> String {
        switch error {
        case .emptyPath:
            return "path is required for file creation."
        case let .ambiguousAlias(alias, matchingRoots):
            let rendered = matchingRoots.map(\.renderedLabel).joined(separator: "; ")
            return "Ambiguous root alias '\(alias)'. It matches multiple loaded roots: \(rendered). Use an absolute path or rename roots so aliases are unique."
        case let .missingAliasWithMultipleRoots(loadedRoots):
            let rootsList = loadedRoots.map(\.renderedLabel).joined(separator: "; ")
            return "Multiple workspace roots are loaded; new files must use either an absolute path inside a loaded root (e.g., '/path/to/root/new_file.swift') or a root-alias prefixed path 'RootName/...'. Loaded roots: \(rootsList)"
        }
    }
}
