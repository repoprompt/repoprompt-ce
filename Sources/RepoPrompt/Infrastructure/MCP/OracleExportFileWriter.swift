import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

struct GeneratedOracleExportFileWriter {
    let store: WorkspaceFileContextStore
    var requireCreateAuthority: (@Sendable () async throws -> Void)?

    @discardableResult
    func write(path rawPath: String, content: String, destination: OracleExportDestination) async throws -> String {
        let logicalPath = try resolvedAbsoluteExportPath(rawPath, destination: destination)
        let physicalPath = StandardizedPath.absolute(destination.lookupContext.translateInputPath(logicalPath))
        let physicalRootPath = StandardizedPath.absolute(
            destination.lookupContext.translateInputPath(destination.primaryRootPath)
        )
        let scopedRoots = await store.rootRefs(scope: destination.lookupContext.rootScope)
        guard let scopedRoot = scopedRoots.first(where: { $0.standardizedFullPath == physicalRootPath }) else {
            throw MCPError.invalidParams(
                "Cannot create generated Oracle export at '\(logicalPath)': destination root is not loaded in the bound read_file workspace scope."
            )
        }
        guard physicalPath == scopedRoot.standardizedFullPath
            || StandardizedPath.isDescendant(physicalPath, of: scopedRoot.standardizedFullPath)
        else {
            throw MCPError.invalidParams(
                "Cannot create generated Oracle export at '\(logicalPath)': translated target path is outside the bound workspace root."
            )
        }

        let fm = FileManager.default
        guard !fm.fileExists(atPath: physicalPath) else {
            throw MCPError.invalidParams("Cannot create generated Oracle export at '\(logicalPath)': path already exists.")
        }

        let mutationRootMappings = await destination.lookupContext.domainMutationPhysicalRootMappings(store: store)
        let mutationService = WorkspaceFileMutationService(store: store)
        do {
            let writeResult = try await withCreateAuthority {
                try await mutationService.createFileWithPostcondition(
                    userPath: physicalPath,
                    content: content,
                    overwrite: false,
                    rootScope: destination.lookupContext.rootScope,
                    pathResolutionPolicy: .literalPreferredIfStronger,
                    mutationRootMappings: mutationRootMappings
                )
            }
            if let reason = writeResult.catalogIneligibility {
                throw MCPError.invalidParams(
                    "Generated Oracle export was written to '\(logicalPath)', but that path is not readable by read_file because \(reason.description). Remove the workspace policy/ignore exclusion for this export path and try again."
                )
            }
            guard writeResult.materializedFile != nil else {
                throw MCPError.invalidParams(
                    "Generated Oracle export was written to '\(logicalPath)', but RepoPrompt did not add it to the workspace catalog, so read_file cannot read it."
                )
            }

            _ = await store.awaitAppliedIngressForExplicitRequest(
                userPath: physicalPath,
                fallbackScope: destination.lookupContext.rootScope
            )
            try await assertReadFileCanReadExport(
                physicalPath: physicalPath,
                logicalPath: logicalPath,
                expectedContent: content,
                rootScope: destination.lookupContext.rootScope
            )
            return logicalPath
        } catch FileSystemError.fileAlreadyExists {
            throw MCPError.invalidParams(
                "Cannot create generated Oracle export at '\(logicalPath)': path already exists."
            )
        } catch is FileManagerError {
            throw MCPError.invalidParams(
                "Cannot create generated Oracle export at '\(logicalPath)': filesystem operation failed."
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as MCPFileToolAuthorityFailure {
            throw error
        } catch {
            throw partialCreationError(logicalPath: logicalPath, underlying: error)
        }
    }

    private func withCreateAuthority<T>(_ create: () async throws -> T) async throws -> T {
        guard let requireCreateAuthority else { return try await create() }
        let outer = MCPDomainMutationCommitContext.controller
        let controller = DomainMutationCommitController(admitPhysicalTargets: { paths, roots in
            try await requireCreateAuthority()
            try await outer?.admitPhysicalTargets(paths, rootMappings: roots)
        }, physicalMutationGuard: {
            let guardForPath = try await outer?.physicalMutationGuard()
            try await requireCreateAuthority()
            return guardForPath
        }, physicalMutationCapability: {
            try await outer?.physicalMutationCapability()
        }, willCommit: {
            try await requireCreateAuthority()
            try await outer?.willCommit()
        })
        return try await MCPDomainMutationCommitContext.controllerTaskLocal.withValue(controller) { try await create() }
    }

    private func resolvedAbsoluteExportPath(_ rawPath: String, destination: OracleExportDestination) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: export path is empty.")
        }
        let expandedPath = (trimmed as NSString).expandingTildeInPath
        guard expandedPath.hasPrefix("/") else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: generated export path must resolve to an absolute workspace path, got '\(trimmed)'.")
        }
        let resolvedPath = StandardizedPath.absolute(expandedPath)
        let rootPath = StandardizedPath.absolute(destination.primaryRootPath)
        guard resolvedPath == rootPath || StandardizedPath.isDescendant(resolvedPath, of: rootPath) else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: generated path escapes the workspace primary root.")
        }
        return resolvedPath
    }

    private func partialCreationError(logicalPath: String, underlying: Error) -> MCPError {
        MCPError.invalidParams(
            "Cannot create generated Oracle export at '\(logicalPath)': \(String(describing: underlying)). Output may remain at the requested path; inspect it before retrying and do not blindly retry."
        )
    }

    private func assertReadFileCanReadExport(
        physicalPath: String,
        logicalPath: String,
        expectedContent: String,
        rootScope: WorkspaceLookupRootScope
    ) async throws {
        let readableService = WorkspaceReadableFileService(store: store)
        let readable = try await readableService.resolveReadableFile(
            physicalPath,
            rootScope: rootScope
        )
        guard case let .workspace(file) = readable else {
            throw MCPError.invalidParams(
                "Generated Oracle export was written to '\(logicalPath)', but read_file cannot resolve that exact path in the bound workspace."
            )
        }
        guard file.standardizedFullPath == physicalPath else {
            throw MCPError.invalidParams(
                "Generated Oracle export was written to '\(logicalPath)', but read_file resolved a different workspace file."
            )
        }
        do {
            guard let loadedContent = try await store.readContent(rootID: file.rootID, relativePath: file.standardizedRelativePath) else {
                throw MCPError.invalidParams(
                    "Generated Oracle export was written to '\(logicalPath)', but read_file cannot load its contents."
                )
            }
            guard loadedContent == expectedContent else {
                throw MCPError.invalidParams(
                    "Generated Oracle export was written to '\(logicalPath)', but read_file loaded different contents."
                )
            }
        } catch let error as MCPError {
            throw error
        } catch {
            throw MCPError.invalidParams(
                "Generated Oracle export was written to '\(logicalPath)', but read_file cannot load its contents."
            )
        }
    }
}

extension GeneratedOracleExportFileWriter {
    func exportOracleResponse(_ request: OracleExportRequest) async throws -> OracleExportFile {
        guard let destination = request.destination else {
            throw MCPError.internalError("Missing Oracle export destination metadata for generated export.")
        }
        let path = try resolvedDefaultOracleExportPath(
            mode: request.mode,
            chatID: request.chatID,
            destination: destination
        )
        let markdown = AgentOracleExport.oracleMarkdown(request: request)
        let resolvedPath = try await write(
            path: path,
            content: markdown,
            destination: destination
        )
        return OracleExportFile(
            path: resolvedPath,
            instruction: AgentOracleExport.instruction(
                path: resolvedPath,
                oracleLaneCount: request.groupResult?.oracleResults.count
            )
        )
    }

    private func defaultOracleExportPath(mode: String, chatID: String?) -> String {
        let timestamp = Self.oracleExportTimestampFormatter.string(from: Date())
        let normalizedMode = slugForOracleExport(mode, fallback: "response")
        let chatSlug = slugForOracleExport(chatID ?? "", fallback: "chat")
        let nonce = UUID().uuidString.prefix(4).lowercased()
        return "prompt-exports/oracle-\(normalizedMode)-\(timestamp)-\(chatSlug)-\(nonce).md"
    }

    func resolvedDefaultOracleExportPath(
        mode: String,
        chatID: String?,
        destination: OracleExportDestination
    ) throws -> String {
        let relativePath = defaultOracleExportPath(mode: mode, chatID: chatID)
        return try Self.resolveGeneratedOracleExportPath(
            relativePath: relativePath,
            destination: destination
        )
    }

    static func makeOracleExportDestination(
        workspaceID: UUID, repoPaths: [String],
        windowID: Int,
        tabID: UUID?,
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) throws -> OracleExportDestination {
        guard let rawPrimaryRoot = repoPaths.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPrimaryRoot.isEmpty
        else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: active workspace has no primary root (workspace.repoPaths.first is missing).")
        }
        let expandedRoot = (rawPrimaryRoot as NSString).expandingTildeInPath
        guard expandedRoot.hasPrefix("/") else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: workspace primary root must be an absolute path, got '\(rawPrimaryRoot)'.")
        }
        let standardizedRoot = (expandedRoot as NSString).standardizingPath
        try validateOracleExportPrimaryRoot(standardizedRoot)
        return OracleExportDestination(
            workspaceID: workspaceID,
            windowID: windowID,
            tabID: tabID,
            primaryRootPath: standardizedRoot,
            lookupContext: lookupContext
        )
    }

    static func resolveGeneratedOracleExportPath(
        relativePath rawRelativePath: String,
        destination: OracleExportDestination
    ) throws -> String {
        try validateOracleExportPrimaryRoot(destination.primaryRootPath)

        let trimmed = rawRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: export path is empty.")
        }
        guard !trimmed.hasPrefix("/") else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: generated export path must be relative, got '\(trimmed)'.")
        }

        let rootPath = (destination.primaryRootPath as NSString).standardizingPath
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        let resolvedPath = rootURL.appendingPathComponent(trimmed).standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard resolvedPath.hasPrefix(rootPrefix) else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: generated path escapes the workspace primary root.")
        }
        return resolvedPath
    }

    private static func validateOracleExportPrimaryRoot(_ rawRootPath: String) throws {
        let rootPath = (rawRootPath as NSString).standardizingPath
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: rootPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: workspace primary root is unavailable: \(rootPath).")
        }
    }

    private func slugForOracleExport(_ raw: String, fallback: String) -> String {
        let maxLength = 20
        let lower = raw.lowercased()
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(min(lower.unicodeScalars.count, maxLength))
        var lastWasSeparator = false

        for scalar in lower.unicodeScalars {
            let isASCIIAlphanumeric = (48 ... 57).contains(Int(scalar.value))
                || (97 ... 122).contains(Int(scalar.value))
            if isASCIIAlphanumeric {
                if scalars.count >= maxLength { break }
                scalars.append(scalar)
                lastWasSeparator = false
            } else if !lastWasSeparator, !scalars.isEmpty {
                if scalars.count >= maxLength { break }
                scalars.append("-")
                lastWasSeparator = true
            }
        }

        var slug = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.isEmpty {
            slug = fallback
        }
        return slug
    }

    private static let oracleExportTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }()
}
