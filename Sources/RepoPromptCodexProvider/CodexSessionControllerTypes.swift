import Foundation

package struct CodexCommandExecutionRunningUpdate {
    package let invocationID: UUID?
    package let processID: String?
    package let appendedOutput: String?
    package let sealsAssistantBoundary: Bool

    package init(
        invocationID: UUID?,
        processID: String?,
        appendedOutput: String?,
        sealsAssistantBoundary: Bool = false
    ) {
        self.invocationID = invocationID
        self.processID = processID
        self.appendedOutput = appendedOutput
        self.sealsAssistantBoundary = sealsAssistantBoundary
    }
}

package struct CodexItemScope: Hashable {
    package let turnID: String
    package let itemID: String

    package init(turnID: String, itemID: String) {
        self.turnID = turnID
        self.itemID = itemID
    }
}

/// Original MCP item.id from the pinned native stream, alongside the local display UUID.
package struct CodexMCPToolIdentity: Equatable {
    package let callID: String
    package let threadID: String?
    package let turnID: String?

    package init(callID: String, threadID: String?, turnID: String?) {
        self.callID = callID
        self.threadID = threadID
        self.turnID = turnID
    }
}
