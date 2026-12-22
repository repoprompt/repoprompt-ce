import Darwin
import Foundation

/// Why Code Map indexing could not make progress.
///
/// Raw values are wire codes: `get_code_structure` reports them and the index log records them.
package enum WorkspaceCodemapGraphIndexFailureCause: String, Codable, Hashable, CaseIterable {
    // Root setup
    case repositoryChanging = "repository_changing"
    case permissionDenied = "permission_denied"
    case gitUnavailable = "git_unavailable"
    case runtimeUnavailable = "runtime_unavailable"
    case registrationFailed = "registration_failed"
    case catalogReconciliationFailed = "catalog_reconciliation_failed"
    // Page indexing
    case catalogNotReady = "catalog_not_ready"
    case catalogUnavailable = "catalog_unavailable"
    case rootStateChanged = "root_state_changed"
    case languageUnavailable = "language_unavailable"
    case gitClassificationFailed = "git_classification_failed"
    case sourceAuthorityUnavailable = "source_authority_unavailable"
    case sourceUnavailable = "source_unavailable"
    case sourceChanged = "source_changed"
    case sourceReadFailed = "source_read_failed"
    case artifactBuildFailed = "artifact_build_failed"
    case hostBusy = "host_busy"
    case publicationUnavailable = "publication_unavailable"
    case accountingMismatch = "accounting_mismatch"

    /// Completes "Code Map indexing stopped after repeated retries: …".
    package var explanation: String {
        switch self {
        case .repositoryChanging: "the Git repository kept changing during setup"
        case .permissionDenied: "the root or its Git directory could not be read"
        case .gitUnavailable: "Git could not be run for this root"
        case .runtimeUnavailable: "Code Map storage or repository settings could not be read"
        case .registrationFailed: "the root could not be registered for indexing"
        case .catalogReconciliationFailed: "the root's file list could not be refreshed"
        case .catalogNotReady: "the root's file list was not ready"
        case .catalogUnavailable: "the root's file list was unavailable"
        case .rootStateChanged: "the root changed while it was being indexed"
        case .languageUnavailable: "a language parser was unavailable"
        case .gitClassificationFailed: "Git could not classify the root's files"
        case .sourceAuthorityUnavailable: "file state could not be verified against the repository"
        case .sourceUnavailable: "a source file could not be inspected"
        case .sourceChanged: "a source file kept changing while it was being indexed"
        case .sourceReadFailed: "a source file could not be read"
        case .artifactBuildFailed: "a code map could not be built for a file"
        case .hostBusy: "the indexer was at its resource limit"
        case .publicationUnavailable: "indexed results could not be published"
        case .accountingMismatch: "indexing progress became inconsistent"
        }
    }
}

package struct WorkspaceCodemapGraphIndexFailure: Hashable {
    package let cause: WorkspaceCodemapGraphIndexFailureCause
    /// The file being indexed when the failure was observed, when one file is known.
    package let standardizedRelativePath: String?

    init(_ cause: WorkspaceCodemapGraphIndexFailureCause, path: String? = nil) {
        self.cause = cause
        standardizedRelativePath = path
    }
}

extension WorkspaceCodemapGraphIndexFailureCause {
    init(_ reason: WorkspaceCodemapGraphIndexCatalogUnavailableReason) {
        self = switch reason {
        case .catalogNotReady: .catalogNotReady
        case .catalogUnavailable: .catalogUnavailable
        case .rootNotCurrent: .rootStateChanged
        }
    }

    init(_ reason: WorkspaceCodemapRootTransientUnavailableReason) {
        self = switch reason {
        case .gitProcessUnavailable: .gitUnavailable
        case .repositoryChanging: .repositoryChanging
        case .permissionFailure: .permissionDenied
        case .runtimeUnavailable: .runtimeUnavailable
        }
    }

    init(_ reason: WorkspaceCodemapArtifactDemandUnavailableReason) {
        self = switch reason {
        case let .rootTransient(reason): .init(reason)
        case .busy: .hostBusy
        case .runtimeFailure: .runtimeUnavailable
        case .staleCurrentness, .cancelled, .rootNotLoaded, .fileNotCataloged: .rootStateChanged
        case .rootTerminal, .demandUnavailable, .rejected, .routeConflict, .registrationFailed,
             .unsupportedFileType: .registrationFailed
        }
    }
}

/// A fault that belongs to one file, so it may cost that file its place in the graph but must never
/// stop the rest of the root.
package enum WorkspaceCodemapGraphIndexFileFault: String, Hashable, CaseIterable {
    case missing = "file_missing"
    case unreadable = "file_unreadable"

    package var explanation: String {
        switch self {
        case .missing: "missing from disk"
        case .unreadable: "unreadable"
        }
    }

    /// Independently attributes a failed read to the file itself, or returns nil.
    ///
    /// The failing operation cannot be trusted to say so: path classification reports `missing` for
    /// any failed open, including descriptor exhaustion or an unmounted root. Only errors that
    /// describe this path while its root is healthy count; everything else stays root-wide.
    static func observed(rootPath: String, relativePath: String) -> Self? {
        let rootDescriptor = open(rootPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard rootDescriptor >= 0 else { return nil }
        defer { close(rootDescriptor) }
        do {
            return try WorkspaceCodemapPathFingerprintClient.withParentDirectory(
                of: relativePath,
                under: rootDescriptor,
                diagnosingMissingFile: true
            ) { directory, leaf in
                leaf.withCString { name in
                    var value = stat()
                    guard fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
                        return fileFault(errno)
                    }
                    guard (value.st_mode & S_IFMT) == S_IFREG else { return nil }
                    let descriptor = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                    guard descriptor >= 0 else { return errno == EIO ? .unreadable : fileFault(errno) }
                    defer { close(descriptor) }
                    var opened = stat()
                    guard fstat(descriptor, &opened) == 0,
                          opened.st_dev == value.st_dev, opened.st_ino == value.st_ino,
                          (opened.st_mode & S_IFMT) == S_IFREG
                    else { return nil }
                    var byte: UInt8 = 0
                    return pread(descriptor, &byte, 1, 0) < 0 && errno == EIO ? .unreadable : nil
                }
            }
        } catch let error as POSIXError {
            return fileFault(error.code.rawValue)
        } catch {
            return nil
        }
    }

    private static func fileFault(_ code: Int32) -> Self? {
        switch code {
        case ENOENT: .missing
        case EACCES, EPERM: .unreadable
        default: nil
        }
    }
}

/// How many files a root's graph is missing because of one kind of file fault.
package struct WorkspaceCodemapGraphIndexExclusion: Hashable {
    package let fault: WorkspaceCodemapGraphIndexFileFault
    package let count: Int

    package init(fault: WorkspaceCodemapGraphIndexFileFault, count: Int) {
        self.fault = fault
        self.count = count
    }
}

package extension [WorkspaceCodemapGraphIndexExclusion] {
    var excludedFileCount: Int {
        reduce(0) { $0 + $1.count }
    }

    /// For example "3 files could not be indexed: 2 unreadable, 1 missing from disk".
    var summary: String {
        let total = excludedFileCount
        let reasons = map { "\($0.count) \($0.fault.explanation)" }.joined(separator: ", ")
        return "\(total) \(total == 1 ? "file" : "files") could not be indexed: \(reasons)"
    }
}

/// What the engine tells the store about one root's index execution, independent of coverage.
struct WorkspaceCodemapGraphIndexExecutionReport: Hashable {
    static let available = Self(state: .available)

    let state: WorkspaceCodemapGraphIndexExecutionState
    var failure: WorkspaceCodemapGraphIndexFailure?
    var exclusions: [WorkspaceCodemapGraphIndexExclusion] = []
    /// When a stopped root, or its excluded files, will next be tried automatically.
    var nextRetryUptimeNanoseconds: UInt64?
}
