import Foundation
import MCP
@testable import RepoPromptDomainRuntime
import XCTest

/// The canonical catalog decode must be forceable off the main actor so app startup can
/// await it instead of blocking the main thread (REPOPROMPT-1GW).
final class MCPDomainCanonicalToolDefinitionsWarmUpTests: XCTestCase {
    func testWarmUpFromDetachedTaskPopulatesCatalog() async {
        let indexedCount = await Task.detached(priority: .userInitiated) {
            MCPDomainCanonicalToolDefinitions.warmUp()
        }.value

        XCTAssertEqual(indexedCount, MCPDomainToolCatalog.orderedToolNames.count)
        XCTAssertNotNil(MCPDomainCanonicalToolDefinitions.definition(named: MCPGlobalToolName.appSettings))
        XCTAssertEqual(
            MCPDomainCanonicalToolDefinitions.definitions.map(\.name),
            MCPDomainToolCatalog.orderedToolNames
        )
    }
}
