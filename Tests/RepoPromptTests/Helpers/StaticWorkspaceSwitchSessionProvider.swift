@testable import RepoPromptApp

/// Static `WorkspaceSwitchSessionProvider` test double that reports fixed active-session items
/// and performs a no-op cancellation.
@MainActor
final class StaticWorkspaceSwitchSessionProvider: WorkspaceSwitchSessionProvider {
    private let items: [WorkspaceSwitchSessionItem]

    init(
        id: String,
        count: Int = 1,
        singularLabel: String = "active session",
        pluralLabel: String = "active sessions"
    ) {
        items = [WorkspaceSwitchSessionItem(
            id: id,
            count: count,
            singularLabel: singularLabel,
            pluralLabel: pluralLabel
        )]
    }

    func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
        items
    }

    func cancelSwitchSessions() async {}
}
