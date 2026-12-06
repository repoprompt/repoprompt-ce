import CryptoKit
import Foundation
@testable import RepoPromptFoundation
import XCTest

final class ChangelogResourceTests: XCTestCase {
    private static func bundledChangelogURL(
        filePath: StaticString = #filePath,
        line: UInt = #line
    ) throws -> URL {
        var current = URL(fileURLWithPath: "\(filePath)")
            .deletingLastPathComponent()
            .standardizedFileURL

        while true {
            let candidate = current.appendingPathComponent("AppResources/changelog.json")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path {
                XCTFail("Could not locate AppResources/changelog.json from \(filePath)", file: filePath, line: line)
                throw CocoaError(.fileNoSuchFile)
            }
            current = parent
        }
    }

    func testBundledChangelogPreservesMigratedHistoryAndBuildOrder() throws {
        let url = try Self.bundledChangelogURL()
        let catalog = try ChangelogResourceLoader.load(from: url)
        // New releases may prepend entries without changing the migrated history.
        let migratedEntries = catalog.entries.drop { $0.buildNumber > 326 }
        let migrated = try ChangelogCatalog(entries: Array(migratedEntries))

        // Exact pre-migration count: 66 recent + 75 archive + 73 early = 214 entries.
        XCTAssertEqual(migrated.entries.count, 214)

        // The newest migrated entry matches pre-change Changelog.current.
        let formatter = ISO8601DateFormatter()
        XCTAssertEqual(migrated.current.id, "2.1.24")
        XCTAssertEqual(migrated.current.buildNumber, 326)
        XCTAssertEqual(migrated.current.date, formatter.date(from: "2026-05-09T00:00:00Z"))
        XCTAssertEqual(migrated.currentVersionString, "2.1.24 (326)")
        XCTAssertEqual(migrated.currentVersionStringLabel, "2.1.24")

        // Last entry matches pre-change Changelog.earlyHistory.last.
        let last = try XCTUnwrap(catalog.entries.last)
        XCTAssertEqual(last.id, "1.3")
        XCTAssertEqual(last.buildNumber, 84)
        XCTAssertEqual(last.date, formatter.date(from: "2024-06-23T00:00:00Z"))

        // Entries remain strictly sorted by descending buildNumber.
        for index in 0 ..< (catalog.entries.count - 1) {
            let newer = catalog.entries[index]
            let older = catalog.entries[index + 1]
            XCTAssertGreaterThan(
                newer.buildNumber,
                older.buildNumber,
                "Expected strictly descending buildNumber at index \(index): \(newer.id) (\(newer.buildNumber)) vs \(older.id) (\(older.buildNumber))"
            )
        }

        // Exact text checks on current, landmark, interpolated, and escaped entries.
        let expectedCurrentChanges = """
        ## [2.1.24] - 2026-05-09

        ### Improvements
        - Codex /goal now works alongside selected app workflows, and typed goal objectives appear immediately as user bubbles in Agent Mode
        - Staged /goal drafts are now visible in the Agent Mode status row
        - ask_user prompts no longer expire while you're typing your answer
        - Faster file tree updates during heavy filesystem activity
        - Updated Z.ai GLM defaults to GLM-5.2 with 1M-context Claude Code routing support

        ### Fixes
        - MCP `read_file` now returns exact paths reusable by `apply_edits`, and rejects fuzzy basename or suffix matches
        - Fixed file tree churn when folders changed on disk
        - Fixed Oracle preview transcripts showing in the wrong chat
        - Fixed the prompt export copy button disappearing in long Agent Mode sessions
        - Fixed Codex goal tracking when using /goal control actions
        - Deep Plan now waits for you instead of silently defaulting when an involvement checkpoint times out

        ### Notes
        - The agent_run MCP/CLI surface no longer accepts the native_workflow parameter — Codex /goal and /computer-use remain available as in-app slash commands
        """
        XCTAssertEqual(migrated.current.changes, expectedCurrentChanges)

        let entry210 = try XCTUnwrap(catalog.entries.first { $0.id == "2.1.0" })
        XCTAssertEqual(entry210.buildNumber, 302)
        XCTAssertEqual(entry210.date, formatter.date(from: "2026-04-02T00:00:00Z"))
        XCTAssertTrue(entry210.changes.contains("## [2.1.0] - 2026-04-02"))
        XCTAssertTrue(entry210.changes.contains("Fixed detached transcript jump-to-top restore"))

        let entry201 = try XCTUnwrap(catalog.entries.first { $0.id == "2.0.1" })
        XCTAssertEqual(entry201.buildNumber, 271)
        XCTAssertTrue(entry201.changes.contains("### New: Repo Prompt Agent"))
        XCTAssertTrue(entry201.changes.contains("### New: Agent Onboarding"))

        let entry1550 = try XCTUnwrap(catalog.entries.first { $0.id == "1.5.50" })
        XCTAssertEqual(entry1550.buildNumber, 232)
        XCTAssertTrue(entry1550.changes.contains("Plan preset locking ensures consistent settings"))
        XCTAssertTrue(entry1550.changes.hasSuffix("- Fixed file deletion detection"))

        let entry1611 = try XCTUnwrap(catalog.entries.first { $0.id == "1.6.11" })
        XCTAssertTrue(entry1611.changes.contains("(like \\n)"))

        let entry1312 = try XCTUnwrap(catalog.entries.first { $0.id == "1.3.12" })
        XCTAssertTrue(entry1312.changes.contains("\t- Ability to create, delete, move, and edit files."))

        let expectedEarliestChanges = """
        ## [1.3] - Major Release

        ### MCP Server
        - Repo Prompt now includes an MCP server that allows external tools to interact with Repo Prompt.
        - Utilize search, codemaps, and planning models for enhanced interaction and improved results with Claude Code or Cursor (Tutorials coming soon).
        - Control the UI: update file selection and instructions.

        ### General Improvements
        - Enhanced prompts for Delegated Edits / Architect XML.
        - Improved layout of Apply XML for better compatibility with small screens.

        ### Fixes
        - Resolved issues causing frequent file edit failures.
        - Fixed Context Builder filter application issues.
        """
        XCTAssertEqual(last.changes, expectedEarliestChanges)

        // Formatting parity and byte-for-byte fullChangelog equivalence against pre-migration d9e972ff compiled Swift data.
        XCTAssertEqual(migrated.formattedChangelog(for: migrated.current), "\n\(expectedCurrentChanges)")
        XCTAssertTrue(migrated.formattedChangelog(for: entry210).hasPrefix("---\n## Version 2.1.0\n"))
        XCTAssertEqual(migrated.fullChangelog.utf8.count, 112_421)
        let fullDigest = SHA256.hash(data: Data(migrated.fullChangelog.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        XCTAssertEqual(fullDigest, "34ede84761831f76cc02368301cd51f3a657eb643a403aa11ba7b7a4263abfee")
    }

    func testDecodeRejectsMalformedInputsLoudly() {
        let invalidJSON = Data("{ not valid json".utf8)
        XCTAssertThrowsError(try ChangelogResourceLoader.decode(from: invalidJSON)) { error in
            guard case .invalidJSON = error as? ChangelogResourceError else {
                return XCTFail("Expected invalidJSON, got \(error)")
            }
        }

        let missingField = Data(#"{"schemaVersion":1,"entries":[{"id":"1.0","buildNumber":1}]}"#.utf8)
        XCTAssertThrowsError(try ChangelogResourceLoader.decode(from: missingField)) { error in
            guard case .invalidJSON = error as? ChangelogResourceError else {
                return XCTFail("Expected invalidJSON, got \(error)")
            }
        }

        let unsupportedSchema = Data(
            #"{"schemaVersion":2,"entries":[{"id":"1.0","buildNumber":1,"date":"2026-01-01T00:00:00Z","changes":"hi"}]}"#.utf8
        )
        XCTAssertThrowsError(try ChangelogResourceLoader.decode(from: unsupportedSchema)) { error in
            XCTAssertEqual(error as? ChangelogResourceError, .unsupportedSchemaVersion(2))
        }

        let emptyEntries = Data(#"{"schemaVersion":1,"entries":[]}"#.utf8)
        XCTAssertThrowsError(try ChangelogResourceLoader.decode(from: emptyEntries)) { error in
            XCTAssertEqual(error as? ChangelogResourceError, .emptyEntries)
        }

        let emptyID = Data(
            #"{"schemaVersion":1,"entries":[{"id":"  ","buildNumber":1,"date":"2026-01-01T00:00:00Z","changes":"hi"}]}"#.utf8
        )
        XCTAssertThrowsError(try ChangelogResourceLoader.decode(from: emptyID)) { error in
            XCTAssertEqual(error as? ChangelogResourceError, .emptyVersionID(index: 0))
        }

        let zeroBuild = Data(
            #"{"schemaVersion":1,"entries":[{"id":"1.0","buildNumber":0,"date":"2026-01-01T00:00:00Z","changes":"hi"}]}"#.utf8
        )
        XCTAssertThrowsError(try ChangelogResourceLoader.decode(from: zeroBuild)) { error in
            XCTAssertEqual(error as? ChangelogResourceError, .nonPositiveBuildNumber(index: 0, buildNumber: 0))
        }

        for invalidDate in ["2026-99-99", "2026-02-30T00:00:00Z", "2026-01-01T00:00:00Zjunk", "2026-01-01T00:00:00+00:00"] {
            let badDate = Data(
                #"{"schemaVersion":1,"entries":[{"id":"1.0","buildNumber":1,"date":"\#(invalidDate)","changes":"hi"}]}"#.utf8
            )
            XCTAssertThrowsError(try ChangelogResourceLoader.decode(from: badDate)) { error in
                XCTAssertEqual(error as? ChangelogResourceError, .invalidISO8601Date(index: 0, value: invalidDate))
            }
        }
    }

    func testLoadRejectsMissingFileLoudly() {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-changelog-\(UUID().uuidString).json")
        XCTAssertThrowsError(try ChangelogResourceLoader.load(from: missingURL)) { error in
            guard case let .unreadableFile(path, _) = error as? ChangelogResourceError else {
                return XCTFail("Expected unreadableFile, got \(error)")
            }
            XCTAssertEqual(path, missingURL.path)
        }
    }

    func testFallbackCatalogProvidesSafeDefaults() {
        let fallback = ChangelogCatalog.fallback(id: " ", buildNumber: -5)
        XCTAssertEqual(fallback.current.id, "0.0.0")
        XCTAssertEqual(fallback.current.buildNumber, 0)
        XCTAssertEqual(fallback.currentVersionString, "0.0.0 (0)")

        let singleBuild = ChangelogCatalog.fallback(id: "1.0", buildNumber: 1)
        XCTAssertEqual(singleBuild.currentVersionString, "1.0")
        XCTAssertEqual(singleBuild.currentVersionStringLabel, "1.0")
    }
}
