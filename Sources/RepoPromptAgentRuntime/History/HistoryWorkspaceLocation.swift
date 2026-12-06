import Foundation

/// Location evidence for a registered workspace. It grants no session administration authority.
package struct HistoryWorkspaceLocation: Equatable {
    package let runtimeID: UUID
    package let lifecycleGeneration: UInt64
    package let locationGeneration: UInt64
    package let workspaceID: UUID
    package let name: String
    package let directory: URL

    package init(
        runtimeID: UUID, lifecycleGeneration: UInt64 = 1, locationGeneration: UInt64 = 1,
        workspaceID: UUID, name: String, directory: URL
    ) {
        self.runtimeID = runtimeID
        self.lifecycleGeneration = lifecycleGeneration
        self.locationGeneration = locationGeneration
        self.workspaceID = workspaceID
        self.name = name
        self.directory = directory.standardizedFileURL
    }
}

package enum HistoryWorkspaceSelector: Equatable {
    case id(UUID)
    case exactName(String)
}

package enum HistoryWorkspaceSelection: Equatable {
    case matched(HistoryWorkspaceLocation)
    case ambiguous
    case unavailable
    case notReady
    case notRegistered
}

package struct HistoryWorkspaceLocationResolver {
    package let resolve: @Sendable (HistoryWorkspaceSelector) async -> HistoryWorkspaceSelection

    package init(resolve: @escaping @Sendable (HistoryWorkspaceSelector) async -> HistoryWorkspaceSelection) {
        self.resolve = resolve
    }
}
