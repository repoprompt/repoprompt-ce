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

/// What the engine tells the store about one root's index execution, independent of coverage.
struct WorkspaceCodemapGraphIndexExecutionReport: Hashable {
    static let available = Self(state: .available)

    let state: WorkspaceCodemapGraphIndexExecutionState
    var failure: WorkspaceCodemapGraphIndexFailure?
}
