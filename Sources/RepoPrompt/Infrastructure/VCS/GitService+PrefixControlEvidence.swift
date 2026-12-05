import CryptoKit
import Darwin
import Foundation
import OSLog
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptProcess
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

private final class GitFileManagerPrefixControlCandidateSource: GitPrefixControlCandidateSource {
    private final class ErrorBox {
        var error: Error?
    }

    private let enumerator: FileManager.DirectoryEnumerator
    private let errorBox: ErrorBox
    private(set) var currentCandidateKind: GitPrefixControlCandidateKind = .other

    init?(root: URL) {
        let errorBox = ErrorBox()
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants],
            errorHandler: { _, error in
                errorBox.error = error
                return false
            }
        ) else { return nil }
        self.enumerator = enumerator
        self.errorBox = errorBox
    }

    func nextCandidate() throws -> URL? {
        if let url = enumerator.nextObject() as? URL {
            var status = stat()
            guard lstat(url.path, &status) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            currentCandidateKind = switch status.st_mode & S_IFMT {
            case S_IFDIR: .directory
            case S_IFREG: .regularFile
            case S_IFLNK: .symbolicLink
            default: .other
            }
            return url
        }
        if let error = errorBox.error { throw error }
        return nil
    }

    func skipDescendants() {
        enumerator.skipDescendants()
    }
}

extension GitService {
    enum BoundedAuthorityFileState {
        case missing
        case directory
        case regular
    }

    struct BoundedAuthorityFileEvidence {
        let digest: String
        let statesByLabel: [String: BoundedAuthorityFileState]
    }

    nonisolated static func boundedAuthorityFileEvidence(
        _ files: [(String, URL)],
        maximumBytesPerFile: Int = 4 * 1024 * 1024
    ) throws -> BoundedAuthorityFileEvidence {
        var canonical = Data()
        var statesByLabel: [String: BoundedAuthorityFileState] = [:]
        for (label, url) in files.sorted(by: { $0.0 < $1.0 }) {
            appendLengthPrefixed(Data(label.utf8), to: &canonical)
            var value = stat()
            if lstat(url.path, &value) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                statesByLabel[label] = .missing
                appendLengthPrefixed(Data("missing".utf8), to: &canonical)
                continue
            }
            let kind = value.st_mode & S_IFMT
            if kind == S_IFDIR {
                statesByLabel[label] = .directory
                appendLengthPrefixed(Data("directory".utf8), to: &canonical)
                continue
            }
            guard kind == S_IFREG else {
                throw GitWorktreeInitializationError.malformedOutput("authority evidence is not a regular file")
            }
            statesByLabel[label] = .regular
            appendLengthPrefixed(Data("regular".utf8), to: &canonical)
            let data = try boundedRead(url, maximumBytes: maximumBytesPerFile)
            appendLengthPrefixed(data, to: &canonical)
        }
        return BoundedAuthorityFileEvidence(
            digest: sha256Hex(canonical),
            statesByLabel: statesByLabel
        )
    }

    nonisolated static func boundedAuthorityFileDigest(
        _ files: [(String, URL)],
        maximumBytesPerFile: Int = 4 * 1024 * 1024
    ) throws -> String {
        try boundedAuthorityFileEvidence(files, maximumBytesPerFile: maximumBytesPerFile).digest
    }

    nonisolated static func boundedAuthorityContentIdentity(
        at url: URL,
        maximumBytes: Int = 4 * 1024 * 1024
    ) throws -> GitWorkspaceAuthorityContentIdentity {
        var value = stat()
        if lstat(url.path, &value) != 0 {
            guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return GitWorkspaceAuthorityContentIdentity(
                exists: false,
                sha256: sha256Hex(Data("missing".utf8)),
                byteCount: 0
            )
        }
        guard value.st_mode & S_IFMT == S_IFREG else {
            throw GitWorktreeInitializationError.malformedOutput("configured authority path is not a regular file")
        }
        let data = try boundedRead(url, maximumBytes: maximumBytes)
        return GitWorkspaceAuthorityContentIdentity(
            exists: true,
            sha256: sha256Hex(data),
            byteCount: data.count
        )
    }

    nonisolated static func indexedGitlinkPaths(
        from data: Data,
        objectFormat: GitObjectFormat
    ) throws -> Set<String> {
        var paths: Set<String> = []
        for rawRecord in data.split(separator: 0, omittingEmptySubsequences: true) {
            guard let tab = rawRecord.firstIndex(of: UInt8(ascii: "\t")),
                  let metadata = String(data: Data(rawRecord[..<tab]), encoding: .utf8),
                  let path = String(data: Data(rawRecord[rawRecord.index(after: tab)...]), encoding: .utf8)
            else {
                throw GitWorktreeInitializationError.malformedOutput("indexed Git topology is malformed")
            }
            let fields = metadata.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 3,
                  fields[0].count == 6,
                  fields[0].utf8.allSatisfy({ (UInt8(ascii: "0") ... UInt8(ascii: "7")).contains($0) }),
                  let stage = Int(fields[2]),
                  (0 ... 3).contains(stage)
            else {
                throw GitWorktreeInitializationError.malformedOutput("indexed Git topology fields are malformed")
            }
            _ = try GitObjectID(objectFormat: objectFormat, lowercaseHex: String(fields[1]))
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty,
                  path.utf8.count <= 16 * 1024,
                  components.count <= 512,
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
            else { throw GitWorktreeInitializationError.pathLimitExceeded }
            if fields[0] == "160000" {
                paths.insert(path)
            }
        }
        return paths
    }

    struct PrefixControlStableRead {
        let identity: GitWorkspaceAuthorityContentIdentity
        let data: Data
        let device: dev_t
        let inode: ino_t
    }

    struct PrefixControlObservedIdentity {
        let identity: GitWorkspaceAuthorityContentIdentity
        let device: dev_t
        let inode: ino_t

        init(_ read: PrefixControlStableRead) {
            identity = read.identity
            device = read.device
            inode = read.inode
        }

        func matches(_ read: PrefixControlStableRead) -> Bool {
            identity == read.identity && device == read.device && inode == read.inode
        }
    }

    struct PrefixControlDirectoryIdentity {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }

        func matches(_ value: stat) -> Bool {
            value.st_mode & S_IFMT == S_IFDIR
                && device == value.st_dev
                && inode == value.st_ino
                && size == value.st_size
                && modifiedSeconds == value.st_mtimespec.tv_sec
                && modifiedNanoseconds == value.st_mtimespec.tv_nsec
                && changedSeconds == value.st_ctimespec.tv_sec
                && changedNanoseconds == value.st_ctimespec.tv_nsec
        }
    }

    struct PrefixControlDirectoryObservation {
        let url: URL
        let identity: PrefixControlDirectoryIdentity
        let observedControls: [String: PrefixControlObservedIdentity]
        let missingControls: Set<String>
        let validatesControls: Bool
        let requiresMissingNestedGitBoundary: Bool
    }

    final class PrefixControlCollectionDetailSink: @unchecked Sendable {
        private static let prunedRootSummaryDomain = Data("rpce-pruned-root-summary-v1".utf8)

        private let lock = NSLock()
        private var collectionCompleted = false
        private var ignoreControlCount = 0
        private var attributeControlCount = 0
        private var prunedRootCount = 0
        private var prunedRootSummary = SHA256()

        init() {
            Self.updateLengthPrefixed(Self.prunedRootSummaryDomain, digest: &prunedRootSummary)
        }

        func markCompleted() {
            lock.lock()
            collectionCompleted = true
            lock.unlock()
        }

        func recordControl(kind: GitWorkspacePrefixControlKind) throws {
            lock.lock()
            defer { lock.unlock() }
            switch kind {
            case .gitAttributes:
                let next = attributeControlCount.addingReportingOverflow(1)
                guard !next.overflow else { throw GitWorktreeInitializationError.outputLimitExceeded }
                attributeControlCount = next.partialValue
            case .gitignore, .repoIgnore, .cursorIgnore:
                let next = ignoreControlCount.addingReportingOverflow(1)
                guard !next.overflow else { throw GitWorktreeInitializationError.outputLimitExceeded }
                ignoreControlCount = next.partialValue
            }
        }

        func recordPrunedRoot(fingerprint: String) throws {
            lock.lock()
            defer { lock.unlock() }
            guard fingerprint.utf8.count == SHA256.byteCount * 2 else {
                throw GitWorktreeInitializationError.malformedOutput("invalid pruned-root fingerprint")
            }
            let next = prunedRootCount.addingReportingOverflow(1)
            guard !next.overflow else { throw GitWorktreeInitializationError.outputLimitExceeded }
            prunedRootCount = next.partialValue
            Self.updateLengthPrefixed(Data(fingerprint.utf8), digest: &prunedRootSummary)
        }

        func snapshot() -> GitPrefixControlCollectionDetail {
            lock.lock()
            defer { lock.unlock() }
            var summary = prunedRootSummary
            return GitPrefixControlCollectionDetail(
                collectionCompleted: collectionCompleted,
                ignoreControlCount: ignoreControlCount,
                attributeControlCount: attributeControlCount,
                prunedRootCount: prunedRootCount,
                prunedRootSummarySHA256: summary.finalize().map { String(format: "%02x", $0) }.joined()
            )
        }

        private static func updateLengthPrefixed(_ value: Data, digest: inout SHA256) {
            var count = UInt64(value.count).bigEndian
            withUnsafeBytes(of: &count) { digest.update(bufferPointer: $0) }
            digest.update(data: value)
        }
    }

    struct PrefixControlReachabilityRules {
        let gitignoreOnly: IgnoreRules
        let gitignoreAndRepo: IgnoreRules
        let gitignoreAndCursor: IgnoreRules
        let allRepositoryLocal: IgnoreRules

        static func root(
            authority: IgnoreRulesManager.CompiledRootAuthority,
            repositoryRelativeRootPrefix: GitRepositoryRelativeRootPrefix
        ) -> PrefixControlReachabilityRules {
            let policy = IgnoreRulePolicy.gitRoot(
                repositoryRelativeRootPrefix: repositoryRelativeRootPrefix
            )
            return PrefixControlReachabilityRules(
                gitignoreOnly: IgnoreRulesManager.makeRootRules(
                    authority: authority,
                    respectRepoIgnore: false,
                    respectCursorignore: false,
                    policy: policy
                ),
                gitignoreAndRepo: IgnoreRulesManager.makeRootRules(
                    authority: authority,
                    respectRepoIgnore: true,
                    respectCursorignore: false,
                    policy: policy
                ),
                gitignoreAndCursor: IgnoreRulesManager.makeRootRules(
                    authority: authority,
                    respectRepoIgnore: false,
                    respectCursorignore: true,
                    policy: policy
                ),
                allRepositoryLocal: IgnoreRulesManager.makeRootRules(
                    authority: authority,
                    respectRepoIgnore: true,
                    respectCursorignore: true,
                    policy: policy
                )
            )
        }

        func adding(
            gitignore: Data?,
            repoIgnore: Data?,
            cursorignore: Data?,
            directoryPath: String
        ) throws -> PrefixControlReachabilityRules {
            let next = PrefixControlReachabilityRules(
                gitignoreOnly: gitignoreOnly.clone(),
                gitignoreAndRepo: gitignoreAndRepo.clone(),
                gitignoreAndCursor: gitignoreAndCursor.clone(),
                allRepositoryLocal: allRepositoryLocal.clone()
            )
            if let gitignore {
                let content = try IgnoreRulesManager.decodeMandatoryGitIgnoreContent(gitignore)
                let compiled = GitignoreCompiler.compile(content: content, directoryPath: directoryPath)
                next.gitignoreOnly.addCompiledLayer(compiled, authority: .mandatoryGit)
                next.gitignoreAndRepo.addCompiledLayer(compiled, authority: .mandatoryGit)
                next.gitignoreAndCursor.addCompiledLayer(compiled, authority: .mandatoryGit)
                next.allRepositoryLocal.addCompiledLayer(compiled, authority: .mandatoryGit)
            }
            if let repoIgnore, let content = String(data: repoIgnore, encoding: .utf8) {
                let compiled = GitignoreCompiler.compile(content: content, directoryPath: directoryPath)
                next.gitignoreAndRepo.addCompiledLayer(compiled, authority: .secondary)
                next.allRepositoryLocal.addCompiledLayer(compiled, authority: .secondary)
            }
            if let cursorignore, let content = String(data: cursorignore, encoding: .utf8) {
                let compiled = GitignoreCompiler.compile(content: content, directoryPath: directoryPath)
                next.gitignoreAndCursor.addCompiledLayer(compiled, authority: .secondary)
                next.allRepositoryLocal.addCompiledLayer(compiled, authority: .secondary)
            }
            return next
        }

        func unanimouslyRejectTraversal(of repositoryRelativeDirectory: String) -> Bool {
            [gitignoreOnly, gitignoreAndRepo, gitignoreAndCursor, allRepositoryLocal].allSatisfy { rules in
                !WorkspaceCatalogDirectoryReachability.shouldTraverse(
                    repositoryRelativeDirectory: repositoryRelativeDirectory,
                    rules: rules.snapshot()
                )
            }
        }
    }

    struct PrefixControlDirectoryFrame {
        let repositoryRelativeDirectory: String
        let rules: PrefixControlReachabilityRules
        let observedControls: [String: PrefixControlObservedIdentity]
    }

    static func streamedPrefixControlEvidence(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        indexedGitlinkPaths: Set<String>,
        candidateSource suppliedSource: GitPrefixControlCandidateSource? = nil,
        resourcePolicy: GitPrefixControlEvidenceResourcePolicy = .default,
        globalIgnoreDefaultsOverride: String? = nil,
        postArtifactFinalizationHook: (@Sendable () async throws -> Void)? = nil
    ) async throws -> GitPrefixControlEvidenceManifestFooter {
        try await streamedPrefixControlEvidenceCore(
            layout: layout,
            prefix: prefix,
            candidateSource: suppliedSource,
            resourcePolicy: resourcePolicy,
            collectionDetailSink: nil,
            globalIgnoreDefaultsOverride: globalIgnoreDefaultsOverride,
            indexedGitlinkPaths: indexedGitlinkPaths,
            postArtifactFinalizationHook: postArtifactFinalizationHook
        )
    }

    static func streamedPrefixControlEvidenceCore(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        candidateSource suppliedSource: GitPrefixControlCandidateSource?,
        resourcePolicy: GitPrefixControlEvidenceResourcePolicy,
        collectionDetailSink: PrefixControlCollectionDetailSink?,
        globalIgnoreDefaultsOverride: String? = nil,
        indexedGitlinkPaths: Set<String>,
        postArtifactFinalizationHook: (@Sendable () async throws -> Void)? = nil
    ) async throws -> GitPrefixControlEvidenceManifestFooter {
        #if DEBUG
            let recorder = WorktreeStartupPreparationInstrumentation.currentRecorder
            let scanSpan = recorder?.begin(.prefixControlScan)
            recorder?.increment(.prefixScanCount)
            defer { scanSpan?.end() }
            var unpublishedCandidateCount: UInt64 = 0
            var unpublishedDirectoryCount: UInt64 = 0
            var unpublishedPrunedDirectoryCount: UInt64 = 0
            var controlRecordCount: UInt64 = 0
            func publishPrefixControlProgress(force: Bool = false) {
                guard force || unpublishedCandidateCount >= 4096 else { return }
                recorder?.increment(.enumeratedCandidates, by: unpublishedCandidateCount)
                recorder?.increment(.enumeratedDirectories, by: unpublishedDirectoryCount)
                recorder?.increment(.explicitlyPrunedDirectories, by: unpublishedPrunedDirectoryCount)
                unpublishedCandidateCount = 0
                unpublishedDirectoryCount = 0
                unpublishedPrunedDirectoryCount = 0
            }
        #endif
        let controlKinds: [String: GitWorkspacePrefixControlKind] = [
            ".gitignore": .gitignore,
            ".repo_ignore": .repoIgnore,
            ".cursorignore": .cursorIgnore,
            ".gitattributes": .gitAttributes
        ]
        let root = layout.workTreeRoot.standardizedFileURL
        let prefixRoot = prefix.value.isEmpty
            ? root
            : root.appendingPathComponent(prefix.value, isDirectory: true).standardizedFileURL
        let initialIndexAuthorityIdentity = try boundedAuthorityFileDigest([
            ("index", layout.gitDir.appendingPathComponent("index"))
        ], maximumBytesPerFile: 32 * 1024 * 1024)
        var rootStatus = stat()
        guard lstat(prefixRoot.path, &rootStatus) == 0,
              rootStatus.st_mode & S_IFMT == S_IFDIR
        else {
            throw GitWorktreeInitializationError.malformedOutput("loaded-root prefix directory is unavailable")
        }
        let globalIgnoreContent = if let globalIgnoreDefaultsOverride {
            globalIgnoreDefaultsOverride
        } else {
            await IgnoreRulesManager.shared.resolvedGlobalIgnoreContent()
        }
        var retainedControlBytes = UInt64(globalIgnoreContent.utf8.count)
        guard retainedControlBytes <= resourcePolicy.maximumAggregateControlBytes else {
            throw GitWorktreeInitializationError.outputLimitExceeded
        }
        let store = try GitPrefixControlEvidenceManifestStore()
        let writer = try store.makeWriter(
            rootPrefixBytes: Data(prefix.value.utf8),
            resourcePolicy: resourcePolicy
        )
        var directoryObservations: [PrefixControlDirectoryObservation] = []

        func retainControlBytes(_ read: PrefixControlStableRead, relativePath: String) throws {
            let overhead = 256
            let (dataAndPath, firstOverflow) = read.data.count.addingReportingOverflow(relativePath.utf8.count)
            let (total, secondOverflow) = dataAndPath.addingReportingOverflow(overhead)
            guard !firstOverflow, !secondOverflow, let amount = UInt64(exactly: total) else {
                throw GitWorktreeInitializationError.outputLimitExceeded
            }
            let (next, overflow) = retainedControlBytes.addingReportingOverflow(amount)
            guard !overflow, next <= resourcePolicy.maximumAggregateControlBytes else {
                throw GitWorktreeInitializationError.outputLimitExceeded
            }
            retainedControlBytes = next
        }

        @discardableResult
        func appendCandidate(
            _ url: URL,
            kind: GitWorkspacePrefixControlKind,
            stableRead suppliedRead: PrefixControlStableRead? = nil
        ) async throws -> PrefixControlStableRead {
            let standardized = url.standardizedFileURL
            let rootPath = root.path
            guard standardized.path.hasPrefix(rootPath + "/") else {
                throw GitWorktreeInitializationError.malformedOutput("control path escapes repository root")
            }
            let relative = String(standardized.path.dropFirst(rootPath.count + 1))
            let components = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard !relative.isEmpty,
                  relative.utf8.count <= 16 * 1024,
                  components.count <= 512,
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
            else { throw GitWorktreeInitializationError.pathLimitExceeded }
            let stableRead: PrefixControlStableRead = if let suppliedRead {
                suppliedRead
            } else {
                try streamedAuthorityContent(at: standardized)
            }
            if suppliedRead != nil {
                try retainControlBytes(stableRead, relativePath: relative)
            }
            try await writer.append(GitPrefixControlEvidenceRecord(
                repositoryRelativePathBytes: Data(relative.utf8),
                kind: kind,
                content: stableRead.identity
            ))
            #if DEBUG
                try collectionDetailSink?.recordControl(kind: kind)
                controlRecordCount &+= 1
            #endif
            return stableRead
        }

        func recordDirectoryObservation(
            directoryURL: URL,
            repositoryRelativeDirectory: String,
            observedControls: [String: PrefixControlObservedIdentity] = [:],
            missingControls: Set<String> = [],
            validatesControls: Bool,
            requiresMissingNestedGitBoundary: Bool
        ) throws {
            var value = stat()
            guard lstat(directoryURL.path, &value) == 0,
                  value.st_mode & S_IFMT == S_IFDIR
            else {
                throw GitWorktreeInitializationError.malformedOutput(
                    "prefix control directory topology changed during observation"
                )
            }
            let overhead = 1024
            let (bytes, overflow) = repositoryRelativeDirectory.utf8.count.addingReportingOverflow(overhead)
            guard !overflow, let amount = UInt64(exactly: bytes) else {
                throw GitWorktreeInitializationError.outputLimitExceeded
            }
            let (next, aggregateOverflow) = retainedControlBytes.addingReportingOverflow(amount)
            guard !aggregateOverflow, next <= resourcePolicy.maximumAggregateControlBytes else {
                throw GitWorktreeInitializationError.outputLimitExceeded
            }
            retainedControlBytes = next
            directoryObservations.append(PrefixControlDirectoryObservation(
                url: directoryURL.standardizedFileURL,
                identity: PrefixControlDirectoryIdentity(value),
                observedControls: observedControls,
                missingControls: missingControls,
                validatesControls: validatesControls,
                requiresMissingNestedGitBoundary: requiresMissingNestedGitBoundary
            ))
        }

        func readDirectoryControls(
            directoryURL: URL,
            repositoryRelativeDirectory: String,
            inheritedRules: PrefixControlReachabilityRules?,
            isRepositoryRoot: Bool = false
        ) async throws -> PrefixControlDirectoryFrame {
            if !repositoryRelativeDirectory.isEmpty,
               indexedGitlinkPaths.contains(repositoryRelativeDirectory)
            {
                throw GitWorktreeInitializationError.malformedOutput(
                    "prefix control enumeration reached an indexed Git topology boundary"
                )
            }
            if !isRepositoryRoot {
                var nestedBoundaryStatus = stat()
                let nestedBoundary = directoryURL.appendingPathComponent(".git")
                if lstat(nestedBoundary.path, &nestedBoundaryStatus) == 0 {
                    throw GitWorktreeInitializationError.malformedOutput(
                        "prefix control enumeration reached a nested Git topology boundary"
                    )
                } else if errno != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            let orderedControls: [(String, GitWorkspacePrefixControlKind)] = [
                (".gitignore", .gitignore),
                (".repo_ignore", .repoIgnore),
                (".cursorignore", .cursorIgnore),
                (".gitattributes", .gitAttributes)
            ]
            var observed: [String: PrefixControlObservedIdentity] = [:]
            var missing: Set<String> = []
            var ruleData: [GitWorkspacePrefixControlKind: Data] = [:]
            for (name, kind) in orderedControls {
                try Task.checkCancellation()
                let url = directoryURL.appendingPathComponent(name)
                var status = stat()
                if lstat(url.path, &status) == 0 {
                    let stableRead = try streamedAuthorityContent(at: url)
                    try await appendCandidate(url, kind: kind, stableRead: stableRead)
                    observed[name] = PrefixControlObservedIdentity(stableRead)
                    ruleData[kind] = stableRead.data
                } else if errno != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                } else {
                    missing.insert(name)
                }
            }
            try recordDirectoryObservation(
                directoryURL: directoryURL,
                repositoryRelativeDirectory: repositoryRelativeDirectory,
                observedControls: observed,
                missingControls: missing,
                validatesControls: true,
                requiresMissingNestedGitBoundary: !isRepositoryRoot
            )
            let rules: PrefixControlReachabilityRules
            if isRepositoryRoot {
                rules = try .root(
                    authority: IgnoreRulesManager.compileRootAuthority(
                        gitignoreContent: ruleData[.gitignore].map {
                            try IgnoreRulesManager.decodeMandatoryGitIgnoreContent($0)
                        },
                        globalIgnoreContent: globalIgnoreContent,
                        repoIgnoreContent: ruleData[.repoIgnore].flatMap { String(data: $0, encoding: .utf8) },
                        cursorignoreContent: ruleData[.cursorIgnore].flatMap { String(data: $0, encoding: .utf8) }
                    ),
                    repositoryRelativeRootPrefix: GitRepositoryRelativeRootPrefix("")
                )
            } else {
                guard let inheritedRules else {
                    throw GitWorktreeInitializationError.malformedOutput(
                        "prefix control enumeration has no inherited reachability policy"
                    )
                }
                rules = try inheritedRules.adding(
                    gitignore: ruleData[.gitignore],
                    repoIgnore: ruleData[.repoIgnore],
                    cursorignore: ruleData[.cursorIgnore],
                    directoryPath: repositoryRelativeDirectory
                )
            }
            return PrefixControlDirectoryFrame(
                repositoryRelativeDirectory: repositoryRelativeDirectory,
                rules: rules,
                observedControls: observed
            )
        }

        func validatedRelativePath(for url: URL) throws -> (path: String, components: [Substring]) {
            let standardized = url.standardizedFileURL
            let rootPath = root.path
            guard standardized.path.hasPrefix(rootPath + "/") else {
                throw GitWorktreeInitializationError.malformedOutput("control path escapes repository root")
            }
            let relative = String(standardized.path.dropFirst(rootPath.count + 1))
            let components = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard !relative.isEmpty,
                  relative.utf8.count <= 16 * 1024,
                  components.count <= 512,
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
            else { throw GitWorktreeInitializationError.pathLimitExceeded }
            return (relative, components)
        }

        func validateObservedAuthority() throws {
            for observation in directoryObservations {
                try Task.checkCancellation()
                var directoryStatus = stat()
                guard lstat(observation.url.path, &directoryStatus) == 0,
                      observation.identity.matches(directoryStatus)
                else {
                    throw GitPrefixControlEvidenceManifestError.corrupt(
                        "directory changed during prefix-control finalization"
                    )
                }
                if observation.requiresMissingNestedGitBoundary {
                    var nestedBoundaryStatus = stat()
                    let nestedBoundary = observation.url.appendingPathComponent(".git")
                    guard lstat(nestedBoundary.path, &nestedBoundaryStatus) != 0,
                          errno == ENOENT
                    else {
                        throw GitPrefixControlEvidenceManifestError.corrupt(
                            "nested Git topology changed during prefix-control finalization"
                        )
                    }
                }
                guard observation.validatesControls else { continue }
                for (name, observed) in observation.observedControls {
                    let current = try streamedAuthorityContent(at: observation.url.appendingPathComponent(name))
                    guard observed.matches(current) else {
                        throw GitPrefixControlEvidenceManifestError.corrupt(
                            "control changed during prefix-control finalization"
                        )
                    }
                }
                for name in observation.missingControls {
                    var controlStatus = stat()
                    let control = observation.url.appendingPathComponent(name)
                    guard lstat(control.path, &controlStatus) != 0,
                          errno == ENOENT
                    else {
                        throw GitPrefixControlEvidenceManifestError.corrupt(
                            "control appeared during prefix-control finalization"
                        )
                    }
                }
            }
            let currentIndexAuthorityIdentity = try boundedAuthorityFileDigest([
                ("index", layout.gitDir.appendingPathComponent("index"))
            ], maximumBytesPerFile: 32 * 1024 * 1024)
            guard currentIndexAuthorityIdentity == initialIndexAuthorityIdentity else {
                throw GitPrefixControlEvidenceManifestError.corrupt(
                    "indexed Git topology changed during prefix-control finalization"
                )
            }
        }

        do {
            var ancestor = root
            var ancestorRelativePath = ""
            var ancestorRules: PrefixControlReachabilityRules?
            let components = prefix.value.isEmpty ? [] : prefix.value.split(separator: "/").map(String.init)
            var prefixFrame: PrefixControlDirectoryFrame?
            for depth in 0 ... components.count {
                if depth > 0 {
                    var nestedBoundaryStatus = stat()
                    let nestedBoundary = ancestor.appendingPathComponent(".git")
                    if lstat(nestedBoundary.path, &nestedBoundaryStatus) == 0 {
                        throw GitWorktreeInitializationError.malformedOutput(
                            "loaded-root prefix crosses a nested Git topology boundary"
                        )
                    } else if errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                let frame = try await readDirectoryControls(
                    directoryURL: ancestor,
                    repositoryRelativeDirectory: ancestorRelativePath,
                    inheritedRules: ancestorRules,
                    isRepositoryRoot: depth == 0
                )
                ancestorRules = frame.rules
                prefixFrame = frame
                if depth < components.count {
                    ancestor.appendPathComponent(components[depth], isDirectory: true)
                    ancestorRelativePath = ancestorRelativePath.isEmpty
                        ? components[depth]
                        : ancestorRelativePath + "/" + components[depth]
                    var ancestorStatus = stat()
                    guard lstat(ancestor.path, &ancestorStatus) == 0,
                          ancestorStatus.st_mode & S_IFMT == S_IFDIR
                    else {
                        throw GitWorktreeInitializationError.malformedOutput(
                            "loaded-root prefix contains an unavailable or ambiguous directory"
                        )
                    }
                }
            }
            guard let prefixFrame else {
                throw GitWorktreeInitializationError.malformedOutput("loaded-root prefix rules are unavailable")
            }
            var frames = [prefixFrame]

            let source: GitPrefixControlCandidateSource
            if let suppliedSource {
                source = suppliedSource
            } else {
                guard let productionSource = GitFileManagerPrefixControlCandidateSource(root: prefixRoot) else {
                    throw GitWorktreeInitializationError.malformedOutput("prefix control enumeration failed")
                }
                source = productionSource
            }
            while let url = try source.nextCandidate() {
                try Task.checkCancellation()
                #if DEBUG
                    unpublishedCandidateCount &+= 1
                    if source.currentCandidateKind == .directory {
                        unpublishedDirectoryCount &+= 1
                    }
                #endif
                let validated = try validatedRelativePath(for: url)
                let relative = validated.path
                let relativeComponents = validated.components
                if indexedGitlinkPaths.contains(relative) {
                    throw GitWorktreeInitializationError.malformedOutput(
                        "prefix control enumeration reached an indexed Git topology boundary"
                    )
                }
                if source.currentCandidateKind == .symbolicLink {
                    guard controlKinds[url.lastPathComponent] == nil else {
                        throw GitWorktreeInitializationError.malformedOutput(
                            "prefix control authority is an ambiguous symbolic link"
                        )
                    }
                    // Directory enumeration never descends through symbolic links.
                    // A non-control link therefore cannot hide a reachable control;
                    // ordinary-crawl symlink inclusion remains catalog-policy-owned.
                    continue
                }
                if source.currentCandidateKind == .other {
                    throw GitWorktreeInitializationError.malformedOutput(
                        "prefix control enumeration encountered unsupported topology"
                    )
                }
                if relativeComponents.contains(".git") {
                    if relativeComponents.last == ".git" {
                        source.skipDescendants()
                        #if DEBUG
                            unpublishedPrunedDirectoryCount &+= 1
                        #endif
                    }
                    #if DEBUG
                        publishPrefixControlProgress()
                    #endif
                    continue
                }
                let parentDirectory = relativeComponents.dropLast().joined(separator: "/")
                while frames.count > 1,
                      frames.last?.repositoryRelativeDirectory != parentDirectory
                {
                    frames.removeLast()
                }
                let parentFrame = frames.last?.repositoryRelativeDirectory == parentDirectory
                    ? frames.last
                    : nil
                guard let parentFrame else {
                    throw GitWorktreeInitializationError.malformedOutput(
                        "prefix control enumeration has unknown reachability"
                    )
                }
                if source.currentCandidateKind == .directory {
                    var directoryStatus = stat()
                    guard lstat(url.path, &directoryStatus) == 0,
                          directoryStatus.st_mode & S_IFMT == S_IFDIR
                    else {
                        throw GitWorktreeInitializationError.malformedOutput(
                            "prefix control directory topology changed during enumeration"
                        )
                    }
                    var nestedBoundaryStatus = stat()
                    let nestedBoundary = url.appendingPathComponent(".git")
                    if lstat(nestedBoundary.path, &nestedBoundaryStatus) == 0 {
                        throw GitWorktreeInitializationError.malformedOutput(
                            "prefix control enumeration reached a nested Git topology boundary"
                        )
                    } else if errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    if parentFrame.rules.unanimouslyRejectTraversal(of: relative) {
                        try recordDirectoryObservation(
                            directoryURL: url,
                            repositoryRelativeDirectory: relative,
                            validatesControls: false,
                            requiresMissingNestedGitBoundary: true
                        )
                        source.skipDescendants()
                        #if DEBUG
                            try collectionDetailSink?.recordPrunedRoot(
                                fingerprint: GitWorkspacePolicyCanonicalizationDiagnostics
                                    .repositoryRelativePathFingerprint(relative)
                            )
                            unpublishedPrunedDirectoryCount &+= 1
                            publishPrefixControlProgress()
                        #endif
                        continue
                    }
                    let frame = try await readDirectoryControls(
                        directoryURL: url,
                        repositoryRelativeDirectory: relative,
                        inheritedRules: parentFrame.rules
                    )
                    frames.append(frame)
                    #if DEBUG
                        publishPrefixControlProgress()
                    #endif
                    continue
                }
                #if DEBUG
                    publishPrefixControlProgress()
                #endif
                guard controlKinds[url.lastPathComponent] != nil else { continue }
                guard let observed = parentFrame.observedControls[url.lastPathComponent] else {
                    throw GitPrefixControlEvidenceManifestError.corrupt(
                        "control appeared during prefix-control evaluation"
                    )
                }
                let current = try streamedAuthorityContent(at: url)
                guard observed.matches(current)
                else {
                    throw GitPrefixControlEvidenceManifestError.corrupt(
                        "control changed during prefix-control evaluation"
                    )
                }
            }
            try validateObservedAuthority()
            let lease = try await writer.finish()
            let reader = try lease.makeReader()
            while try await reader.next() != nil {
                try Task.checkCancellation()
            }
            guard await reader.validationState == .verified else {
                throw GitPrefixControlEvidenceManifestError.corrupt("prefix-control reader did not verify")
            }
            try await postArtifactFinalizationHook?()
            try validateObservedAuthority()
            #if DEBUG
                collectionDetailSink?.markCompleted()
                publishPrefixControlProgress(force: true)
                recorder?.increment(.controlRecordCount, by: controlRecordCount)
            #endif
            return lease.footer
        } catch {
            #if DEBUG
                publishPrefixControlProgress(force: true)
                recorder?.increment(.controlRecordCount, by: controlRecordCount)
                if error is CancellationError {
                    recorder?.recordReason(.cancellation)
                } else {
                    recorder?.recordReason(.failure)
                }
            #endif
            await writer.cancel()
            throw error
        }
    }

    nonisolated static func streamedAuthorityContent(
        at url: URL,
        maximumBytes: Int = 4 * 1024 * 1024
    ) throws -> PrefixControlStableRead {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard before.st_mode & S_IFMT == S_IFREG else {
            throw GitWorktreeInitializationError.malformedOutput("control authority is not a regular file")
        }
        var digest = SHA256()
        var byteCount = 0
        var content = Data()
        var buffer = Data(count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            let amount = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if amount == 0 { break }
            if amount < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let (nextCount, overflow) = byteCount.addingReportingOverflow(amount)
            guard !overflow, nextCount <= maximumBytes else {
                throw GitWorktreeInitializationError.outputLimitExceeded
            }
            byteCount = nextCount
            let chunk = buffer.prefix(amount)
            digest.update(data: chunk)
            content.append(chunk)
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0,
              before.st_dev == after.st_dev,
              before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
        else { throw GitPrefixControlEvidenceManifestError.corrupt("control identity changed during hashing") }
        var rebound = stat()
        guard lstat(url.path, &rebound) == 0,
              rebound.st_mode & S_IFMT == S_IFREG,
              rebound.st_dev == before.st_dev,
              rebound.st_ino == before.st_ino
        else { throw GitPrefixControlEvidenceManifestError.corrupt("control path rebound during hashing") }
        return PrefixControlStableRead(
            identity: GitWorkspaceAuthorityContentIdentity(
                exists: true,
                sha256: hex(Data(digest.finalize())),
                byteCount: byteCount
            ),
            data: content,
            device: before.st_dev,
            inode: before.st_ino
        )
    }

    nonisolated static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func boundedPrefixControlIdentities(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        limits: GitWorktreeInitializationLimits
    ) throws -> [GitWorkspacePrefixControlIdentity] {
        let controlKinds: [String: GitWorkspacePrefixControlKind] = [
            ".gitignore": .gitignore,
            ".repo_ignore": .repoIgnore,
            ".cursorignore": .cursorIgnore,
            ".gitattributes": .gitAttributes
        ]
        let root = layout.workTreeRoot.standardizedFileURL
        let prefixRoot = prefix.value.isEmpty
            ? root
            : root.appendingPathComponent(prefix.value, isDirectory: true).standardizedFileURL
        var prefixIsDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: prefixRoot.path, isDirectory: &prefixIsDirectory),
              prefixIsDirectory.boolValue
        else {
            throw GitWorktreeInitializationError.malformedOutput("loaded-root prefix directory is unavailable")
        }

        var candidates: [String: GitWorkspacePrefixControlKind] = [:]
        func addCandidate(_ url: URL, kind: GitWorkspacePrefixControlKind) throws {
            let path = url.standardizedFileURL.path
            let rootPath = root.path
            guard path.hasPrefix(rootPath + "/") else {
                throw GitWorktreeInitializationError.malformedOutput("control path escapes repository root")
            }
            let relative = String(path.dropFirst(rootPath.count + 1))
            guard !relative.isEmpty,
                  relative.utf8.count <= limits.maximumPathUTF8Bytes,
                  relative.split(separator: "/", omittingEmptySubsequences: false).count <= limits.maximumPathDepth,
                  !relative.split(separator: "/", omittingEmptySubsequences: false)
                  .contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
            else {
                throw GitWorktreeInitializationError.pathLimitExceeded
            }
            candidates[relative] = kind
        }

        var ancestor = root
        let prefixComponents = prefix.value.isEmpty ? [] : prefix.value.split(separator: "/").map(String.init)
        for depth in 0 ... prefixComponents.count {
            for (name, kind) in controlKinds {
                let url = ancestor.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) {
                    try addCandidate(url, kind: kind)
                }
            }
            if depth < prefixComponents.count {
                ancestor.appendPathComponent(prefixComponents[depth], isDirectory: true)
            }
        }

        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: prefixRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw GitWorktreeInitializationError.malformedOutput("prefix control enumeration failed")
        }
        var inspectedCount = 0
        while let url = enumerator.nextObject() as? URL {
            inspectedCount += 1
            guard inspectedCount <= limits.maximumRecordCount else {
                throw GitWorktreeInitializationError.recordLimitExceeded
            }
            if url.lastPathComponent == ".git" {
                enumerator.skipDescendants()
                continue
            }
            guard let kind = controlKinds[url.lastPathComponent] else { continue }
            try addCandidate(url, kind: kind)
        }
        if let enumerationError { throw enumerationError }

        var result: [GitWorkspacePrefixControlIdentity] = []
        var totalBytes = 0
        for (relativePath, kind) in candidates.sorted(by: { $0.key < $1.key }) {
            let identity = try boundedAuthorityContentIdentity(
                at: root.appendingPathComponent(relativePath),
                maximumBytes: min(4 * 1024 * 1024, limits.maximumOutputBytes)
            )
            let addition = totalBytes.addingReportingOverflow(identity.byteCount)
            guard !addition.overflow, addition.partialValue <= limits.maximumOutputBytes else {
                throw GitWorktreeInitializationError.outputLimitExceeded
            }
            totalBytes = addition.partialValue
            result.append(GitWorkspacePrefixControlIdentity(
                repositoryRelativePath: relativePath,
                kind: kind,
                content: identity
            ))
        }
        return result
    }

    nonisolated static func canonicalControlIdentityDigest(
        _ identities: [GitWorkspacePrefixControlIdentity]
    ) -> String {
        var data = Data()
        for identity in identities.sorted(by: { $0.repositoryRelativePath < $1.repositoryRelativePath }) {
            appendLengthPrefixed(Data(identity.repositoryRelativePath.utf8), to: &data)
            appendLengthPrefixed(Data(identity.kind.rawValue.utf8), to: &data)
            appendLengthPrefixed(canonicalContentIdentityData(identity.content), to: &data)
        }
        return sha256Hex(data)
    }

    nonisolated static func canonicalOptionalContentIdentityData(
        _ identity: GitWorkspaceAuthorityContentIdentity?
    ) -> Data {
        guard let identity else { return Data("unset".utf8) }
        return canonicalContentIdentityData(identity)
    }

    nonisolated static func canonicalContentIdentityData(
        _ identity: GitWorkspaceAuthorityContentIdentity
    ) -> Data {
        var data = Data()
        appendLengthPrefixed(Data(identity.exists ? "present".utf8 : "missing".utf8), to: &data)
        appendLengthPrefixed(Data(identity.sha256.utf8), to: &data)
        appendUInt64(UInt64(clamping: identity.byteCount), to: &data)
        return data
    }

    nonisolated static func boundedRead(_ url: URL, maximumBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else {
            throw GitWorktreeInitializationError.outputLimitExceeded
        }
        return data
    }

    nonisolated static func appendLengthPrefixed(_ value: Data, to data: inout Data) {
        appendUInt64(UInt64(clamping: value.count), to: &data)
        data.append(value)
    }

    nonisolated static func appendUInt64(_ value: UInt64, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func gitAdmissionDeadline(
        after duration: Duration
    ) -> GitProcessAdmissionDeadline {
        let components = duration.components
        let seconds = UInt64(clamping: max(0, components.seconds))
        let attoseconds = UInt64(clamping: max(0, components.attoseconds))
        let secondsNanoseconds = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let nanoseconds = secondsNanoseconds.overflow
            ? UInt64.max
            : secondsNanoseconds.partialValue.addingReportingOverflow(attoseconds / 1_000_000_000).partialValue
        let now = DispatchTime.now().uptimeNanoseconds
        let deadline = now.addingReportingOverflow(nanoseconds)
        return GitProcessAdmissionDeadline(
            uptimeNanoseconds: deadline.overflow ? UInt64.max : deadline.partialValue
        )
    }

    nonisolated func appendLiteralPrefix(
        _ prefix: GitRepositoryRelativeRootPrefix,
        to args: inout [String]
    ) {
        guard !prefix.value.isEmpty else { return }
        args.append("--")
        args.append(prefix.value)
    }
}
