import Foundation
import os

package enum WorkspaceFileWrite {
    /// Publishes a complete new file without replacing a destination that appeared concurrently.
    package static func atomicallyWithoutOverwriting(_ data: Data, to destinationURL: URL) throws {
        let temporaryURL = destinationURL.deletingLastPathComponent().appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        try data.write(to: temporaryURL, options: .atomic)
        try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
    }
}

package enum WorkspaceSessionSidecarPreparedDestinationState {
    case absent
    case replace(expectedData: Data)
    case verifyOnly(expectedData: Data)

    package var requiresWrite: Bool {
        switch self {
        case .absent, .replace:
            true
        case .verifyOnly:
            false
        }
    }
}

package struct WorkspaceSessionSidecarPreparedCopy {
    package let sourceURL: URL
    package let expectedSourceData: Data
    package let destinationURL: URL
    package let data: Data
    package let modificationDate: Date?
    package let destinationState: WorkspaceSessionSidecarPreparedDestinationState

    package init(
        sourceURL: URL,
        expectedSourceData: Data,
        destinationURL: URL,
        data: Data,
        modificationDate: Date?,
        destinationState: WorkspaceSessionSidecarPreparedDestinationState
    ) {
        self.sourceURL = sourceURL
        self.expectedSourceData = expectedSourceData
        self.destinationURL = destinationURL
        self.data = data
        self.modificationDate = modificationDate
        self.destinationState = destinationState
    }
}

package struct WorkspaceSessionSidecarPreparedBatch {
    package let sourceFolder: URL
    package let destinationFolder: URL
    package let filenamePrefix: String
    package let copies: [WorkspaceSessionSidecarPreparedCopy]
    private let sourceLocation: WorkspaceSessionLocation?
    private let destinationLocation: WorkspaceSessionLocation?
    /// The other sidecar family can reject after this batch commits. All value copies of
    /// the prepared batch must then see the identities of the files we actually wrote.
    fileprivate let publications = OSAllocatedUnfairLock(initialState: [URL: AgentSessionDiskWriter.FileStamp]())

    package init(
        sourceFolder: URL,
        destinationFolder: URL,
        filenamePrefix: String,
        copies: [WorkspaceSessionSidecarPreparedCopy],
        sourceLocation: WorkspaceSessionLocation? = nil,
        destinationLocation: WorkspaceSessionLocation? = nil
    ) throws {
        self.sourceFolder = sourceFolder
        self.destinationFolder = destinationFolder
        self.filenamePrefix = filenamePrefix
        self.copies = copies
        self.sourceLocation = sourceLocation
        self.destinationLocation = destinationLocation
        try validateLocations()
    }

    /// A rename or a second history folder may appear while a prepared copy waits for its writer.
    func validateLocations() throws {
        for copy in copies {
            try validateLocations(for: copy)
        }
    }

    func validateLocations(for copy: WorkspaceSessionSidecarPreparedCopy) throws {
        try sourceLocation?.validate(folder: sourceFolder.lastPathComponent, filename: copy.sourceURL.lastPathComponent)
        try validateDestination(for: copy)
    }

    /// A changed source can force a rollback. Only the destination authorizes withdrawal.
    func validateDestination(for copy: WorkspaceSessionSidecarPreparedCopy) throws {
        try destinationLocation?.validate(folder: destinationFolder.lastPathComponent, filename: copy.destinationURL.lastPathComponent)
    }
}

package enum WorkspaceSessionSidecarMigrationError: LocalizedError {
    case invalidSessionFile(URL)
    case oracleGroupOwnerChange(URL)
    case sessionIdentityMismatch(URL)
    case divergentCollision(URL)
    case aliasedSessionFolders(source: URL, destination: URL)
    case sourceChanged(URL)
    case destinationChanged(URL)
    case sourceWriteInProgress(URL)
    case destinationWriteInProgress(URL)
    case rollbackIncomplete([URL])

    package var errorDescription: String? {
        switch self {
        case let .invalidSessionFile(url):
            "Invalid session sidecar: \(url.lastPathComponent)"
        case let .oracleGroupOwnerChange(url):
            "Grouped Oracle history cannot be moved between workspaces: \(url.lastPathComponent)"
        case let .sessionIdentityMismatch(url):
            "Session identity does not match its filename: \(url.lastPathComponent)"
        case let .divergentCollision(url):
            "A different session already exists in the canonical workspace: \(url.lastPathComponent)"
        case let .aliasedSessionFolders(source, destination):
            "Source and destination session folders resolve to the same directory: "
                + "\(source.path), \(destination.path)"
        case let .sourceChanged(url):
            "The source sessions changed after preflight: \(url.lastPathComponent)"
        case let .destinationChanged(url):
            "The destination session changed after preflight: \(url.lastPathComponent)"
        case let .sourceWriteInProgress(url):
            "The source session has a pending write: \(url.lastPathComponent)"
        case let .destinationWriteInProgress(url):
            "The destination session has a pending write: \(url.lastPathComponent)"
        case let .rollbackIncomplete(urls):
            "Failed to withdraw migrated session files: \(urls.map(\.lastPathComponent).joined(separator: ", "))"
        }
    }
}

package enum WorkspaceSessionSidecarMigration {
    package static func workspaceDirectory(
        for workspace: some AgentSessionWorkspaceTarget,
        root: URL
    ) -> URL {
        if workspace.isEphemeral {
            return WorkspaceEphemeralStorage.directory(for: workspace.id)
        }
        if let document = workspace.registeredDocumentURL {
            return document.standardizedFileURL.deletingLastPathComponent()
        }
        if let customStoragePath = workspace.customStoragePath {
            return customStoragePath.standardizedFileURL
        }
        return root.standardizedFileURL.appendingPathComponent(
            WorkspaceDirectoryName.directoryName(name: workspace.name, id: workspace.id),
            isDirectory: true
        )
    }

    package static func validateDistinctSessionFolders(
        source sourceFolder: URL,
        destination destinationFolder: URL
    ) throws {
        let physicalSource = sourceFolder.standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let physicalDestination = destinationFolder.standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard physicalSource != physicalDestination else {
            throw WorkspaceSessionSidecarMigrationError.aliasedSessionFolders(
                source: sourceFolder,
                destination: destinationFolder
            )
        }
    }

    package static func sessionFileURLs(in folder: URL, prefix: String) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ).filter { url in
            guard url.lastPathComponent.hasPrefix(prefix),
                  url.pathExtension.lowercased() == "json"
            else { return false }
            return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    package static func prepareCopies(
        from sourceFolder: URL,
        to destinationFolder: URL,
        filenamePrefix: String,
        canonicalWorkspaceID: UUID
    ) throws -> [WorkspaceSessionSidecarPreparedCopy] {
        let sourceFiles = try sessionFileURLs(in: sourceFolder, prefix: filenamePrefix)
        guard !sourceFiles.isEmpty else { return [] }

        var prepared: [WorkspaceSessionSidecarPreparedCopy] = []
        prepared.reserveCapacity(sourceFiles.count)
        for sourceURL in sourceFiles {
            let sessionID = try sessionID(
                from: sourceURL,
                filenamePrefix: filenamePrefix
            )
            let destinationURL = destinationFolder
                .appendingPathComponent(sourceURL.lastPathComponent)
                .standardizedFileURL
            let sourceData = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
            let normalizedSource = try normalizedPayload(
                sourceData,
                expectedSessionID: sessionID,
                canonicalWorkspaceID: canonicalWorkspaceID,
                destinationURL: destinationURL
            )

            if FileManager.default.fileExists(atPath: destinationURL.path) {
                let destinationData = try Data(contentsOf: destinationURL, options: .mappedIfSafe)
                let normalizedDestination = try normalizedPayload(
                    destinationData,
                    expectedSessionID: sessionID,
                    canonicalWorkspaceID: canonicalWorkspaceID,
                    destinationURL: destinationURL
                )
                guard normalizedDestination.data == normalizedSource.data else {
                    throw WorkspaceSessionSidecarMigrationError.divergentCollision(destinationURL)
                }

                let destinationState: WorkspaceSessionSidecarPreparedDestinationState
                let modificationDate: Date?
                if normalizedDestination.alreadyRehomed {
                    destinationState = .verifyOnly(expectedData: destinationData)
                    modificationDate = nil
                } else {
                    destinationState = .replace(expectedData: destinationData)
                    modificationDate = try? destinationURL.resourceValues(
                        forKeys: [.contentModificationDateKey]
                    ).contentModificationDate
                }
                prepared.append(WorkspaceSessionSidecarPreparedCopy(
                    sourceURL: sourceURL,
                    expectedSourceData: sourceData,
                    destinationURL: destinationURL,
                    data: normalizedDestination.data,
                    modificationDate: modificationDate,
                    destinationState: destinationState
                ))
            } else {
                let modificationDate = try? sourceURL.resourceValues(
                    forKeys: [.contentModificationDateKey]
                ).contentModificationDate
                prepared.append(WorkspaceSessionSidecarPreparedCopy(
                    sourceURL: sourceURL,
                    expectedSourceData: sourceData,
                    destinationURL: destinationURL,
                    data: normalizedSource.data,
                    modificationDate: modificationDate,
                    destinationState: .absent
                ))
            }
        }
        return prepared
    }

    package static func validatePreparedSources(_ batch: WorkspaceSessionSidecarPreparedBatch) throws {
        let currentSourceURLs = try sessionFileURLs(
            in: batch.sourceFolder,
            prefix: batch.filenamePrefix
        ).map(\.standardizedFileURL)
        let expectedSourceURLs = batch.copies.map(\.sourceURL.standardizedFileURL)
        guard Set(currentSourceURLs) == Set(expectedSourceURLs) else {
            throw WorkspaceSessionSidecarMigrationError.sourceChanged(batch.sourceFolder)
        }
        for copy in batch.copies {
            guard let currentData = try? Data(
                contentsOf: copy.sourceURL,
                options: .mappedIfSafe
            ), currentData == copy.expectedSourceData
            else {
                throw WorkspaceSessionSidecarMigrationError.sourceChanged(copy.sourceURL)
            }
        }
    }

    /// Performs the commit's complete destination validation before any filesystem mutation.
    package static func validatePreparedCopies(_ copies: [WorkspaceSessionSidecarPreparedCopy]) throws {
        let fileManager = FileManager.default
        for copy in copies {
            switch copy.destinationState {
            case .absent:
                guard !fileManager.fileExists(atPath: copy.destinationURL.path) else {
                    throw WorkspaceSessionSidecarMigrationError.destinationChanged(copy.destinationURL)
                }
            case let .replace(expectedData), let .verifyOnly(expectedData):
                guard let currentData = try? Data(
                    contentsOf: copy.destinationURL,
                    options: .mappedIfSafe
                ), currentData == expectedData
                else {
                    throw WorkspaceSessionSidecarMigrationError.destinationChanged(copy.destinationURL)
                }
            }
        }
    }

    /// Commits a prepared batch synchronously. Callers must invoke this inside their service's
    /// serialization boundary so validation cannot be interleaved with an in-process normal save.
    package static func commitPreparedBatch(_ batch: WorkspaceSessionSidecarPreparedBatch) throws {
        try validateDistinctSessionFolders(
            source: batch.sourceFolder,
            destination: batch.destinationFolder
        )
        try batch.validateLocations()
        try validatePreparedSources(batch)
        try validatePreparedCopies(batch.copies)
        guard batch.copies.contains(where: \.destinationState.requiresWrite) else {
            return
        }

        try FileManager.default.createDirectory(
            at: batch.destinationFolder,
            withIntermediateDirectories: true
        )
        var published: [WorkspaceSessionSidecarPreparedCopy] = []
        do {
            for copy in batch.copies {
                try batch.validateLocations(for: copy)
                switch copy.destinationState {
                case .absent:
                    try WorkspaceFileWrite.atomicallyWithoutOverwriting(copy.data, to: copy.destinationURL)
                case .replace:
                    try copy.data.write(to: copy.destinationURL, options: .atomic)
                case .verifyOnly:
                    continue
                }
                // Include the write even if preserving its timestamp fails. Never withdraw
                // a racing destination that defeated our exclusive move.
                published.append(copy)
                guard let stamp = try AgentSessionDiskWriter.FileStamp.read(copy.destinationURL, allowDirectory: false) else {
                    throw WorkspaceSessionSidecarMigrationError.destinationChanged(copy.destinationURL)
                }
                let url = copy.destinationURL
                batch.publications.withLock { $0[url] = stamp }
                if let modificationDate = copy.modificationDate {
                    try FileManager.default.setAttributes(
                        [.modificationDate: modificationDate],
                        ofItemAtPath: url.path
                    )
                    guard let dated = try AgentSessionDiskWriter.FileStamp.read(url, allowDirectory: false),
                          dated.inode == stamp.inode, dated.device == stamp.device
                    else { throw WorkspaceSessionSidecarMigrationError.destinationChanged(url) }
                    batch.publications.withLock { $0[url] = dated }
                }
            }
        } catch {
            let unresolved = rollbackPreparedCopies(published, in: batch)
            guard unresolved.isEmpty else { throw WorkspaceSessionSidecarMigrationError.rollbackIncomplete(unresolved) }
            throw error
        }
    }

    /// Withdraws the destination writes a committed batch published.
    ///
    /// The two sidecar families commit one after the other, so the later family's rejection arrives
    /// when this family's files are already visible in the canonical workspace. Undoing them keeps
    /// the canonical workspace free of a half-merged history while the duplicate it came from is
    /// still present and still deletable by the user.
    ///
    /// Only bytes this batch published are withdrawn. A destination holding anything else belongs to
    /// a newer writer and is deliberately left alone; it is returned instead, so the caller reports
    /// the residue rather than claiming a clean withdrawal.
    package static func rollbackPreparedBatch(
        _ batch: WorkspaceSessionSidecarPreparedBatch
    ) -> [URL] {
        rollbackPreparedCopies(batch.copies, in: batch)
    }

    private static func rollbackPreparedCopies(
        _ copies: [WorkspaceSessionSidecarPreparedCopy], in batch: WorkspaceSessionSidecarPreparedBatch
    ) -> [URL] {
        var unresolved: [URL] = []
        for copy in copies.reversed() where copy.destinationState.requiresWrite {
            do {
                try batch.validateDestination(for: copy)
                guard let stamp = try AgentSessionDiskWriter.FileStamp.read(copy.destinationURL, allowDirectory: false) else {
                    if case .replace = copy.destinationState { unresolved.append(copy.destinationURL) }
                    continue
                }
                let url = copy.destinationURL
                let receipt = batch.publications.withLock { $0[url] }
                guard receipt == stamp,
                      try Data(contentsOf: url, options: .mappedIfSafe) == copy.data,
                      try AgentSessionDiskWriter.FileStamp.read(url, allowDirectory: false) == stamp
                else {
                    unresolved.append(copy.destinationURL)
                    continue
                }
                try batch.validateDestination(for: copy)
                switch copy.destinationState {
                case .verifyOnly:
                    continue
                case .absent:
                    try FileManager.default.removeItem(at: copy.destinationURL)
                case let .replace(expectedData):
                    try expectedData.write(to: copy.destinationURL, options: .atomic)
                    if let modificationDate = copy.modificationDate {
                        try FileManager.default.setAttributes(
                            [.modificationDate: modificationDate],
                            ofItemAtPath: copy.destinationURL.path
                        )
                    }
                }
            } catch {
                unresolved.append(copy.destinationURL)
            }
        }
        return unresolved
    }

    private struct NormalizedPayload {
        let data: Data
        let alreadyRehomed: Bool
    }

    private static func normalizedPayload(
        _ data: Data,
        expectedSessionID: UUID,
        canonicalWorkspaceID: UUID,
        destinationURL: URL
    ) throws -> NormalizedPayload {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawSessionID = object["id"] as? String,
              let embeddedSessionID = UUID(uuidString: rawSessionID)
        else {
            throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(destinationURL)
        }
        guard embeddedSessionID == expectedSessionID else {
            throw WorkspaceSessionSidecarMigrationError.sessionIdentityMismatch(destinationURL)
        }

        let canonicalWorkspaceIDString = canonicalWorkspaceID.uuidString
        let destinationURLString = destinationURL.absoluteString
        let alreadyRehomed = (object["workspaceID"] as? String) == canonicalWorkspaceIDString
            && (object["fileURL"] as? String) == destinationURLString
        object["workspaceID"] = canonicalWorkspaceIDString
        object["fileURL"] = destinationURLString
        let normalizedData = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
        return NormalizedPayload(
            data: normalizedData,
            alreadyRehomed: alreadyRehomed
        )
    }

    private static func sessionID(
        from fileURL: URL,
        filenamePrefix: String
    ) throws -> UUID {
        let filename = fileURL.deletingPathExtension().lastPathComponent
        guard filename.hasPrefix(filenamePrefix) else {
            throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(fileURL)
        }
        let rawID = String(filename.dropFirst(filenamePrefix.count))
        guard let id = UUID(uuidString: rawID) else {
            throw WorkspaceSessionSidecarMigrationError.invalidSessionFile(fileURL)
        }
        return id
    }
}
