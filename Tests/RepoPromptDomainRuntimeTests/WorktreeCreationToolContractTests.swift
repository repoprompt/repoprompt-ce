import Foundation
import MCP
@testable import RepoPromptDomainRuntime
import XCTest

final class WorktreeCreationToolContractTests: XCTestCase {
    func testCanonicalCreationToolsExposeManagedDefaultWithoutPromptHistory() throws {
        // This is the catalog consumed by both app bindings and direct tools/list,
        // not legacy provider prose or a conversation's system-prompt fragment.
        for (name, pathKey) in [("manage_worktree", "path"), ("agent_run", "worktree_path")] {
            let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: name))
            let firstLine = try XCTUnwrap(definition.description.components(separatedBy: "\n").first)
            XCTAssertTrue(firstLine.contains(".repoprompt-worktrees"), name)
            XCTAssertTrue(firstLine.contains("omit"), name)
            XCTAssertTrue(definition.description.contains("unless the user explicitly requests that location"), name)
            for location in ["`/tmp`", "`/private/tmp`", "`/var/tmp`", "`$TMPDIR`", "`/var/folders`", "symlink aliases"] {
                XCTAssertTrue(definition.description.contains(location), "\(name): missing \(location)")
            }

            let schema = try XCTUnwrap(definition.inputSchema.objectValue)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            let path = try XCTUnwrap(properties[pathKey]?.objectValue)
            let help = try XCTUnwrap(path["description"]?.stringValue, name)
            XCTAssertTrue(help.contains(".repoprompt-worktrees"), name)
            XCTAssertTrue(help.lowercased().contains("omit"), name)
            XCTAssertFalse(schema["required"]?.arrayValue?.contains(.string(pathKey)) ?? false, name)
            XCTAssertNil(path["default"], "The app computes the destination; do not advertise a literal relative path")
        }
    }

    func testCanonicalManageWorktreeTeachesPathlessCreationRatherThanGuessingLocation() throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "manage_worktree"))
        XCTAssertTrue(definition.description.contains(#"{"op":"create"}"#))
        XCTAssertTrue(definition.description.contains("Do not invent a path"))
        XCTAssertTrue(definition.description.contains("Direct headless"))
    }
}
