import AppKit
import Combine
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

enum WindowKind: String, Codable {
    case standard
    case contextBuilder

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case Self.standard.rawValue:
            self = .standard
        case Self.contextBuilder.rawValue, "discoverAgent":
            self = .contextBuilder
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unknown window kind: \(rawValue)"
                )
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum WindowTitleFormatter {
    /// Text-presentation eye marker used for the exact current overseer role.
    ///
    /// Variation Selector-15 is intentional: the native title must use the monochrome text glyph,
    /// not an emoji-presentation eye that can change titlebar metrics.
    static let overseerPrefix = "\u{1F441}\u{FE0E} "

    /// Default window title when no user workspace is active.
    /// Mirrors the app's display name so window and tab titles match the running distribution.
    static let defaultTitle: String = {
        let info = Bundle.main.infoDictionary
        let candidates = [info?["CFBundleDisplayName"] as? String, info?["CFBundleName"] as? String]
        let resolved = candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return resolved ?? "RepoPrompt CE"
    }()

    static func compose(
        workspaceTitle: String,
        agentSessionTitle: String?,
        duplicateWorkspaceTitle: String? = nil
    ) -> String {
        let trimmedSessionTitle = agentSessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedSessionTitle.isEmpty else { return workspaceTitle }

        let duplicateTitles = [workspaceTitle, duplicateWorkspaceTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !duplicateTitles.contains(where: { trimmedSessionTitle.caseInsensitiveCompare($0) == .orderedSame }) else {
            return workspaceTitle
        }

        return "\(workspaceTitle) — \(trimmedSessionTitle)"
    }

    static func applyingOverseerPrefix(to baseTitle: String, isOverseer: Bool) -> String {
        isOverseer ? overseerPrefix + baseTitle : baseTitle
    }
}

/// Sticky instance number qualified by the workspace it was allocated for.
struct WorkspaceInstanceAssignment: Equatable {
    let workspaceID: UUID
    let number: Int
}

/// One complete window-title resolution: workspace label, decorated tab and rendered title together.
struct CoherentWindowTitlePresentation: Equatable {
    let workspaceID: UUID?
    let tabID: UUID?
    let workspaceDisplayName: String
    let renderedTitle: String
    /// Colour of the workspace this title shows; nil for None, System, or no workspace. Resolved
    /// with the title so the accent line never describes a different workspace than the text.
    var workspaceColor: WorkspaceColor?

    static let appDefault = CoherentWindowTitlePresentation(
        workspaceID: nil,
        tabID: nil,
        workspaceDisplayName: WindowTitleFormatter.defaultTitle,
        renderedTitle: WindowTitleFormatter.defaultTitle
    )
}

/// The active workspace's title-relevant model facts. A window re-resolves its title only when these
/// change, so a same-ID edit (colour, rename) repaints while edits to any other workspace — about 40
/// windows each hold this subscription — emit nothing.
struct ActiveWorkspaceTitleFacts: Equatable {
    let name: String
    let color: WorkspaceColor?
    let acceptsWorkspaceColor: Bool

    static func publisher(
        workspaces: some Publisher<[WorkspaceModel], Never>,
        activeWorkspaceID: some Publisher<UUID?, Never>
    ) -> AnyPublisher<ActiveWorkspaceTitleFacts?, Never> {
        workspaces
            .combineLatest(activeWorkspaceID)
            .map { workspaces, activeWorkspaceID in
                activeWorkspaceID
                    .flatMap { id in workspaces.first { $0.id == id } }
                    .map { ActiveWorkspaceTitleFacts(name: $0.name, color: $0.workspaceColor, acceptsWorkspaceColor: $0.acceptsWorkspaceColor) }
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

enum PendingInteractionSurface {
    case contextualQuestion
    case agentQuestion
}

/// Represents a command from CLI or URL
struct AppCommand {
    let workspaceName: String?
    let fileList: [String]
    let promptText: String?
    let folderPath: String?

    /// NEW: prompt that should be saved to `PromptViewModel`
    let newPrompt: (title: String, content: String)?

    /// When true, attempt to focus an existing window for the given workspace/folder if already open.
    let focus: Bool?

    /// When true, do not persist this workspace to disk/index (only keep in memory).
    /// If set, you can treat this as "ephemeral" usage.
    let ephemeral: Bool?

    /// When false, skip saving changes to disk/index. If nil or true, persist by default.
    let persist: Bool?

    var isEmpty: Bool {
        workspaceName == nil
            && fileList.isEmpty
            && promptText == nil
            && folderPath == nil
            && newPrompt == nil // <- include new field
            && focus == nil
            && ephemeral == nil
            && persist == nil
    }
}

@MainActor
enum FolderRouteState: Equatable {
    case notRequested
    case unresolved(expectedRoot: WorkspaceRootSetKey)
    case authorityExactRoot(expectedRoot: WorkspaceRootSetKey)
    case pendingPersistentPublication(PendingPersistentWorkspacePublication)
    case ephemeralLiveWindowSupplement(workspaceID: UUID, expectedRoot: WorkspaceRootSetKey)

    var expectedRoot: WorkspaceRootSetKey? {
        switch self {
        case .notRequested:
            nil
        case let .unresolved(expectedRoot),
             let .authorityExactRoot(expectedRoot),
             let .ephemeralLiveWindowSupplement(_, expectedRoot):
            expectedRoot
        case let .pendingPersistentPublication(publication):
            publication.expectedRoot
        }
    }

    var routedPersistentResolution: PersistentFolderOpenProvenance? {
        switch self {
        case .authorityExactRoot, .pendingPersistentPublication:
            .reused
        case .notRequested, .unresolved, .ephemeralLiveWindowSupplement:
            nil
        }
    }

    var logLabel: String {
        switch self {
        case .notRequested:
            "notRequested"
        case .unresolved:
            "unresolved"
        case .authorityExactRoot:
            "authorityExactRoot"
        case .pendingPersistentPublication:
            "pendingPersistentPublication"
        case .ephemeralLiveWindowSupplement:
            "ephemeralLiveWindowSupplement"
        }
    }
}

enum AppCommandExecutionFailure: String, Equatable {
    case invalidFolder
    case workspaceUnavailable
    case workspaceSwitchBlocked
    case authorityFailure
    case routeChangedAfterRetry
    case windowClosed
    case payloadApplicationFailed
}

enum AppCommandPartialSuccessReason: Equatable {
    case cancelled
    case failed(AppCommandExecutionFailure)
}

enum AppCommandExecutionResult: Equatable {
    case completed(workspaceID: UUID?)
    case partialSuccess(workspaceID: UUID, reason: AppCommandPartialSuccessReason)
    case failed(AppCommandExecutionFailure)
    case cancelled
}

typealias AppCommandCompletion = @MainActor (AppCommandExecutionResult) -> Void
typealias AgentSessionHandoffInstructionsProvider = @MainActor () -> String

enum AgentChatHandoffCopyOutcome: Equatable {
    case copied
    case staleTarget
    case instructionsTooLong(count: Int, maximum: Int)
}
