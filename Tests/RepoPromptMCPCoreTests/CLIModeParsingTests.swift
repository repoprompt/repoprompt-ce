@testable import RepoPromptMCPCore
import XCTest

#if DEBUG
    final class CLIModeParsingTests: XCTestCase {
        func testSingleShotRetainsLastSharedSelectorValues() {
            let mode = parseCLIMode(arguments: [
                "rpce-cli",
                "--tab", "first-tab",
                "-t", "last-tab",
                "--context-id", "first-context",
                "--context-id", "last-context",
                "-c", "workspace_context"
            ])

            guard case let .interactive(options) = mode else {
                return XCTFail("Expected interactive mode for a single-shot tool call")
            }

            XCTAssertEqual(options.callTool, "workspace_context")
            XCTAssertEqual(options.tabID, "last-tab")
            XCTAssertEqual(options.contextID, "last-context")
        }

        func testPlainREPLRetainsBothSharedSelectors() {
            let mode = parseCLIMode(arguments: [
                "rpce-cli",
                "-i",
                "-t", "review-tab",
                "--context-id", "compose-context"
            ])

            guard case let .interactive(options) = mode else {
                return XCTFail("Expected interactive mode for the plain REPL")
            }

            XCTAssertNil(options.callTool)
            XCTAssertEqual(options.tabID, "review-tab")
            XCTAssertEqual(options.contextID, "compose-context")
        }

        func testStructureCommandForwardsRetryIndexingOnlyWhenGiven() throws {
            func arguments(_ command: String) throws -> [String: Any] {
                guard case let .aliasCall(toolName, args) = try MCPCommandParser.parseCommand(
                    command, ctx: CommandParseContext()
                ) else {
                    XCTFail("Expected a tool call for \(command)")
                    return [:]
                }
                XCTAssertEqual(toolName, "get_code_structure")
                return args.mapValues(\.value)
            }

            XCTAssertNil(try arguments("structure src/")["retry_indexing"])
            XCTAssertEqual(try arguments("structure src/ --retry-indexing")["retry_indexing"] as? Bool, true)
            XCTAssertEqual(try arguments("structure src/ --retry-indexing=false")["retry_indexing"] as? Bool, false)
            let leading = try arguments("structure --retry-indexing src/")
            XCTAssertEqual(leading["retry_indexing"] as? Bool, true)
            XCTAssertEqual(leading["paths"] as? [String], try arguments("structure src/")["paths"] as? [String])
            XCTAssertEqual(try arguments("structure --retry_indexing false src/")["retry_indexing"] as? Bool, false)
            XCTAssertThrowsError(try arguments("structure src/ --retry-indexing=maybe"))
        }

        func testExecModePrecedenceAndSelectorStateRemainUnchanged() {
            let mode = parseCLIMode(arguments: [
                "rpce-cli",
                "-c", "workspace_context",
                "-t", "review-tab",
                "--context-id", "compose-context",
                "-e", "tree"
            ])

            guard case let .exec(options) = mode else {
                return XCTFail("Expected exec mode to retain precedence over interactive flags")
            }

            XCTAssertEqual(options.commands, ["tree"])
            XCTAssertEqual(options.tabID, "review-tab")
            XCTAssertEqual(options.contextID, "compose-context")
        }
    }
#endif
