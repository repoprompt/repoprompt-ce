import Foundation
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptInstrumentation
import RepoPromptProcess
import RepoPromptSecureStorage
import XCTest

final class CodexRuntimeAuthorityTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexRuntimeAuthorityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
    }

    func testBundledRuntimeResolvesRequestedArchitectureAndOwnedState() throws {
        let resources = temporaryDirectory.appendingPathComponent("Resources", isDirectory: true)
        let support = temporaryDirectory.appendingPathComponent("Support", isDirectory: true)
        let armExecutable = try makePackage(in: resources, target: "aarch64-apple-darwin")
        _ = try makePackage(in: resources, target: "x86_64-apple-darwin")

        let runtime = try CodexRuntimeAuthority.resolve(
            environment: ["PATH": "/tmp/untrusted-path"],
            resourcesURL: resources,
            architectureTarget: "aarch64-apple-darwin",
            applicationSupportURL: support
        ).get()

        XCTAssertEqual(runtime.executableURL, armExecutable)
        XCTAssertEqual(runtime.version, CodexRuntimeAuthority.bundledVersion)
        XCTAssertEqual(runtime.source, .bundled(target: "aarch64-apple-darwin"))
        XCTAssertTrue(runtime.statePaths.codexHome.path.hasPrefix(support.path))
        XCTAssertTrue(runtime.statePaths.sqliteHome.path.hasPrefix(support.path))
        XCTAssertNotEqual(runtime.statePaths.codexHome.path, ("~/.codex" as NSString).expandingTildeInPath)
        XCTAssertEqual(runtime.statePaths.environment["CODEX_HOME"], runtime.statePaths.codexHome.path)
        XCTAssertEqual(runtime.statePaths.environment["CODEX_SQLITE_HOME"], runtime.statePaths.sqliteHome.path)
        try runtime.prepareState(
            ordinaryCodexHomeURL: temporaryDirectory.appendingPathComponent("empty-ordinary-home")
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: runtime.statePaths.codexHome.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: runtime.statePaths.sqliteHome.path))
        XCTAssertTrue(runtime.redactedDiagnosticSummary.contains("provenance=bundled:aarch64-apple-darwin"))
        XCTAssertTrue(
            runtime.redactedDiagnosticSummary.contains("version=\(CodexRuntimeAuthority.bundledVersion)")
        )
        XCTAssertFalse(runtime.redactedDiagnosticSummary.contains(temporaryDirectory.path))
    }

    func testOnlyBundledAppServerOptsIntoRolloutCompression() throws {
        let host = CodexAppServerAppLaunchHost(
            computerUseRuntimeUnavailableMessage: { _ in nil },
            processEnvironmentBuilder: { _ in fatalError("Unexpected environment lookup") },
            runtimeStatePreparer: { _ in XCTFail("Unexpected state preparation") },
            launchSnapshot: .init(selection: .bundled)
        )
        let setting = "features.local_thread_store_compression=true"
        let configURL = temporaryDirectory.appendingPathComponent("config.toml")
        for source in [CodexRuntimeAuthority.Source.bundled(target: "aarch64-apple-darwin"), .externalOverride] {
            let runtime = CodexRuntimeAuthority.Runtime(
                executableURL: temporaryDirectory.appendingPathComponent("codex"),
                version: CodexRuntimeAuthority.bundledVersion,
                source: source,
                statePaths: .init(codexHome: temporaryDirectory, sqliteHome: temporaryDirectory)
            )
            let arguments = try host.baseProcessArguments(
                runtime: runtime,
                provisionsRepoPromptMCP: false,
                featurePolicy: .defaultDisabled,
                reasoningSummary: nil
            )
            if case .bundled = source {
                XCTAssertEqual(Array(arguments.suffix(2)), ["-c", setting])
            } else {
                XCTAssertFalse(arguments.contains(setting))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path))
        }
    }

    func testVoiceAndSessionOverridesDisableModelSelectedSubagents() throws {
        let host = CodexAppServerAppLaunchHost(
            computerUseRuntimeUnavailableMessage: { _ in nil },
            processEnvironmentBuilder: { _ in fatalError("Unexpected environment lookup") },
            runtimeStatePreparer: { _ in XCTFail("Unexpected state preparation") },
            launchSnapshot: .init(selection: .bundled),
            workspaceVoiceOnly: true
        )
        let runtime = CodexRuntimeAuthority.Runtime(
            executableURL: temporaryDirectory.appendingPathComponent("codex"),
            version: CodexRuntimeAuthority.bundledVersion,
            source: .bundled(target: "aarch64-apple-darwin"),
            statePaths: .init(codexHome: temporaryDirectory, sqliteHome: temporaryDirectory)
        )
        let voice = try host.baseProcessArguments(
            runtime: runtime, provisionsRepoPromptMCP: false, featurePolicy: .defaultDisabled, reasoningSummary: nil
        )
        let policy = CodexOverrides.ToolPolicy(toolOutputTokenLimit: 1000, multiAgentEnabled: false)
        let session = CodexOverrides.appServerConfigMap(toolPolicy: policy)
        for key in ["agents.enabled", "features.multi_agent_v2"] {
            XCTAssertTrue(voice.contains("\(key)=false"))
            XCTAssertEqual(session[key] as? Bool, false)
        }
        XCTAssertTrue(voice.contains("features.shell_tool=false"))
        XCTAssertTrue(voice.contains("realtime.type=\"conversational\""))
    }

    func testPersistedCommandRecoveryReadsCompressedRolloutUsingEitherPath() throws {
        let plain = temporaryDirectory.appendingPathComponent("rollout-fixture.jsonl")
        let compressed = plain.appendingPathExtension("zst")
        // zstd -3 (stdin) of one response_item function_call to wait_agent with call_id fixture-call.
        let frame = try XCTUnwrap(Data(base64Encoded: """
        KLUv/QRYtQIAAkYTF5A3bbiN1Ws5keSdt5tI3b1IC83GcgoQgCRx5k3gimMJOLh80DJvXLx6gtviBy4f
        cXVx5o0pwjV6DOVzlMiTi4lbtDMUJeMKly8h60IBACqFegJim7/c
        """, options: .ignoreUnknownCharacters))
        try frame.write(to: compressed)

        for path in [plain.path, compressed.path] {
            let signals = CodexNativeSessionController.loadPersistedCommandSignals(fromRolloutPath: path)
            XCTAssertEqual(signals.outstandingBlockingNativeToolNameByCallID, ["fixture-call": "wait_agent"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.path), "Reading must not materialize JSONL")

        try Data(frame.dropLast()).write(to: compressed)
        XCTAssertNil(CodexRolloutText.read(atPath: plain.path), "A truncated frame must not return partial text")

        let newText = #"{"type":"session_meta"}"# + "\n"
        try Data(newText.utf8).write(to: plain)
        XCTAssertEqual(CodexRolloutText.read(atPath: compressed.path), newText)
    }

    func testRuntimePrepareStateProjectsGlobalInstructionsIntoManagedCodexHome() throws {
        let resources = temporaryDirectory.appendingPathComponent("Resources", isDirectory: true)
        let support = temporaryDirectory.appendingPathComponent("Support", isDirectory: true)
        let ordinaryHome = temporaryDirectory.appendingPathComponent("ordinary", isDirectory: true)
        try FileManager.default.createDirectory(at: ordinaryHome, withIntermediateDirectories: true)
        try Data().write(to: ordinaryHome.appendingPathComponent("AGENTS.override.md"))
        try Data("global".utf8).write(to: ordinaryHome.appendingPathComponent("AGENTS.md"))
        _ = try makePackage(in: resources, target: "aarch64-apple-darwin")

        let runtime = try CodexRuntimeAuthority.resolve(
            resourcesURL: resources,
            architectureTarget: "aarch64-apple-darwin",
            applicationSupportURL: support
        ).get()

        try runtime.prepareState(ordinaryCodexHomeURL: ordinaryHome)

        XCTAssertEqual(
            try Data(contentsOf: runtime.statePaths.codexHome.appendingPathComponent("AGENTS.override.md")),
            Data()
        )
        XCTAssertEqual(
            try Data(contentsOf: runtime.statePaths.codexHome.appendingPathComponent("AGENTS.md")),
            Data("global".utf8)
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: runtime.statePaths.codexHome.appendingPathComponent(".repoprompt-agents-projection.json").path
            )
        )
    }

    func testBundledRuntimeResolvesIntelPackageIndependently() throws {
        let resources = temporaryDirectory.appendingPathComponent("Resources", isDirectory: true)
        _ = try makePackage(in: resources, target: "aarch64-apple-darwin")
        let intelExecutable = try makePackage(in: resources, target: "x86_64-apple-darwin")

        let runtime = try CodexRuntimeAuthority.resolve(
            resourcesURL: resources,
            architectureTarget: "x86_64-apple-darwin",
            applicationSupportURL: temporaryDirectory
        ).get()

        XCTAssertEqual(runtime.executableURL, intelExecutable)
        XCTAssertEqual(runtime.source, .bundled(target: "x86_64-apple-darwin"))
    }

    func testMissingOrCorruptBundledRuntimeFailsClosedWithoutPATHFallback() throws {
        let resources = temporaryDirectory.appendingPathComponent("Resources", isDirectory: true)
        XCTAssertEqual(
            failure(
                from: CodexRuntimeAuthority.resolve(
                    environment: ["PATH": "/usr/local/bin:/opt/homebrew/bin"],
                    resourcesURL: resources,
                    architectureTarget: "aarch64-apple-darwin",
                    applicationSupportURL: temporaryDirectory
                )
            ),
            .bundledPackageMissing(target: "aarch64-apple-darwin")
        )

        let executable = try makePackage(in: resources, target: "aarch64-apple-darwin")
        let packageRoot = executable.deletingLastPathComponent().deletingLastPathComponent()
        try Data("{not-json".utf8).write(to: packageRoot.appendingPathComponent("codex-package.json"))
        XCTAssertEqual(
            failure(
                from: CodexRuntimeAuthority.resolve(
                    resourcesURL: resources,
                    architectureTarget: "aarch64-apple-darwin",
                    applicationSupportURL: temporaryDirectory
                )
            ),
            .bundledMetadataUnreadable(target: "aarch64-apple-darwin")
        )
    }

    func testBundledRuntimeRequiresExecutableExecServer() throws {
        let resources = temporaryDirectory.appendingPathComponent("Resources", isDirectory: true)
        let target = "aarch64-apple-darwin"
        let executable = try makePackage(in: resources, target: target)
        try FileManager.default.removeItem(at: executable.deletingLastPathComponent().appendingPathComponent("codex-exec-server"))

        let result = CodexRuntimeAuthority.resolve(
            resourcesURL: resources,
            architectureTarget: target,
            applicationSupportURL: temporaryDirectory
        )

        XCTAssertEqual(failure(from: result), .bundledLayoutIncomplete(target: target, missingComponent: "bin/codex-exec-server"))
    }

    func testVersionParserRejectsMalformedTokensAndInvalidNumericPrereleaseIdentifiers() {
        XCTAssertNil(CodexRuntimeAuthority.Version.parse("codex-cli 0.156.0.1"))
        XCTAssertNil(CodexRuntimeAuthority.Version.parse("codex-cli 0.156.0-rc.01"))
        XCTAssertEqual(
            CodexRuntimeAuthority.Version.parse("codex-cli 0.156.0-rc.1"),
            .init(major: 0, minor: 156, patch: 0, prerelease: "rc.1")
        )
    }

    func testExplicitExternalOverrideIsAbsoluteVersionGatedAndObservable() throws {
        let override = temporaryDirectory.appendingPathComponent("external/codex")
        try makeExecutable(at: override)

        for supportedVersion in ["0.155.0", "0.156.0", "0.170.0"] {
            let accepted = try CodexRuntimeAuthority.resolve(
                resourcesURL: nil,
                applicationSupportURL: temporaryDirectory,
                explicitExecutableOverride: override.path,
                externalVersionReader: { _ in "codex-cli \(supportedVersion)" }
            ).get()
            XCTAssertEqual(accepted.source, .externalOverride)
            XCTAssertEqual(accepted.version, CodexRuntimeAuthority.Version.parse(supportedVersion))
            XCTAssertTrue(accepted.redactedDiagnosticSummary.contains("provenance=external-override:codex"))
            XCTAssertFalse(accepted.redactedDiagnosticSummary.contains(temporaryDirectory.path))
        }

        let old = CodexRuntimeAuthority.resolve(
            resourcesURL: nil,
            applicationSupportURL: temporaryDirectory,
            explicitExecutableOverride: override.path,
            externalVersionReader: { _ in "codex-cli 0.154.9" }
        )
        XCTAssertEqual(
            failure(from: old),
            .externalOverrideTooOld(
                actual: .init(major: 0, minor: 154, patch: 9),
                minimum: .init(major: 0, minor: 155, patch: 0)
            )
        )
        XCTAssertTrue(
            failure(from: old)?.localizedDescription.contains("update the configured executable") == true
        )

        let prerelease = CodexRuntimeAuthority.resolve(
            resourcesURL: nil,
            applicationSupportURL: temporaryDirectory,
            explicitExecutableOverride: override.path,
            externalVersionReader: { _ in "codex-cli 0.155.0-rc.1" }
        )
        XCTAssertEqual(
            failure(from: prerelease),
            .externalOverrideTooOld(
                actual: .init(major: 0, minor: 155, patch: 0, prerelease: "rc.1"),
                minimum: .init(major: 0, minor: 155, patch: 0)
            )
        )

        XCTAssertEqual(
            failure(
                from: CodexRuntimeAuthority.resolve(
                    resourcesURL: nil,
                    applicationSupportURL: temporaryDirectory,
                    explicitExecutableOverride: "codex",
                    externalVersionReader: { _ in "codex-cli 0.156.0" }
                )
            ),
            .externalOverrideMustBeAbsolute
        )

        let missing = temporaryDirectory.appendingPathComponent("external/missing-codex")
        let missingResult = CodexRuntimeAuthority.resolve(
            resourcesURL: nil,
            applicationSupportURL: temporaryDirectory,
            explicitExecutableOverride: missing.path,
            externalVersionReader: { _ in "codex-cli 0.156.0" }
        )
        XCTAssertEqual(failure(from: missingResult), .externalOverrideMissing(missing.path))
        XCTAssertTrue(
            failure(from: missingResult)?.localizedDescription.contains("Choose another in Settings") == true
        )
    }

    func testInjectedLaunchSnapshotsPreserveBundledLocalBundledChoices() throws {
        let resources = temporaryDirectory.appendingPathComponent("Resources", isDirectory: true)
        let environment = temporaryDirectory.appendingPathComponent("environment/codex")
        let selected = temporaryDirectory.appendingPathComponent("selected/codex")
        try makeExecutable(at: environment, content: "#!/bin/sh\necho 'codex 0.153.3'\n")
        try makeExecutable(at: selected, content: "#!/bin/sh\necho 'codex 0.157.0'\n")
        let bundledExecutable = try makePackage(in: resources, target: "aarch64-apple-darwin")
        let suiteName = "CodexRuntimeLaunchSnapshotTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        CodexRuntimePreferences.setSelection(.bundled, defaults: defaults)
        let bundledSnapshot = CodexRuntimeAuthority.makeLaunchSnapshot(defaults: defaults)
        CodexRuntimePreferences.setSelection(.external(path: selected.path), defaults: defaults)
        let localSnapshot = CodexRuntimeAuthority.makeLaunchSnapshot(defaults: defaults)
        CodexRuntimePreferences.setSelection(.bundled, defaults: defaults)
        let bundledAgainSnapshot = CodexRuntimeAuthority.makeLaunchSnapshot(defaults: defaults)

        let environmentValues = [
            "PATH": temporaryDirectory.path,
            CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey: environment.path
        ]
        let resolve: (CodexRuntimeAuthority.LaunchSnapshot) throws -> CodexRuntimeAuthority.Runtime = { snapshot in
            try CodexRuntimeAuthority.resolveConfigured(
                environment: environmentValues,
                resourcesURL: resources,
                architectureTarget: "aarch64-apple-darwin",
                applicationSupportURL: self.temporaryDirectory,
                defaults: defaults,
                launchSnapshot: snapshot,
                externalVersionReader: { url in
                    url == selected ? "codex 0.157.0" : nil
                }
            ).get()
        }

        XCTAssertEqual(try resolve(bundledSnapshot).executableURL, bundledExecutable)
        XCTAssertEqual(try resolve(localSnapshot).executableURL, selected)
        XCTAssertEqual(try resolve(bundledAgainSnapshot).executableURL, bundledExecutable)
    }

    func testDefaultsMigrationFeedsIsolatedLaunchSnapshotForBundledAndExternalSelections() throws {
        let externalPath = temporaryDirectory.appendingPathComponent("legacy/codex").path
        let external: [String: Any] = [
            "codexRuntimeSelectionMode": "external",
            "codexRuntimeExecutablePath": externalPath
        ]
        let bundled = ["codexRuntimeSelectionMode": "bundled"]
        let cases: [(expected: CodexRuntimePreferences.Selection, legacyDomain: [String: Any], successorDomain: [String: Any])] = [
            (.bundled, bundled, [:]),
            (.external(path: externalPath), external, [:]),
            (.external(path: externalPath), bundled, external)
        ]

        for testCase in cases {
            let successorDomainName = "CodexRuntimeMigrationSnapshotTests-\(UUID().uuidString)"
            let legacyDomainName = "\(successorDomainName).legacy"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: successorDomainName))
            defer {
                defaults.removePersistentDomain(forName: successorDomainName)
                defaults.removePersistentDomain(forName: legacyDomainName)
            }
            defaults.removePersistentDomain(forName: successorDomainName)
            defaults.removePersistentDomain(forName: legacyDomainName)
            defaults.setPersistentDomain(testCase.legacyDomain, forName: legacyDomainName)
            defaults.setPersistentDomain(testCase.successorDomain, forName: successorDomainName)

            let report = BundleIdentityDefaultsMigration.migrateIfNeeded(
                bundleIdentifier: RuntimeCodeSigningPolicy.successorDeveloperIDBundleIdentifier,
                legacyDomainName: legacyDomainName,
                successorDomainName: successorDomainName
            )
            XCTAssertEqual(report.outcome, .migrated)

            let snapshot = CodexRuntimeAuthority.makeLaunchSnapshot(defaults: defaults)
            XCTAssertEqual(snapshot.selection, testCase.expected)
        }
    }

    func testNewlyPreparedClientsKeepLaunchAuthorityAfterPendingPreferenceWrite() async throws {
        let environment = temporaryDirectory.appendingPathComponent("environment/codex")
        let pending = temporaryDirectory.appendingPathComponent("pending/codex")
        try makeExecutable(at: environment, content: "#!/bin/sh\necho 'codex 0.156.0'\n")
        try makeExecutable(at: pending, content: "#!/bin/sh\necho 'codex 0.157.0'\n")
        let suiteName = "CodexRuntimeClientSnapshotTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        CodexRuntimePreferences.setSelection(.external(path: environment.path), defaults: defaults)
        let launchSnapshot = CodexRuntimeAuthority.makeLaunchSnapshot(defaults: defaults)
        CodexRuntimePreferences.setSelection(.external(path: pending.path), defaults: defaults)

        let environmentValues = [
            "HOME": temporaryDirectory.path,
            CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey: environment.path
        ]
        func makeClient() -> CodexAppServerClient {
            CodexAppServerClient(
                processEnvironmentBuilder: { _ in
                    ProcessEnvironmentResult(
                        environment: environmentValues,
                        launchContext: .detect(from: environmentValues),
                        shellEnvironmentSource: .capturedLoginShell
                    )
                },
                runtimeStatePreparer: { _ in },
                launchSnapshot: launchSnapshot,
                provisionsRepoPromptMCPOnStart: false
            )
        }

        XCTAssertEqual(SentryTelemetryValue.formatShellEnvironmentSource(.capturedLoginShell), "captured_login_shell")
        XCTAssertEqual(SentryTelemetryValue.formatShellEnvironmentSource(.enrichedFallback), "enriched_fallback")
        XCTAssertEqual(SentryTelemetryValue.formatShellEnvironmentSource(.inheritedRichEnvironment), "inherited_rich_environment")
        XCTAssertEqual(SentryTelemetryValue.formatShellEnvironmentSource(.previousCapturedFallback), "previous_captured_fallback")

        let first = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { try await makeClient().prepareRuntimeForLaunch() }
        let newlyPrepared = try await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { try await makeClient().prepareRuntimeForLaunch() }
        XCTAssertEqual(first, newlyPrepared)
        XCTAssertEqual(first.executableURL, environment)
        XCTAssertEqual(first.version, .init(major: 0, minor: 156, patch: 0))
        XCTAssertNotEqual(first.executableURL, pending)

        let preview = try CodexRuntimeAuthority.resolveConfigured(
            environment: environmentValues,
            resourcesURL: nil,
            applicationSupportURL: temporaryDirectory,
            defaults: defaults,
            selection: CodexRuntimePreferences.selection(defaults: defaults),
            externalVersionReader: { _ in "codex 0.157.0" }
        ).get()
        XCTAssertEqual(preview.executableURL, pending)
    }

    func testEnvironmentOverrideDoesNotReplaceBundledRuntime() throws {
        let resources = temporaryDirectory.appendingPathComponent("Resources", isDirectory: true)
        let bundledExecutable = try makePackage(in: resources, target: "aarch64-apple-darwin")
        let override = temporaryDirectory.appendingPathComponent("external/codex")
        try makeExecutable(at: override)

        let runtime = try CodexRuntimeAuthority.resolve(
            environment: [CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey: override.path],
            resourcesURL: resources,
            architectureTarget: "aarch64-apple-darwin",
            applicationSupportURL: temporaryDirectory,
            externalVersionReader: { _ in "codex 0.157.0" }
        ).get()

        XCTAssertEqual(runtime.executableURL, bundledExecutable)
        XCTAssertEqual(runtime.source, .bundled(target: "aarch64-apple-darwin"))
    }

    func testConfiguredRuntimePrefersAndClearsPersistedExecutable() throws {
        let suiteName = "CodexRuntimePreferencesTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let selected = temporaryDirectory.appendingPathComponent("selected/codex")
        let environment = temporaryDirectory.appendingPathComponent("environment/codex")
        try makeExecutable(at: selected)
        try makeExecutable(at: environment)

        CodexRuntimePreferences.setSelection(.external(path: "   "), defaults: defaults)
        XCTAssertEqual(CodexRuntimePreferences.selection(defaults: defaults), .invalidExternalPreference)
        XCTAssertEqual(
            failure(
                from: CodexRuntimeAuthority.resolveConfigured(
                    resourcesURL: nil,
                    applicationSupportURL: temporaryDirectory,
                    selection: CodexRuntimePreferences.selection(defaults: defaults)
                )
            ),
            .externalPreferenceMalformed
        )
        CodexRuntimePreferences.setSelection(.external(path: "  \(selected.path)  "), defaults: defaults)

        let configured = try CodexRuntimeAuthority.resolveConfigured(
            environment: [CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey: environment.path],
            resourcesURL: nil,
            applicationSupportURL: temporaryDirectory,
            selection: CodexRuntimePreferences.selection(defaults: defaults),
            externalVersionReader: { _ in "codex 0.156.0" }
        ).get()
        XCTAssertEqual(configured.executableURL, selected)

        CodexRuntimePreferences.setSelection(.bundled, defaults: defaults)
        let resources = temporaryDirectory.appendingPathComponent("Resources", isDirectory: true)
        let bundledExecutable = try makePackage(in: resources, target: "aarch64-apple-darwin")
        let bundled = try CodexRuntimeAuthority.resolveConfigured(
            environment: [CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey: environment.path],
            resourcesURL: resources,
            architectureTarget: "aarch64-apple-darwin",
            applicationSupportURL: temporaryDirectory,
            selection: CodexRuntimePreferences.selection(defaults: defaults),
            externalVersionReader: { _ in "codex 0.157.0" }
        ).get()
        XCTAssertEqual(bundled.executableURL, bundledExecutable)

        CodexRuntimePreferences.setSelection(.inherited, defaults: defaults)
        let fallback = try CodexRuntimeAuthority.resolveConfigured(
            environment: [CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey: environment.path],
            resourcesURL: resources,
            architectureTarget: "aarch64-apple-darwin",
            applicationSupportURL: temporaryDirectory,
            selection: CodexRuntimePreferences.selection(defaults: defaults),
            externalVersionReader: { _ in "codex 0.157.0" }
        ).get()
        XCTAssertEqual(fallback.executableURL, bundledExecutable)
    }

    func testRuntimeSelectionProjectionKeepsActiveAndPendingDistinct() {
        let custom = CodexRuntimePreferences.Selection.external(path: "/tmp/custom-codex")

        XCTAssertFalse(
            CodexRuntimePreferences.runtimeSelectionProjection(
                active: .inherited,
                pending: .bundled
            ).changesAfterRelaunch
        )
        XCTAssertTrue(
            CodexRuntimePreferences.runtimeSelectionProjection(
                active: .bundled,
                pending: custom
            ).changesAfterRelaunch
        )
        XCTAssertTrue(
            CodexRuntimePreferences.runtimeSelectionProjection(
                active: custom,
                pending: .bundled
            ).changesAfterRelaunch
        )
    }

    func testSettingsPreflightKeepsActiveAndPendingRuntimeSelectionsSeparate() async throws {
        let legacyOverride = temporaryDirectory.appendingPathComponent("legacy/codex")
        try makeExecutable(at: legacyOverride, content: "#!/bin/sh\necho 'codex 0.156.0'\n")

        let temporaryPath = temporaryDirectory.path
        let shellEnvironmentProvider: ProcessEnvironmentBuilder.ShellEnvironmentProvider = { _, _ in
            CLIEnvironmentSnapshot(
                environment: [
                    "HOME": temporaryPath,
                    CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey: legacyOverride.path
                ],
                source: .capturedLoginShell
            )
        }
        let inherited = await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { await CodexProviderHelpers.preflightCodexRuntimeSettings(
            inheritedEnvironment: ["HOME": temporaryPath],
            shellEnvironmentProvider: shellEnvironmentProvider,
            activeSelection: .inherited,
            pendingSelection: .inherited
        ) }

        XCTAssertTrue(inherited.ignoredLegacyEnvironmentOverride)
        XCTAssertNotEqual(inherited.activeResolution.resolvedCommand, legacyOverride.path)
        XCTAssertNotEqual(inherited.pendingResolution.resolvedCommand, legacyOverride.path)
        XCTAssertFalse(inherited.activeResolution.debugMessage.contains(legacyOverride.path))

        let customAfterRelaunch = await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { await CodexProviderHelpers.preflightCodexRuntimeSettings(
            inheritedEnvironment: ["HOME": temporaryPath],
            shellEnvironmentProvider: shellEnvironmentProvider,
            activeSelection: .inherited,
            pendingSelection: .external(path: legacyOverride.path)
        ) }

        XCTAssertTrue(customAfterRelaunch.ignoredLegacyEnvironmentOverride)
        XCTAssertNotEqual(customAfterRelaunch.activeResolution.resolvedCommand, legacyOverride.path)
        XCTAssertEqual(customAfterRelaunch.pendingResolution.status, .available)
        XCTAssertEqual(customAfterRelaunch.pendingResolution.resolvedCommand, legacyOverride.path)
        XCTAssertEqual(customAfterRelaunch.pendingResolution.runtime?.source, .externalOverride)
        XCTAssertFalse(customAfterRelaunch.pendingResolution.debugMessage.contains(legacyOverride.path))

        let bundledAfterRelaunch = await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { await CodexProviderHelpers.preflightCodexRuntimeSettings(
            inheritedEnvironment: ["HOME": temporaryPath],
            shellEnvironmentProvider: shellEnvironmentProvider,
            activeSelection: .external(path: legacyOverride.path),
            pendingSelection: .bundled
        ) }

        XCTAssertFalse(bundledAfterRelaunch.ignoredLegacyEnvironmentOverride)
        XCTAssertEqual(bundledAfterRelaunch.activeResolution.resolvedCommand, legacyOverride.path)
        XCTAssertEqual(bundledAfterRelaunch.activeResolution.runtime?.source, .externalOverride)
        XCTAssertNotEqual(bundledAfterRelaunch.pendingResolution.runtime?.source, .externalOverride)
    }

    func testCapturedShellEnvironmentIsUsedByVersionProbeForInterpreterScripts() async throws {
        let bin = temporaryDirectory.appendingPathComponent("shell-bin", isDirectory: true)
        let node = bin.appendingPathComponent("node")
        let codex = bin.appendingPathComponent("codex")
        try makeExecutable(at: node, content: "#!/bin/sh\necho 'codex-cli 0.156.0'\n")
        try makeExecutable(at: codex, content: "#!/usr/bin/env node\n")

        let temporaryPath = temporaryDirectory.path
        let resolution = await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { await CodexProviderHelpers.preflightCodexExecutable(
            inheritedEnvironment: ["HOME": temporaryPath],
            shellEnvironmentProvider: { _, _ in
                CLIEnvironmentSnapshot(
                    environment: [
                        "HOME": temporaryPath,
                        "PATH": bin.path
                    ],
                    source: .capturedLoginShell
                )
            },
            launchSnapshot: .init(selection: .external(path: codex.path))
        ) }

        XCTAssertEqual(resolution.status, .available)
        XCTAssertEqual(resolution.resolvedCommand, codex.path)
        XCTAssertEqual(resolution.runtime?.version, .init(major: 0, minor: 156, patch: 0))
    }

    func testVersionProbeRefusesOutputWhileAnotherWriterStillOwnsThePipe() throws {
        let output = Pipe()
        let reader = output.fileHandleForReading
        let writer = output.fileHandleForWriting
        defer { try? writer.close() }
        try writer.write(contentsOf: Data("codex-cli 0.156.0\n".utf8))
        let finished = expectation(description: "No wait for inherited writer")
        DispatchQueue.global().async {
            XCTAssertNil(CodexExternalVersionProbe.readCompletedOutput(reader))
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
    }

    func testVersionProbeRequiresCompleteBoundedOutput() throws {
        func read(limit: Int) throws -> String? {
            let output = Pipe()
            try output.fileHandleForWriting.write(contentsOf: Data("0.156.0".utf8))
            try output.fileHandleForWriting.close()
            return CodexExternalVersionProbe.readCompletedOutput(output.fileHandleForReading, limit: limit)
        }
        XCTAssertEqual(try read(limit: 7), "0.156.0")
        XCTAssertNil(try read(limit: 6))
    }

    func testVersionProbeRejectsAReportedVersionWhenTheExecutableTimesOut() throws {
        let executable = temporaryDirectory.appendingPathComponent("codex-timeout")
        let marker = temporaryDirectory.appendingPathComponent("started")
        try makeExecutable(at: executable, content: """
        #!/bin/sh
        echo $$ > "$STARTED"
        echo 'codex-cli 0.156.0'
        exec /bin/sleep 30

        """)
        let start = ContinuousClock.now
        let result = ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) {
            CodexExternalVersionProbe.readExternalVersion(
                executableURL: executable, environment: ["STARTED": marker.path], timeout: 2
            )
        }
        XCTAssertNil(result)
        XCTAssertLessThan(start.duration(to: .now), .seconds(15))
        let pid = try XCTUnwrap(Int32(String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertTrue(ProcessTermination.childIsTerminalOrAlreadyReaped(pid))
    }

    func testVersionProbeCacheSeparatesCapturedPATHForSameExecutableMetadata() throws {
        let firstBin = temporaryDirectory.appendingPathComponent("first-shell-bin", isDirectory: true)
        let secondBin = temporaryDirectory.appendingPathComponent("second-shell-bin", isDirectory: true)
        let firstInterpreter = firstBin.appendingPathComponent("node")
        let secondInterpreter = secondBin.appendingPathComponent("node")
        let codex = temporaryDirectory.appendingPathComponent("codex")
        try makeExecutable(at: firstInterpreter, content: "#!/bin/sh\necho 'codex-cli 0.156.0'\n")
        try makeExecutable(at: secondInterpreter, content: "#!/bin/sh\necho 'codex-cli 0.157.0'\n")
        try makeExecutable(at: codex, content: "#!/usr/bin/env node\n")
        let metadataBefore = try FileManager.default.attributesOfItem(atPath: codex.path)

        let first = try ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { CodexRuntimeAuthority.resolve(
            environment: ["PATH": firstBin.path],
            resourcesURL: nil,
            applicationSupportURL: temporaryDirectory,
            explicitExecutableOverride: codex.path
        ) }.get()
        let second = try ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { CodexRuntimeAuthority.resolve(
            environment: ["PATH": secondBin.path],
            resourcesURL: nil,
            applicationSupportURL: temporaryDirectory,
            explicitExecutableOverride: codex.path
        ) }.get()
        let metadataAfter = try FileManager.default.attributesOfItem(atPath: codex.path)

        XCTAssertEqual(first.executableURL.path, codex.path)
        XCTAssertEqual(second.executableURL.path, codex.path)
        XCTAssertEqual(first.version, .init(major: 0, minor: 156, patch: 0))
        XCTAssertEqual(second.version, .init(major: 0, minor: 157, patch: 0))
        XCTAssertEqual(
            (metadataBefore[.size] as? NSNumber)?.uint64Value,
            (metadataAfter[.size] as? NSNumber)?.uint64Value
        )
        XCTAssertEqual(
            metadataBefore[.modificationDate] as? Date,
            metadataAfter[.modificationDate] as? Date
        )
    }

    func testSettingsPreflightDoesNotSelectExecutableDiscoveredOnPATH() async throws {
        let bin = temporaryDirectory.appendingPathComponent("bin", isDirectory: true)
        let shim = bin.appendingPathComponent("volta-shim")
        let codex = bin.appendingPathComponent("codex")
        try makeExecutable(
            at: shim,
            content: "#!/bin/sh\n[ \"${0##*/}\" = codex ] || exit 126\necho 'codex-cli 0.157.0'\n"
        )
        try FileManager.default.createSymbolicLink(at: codex, withDestinationURL: shim)

        let temporaryPath = temporaryDirectory.path
        let preflight = await ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { await CodexProviderHelpers.preflightCodexRuntimeSettings(
            inheritedEnvironment: ["HOME": temporaryPath],
            shellEnvironmentProvider: { _, _ in
                CLIEnvironmentSnapshot(
                    environment: ["HOME": temporaryPath, "PATH": bin.path],
                    source: .capturedLoginShell
                )
            },
            activeSelection: .inherited,
            pendingSelection: .inherited
        ) }

        XCTAssertFalse(preflight.ignoredLegacyEnvironmentOverride)
        XCTAssertNotEqual(preflight.activeResolution.resolvedCommand, codex.path)
        XCTAssertNotEqual(preflight.pendingResolution.resolvedCommand, codex.path)
        XCTAssertNotEqual(preflight.pendingResolution.runtime?.source, .externalOverride)
    }

    func testExternalVersionProbeUsesEnvironmentAndSeparatesCachedResults() throws {
        let bin = temporaryDirectory.appendingPathComponent("interpreter-bin", isDirectory: true)
        let interpreter = bin.appendingPathComponent("rpce-test-codex-interpreter")
        let codex = temporaryDirectory.appendingPathComponent("launcher/codex")
        try makeExecutable(at: interpreter, content: "#!/bin/sh\necho codex-cli 0.156.0\n")
        try makeExecutable(at: codex, content: "#!/usr/bin/env rpce-test-codex-interpreter\n")
        let absentEnvironment = ["PATH": "/usr/bin:/bin"]
        let capturedEnvironment = ["PATH": bin.path + ":/usr/bin:/bin"]

        func resolve(_ environment: [String: String]) -> Result<CodexRuntimeAuthority.Runtime, CodexRuntimeAuthority.Failure> {
            ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(true) { CodexRuntimeAuthority.resolve(
                environment: environment,
                applicationSupportURL: temporaryDirectory,
                explicitExecutableOverride: codex.path
            ) }
        }

        XCTAssertEqual(failure(from: resolve(absentEnvironment)), .externalOverrideVersionUnreadable(codex.path))
        XCTAssertEqual(try resolve(capturedEnvironment).get().version, .init(major: 0, minor: 156, patch: 0))
        XCTAssertEqual(failure(from: resolve(absentEnvironment)), .externalOverrideVersionUnreadable(codex.path))
    }

    func testManagedAuthGuidanceUsesRepoPromptOwnedLoginFlow() {
        let guidance = CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage

        XCTAssertTrue(guidance.contains("Login with ChatGPT"))
        XCTAssertFalse(guidance.localizedCaseInsensitiveContains("codex login"))
    }

    private func failure(
        from result: Result<CodexRuntimeAuthority.Runtime, CodexRuntimeAuthority.Failure>
    ) -> CodexRuntimeAuthority.Failure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    @discardableResult
    private func makePackage(in resources: URL, target: String) throws -> URL {
        let root = resources
            .appendingPathComponent("BundledRuntimes/Codex", isDirectory: true)
            .appendingPathComponent(target, isDirectory: true)
        let executable = root.appendingPathComponent("bin/codex")
        try makeExecutable(at: executable)
        try makeExecutable(at: root.appendingPathComponent("bin/codex-code-mode-host"))
        try makeExecutable(at: root.appendingPathComponent("bin/codex-exec-server"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("codex-resources", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("codex-path", isDirectory: true),
            withIntermediateDirectories: true
        )
        let metadata: [String: Any] = [
            "layoutVersion": 1,
            "version": CodexRuntimeAuthority.bundledVersion.description,
            "target": target,
            "variant": "codex",
            "entrypoint": "bin/codex",
            "execServer": "bin/codex-exec-server",
            "resourcesDir": "codex-resources",
            "pathDir": "codex-path"
        ]
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        try data.write(to: root.appendingPathComponent("codex-package.json"))
        return executable
    }

    private func makeExecutable(at url: URL, content: String = "#!/bin/sh\nexit 0\n") throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(content.utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
