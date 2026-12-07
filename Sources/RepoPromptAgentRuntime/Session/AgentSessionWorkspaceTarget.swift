import Foundation

/// Minimal workspace storage identity required by headless session persistence and sidecar migration.
package protocol AgentSessionWorkspaceTarget {
    var id: UUID { get }
    var name: String { get }
    var isEphemeral: Bool { get }
    var customStoragePath: URL? { get }
}

package struct AgentSessionWorkspaceDescriptor: AgentSessionWorkspaceTarget, Equatable {
    package let id: UUID
    package let name: String
    package let isEphemeral: Bool
    package let customStoragePath: URL?

    package init(
        id: UUID,
        name: String,
        isEphemeral: Bool = false,
        customStoragePath: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.isEphemeral = isEphemeral
        self.customStoragePath = customStoragePath
    }

    package init(_ target: some AgentSessionWorkspaceTarget) {
        self.init(
            id: target.id,
            name: target.name,
            isEphemeral: target.isEphemeral,
            customStoragePath: target.customStoragePath
        )
    }
}
