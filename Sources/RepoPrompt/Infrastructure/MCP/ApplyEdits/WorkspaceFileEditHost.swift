import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptWorkspaceContext

struct WorkspaceFileEditHost: FileEditHost {
    final class WriteReceipt: Sendable {
        private struct State {
            var file: WorkspaceFileRecord?
            var destination: WorkspaceFileWriteDestination?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var file: WorkspaceFileRecord? {
            state.withLock(\.file)
        }

        var destination: WorkspaceFileWriteDestination? {
            state.withLock(\.destination)
        }

        func record(_ result: WorkspaceFileMutationWriteResult, file: WorkspaceFileRecord?) {
            state.withLock {
                $0.destination = result.destination
                $0.file = file
            }
        }
    }

    enum Target {
        case existing(WorkspaceFileRecord)
        case create(path: String)
    }

    let mutationService: WorkspaceFileMutationService
    let target: Target
    let selectionCoordinator: WorkspaceSelectionCoordinator?
    let lookupRootScope: WorkspaceLookupRootScope
    let createPathResolutionPolicy: WorkspaceFileCreatePathResolutionPolicy
    let capturedSelectedPaths: Set<String>?
    let selectCreatedFiles: Bool
    let mutationRootMappings: [DomainMutationPhysicalRootMapping]
    let writeReceipt: WriteReceipt?
    /// Bounds only the Git-sync wait of the original-file read, which precedes every write.
    let originalReadDeadline: MCPDomainAdmissionDeadline?

    init(
        store: WorkspaceFileContextStore,
        target: Target,
        selectionCoordinator: WorkspaceSelectionCoordinator? = nil,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        capturedSelectedPaths: Set<String>? = nil,
        createPathResolutionPolicy: WorkspaceFileCreatePathResolutionPolicy = .literalPreferredIfStronger,
        selectCreatedFiles: Bool = true,
        mutationRootMappings: [DomainMutationPhysicalRootMapping] = [],
        writeReceipt: WriteReceipt? = nil,
        originalReadDeadline: MCPDomainAdmissionDeadline? = nil
    ) {
        mutationService = WorkspaceFileMutationService(store: store)
        self.target = target
        self.selectionCoordinator = selectionCoordinator
        self.lookupRootScope = lookupRootScope
        self.capturedSelectedPaths = capturedSelectedPaths
        self.createPathResolutionPolicy = createPathResolutionPolicy
        self.selectCreatedFiles = selectCreatedFiles
        self.mutationRootMappings = mutationRootMappings
        self.writeReceipt = writeReceipt
        self.originalReadDeadline = originalReadDeadline
    }

    func fileExists(path _: String) async -> Bool {
        if case .existing = target { return true }
        return false
    }

    func readText(path _: String) async throws -> String {
        guard case let .existing(file) = target else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Cannot read a missing file before creation.")
        }
        let content = try await Self.timed(.originalRead) {
            try await mutationService.readText(file: file, authorityDeadline: originalReadDeadline)
        }
        guard let content else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                "The resolved file is no longer present or readable."
            )
        }
        return content
    }

    func writeTextIfUnchanged(path _: String, content: String, expectedOriginalText: String) async throws {
        guard case let .existing(file) = target else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Approved writes require an existing file.")
        }
        try Task.checkCancellation()
        _ = try await Self.timed(.write) {
            try await mutationService.overwriteIfUnchanged(
                file: file,
                content: content,
                expectedOriginalContent: expectedOriginalText,
                mutationRootMappings: mutationRootMappings
            )
        }
    }

    func writeText(path: String, content: String, overwrite: Bool) async throws {
        try await Self.timed(.write) {
            try await writeTextUntimed(path: path, content: content, overwrite: overwrite)
        }
    }

    private func writeTextUntimed(path _: String, content: String, overwrite: Bool) async throws {
        switch target {
        case let .existing(file):
            guard overwrite else {
                throw FileManagerError.fileSystemServiceNotFoundWithContext("Existing file write requires overwrite semantics.")
            }
            try Task.checkCancellation()
            let result = try await mutationService.overwrite(
                file: file,
                content: content,
                mutationRootMappings: mutationRootMappings
            )
            writeReceipt?.record(result, file: file)

        case let .create(path):
            try Task.checkCancellation()
            let selectedPaths: Set<String> = if (path as NSString).expandingTildeInPath.hasPrefix("/") {
                []
            } else if let capturedSelectedPaths {
                capturedSelectedPaths
            } else {
                await selectedFileFullPathsFromCoordinator()
            }
            let writeResult = try await mutationService.createFileWithPostcondition(
                userPath: path,
                content: content,
                overwrite: overwrite,
                rootScope: lookupRootScope,
                selectedFileFullPaths: selectedPaths,
                pathResolutionPolicy: createPathResolutionPolicy,
                mutationRootMappings: mutationRootMappings
            )
            writeReceipt?.record(writeResult, file: writeResult.materializedFile)
            if selectCreatedFiles, let selectionCoordinator, let created = writeResult.materializedFile {
                _ = await selectionCoordinator.addPathsToActiveSelection(
                    paths: [created.standardizedFullPath],
                    mode: "full",
                    rootScope: lookupRootScope
                )
            }
        }
    }

    /// Records a stage of the current mutation call (log-only; no paths or contents).
    private static func timed<T>(
        _ stage: MCPDomainMutationCall.Stage,
        _ body: () async throws -> T
    ) async throws -> T {
        guard let call = MCPDomainMutationCall.current else { return try await body() }
        let span = call.begin(stage)
        do {
            let value = try await body()
            call.end(span, .completed)
            return value
        } catch {
            let outcome: MCPDomainMutationCall.Outcome = switch error {
            case is CancellationError: .cancelled
            case is WorkspaceSeededAuthorityWaitTimeout: .expired
            default: .failed
            }
            call.end(span, outcome)
            throw error
        }
    }

    @MainActor
    private func selectedFileFullPathsFromCoordinator() -> Set<String> {
        guard let selectionCoordinator else { return [] }
        let snapshot = selectionCoordinator.activeSelectionSnapshot(flushPendingUI: true)
        return Set(StoredSelectionPathNormalization.standardizedPaths(snapshot.selection.selectedPaths))
    }
}
