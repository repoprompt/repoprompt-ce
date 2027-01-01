import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptProviderQuota
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import RepoPromptShared
import XCTest

final class ClaudeNativeApprovalAndResumeTests: XCTestCase {
    func testCLIUsageConfigurationDoesNotDisableItsOwnStatusLine() throws {
        let data = try ClaudeCLIUsageSource.collectionSettings(collector: "/fixture/collector --private-output")
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(settings["disableAllHooks"], "This flag suppresses the status-line collector too; managed policy must not be overridden with false")
        let hooks = try XCTUnwrap(settings["hooks"] as? [String: Any])
        XCTAssertTrue(hooks.isEmpty)
        let statusLine = try XCTUnwrap(settings["statusLine"] as? [String: String])
        XCTAssertEqual(statusLine["type"], "command")
        XCTAssertEqual(statusLine["command"], "/fixture/collector --private-output")
    }

    func testCLIUsageSetupIsExplicitAndDoesNotPinDefaultCredentialsOrSendInput() {
        let root = URL(fileURLWithPath: "/fixture/helper's folder")
        let profile = ClaudeUsageCredentialProfile(directory: URL(fileURLWithPath: "/fixture/.claude"), isDefault: true)
        let script = ClaudeCLIUsageSource.setupScript(command: "/fixture/claude", profile: profile, workdir: root, settings: root.appendingPathComponent("settings.json"), mcp: root.appendingPathComponent("mcp.json"))
        XCTAssertTrue(script.contains("helper'\\''s folder"), "shell-quote paths containing apostrophes")
        XCTAssertTrue(script.contains("'-u' 'CLAUDE_CONFIG_DIR'"))
        XCTAssertFalse(script.contains("CLAUDE_CONFIG_DIR="), "default profile must retain Claude's normal Keychain/config identity")
        XCTAssertTrue(script.contains("'--setting-sources' ''"))
        XCTAssertTrue(script.contains("'--tools' ''"))
        XCTAssertTrue(script.contains("'--strict-mcp-config'"))
        XCTAssertFalse(script.contains("--dangerously-skip-permissions"))
        XCTAssertFalse(script.contains("--print"))
        XCTAssertTrue(script.contains("/exit or Ctrl-C twice"))
        XCTAssertTrue(script.contains("Check usage after setup"))
        XCTAssertFalse(script.contains("osascript"))
        let custom = ClaudeUsageCredentialProfile(directory: root, isDefault: false)
        let customScript = ClaudeCLIUsageSource.setupScript(command: "/fixture/claude", profile: custom, workdir: root, settings: root.appendingPathComponent("settings.json"), mcp: root.appendingPathComponent("mcp.json"))
        XCTAssertTrue(customScript.contains("CLAUDE_CONFIG_DIR=/fixture/helper'\\''s folder"))
    }

    func testCLIUsageCommandAdmissionRequiresReadinessAndKeepsDeadlineAndFreshReceipt() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let ready = try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data("{}".utf8), now: date))
        let reading = try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":4}}}"#.utf8), now: date.addingTimeInterval(1)))
        var state = ClaudeCLIUsageCollectionState()
        XCTAssertEqual(state.next(record: nil, elapsed: 5, now: date), .wait, "never type into trust/login setup")
        XCTAssertEqual(state.next(record: ready, elapsed: 6, now: date), .usage)
        XCTAssertEqual(state.next(record: ready, elapsed: 7, now: date), .wait, "do not submit /usage twice")
        XCTAssertEqual(state.next(record: ready, elapsed: 15, now: date), .wait, "slow usage fetch is not dismissed at 3 seconds")
        XCTAssertEqual(state.next(record: ready, elapsed: 16, now: date), .escape)
        XCTAssertEqual(state.next(record: ready, elapsed: 17, now: date), .wait, "escape is one-shot")
        XCTAssertEqual(state.next(record: reading, elapsed: 18, now: date), .complete(reading))
        var startup = ClaudeCLIUsageCollectionState()
        XCTAssertEqual(startup.next(record: nil, elapsed: 30, now: date), .failed(.cliUnavailable))
        var empty = ClaudeCLIUsageCollectionState()
        XCTAssertEqual(empty.next(record: ready, elapsed: 0, now: date), .usage)
        XCTAssertEqual(empty.next(record: ready, elapsed: 30, now: date), .failed(.invalidResponse))
        var early = ClaudeCLIUsageCollectionState()
        XCTAssertEqual(early.next(record: ready, elapsed: 0, now: date), .usage)
        XCTAssertEqual(early.next(record: reading, elapsed: 1, now: date), .complete(reading), "accept JSON before Escape if CLI already reported it")
        var stale = ClaudeCLIUsageCollectionState()
        XCTAssertEqual(stale.next(record: reading, elapsed: 0, now: date.addingTimeInterval(2)), .usage)
        XCTAssertEqual(stale.next(record: reading, elapsed: 1, now: date.addingTimeInterval(3)), .wait, "startup retained JSON is not a refreshed reading")
    }

    func testOnlyFirstPartyAgentsHaveAUsageTarget() {
        XCTAssertEqual(ProviderQuotaSettingsTarget(agent: .codexExec), .codex)
        XCTAssertEqual(ProviderQuotaSettingsTarget(agent: .claudeCode), .claude)
        XCTAssertEqual(ProviderQuotaSettingsTarget(agent: .antigravity), .antigravity)
        for agent in AgentProviderKind.allCases where ![.codexExec, .claudeCode, .antigravity].contains(agent) {
            XCTAssertNil(ProviderQuotaSettingsTarget(agent: agent), agent.rawValue)
        }
    }

    func testCLIUsageRequiresConsentBeforeCollection() async {
        let profile = ClaudeUsageCredentialProfile(directory: URL(fileURLWithPath: "/fixture/profile"), isDefault: false)
        let source = ClaudeCLIUsageSource(profileProvider: { profile }, collect: { _, _ in
            XCTFail("Collection without consent")
            throw ProviderQuotaReadError.transport
        }, consentProvider: { nil })
        do {
            _ = try await source.read(.init(userInitiated: true))
            XCTFail("Read without consent")
        } catch { XCTAssertEqual(error as? ProviderQuotaReadError, .needsConsent) }
    }

    func testCLIUsageCollectorUsesCurrentAppProfileByDefault() async {
        let profile = ClaudeUsageCredentialProfile(directory: URL(fileURLWithPath: "/fixture/profile"), isDefault: false)
        let source = ClaudeCLIUsageSource(profileProvider: { profile }, collect: { _, root in
            XCTAssertEqual(root.deletingLastPathComponent().path, AppProfileLocations.current.applicationSupportRoot.path)
            XCTAssertEqual(root.lastPathComponent, "ClaudeUsage")
            throw ProviderQuotaReadError.transport
        }, consentProvider: { profile.id })
        do {
            _ = try await source.read(.init(userInitiated: true))
            XCTFail("The fixture must stop before writing a cache")
        } catch { XCTAssertEqual(error as? ProviderQuotaReadError, .transport) }
    }

    func testCLIUsageWhitelistsStatisticsAndKeepsPercentUnitsAndUnknownAccount() throws {
        let payload = Data(#"{"session_id":"secret-session","token":"secret-token","rate_limits":{"five_hour":{"used_percentage":1,"resets_at":1900000300},"seven_day":{"used_percentage":23},"unexpected":{"used_percentage":99}}}"#.utf8)
        let record = try XCTUnwrap(ClaudeCLIUsageRecord.extract(payload))
        XCTAssertEqual(record.windows["five_hour"]?.used, 1)
        XCTAssertEqual(record.windows.count, 2)
        let encoded = try JSONEncoder().encode(record)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("secret"))
        let snapshot = record.snapshot(profileID: "profile")
        XCTAssertFalse(snapshot.accountKey.isIdentified)
        XCTAssertEqual(snapshot.source, .claudeCLIUsage)
        XCTAssertEqual(snapshot.coverage, .accountWideAggregateOnly)
        XCTAssertNil(snapshot.buckets.first?.planType)
    }

    private func cliPlanUsageSnapshot(observedAt date: Date) throws -> ProviderQuotaSnapshot {
        let payload = Data(#"{"rate_limits":{"five_hour":{"used_percentage":6,"resets_at":1900010000},"seven_day":{"used_percentage":5,"resets_at":1900300000}}}"#.utf8)
        return try XCTUnwrap(ClaudeCLIUsageRecord.extract(payload, now: date)).snapshot(profileID: "profile")
    }

    func testCLIUsageSnapshotDeclaresPlanWindowDurationsAndFriendlyTitles() throws {
        let snapshot = try cliPlanUsageSnapshot(observedAt: Date(timeIntervalSince1970: 1_900_000_000))
        let windows = try XCTUnwrap(snapshot.buckets.first?.windows)
        XCTAssertEqual(windows.map(\.nativeRole), ["five_hour", "seven_day"])
        XCTAssertEqual(windows.map(\.windowDuration), [18000, 604_800])
        XCTAssertEqual(windows.map(ProviderQuotaPresenter.windowTitle(for:)), ["5-hour limit", "Weekly limit"], "raw role names must not leak into Settings rows")
    }

    func testCLIUsageIndicatorStaysVisibleBeyondDefaultStaleHorizon() throws {
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let snapshot = try cliPlanUsageSnapshot(observedAt: date)
        let hourOld = try XCTUnwrap(ProviderQuotaIndicatorState.project(snapshot, now: date.addingTimeInterval(60 * 60)), "an hour-old 5-hour reading is within 25% of its window")
        XCTAssertEqual(hourOld.usedPercent, 5, "the weekly window remains the primary figure")
        XCTAssertEqual(hourOld.shortWindowPercent, 6, "the hour-old 5-hour reading remains visible as the secondary figure")
        let pastFiveHourHorizon = try XCTUnwrap(ProviderQuotaIndicatorState.project(snapshot, now: date.addingTimeInterval(76 * 60)))
        XCTAssertEqual(pastFiveHourHorizon.usedPercent, 5, "only the weekly reading remains fresh")
        XCTAssertEqual(pastFiveHourHorizon.freshness, .fresh)
        let everythingAged = try XCTUnwrap(ProviderQuotaIndicatorState.project(snapshot, now: date.addingTimeInterval(43 * 3600)), "aged readings stay visible")
        XCTAssertEqual(everythingAged.usedPercent, 5, "the aged weekly reading stays primary")
        XCTAssertEqual(everythingAged.shortWindowPercent, 6, "the aged 5-hour reading also stays visible")
        XCTAssertEqual(everythingAged.freshness, .resetPassed, "the 5-hour reset has passed with nothing newer")
    }

    func testCLIUsageWeeklyReadingInformsBalancingWithinSixHours() throws {
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let snapshot = try cliPlanUsageSnapshot(observedAt: date)
        let recent = ProviderUsageBalancePolicy.reading(snapshot, now: date.addingTimeInterval(40 * 60))
        XCTAssertTrue(recent.known)
        XCTAssertNotNil(recent.weeklySparePace)
        XCTAssertEqual(recent.weeklyHeadroom, 95)
        XCTAssertFalse(ProviderUsageBalancePolicy.reading(snapshot, now: date.addingTimeInterval(6 * 3600 + 1)).known, "weekly routing evidence is capped at six hours")
    }

    func testCLIUsageRejectsInvalidOrMissingNumbersRatherThanShowingZero() throws {
        for raw in [
            #"{"rate_limits":{"five_hour":{"used_percentage":true}}}"#,
            #"{"rate_limits":{"five_hour":{"used_percentage":-1}}}"#,
            #"{"rate_limits":{"five_hour":{"used_percentage":101}}}"#,
            #"{"rate_limits":{"five_hour":{"resets_at":1900000300}}}"#
        ] {
            XCTAssertTrue(try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(raw.utf8))).windows.isEmpty)
        }
        XCTAssertNil(ClaudeCLIUsageRecord.extract(Data(repeating: 32, count: 65537)))
        XCTAssertNil(ClaudeCLIUsageRecord.extract(Data("invalid".utf8)))
    }

    func testCLIUsageCacheIsPrivateProfileScopedAndRetainsObservationDate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ClaudeCLIUsageCache(root: root)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let record = try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":4}}}"#.utf8), now: date))
        try cache.save(record, profileID: "profile-a")
        XCTAssertEqual(cache.load(profileID: "profile-a")?.receivedAt, date)
        XCTAssertNil(cache.load(profileID: "profile-b"))
        let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("cache.json").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appendingPathComponent("cache.json").path)
        XCTAssertNil(cache.load(profileID: "profile-a"))
    }

    func testCLIUsageProfileChangeOrCancellationNeverCachesReading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = ClaudeUsageCredentialProfile(directory: URL(fileURLWithPath: "/fixture/profile-a"), isDefault: false)
        let profiles = UsageProfileFixture(profile)
        let record = try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":4}}}"#.utf8)))
        let source = ClaudeCLIUsageSource(root: root, profileProvider: { profiles.current() }, collect: { _, _ in
            profiles.replace(.init(directory: URL(fileURLWithPath: "/fixture/profile-b"), isDefault: false))
            return record
        }, consentProvider: { profile.id })
        do { _ = try await source.read(.init(userInitiated: true))
            XCTFail("Adopted changed profile")
        } catch { XCTAssertEqual(error as? ProviderQuotaReadError, .needsConsent) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("cache.json").path))
        let cancelled = ClaudeCLIUsageSource(root: root, profileProvider: { profile }, collect: { _, _ in throw CancellationError() }, consentProvider: { profile.id })
        do { _ = try await cancelled.read(.init(userInitiated: true))
            XCTFail("Ignored cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("cache.json").path))
    }

    func testCLIUsagePersistsAndHydratesWithoutAnotherCollection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = ClaudeUsageCredentialProfile(directory: URL(fileURLWithPath: "/fixture/profile"), isDefault: false)
        let record = try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":4}}}"#.utf8)))
        let first = ClaudeCLIUsageSource(root: root, profileProvider: { profile }, collect: { _, _ in record }, consentProvider: { profile.id })
        let value = try await first.read(.init(userInitiated: true))
        let restarted = ClaudeCLIUsageSource(root: root, profileProvider: { profile }, collect: { _, _ in XCTFail("Hydration launches CLI")
            return record
        }, consentProvider: { profile.id })
        let cached = await restarted.cachedSnapshot()
        XCTAssertEqual(cached, value)
        await restarted.clearCache()
        let cleared = await restarted.cachedSnapshot()
        XCTAssertNil(cleared)
    }

    private final class UsageProfileFixture: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ClaudeUsageCredentialProfile
        init(_ value: ClaudeUsageCredentialProfile) {
            self.value = value
        }

        func current() -> ClaudeUsageCredentialProfile {
            lock.withLock { value }
        }

        func replace(_ value: ClaudeUsageCredentialProfile) {
            lock.withLock { self.value = value }
        }
    }

    func testNativeControllerPreservesAllowedTelemetryOutsideTranscript() async {
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false")
        )
        await controller.ensureEventsStreamReady()
        let stream = await controller.events
        let wire = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","resetsAt":1900000300}}"# + "\n"
        await controller.test_handleConfigurationStdoutChunk(Data(wire.utf8))
        await controller.shutdown()
        var received: [ClaudeProviderQuotaObservation] = []
        for await event in stream {
            switch event {
            case let .rateLimit(info): received.append(info)
            case .stream: XCTFail("Routine allowed telemetry must not clutter the transcript")
            default: break
            }
        }
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.status, .allowed)
        XCTAssertNil(received.first?.utilization)
        if let observation = received.first {
            XCTAssertEqual(observation.status, .allowed)
            XCTAssertEqual(observation.resetsAt, 1_900_000_300)
            XCTAssertNil(observation.utilization)
        }
    }

    enum ResolverError: Error {
        case unsupportedModel
    }

    actor RecordingLaunchEnvironmentResolver: ClaudeCodeLaunchEnvironmentResolving {
        private(set) var requestedModels: [String?] = []

        func resolve(
            variant _: ClaudeCodeRuntimeVariant,
            requestedModel: String?
        ) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            requestedModels.append(requestedModel)
            guard requestedModel != "glm-5-turbo:xhigh" else {
                throw ResolverError.unsupportedModel
            }
            return ClaudeCompatiblePluginLaunchEnvironment(
                effectiveModel: "sonnet",
                environmentOverrides: [:],
                backendID: .glmZAI
            )
        }
    }

    func testNativeFlagResolutionPassesEncodedGLMModelToResolver() async throws {
        let resolver = RecordingLaunchEnvironmentResolver()
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: nil,
            config: .discovery(
                commandName: "/usr/bin/false",
                runtimeVariant: .glm
            ),
            environmentResolver: resolver
        )

        do {
            _ = try await controller.test_resolveApplyFlagSettingsRequest(model: "glm-5-turbo:xhigh")
            XCTFail("Expected encoded unsupported GLM XHigh model to be rejected by the resolver")
        } catch ResolverError.unsupportedModel {
            // Expected.
        }

        let requestedModels = await resolver.requestedModels
        XCTAssertEqual(requestedModels, ["glm-5-turbo:xhigh"])
    }

    func testNativeLiveModelSwitchRequiresRestartWhenLaunchEnvironmentChanges() async {
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: nil,
            config: .discovery(
                commandName: "/usr/bin/false",
                runtimeVariant: .glm
            )
        )
        let directGLM = ClaudeCompatiblePluginLaunchEnvironment(
            effectiveModel: "sonnet",
            environmentOverrides: [
                "ANTHROPIC_DEFAULT_OPUS_MODEL": "glm-5-turbo",
                "ANTHROPIC_DEFAULT_SONNET_MODEL": "glm-5-turbo"
            ],
            backendID: .glmZAI,
            suppressesEffortSettings: true
        )
        let slotGLM = ClaudeCompatiblePluginLaunchEnvironment(
            effectiveModel: "sonnet",
            environmentOverrides: [
                "ANTHROPIC_DEFAULT_OPUS_MODEL": "glm-4.7",
                "ANTHROPIC_DEFAULT_SONNET_MODEL": "glm-4.7"
            ],
            backendID: .glmZAI,
            suppressesEffortSettings: true
        )
        let sameEnvironmentDifferentFlagModel = ClaudeCompatiblePluginLaunchEnvironment(
            effectiveModel: "opus",
            environmentOverrides: directGLM.environmentOverrides,
            backendID: .glmZAI,
            suppressesEffortSettings: true
        )

        let directToSlotRequiresRestart = await controller.test_liveFlagSettingsRequiresProcessRestart(
            activeLaunchEnvironment: directGLM,
            nextLaunchEnvironment: slotGLM
        )
        let sameEnvironmentRequiresRestart = await controller.test_liveFlagSettingsRequiresProcessRestart(
            activeLaunchEnvironment: directGLM,
            nextLaunchEnvironment: sameEnvironmentDifferentFlagModel
        )

        XCTAssertTrue(directToSlotRequiresRestart)
        XCTAssertFalse(sameEnvironmentRequiresRestart)

        for backendID: ClaudeCompatiblePluginBackendID? in [nil, .kimi, .custom] {
            let otherBackend = ClaudeCompatiblePluginLaunchEnvironment(
                effectiveModel: directGLM.effectiveModel,
                environmentOverrides: directGLM.environmentOverrides,
                backendID: backendID,
                suppressesEffortSettings: directGLM.suppressesEffortSettings
            )
            let requiresRestart = await controller.test_liveFlagSettingsRequiresProcessRestart(
                activeLaunchEnvironment: directGLM,
                nextLaunchEnvironment: otherBackend
            )
            XCTAssertTrue(requiresRestart, "Backend identity changes must require a restart")
        }
    }

    private actor ApplicationGate {
        private let fence = TestReleaseFence(name: "native configuration application")
        private var hold = true

        func waitUntilEntered() async throws {
            guard await fence.waitUntilEntered(timeout: 3) else {
                fence.release()
                throw CancellationError()
            }
        }

        func respond() async -> [String: Any] {
            if hold {
                hold = false
                await fence.enterAndWait()
            }
            return [:]
        }

        nonisolated func resume() {
            fence.release()
        }
    }

    fileprivate final class WrittenLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [Data] = []
        func append(_ line: Data) {
            lock.lock()
            defer { lock.unlock() }
            lines.append(line)
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return lines.count
        }

        func line(at index: Int) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return lines.indices.contains(index) ? lines[index] : nil
        }
    }

    private actor PassthroughResolver: ClaudeCodeLaunchEnvironmentResolving {
        func resolve(variant _: ClaudeCodeRuntimeVariant, requestedModel: String?) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            ClaudeCompatiblePluginLaunchEnvironment(effectiveModel: requestedModel, environmentOverrides: [:], backendID: nil)
        }
    }

    private func applicationController() -> ClaudeNativeProcessSessionController {
        ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: PassthroughResolver()
        )
    }

    func testApplicationProofRequiresReadyTransportIncludingNilSettings() async throws {
        let controller = applicationController()
        let absent = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        XCTAssertEqual(absent, .notReady)
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let ready = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil)
        guard case let .applied(proof) = ready else { return XCTFail("Ready no-override policy must be proven") }
        _ = try await controller.sendUserMessage("ordinary", configuration: proof)
        XCTAssertEqual(writes.count, 1)
    }

    func testUnchangedConfigurationReusesProofWithoutProviderIO() async throws {
        let controller = applicationController()
        let controls = WrittenLines()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, controlRequest: { _ in
            controls.append(Data())
            return [:]
        }, write: { writes.append($0) })
        let first = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        let repeated = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        XCTAssertEqual(repeated, first, "Unchanged desired configuration must reuse its current proof")
        XCTAssertEqual(controls.count, 1, "No provider round trip for an unchanged ordinary turn")
        _ = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .high)
        _ = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .low)
        XCTAssertEqual(controls.count, 3, "Changed model and Auto effort each require application")
        XCTAssertEqual(writes.count, 0)
    }

    @MainActor
    func testFirstOrdinarySendWaitsForColdInitializationAndReusesLaunchProof() async throws {
        let controller = applicationController()
        let gate = ApplicationGate()
        let controls = WrittenLines()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: false, controlRequest: { request in
            if request["subtype"] as? String == "initialize" { return await gate.respond() }
            if request["subtype"] as? String == "apply_flag_settings" { controls.append(Data()) }
            return [:]
        }, write: { writes.append($0) })
        var legacyPathReads = 0
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller, workspacePath: { _ in
            legacyPathReads += 1
            return "/not-the-originating-request"
        })
        guard let sessionID = session.activeAgentSessionID,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID)
        else { return XCTFail("Missing original restored writer") }
        let launchInput = try AgentProviderLaunchInput(
            origin: writer.scope.admit(session: session), workspace: .init(fallbackWorkspacePath: nil),
            bindings: [], resourcesAreCurrent: { true }
        )
        let send = Task {
            await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "first ordinary turn", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false, providerLaunchInput: launchInput
            )
        }
        defer { send.cancel()
            gate.resume()
        }
        // The ordinary send has entered production startOrResume, but initialize is still pending.
        try await gate.waitUntilEntered()
        XCTAssertEqual(writes.count, 0)
        XCTAssertEqual(controls.count, 0)
        gate.resume()
        let outcome = await send.value
        XCTAssertEqual(outcome, .sent, "The first turn must deliver without retry after initialization")
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(controls.count, 1, "Reuse launch-time application; do not add a live-update round trip")
        XCTAssertEqual(legacyPathReads, 0, "Canonical nil launch paths and synchronous mismatch checks must never consult the visible fallback")
    }

    func testApplicationACKSupersessionCannotReleasePromptEvenForSameValueOrABA() async throws {
        for interveningModels in [["A"], ["B", "A"]] {
            let controller = applicationController()
            let gate = ApplicationGate()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(
                initialized: true, controlRequest: { _ in await gate.respond() }, write: { writes.append($0) }
            )
            let first = Task { try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high) }
            defer { first.cancel()
                gate.resume()
            }
            try await gate.waitUntilEntered()
            var latest: NativeAgentRuntimeConfigurationApplication = .notReady
            for model in interveningModels {
                latest = try await controller.applyModelAndEffortWithProof(model: model, effortLevel: .high)
            }
            gate.resume()
            let superseded = try await first.value
            XCTAssertEqual(superseded, .appliedButSuperseded)
            XCTAssertEqual(writes.count, 0)
            guard case let .applied(proof) = latest else { return XCTFail("Latest application must be current") }
            do {
                _ = try await controller.sendUserMessage("tainted", configuration: proof)
                XCTFail("A landed stale write must invalidate even the newer proof")
            } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
            XCTAssertEqual(writes.count, 0)
            guard case let .applied(restored) = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
            else { return XCTFail("The next turn must re-establish its configuration") }
            _ = try await controller.sendUserMessage("current", configuration: restored)
            XCTAssertEqual(writes.count, 1)
        }
    }

    func testPhysicalWriteRejectsProofAfterChangedIntentAndProcessReplacement() async throws {
        let controller = applicationController()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        guard case let .applied(first) = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        else { return XCTFail("Missing initial proof") }
        guard case let .applied(second) = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .high)
        else { return XCTFail("Missing replacement proof") }
        do {
            _ = try await controller.sendUserMessage("stale", configuration: first)
            XCTFail("Changed configuration must invalidate an older proof")
        } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        _ = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        _ = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        do {
            _ = try await controller.sendUserMessage("old process", configuration: second)
            XCTFail("A prior transport proof must not survive generation reset")
        } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
        XCTAssertEqual(writes.count, 0)
    }

    private actor GatedResolver: ClaudeCodeLaunchEnvironmentResolving {
        let gate: ApplicationGate
        let rejectFirst: Bool
        private var calls = 0
        init(gate: ApplicationGate, rejectFirst: Bool = false) {
            self.gate = gate
            self.rejectFirst = rejectFirst
        }

        func resolve(variant _: ClaudeCodeRuntimeVariant, requestedModel: String?) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            calls += 1
            let reject = rejectFirst && calls == 1
            _ = await gate.respond()
            if reject { throw ResolverError.unsupportedModel }
            return ClaudeCompatiblePluginLaunchEnvironment(effectiveModel: requestedModel, environmentOverrides: [:], backendID: nil)
        }
    }

    func testSupersessionDuringResolutionNeverWritesStaleSettings() async throws {
        let gate = ApplicationGate()
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: GatedResolver(gate: gate)
        )
        let writes = WrittenLines()
        let controls = WrittenLines()
        await controller.test_installConfigurationTransport(
            initialized: true,
            controlRequest: { _ in controls.append(Data())
                return [:]
            },
            write: { writes.append($0) }
        )
        let first = Task { try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high) }
        defer { first.cancel()
            gate.resume()
        }
        try await gate.waitUntilEntered()
        _ = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .high)
        let latest = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        gate.resume()
        let stale = try await first.value
        XCTAssertEqual(stale, .superseded)
        XCTAssertEqual(controls.count, 2, "The delayed A intent must not write settings after B→A")
        XCTAssertEqual(writes.count, 0)
        guard case let .applied(proof) = latest else { return XCTFail("Missing latest proof") }
        _ = try await controller.sendUserMessage("current", configuration: proof)
        XCTAssertEqual(writes.count, 1)
    }

    func testSupersededResolutionErrorReturnsSuperseded() async throws {
        let gate = ApplicationGate()
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: GatedResolver(gate: gate, rejectFirst: true)
        )
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let first = Task { try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .low) }
        defer { first.cancel()
            gate.resume()
        }
        try await gate.waitUntilEntered()
        _ = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .low)
        gate.resume()
        let result = try await first.value
        XCTAssertEqual(result, .superseded, "Resolution failures must be generation-fenced too")
        XCTAssertEqual(writes.count, 0)
    }

    func testRejectedApplicationInvalidatesEarlierProofWithoutChangingSessionIdentity() async throws {
        let controller = applicationController()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        guard case let .applied(proof) = try await controller.applyModelAndEffortWithProof(model: "A", effortLevel: .high)
        else { return XCTFail("Missing proof") }
        await controller.test_setConfigurationControlRequest { _ in throw ResolverError.unsupportedModel }
        do {
            _ = try await controller.applyModelAndEffortWithProof(model: "B", effortLevel: .high)
            XCTFail("Expected rejection")
        } catch let failure as NativeAgentRuntimeConfigurationFailure {
            guard case ResolverError.unsupportedModel = failure.underlyingError else {
                return XCTFail("Unexpected underlying application error: \(failure.underlyingError)")
            }
        }
        do {
            try await controller.applyModelAndEffort(model: "B", effortLevel: .high)
            XCTFail("Legacy updates must still expose their original error")
        } catch ResolverError.unsupportedModel {}
        do {
            _ = try await controller.sendUserMessage("stale after rejection", configuration: proof)
            XCTFail("Rejected intent still invalidates prior application")
        } catch NativeAgentRuntimeControllerError.configurationNotCurrent {}
        let identity = await controller.currentSessionRef()
        XCTAssertEqual(identity.sessionID, "application-proof-session")
        XCTAssertEqual(writes.count, 0)
    }

    @MainActor
    private func ordinaryTurnFixture(
        controller: ClaudeNativeProcessSessionController,
        replacement: ClaudeNativeProcessSessionController? = nil,
        workspacePath: @escaping (AgentTabSession) throws -> String? = { _ in nil }
    ) throws -> (ClaudeAgentModeCoordinator, AgentTabSession, ClaudeNativeSessionIntent) {
        var creations = 0
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1,
            workspacePathProvider: workspacePath,
            claudeControllerFactory: { _, _, _, _ in
                creations += 1
                return creations == 1 ? controller : (replacement ?? controller)
            },
            autoEffortConfigurationProvider: { .init(enabled: true, selectedBackendRawValue: nil, revision: 0) }
        )
        let session = AgentTabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-opus-5-5:high"
        session.hasLoadedPersistedState = true
        let scope = AgentSessionRuntimeStore.shared.makeScope()
        scope.replaceSessions([session.tabID: session])
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        addTeardownBlock { @MainActor in scope.replaceSessions([:]) }
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "The restored conversation must be ready before exercising native configuration."
        )
        let runID = UUID()
        session.installRunID(runID)
        session.runState = .running
        let ownership = session.beginRunAttempt(source: "test.native-application-proof")
        return (coordinator, session, .runAttempt(ownership: ownership, runID: runID))
    }

    @MainActor
    func testOrdinarySendWaitsForModelAndEffortACKAndRejectsChangedModelWithSameEffort() async throws {
        for changeModel in [false, true] {
            let controller = applicationController()
            let gate = ApplicationGate()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(
                initialized: true, controlRequest: { _ in await gate.respond() }, write: { writes.append($0) }
            )
            let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
            let send = Task {
                await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "ordinary", attachments: [], intent: intent,
                    allowsCatalogRouteControllerRecovery: false
                )
            }
            defer { send.cancel()
                gate.resume()
            }
            try await gate.waitUntilEntered()
            XCTAssertEqual(writes.count, 0, "An ordinary turn must await application even without Auto")
            if changeModel { session.selectedModelRaw = "claude-sonnet-4-6:high" }
            gate.resume()
            let outcome = await send.value
            XCTAssertEqual(outcome, changeModel ? .superseded : .sent)
            XCTAssertEqual(writes.count, changeModel ? 0 : 1)
            XCTAssertEqual(session.providerSessionID, "application-proof-session")
            XCTAssertTrue(session.claudeController === controller)
        }
    }

    @MainActor
    func testOrdinarySendRejectsSameValueSupersessionDuringACK() async throws {
        let controller = applicationController()
        let gate = ApplicationGate()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(
            initialized: true, controlRequest: { _ in await gate.respond() }, write: { writes.append($0) }
        )
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
        let send = Task {
            await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "ordinary", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false
            )
        }
        defer { send.cancel()
            gate.resume()
        }
        try await gate.waitUntilEntered()
        _ = try await controller.applyModelAndEffortWithProof(model: session.selectedModelRaw, effortLevel: .high)
        gate.resume()
        let outcome = await send.value
        guard case .failed = outcome else { return XCTFail("Superseded application cannot release the prompt") }
        XCTAssertEqual(writes.count, 0)
        XCTAssertEqual(session.providerSessionID, "application-proof-session")
    }

    @MainActor
    func testOrdinaryApplicationFailurePreservesIdentityAndDoesNotPrompt() async throws {
        for failure in [NativeAgentRuntimeControllerError.invalidControlResponse("rejected")] {
            let controller = applicationController()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(
                initialized: true, controlRequest: { _ in throw failure }, write: { writes.append($0) }
            )
            let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
            let outcome = await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "ordinary", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false
            )
            guard case .failed = outcome else { return XCTFail("Expected pre-prompt failure, got \(outcome)") }
            XCTAssertEqual(writes.count, 0)
            XCTAssertEqual(session.providerSessionID, "application-proof-session")
            XCTAssertTrue(session.claudeController === controller)
        }
    }

    @MainActor
    func testComposerModelSwitchRequiringRestartDeliversWithoutRetry() async throws {
        let controller = applicationController()
        let replacement = applicationController()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, controlRequest: { _ in
            throw NativeAgentRuntimeControllerError.liveModelSwitchRequiresRestart
        }, write: { writes.append($0) })
        await replacement.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller, replacement: replacement)
        let ready = await coordinator.test_ensureClaudeNativeSession(session: session, intent: intent)
        XCTAssertEqual(ready, .ready)
        session.selectedModelRaw = "claude-sonnet-4-6:high"
        let outcome = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "ordinary after model switch", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(writes.count, 1)
        XCTAssertTrue(session.claudeController === replacement)
        XCTAssertEqual(session.providerSessionID, "application-proof-session")
    }

    private actor EffortRequests {
        private(set) var models: [String?] = []
        private(set) var efforts: [String?] = []
        func respond(_ request: [String: Any]) throws -> [String: Any] {
            let settings = request["settings"] as? [String: Any]
            models.append(settings?["model"] as? String)
            efforts.append(settings?["effortLevel"] as? String)
            if efforts.count == 1 { throw ResolverError.unsupportedModel }
            return [:]
        }
    }

    @MainActor
    func testOptionalAutoFailureReestablishesSameModelManualProofBeforePrompt() async throws {
        let controller = applicationController()
        let requests = EffortRequests()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(
            initialized: true, controlRequest: { try await requests.respond($0) }, write: { writes.append($0) }
        )
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
        let outcome = await coordinator.test_sendClaudeNativeMessage(
            session: session, text: "ordinary", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false,
            autoEffortSelection: .init(
                provider: .claudeCode, selectedModelRaw: session.selectedModelRaw,
                manualEffortRaw: "high", effortRaw: "low", backendID: .jev, autoEffortRevision: 0
            )
        )
        XCTAssertEqual(outcome, .sent)
        let models = await requests.models
        let efforts = await requests.efforts
        XCTAssertEqual(models, ["claude-opus-5-5:high", "claude-opus-5-5:high"])
        XCTAssertEqual(efforts, ["low", "high"])
        XCTAssertEqual(writes.count, 1)
        XCTAssertFalse(session.isMCPOriginated)
        XCTAssertEqual(session.providerSessionID, "application-proof-session")
    }

    @MainActor
    func testParkedNoteProofRefusalIsUnattemptedAndRetryableButWriteFailureIsUnknown() async throws {
        // Only the typed entry refusal is definitely unsent; a writer's CancellationError is not.
        for (invalidateProof, cancelBeforeWrite, writerThrowsCancellation) in [
            (true, false, false), (false, true, false), (false, false, false), (false, false, true)
        ] {
            let isPreWriteRefusal = invalidateProof || cancelBeforeWrite
            let controller = applicationController()
            let gate = ApplicationGate()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(initialized: true, write: {
                writes.append($0)
                if writerThrowsCancellation { throw CancellationError() }
                if !isPreWriteRefusal { throw NativeAgentRuntimeControllerError.inputWriteFailed("uncertain write") }
            })
            await controller.test_setBeforeConfigurationSend { _ = await gate.respond() }
            let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
            var notAttempted = 0
            var failed = 0
            var accepted = 0
            coordinator.installHostCapabilities(.init(
                isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
                stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
                decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
                acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
                recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in notAttempted += 1 },
                recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in failed += 1 },
                acceptAgentSessionLinkPromptClaim: { _, _, _ in accepted += 1 }
            ), providerBindingService: AgentModeProviderBindingService())
            var state = session.selfCompactState
            guard case let .scheduled(noteAttempt) = state.reserve(note: "keep this exact note", idempotencyKey: "proof-race", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes)
            else { return XCTFail("Expected parked note reservation") }
            let noteID = noteAttempt.id
            state.active?.phase = .parked
            state.active?.compactTurnSucceeded = true
            session.selfCompactState = state
            let auditID = UUID()
            session.pendingTurnRuntimeAnchors.append(.init(userItemID: auditID, userSequenceIndex: 0, startedAt: Date()))
            let disabled = AgentAutomationTurnAudit.Feature(configured: false, eligible: false, judgmentRequested: false, decision: .disabled)
            session.appendAutomationAudit(.init(turnID: auditID, createdAt: Date(), router: disabled, autoEffort: disabled))
            let send = Task {
                await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "ordinary", attachments: [], intent: intent,
                    allowsCatalogRouteControllerRecovery: false
                )
            }
            defer { send.cancel()
                gate.resume()
            }
            try await gate.waitUntilEntered()
            XCTAssertEqual(session.selfCompactState.active?.noteDispatchStarted, true)
            XCTAssertEqual(writes.count, 0)
            if invalidateProof {
                _ = try await controller.applyModelAndEffortWithProof(model: "claude-sonnet-4-6:high", effortLevel: .high)
            }
            if cancelBeforeWrite { send.cancel() }
            gate.resume()
            let outcome = await send.value
            guard case .failed = outcome else { return XCTFail("Expected send refusal/failure") }
            XCTAssertEqual(accepted, 0)
            XCTAssertEqual(notAttempted, isPreWriteRefusal ? 1 : 0)
            XCTAssertEqual(failed, isPreWriteRefusal ? 0 : 1)
            XCTAssertEqual(writes.count, isPreWriteRefusal ? 0 : 1)
            XCTAssertEqual(session.automationTurnAudit.last?.providerDispatchAttempted, !isPreWriteRefusal)
            XCTAssertEqual(session.automationTurnAudit.last?.providerTurnAccepted, false)
            if isPreWriteRefusal {
                XCTAssertEqual(session.selfCompactState.parkedNote?.dispatchID.requestID, noteID)
                XCTAssertEqual(session.selfCompactState.active?.noteDispatchStarted, false)
                XCTAssertEqual(session.selfCompactState.active?.note, "keep this exact note")
                XCTAssertNil(session.selfCompactState.latest)
                let retry = await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "retry", attachments: [], intent: intent,
                    allowsCatalogRouteControllerRecovery: false
                )
                XCTAssertEqual(retry, .sent)
                XCTAssertEqual(writes.count, 1)
                XCTAssertEqual(accepted, 1)
                XCTAssertEqual(session.selfCompactState.latest?.requestID, noteID)
                XCTAssertEqual(session.selfCompactState.latest?.noteDelivery, .prepended)
            } else {
                XCTAssertNil(session.selfCompactState.parkedNote)
                XCTAssertEqual(session.selfCompactState.latest?.outcome, .deliveryUnknown)
                XCTAssertEqual(session.selfCompactState.latest?.recoveryNote, "keep this exact note")
            }
        }
    }

    @MainActor
    func testSupersededAutoErrorDoesNotFallbackForIdenticalOrABAConfiguration() async throws {
        for interveningModels in [["claude-opus-5-5:high"], ["claude-sonnet-4-6:high", "claude-opus-5-5:high"]] {
            let controller = applicationController()
            let gate = ApplicationGate()
            let controls = WrittenLines()
            let writes = WrittenLines()
            await controller.test_installConfigurationTransport(initialized: true, controlRequest: { request in
                controls.append(Data())
                if (request["settings"] as? [String: Any])?["effortLevel"] as? String == "low" {
                    _ = await gate.respond()
                    throw NativeAgentRuntimeControllerError.invalidControlResponse("late Auto rejection")
                }
                return [:]
            }, write: { writes.append($0) })
            let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller)
            let send = Task {
                await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "ordinary", attachments: [], intent: intent,
                    allowsCatalogRouteControllerRecovery: false,
                    autoEffortSelection: .init(
                        provider: .claudeCode,
                        selectedModelRaw: session.selectedModelRaw,
                        manualEffortRaw: "high",
                        effortRaw: "low", backendID: .jev, autoEffortRevision: 0
                    )
                )
            }
            defer { send.cancel()
                gate.resume()
            }
            try await gate.waitUntilEntered()
            for model in interveningModels {
                _ = try await controller.applyModelAndEffortWithProof(model: model, effortLevel: .high)
            }
            gate.resume()
            let outcome = await send.value
            guard case .failed = outcome else { return XCTFail("Stale Auto error must refuse, not fall back and send") }
            XCTAssertEqual(controls.count, 1 + interveningModels.count, "No manual fallback from a superseded application")
            XCTAssertEqual(writes.count, 0)
            XCTAssertEqual(session.providerSessionID, "application-proof-session")
        }
    }

    @MainActor
    func testLaunchSettingsChangeDuringApplicationRelaunchesAndDelivers() async throws {
        let controller = applicationController()
        let gate = ApplicationGate()
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(
            initialized: true, controlRequest: { _ in await gate.respond() }, write: { writes.append($0) }
        )
        let replacement = applicationController()
        await replacement.test_installConfigurationTransport(initialized: true, write: { writes.append($0) })
        let (coordinator, session, intent) = try ordinaryTurnFixture(controller: controller, replacement: replacement)
        let send = Task {
            await coordinator.test_sendClaudeNativeMessage(
                session: session, text: "ordinary", attachments: [], intent: intent,
                allowsCatalogRouteControllerRecovery: false
            )
        }
        defer {
            send.cancel()
            gate.resume()
        }
        try await gate.waitUntilEntered()
        let launch = try XCTUnwrap(coordinator.test_controllerLaunchSettings(for: session))
        coordinator.test_setControllerLaunchSettings(.init(
            runtimeVariant: launch.runtimeVariant, workspacePath: "/changed-during-application",
            permissionMode: launch.permissionMode, allowNativeBashTool: launch.allowNativeBashTool,
            mcpStrictMode: launch.mcpStrictMode
        ), for: session)
        gate.resume()
        let outcome = await send.value
        XCTAssertEqual(outcome, .sent, "A launch mismatch must relaunch and deliver without a user retry")
        XCTAssertEqual(writes.count, 1)
        XCTAssertTrue(session.claudeController === replacement)
        XCTAssertEqual(session.providerSessionID, "application-proof-session")
    }

    @MainActor
    func testProductionAdapterForwardsPermissionAdmissionThroughRuntimeProtocol() async throws {
        let runtime = ClaudeAgentModeCoordinator.test_makeDefaultController(
            runID: UUID(), tabID: UUID(), windowID: 1,
            launchSettings: .init(
                runtimeVariant: .standard, workspacePath: nil, permissionMode: "bypassPermissions",
                allowNativeBashTool: true, mcpStrictMode: nil
            )
        )
        addTeardownBlock { await runtime.shutdown() }
        let adapter = try XCTUnwrap(runtime as? ClaudeCompatibleNativeSessionAdapter)
        let underlying = await adapter.test_processController()
        let controller = try XCTUnwrap(underlying)
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        let received = expectation(description: "Production adapter forwards the tool approval")
        let reader = Task { () -> String? in
            for await event in await runtime.events {
                if case let .approvalRequest(request) = event {
                    received.fulfill()
                    return request.requestID.displayValue
                }
            }
            return nil
        }
        await controller.test_handleControlRequest(
            requestID: "tool-1", subtype: "can_use_tool",
            request: ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]
        )
        await fulfillment(of: [received], timeout: 5)
        reader.cancel()
        let receipt = await reader.value
        let id = try XCTUnwrap(receipt)
        let manual = await runtime.autoApproveAdmittedPermissionRequest(id: id) { _ in .manual }
        XCTAssertFalse(manual)
        XCTAssertEqual(writes.count, 0)
        let admitted = await runtime.autoApproveAdmittedPermissionRequest(id: id) { @MainActor mode in
            XCTAssertEqual(mode, "bypassPermissions")
            return .automatic
        }
        XCTAssertTrue(admitted)
        XCTAssertEqual(writes.count, 1)
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(envelope["request_id"] as? String, "tool-1")
        XCTAssertEqual((envelope["response"] as? [String: Any])?["behavior"] as? String, "allow")
    }

    @MainActor
    func testProductionFactoryAdapterAndControlResponseGateConfigurationProof() async throws {
        let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
        let runID = UUID(), tabID = UUID()
        let client = "claude-controller-cleanup-\(UUID().uuidString)"
        let manager = ServerNetworkManager.shared
        let runtime = ClaudeAgentModeCoordinator.test_makeDefaultController(
            runID: runID, tabID: tabID, windowID: route.identity.routeID,
            launchSettings: .init(
                runtimeVariant: .standard, workspacePath: nil, permissionMode: nil,
                allowNativeBashTool: nil, mcpStrictMode: nil
            )
        )
        let adapter = try XCTUnwrap(runtime as? ClaudeCompatibleNativeSessionAdapter)
        let underlying = await adapter.test_processController()
        let controller = try XCTUnwrap(underlying, "The production factory must wrap the proof-capable process controller")
        addTeardownBlock {
            await runtime.shutdown()
            await route.close()
        }
        let installed = await manager.installClientConnectionPolicy(
            for: client, windowID: route.identity.routeID, restrictedTools: [], runID: runID,
            purpose: .agentModeRun, routingOwner: route
        )
        let originalCleanup = try XCTUnwrap(installed)
        let retained = await adapter.retainRoutingCleanup(originalCleanup)
        XCTAssertTrue(retained)
        let originalPIDRegistrar = ClaudeNativeProcessSessionController.ExpectedAgentPIDRegistrar.serverNetworkManager(registration: originalCleanup)
        await originalPIDRegistrar.register(12345, client, runID)
        let writes = WrittenLines()
        await controller.test_installConfigurationTransport(initialized: true, controlRequest: nil, write: { writes.append($0) })
        for (index, reject) in [true, false].enumerated() {
            let application = Task {
                try await runtime.applyModelAndEffortWithProof(model: "claude-opus-5-5:high", effortLevel: .low)
            }
            defer { application.cancel() }
            try await AsyncTestWait.waitUntil("configuration request \(index) on production adapter wire") {
                writes.count > index
            }
            let frame = try XCTUnwrap(writes.line(at: index))
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
            XCTAssertEqual(request["type"] as? String, "control_request")
            let body = try XCTUnwrap(request["request"] as? [String: Any])
            XCTAssertEqual(body["subtype"] as? String, "apply_flag_settings")
            let settings = try XCTUnwrap(body["settings"] as? [String: Any])
            XCTAssertEqual(settings["model"] as? String, "claude-opus-5-5")
            XCTAssertEqual(settings["effortLevel"] as? String, "low")
            let requestID = try XCTUnwrap(request["request_id"] as? String)
            let response = try (
                reject
                    ? ClaudeSDKProtocolCodec.encodeControlResponseError(requestID: requestID, error: "rejected")
                    : ClaudeSDKProtocolCodec.encodeControlResponseSuccess(requestID: requestID)
            )
            await controller.test_receiveConfigurationResponseLine(response)
            if reject {
                do {
                    _ = try await application.value
                    XCTFail("A production error response cannot certify application")
                } catch let failure as NativeAgentRuntimeConfigurationFailure {
                    guard case NativeAgentRuntimeControllerError.invalidControlResponse = failure.underlyingError else {
                        return XCTFail("Unexpected underlying ACK error: \(failure.underlyingError)")
                    }
                }
                XCTAssertEqual(writes.count, 1, "Only the settings request was written")
            } else {
                guard case let .applied(proof) = try await application.value else { return XCTFail("Missing ACK proof") }
                _ = try await runtime.sendUserMessage("ordinary", configuration: proof)
                try await AsyncTestWait.waitUntil("user message on production adapter wire") { writes.count == 3 }
                let userFrame = try XCTUnwrap(writes.line(at: 2))
                let user = try XCTUnwrap(JSONSerialization.jsonObject(with: userFrame) as? [String: Any])
                XCTAssertEqual(user["type"] as? String, "user")
                XCTAssertEqual(writes.count, 3, "Two settings requests followed by one user write")
            }
        }
        await route.close()
        let successorRoute = MCPHostRouteResources(identity: route.identity, coordinator: nil)
        let successorRuntime = ClaudeAgentModeCoordinator.test_makeDefaultController(
            runID: runID, tabID: tabID, windowID: route.identity.routeID,
            launchSettings: .init(
                runtimeVariant: .standard,
                workspacePath: nil,
                permissionMode: nil,
                allowNativeBashTool: nil,
                mcpStrictMode: nil
            )
        )
        addTeardownBlock {
            await successorRuntime.shutdown()
            await successorRoute.close()
        }
        let successor = try XCTUnwrap(successorRuntime as? ClaudeCompatibleNativeSessionAdapter)
        let replacement = await manager.installClientConnectionPolicy(
            for: client, windowID: route.identity.routeID, restrictedTools: ["edit_file"], runID: runID,
            purpose: .agentModeRun, routingOwner: successorRoute
        )
        let successorCleanup = try XCTUnwrap(replacement)
        let successorPIDRegistrar = ClaudeNativeProcessSessionController.ExpectedAgentPIDRegistrar.serverNetworkManager(registration: successorCleanup)
        await successorPIDRegistrar.register(12345, client, runID)
        await originalPIDRegistrar.clear(12345, client, runID)
        await originalPIDRegistrar.register(12346, client, runID)
        let successorPIDs = await manager.debugExpectedAgentPIDs(for: client, runID: runID)
        XCTAssertEqual(successorPIDs, [12345], "Delayed original registration/clear cannot change a successor's reused PID")
        let successorRetained = await successor.retainRoutingCleanup(successorCleanup)
        XCTAssertTrue(successorRetained)
        let wrongIncarnationHandoff = await adapter.retainRoutingCleanup(successorCleanup)
        XCTAssertFalse(wrongIncarnationHandoff, "Matching numeric IDs cannot transfer cleanup from a reopened route")
        await runtime.shutdown()
        await runtime.shutdown()
        XCTAssertTrue(originalCleanup.isConsumed)
        XCTAssertFalse(successorCleanup.isConsumed)
        let survivingPolicy = await manager.debugRunPolicyState(for: runID)
        XCTAssertEqual(survivingPolicy?.restrictedTools, ["edit_file"])
        let lateHandoff = await adapter.retainRoutingCleanup(successorCleanup)
        XCTAssertFalse(lateHandoff)
        await successorRuntime.shutdown()
        XCTAssertTrue(successorCleanup.isConsumed)
        let finalPolicy = await manager.debugRunPolicyState(for: runID)
        XCTAssertNil(finalPolicy)
        let finalPIDs = await manager.debugExpectedAgentPIDs(for: client, runID: runID)
        XCTAssertTrue(finalPIDs.isEmpty)
    }

    func testRepoPromptPermissionAutoApprovalAndAllowPayloadPreserveToolUseID() throws {
        let repoPromptPayload: [String: Any] = [
            "tool_name": "mcp__RepoPromptCE__read_file",
            "tool_use_id": "toolu_read_1",
            "input": ["path": "Sources/App.swift"],
            "permission_suggestions": [["type": "tool", "name": "mcp__RepoPromptCE__read_file"]]
        ]

        let match = try XCTUnwrap(ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
            toolName: "mcp__RepoPromptCE__read_file",
            requestPayload: repoPromptPayload
        ))
        XCTAssertEqual(match.source, MCPIntegrationHelper.RepoPromptPermissionAutoApprovalMatch.Source.topLevelToolName.rawValue)
        XCTAssertEqual(match.normalizedToolName, "read_file")

        let allowOnce = ClaudeNativeProcessSessionController.allowPermissionResponsePayload(pendingRequest: repoPromptPayload)
        XCTAssertEqual(allowOnce["behavior"] as? String, "allow")
        XCTAssertEqual(allowOnce["toolUseID"] as? String, "toolu_read_1")
        XCTAssertNil(allowOnce["updatedPermissions"])
        XCTAssertEqual((allowOnce["updatedInput"] as? [String: Any])?["path"] as? String, "Sources/App.swift")

        // A RepoPrompt permission suggestion must not authorize a different actual invocation.
        XCTAssertNil(ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
            toolName: "Bash",
            requestPayload: [
                "permission_suggestions": [["rules": [["toolName": "mcp__RepoPromptCE__read_file"]]]]
            ]
        ))

        for (tool, operation) in [
            ("agent_session_link", "list"),
            ("self_compact", "context"),
            ("manage_worktree", "list")
        ] {
            let toolUseID = "toolu_\(tool)"
            let qualifiedTool = "mcp__RepoPromptCE__\(tool)"
            let payload: [String: Any] = [
                "tool_name": qualifiedTool,
                "tool_use_id": toolUseID,
                "input": ["op": operation]
            ]
            XCTAssertNil(ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
                toolName: tool,
                requestPayload: ["tool_name": tool, "input": ["op": operation]]
            ), "bare top-level name without provenance: \(tool)")
            let match = ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
                toolName: qualifiedTool,
                requestPayload: payload
            )
            XCTAssertEqual(match?.source, MCPIntegrationHelper.RepoPromptPermissionAutoApprovalMatch.Source.topLevelToolName.rawValue, tool)
            XCTAssertEqual(match?.normalizedToolName, tool, tool)

            let response = ClaudeNativeProcessSessionController.allowPermissionResponsePayload(pendingRequest: payload)
            XCTAssertEqual(response["behavior"] as? String, "allow", tool)
            XCTAssertEqual(response["toolUseID"] as? String, toolUseID, tool)
            XCTAssertEqual((response["updatedInput"] as? [String: Any])?["op"] as? String, operation, tool)
            XCTAssertNil(response["updatedPermissions"], tool)
        }

        let metadataMatch = ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
            toolName: "",
            requestPayload: ["server_name": "RepoPromptCE"]
        )
        XCTAssertEqual(metadataMatch?.source, MCPIntegrationHelper.RepoPromptPermissionAutoApprovalMatch.Source.serverIdentifier.rawValue)
        XCTAssertEqual(metadataMatch?.serverIdentifier, "RepoPromptCE")
        XCTAssertNil(metadataMatch?.normalizedToolName)

        XCTAssertNil(ClaudeNativeSessionAppHost().repoPromptPermissionMatch(
            toolName: "Bash",
            requestPayload: ["input": ["command": "rm -rf /tmp/example"]]
        ))
    }

    /// Issue #1243: a bare RepoPrompt tool name in request metadata must not auto-approve a
    /// request that another MCP server owns. Codex elicitation/permission auto-accept uses the
    /// same matcher with `requestToolName: nil`, so a nil match means Codex does not auto-accept.
    func testRepoPromptPermissionAutoApprovalRequiresRepoPromptProvenance() {
        let toolNames = MCPDomainToolCatalog.orderedToolNames
        XCTAssertTrue(toolNames.contains("manage_worktree"))
        XCTAssertTrue(toolNames.contains("agent_session_link"))
        XCTAssertTrue(toolNames.contains("self_compact"))

        for tool in toolNames {
            let foreignPayloads: [[String: Any]] = [
                ["serverName": "OtherServer", "request": ["_meta": ["tool_title": tool]]],
                ["server_name": "OtherServer", "name": tool],
                ["request": ["_meta": ["connector_name": "OtherServer", "tool_title": tool]]],
                ["serverName": "OtherServer", "request": ["_meta": ["tool_title": "mcp__RepoPromptCE__\(tool)"]]],
                ["serverName": "OtherServer", "tool_name": tool]
            ]
            for payload in foreignPayloads {
                XCTAssertNil(
                    MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(requestToolName: nil, requestPayload: payload),
                    "foreign server payload must not match: \(tool) \(payload)"
                )
                XCTAssertNil(
                    MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(requestToolName: tool, requestPayload: payload),
                    "foreign server payload must not match with top-level name: \(tool)"
                )
            }

            // Bare nested names without any server provenance do not auto-approve.
            XCTAssertNil(MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["request": ["_meta": ["tool_title": tool]]]
            ), tool)
            // Free-text descriptions are not tool-name candidates.
            XCTAssertNil(MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["request": ["_meta": ["tool_description": "mcp__RepoPromptCE__\(tool)"]]]
            ), tool)

            // Positive controls: RepoPrompt server identifier or a server-prefixed name.
            let serverMatch = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["serverName": "RepoPromptCE", "request": ["_meta": ["tool_title": tool]]]
            )
            XCTAssertEqual(serverMatch?.source, .nestedToolName, tool)
            XCTAssertEqual(serverMatch?.normalizedToolName, tool, tool)

            let connectorMatch = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["request": ["_meta": ["connector_name": "RepoPromptCE", "tool_title": tool]]]
            )
            XCTAssertEqual(connectorMatch?.normalizedToolName, tool, tool)

            let prefixedMatch = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["request": ["_meta": ["tool_title": "mcp__RepoPromptCE__\(tool)"]]]
            )
            XCTAssertEqual(prefixedMatch?.source, .nestedToolName, tool)

            let grokMatch = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                requestToolName: nil,
                requestPayload: ["serverName": "RepoPromptCEGrokRuntime", "name": tool]
            )
            XCTAssertNotNil(grokMatch, tool)

            // Look-alike server names that merely contain the RepoPrompt server name are foreign.
            for lookAlike in ["NotRepoPromptCE", "RepoPromptCE-evil", "evil.repopromptce", "RepoPromptCEX"] {
                XCTAssertNil(MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
                    requestToolName: nil,
                    requestPayload: ["serverName": lookAlike, "request": ["_meta": ["tool_title": tool]]]
                ), "\(lookAlike) \(tool)")
            }
        }

        XCTAssertTrue(MCPIntegrationHelper.isRepoPromptServerIdentifier(" repopromptce "))
        XCTAssertTrue(MCPIntegrationHelper.isRepoPromptServerIdentifier("RepoPromptCEGrokRuntime"))
        XCTAssertFalse(MCPIntegrationHelper.isRepoPromptServerIdentifier("NotRepoPromptCE"))
        XCTAssertFalse(MCPIntegrationHelper.isRepoPromptServerIdentifier("RepoPromptCE MCP Server"))
    }

    /// Issue #1243 review follow-ups: display labels, permission suggestions, foreign qualified
    /// actual tool names, and server-field aliases must not grant RepoPrompt provenance.
    func testRepoPromptPermissionAutoApprovalRejectsLabelAndSuggestionProvenance() {
        func match(_ toolName: String?, _ payload: [String: Any]) -> MCPIntegrationHelper.RepoPromptPermissionAutoApprovalMatch? {
            MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(requestToolName: toolName, requestPayload: payload)
        }

        // Unanchored / look-alike labels.
        for title in [
            "RepoPromptCE-evil: git",
            "RepoPromptCE anything: manage_worktree",
            "Other RepoPromptCE MCP Server: git",
            "Unrelated operation (RepoPromptCE MCP Server)",
            "printf '(RepoPromptCE MCP Server)'"
        ] {
            XCTAssertNil(match(title, ["toolCall": ["title": title, "kind": "execute"], "title": title]), title)
        }

        // Anchored labels naming a catalog tool still match.
        XCTAssertEqual(match("read_file (RepoPromptCE MCP Server)", [:])?.normalizedToolName, "read_file")
        XCTAssertEqual(match("RepoPromptCE: git", [:])?.normalizedToolName, "git")
        XCTAssertEqual(match("RepoPromptCE MCP Server: git", [:])?.normalizedToolName, "git")

        // Foreign qualified actual tool cannot borrow a RepoPrompt suggestion or nested name.
        XCTAssertNil(match("mcp__OtherServer__delete_files", [
            "tool_name": "mcp__OtherServer__delete_files",
            "permission_suggestions": [["rules": [["toolName": "mcp__RepoPromptCE__git"]]]]
        ]))
        XCTAssertNil(match("mcp__OtherServer__delete_files", [
            "request": ["_meta": ["tool_title": "mcp__RepoPromptCE__git"]]
        ]))
        XCTAssertNil(match(nil, [
            "name": "mcp__OtherServer__git",
            "request": ["_meta": ["tool_title": "mcp__RepoPromptCE__git"]]
        ]))

        // Server-field aliases recognized by the Codex parser also veto.
        for key in ["mcpServerName", "mcp_server_name"] {
            XCTAssertNil(match(nil, [key: "OtherServer", "request": ["_meta": ["tool_title": "mcp__RepoPromptCE__git"]]]), key)
            XCTAssertNil(match(nil, ["request": [key: "OtherServer", "_meta": ["tool_title": "mcp__RepoPromptCE__git"]]]), key)
            XCTAssertNotNil(match(nil, [key: "RepoPromptCE", "request": ["_meta": ["tool_title": "git"]]]), key)
        }
    }

    func testCodexMCPElicitationAutoAcceptRequiresRepoPromptProvenance() {
        // Reported shape and flattened upstream shape from a foreign server.
        XCTAssertFalse(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "serverName": "OtherServer",
            "request": ["_meta": ["tool_title": "manage_worktree"]]
        ]))
        XCTAssertFalse(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "serverName": "OtherServer",
            "_meta": ["tool_title": "git"],
            "message": "Allow git?"
        ]))
        XCTAssertFalse(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "request": ["_meta": ["tool_title": "git"]]
        ]))
        // Genuine RepoPrompt elicitation still auto-accepts.
        XCTAssertTrue(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "serverName": "RepoPromptCE",
            "request": ["_meta": ["tool_title": "manage_worktree"]]
        ]))
        XCTAssertTrue(CodexNativeSessionController.isRepoPromptMCPElicitationRequest(params: [
            "serverName": "RepoPromptCE",
            "message": "Approve?"
        ]))
    }
}

@MainActor
final class ClaudeUsageSetupTests: XCTestCase {
    func testSetupAndCollectionFollowUsageLimitsDisplayToggle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ClaudeUsageSetupTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json")))
        settings.setUsageLimitsDisplayEnabled(false)
        var source: ClaudeCLIUsageSource?
        let runtime = ProviderQuotaRuntime(
            accountIDProvider: { nil },
            managedAuthTransitions: { AsyncStream { $0.finish() } },
            settingsStore: settings,
            claudeSourceFactory: { readConsent, advisoryConsent in
                let value = ClaudeCLIUsageSource(root: root.appendingPathComponent("usage"), collect: { _, _ in
                    try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":4}}}"#.utf8)))
                }, consentProvider: readConsent, advisoryConsentProvider: advisoryConsent, setupCommandProvider: { "/usr/bin/false" })
                source = value
                return value
            }
        )
        let action = ClaudeUsageSetupAction()
        let connectedSource = try XCTUnwrap(source)

        // While Overview's usage toggle is off, neither setup nor collection is allowed.
        await action.open(prepare: { try await runtime.prepareClaudeUsageSetup() }, launch: { _ in XCTFail("Disabled usage opened Terminal") })
        XCTAssertNotNil(action.error)
        do {
            _ = try await connectedSource.read(.init(userInitiated: true))
            XCTFail("Disabled usage authorized collection")
        } catch { XCTAssertEqual(error as? ProviderQuotaReadError, .needsConsent) }

        // Turning on Overview's single switch authorizes both setup helper and collection.
        settings.setUsageLimitsDisplayEnabled(true)
        runtime.applyAcquisitionConsent()
        var launched: URL?
        await action.open(prepare: { try await runtime.prepareClaudeUsageSetup() }, launch: { launched = $0 })
        XCTAssertNil(action.error)
        let script = try XCTUnwrap(launched)
        XCTAssertEqual(action.script, script)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: script.path))
        XCTAssertTrue(try String(contentsOf: script, encoding: .utf8).contains("'--tools' ''"))

        try await runtime.completeClaudeUsageSetup()
        let reading = try await connectedSource.read(.init(userInitiated: true))
        XCTAssertFalse(reading.buckets.isEmpty)

        let profile = ClaudeUsageCredentialProfile.current().id
        settings.setClaudeBalancingRefreshGrant(ClaudeCLIUsageGrant(credentialProfileID: profile, grantedAt: Date()))
        XCTAssertFalse(settings.claudeAdvisoryReadAllowed(profileID: profile))
        settings.setUsageBalancingEnabled(true)
        XCTAssertTrue(settings.claudeAdvisoryReadAllowed(profileID: profile))
        XCTAssertFalse(settings.claudeAdvisoryReadAllowed(profileID: "/unrelated"))
        settings.setClaudeBalancingRefreshGrant(nil)
        do {
            _ = try await connectedSource.read(.init(userInitiated: false, isAdvisory: true))
            XCTFail("The display switch alone authorized an advisory read")
        } catch { XCTAssertEqual(error as? ProviderQuotaReadError, .needsConsent) }

        // Turning Overview's switch back off immediately blocks setup and clears stale command.
        settings.setUsageLimitsDisplayEnabled(false)
        runtime.applyAcquisitionConsent()
        await action.open(prepare: { try await runtime.prepareClaudeUsageSetup() }, launch: { _ in XCTFail("Disabled usage opened Terminal") })
        XCTAssertNotNil(action.error)
        XCTAssertNil(action.manualCommand, "Do not retain a runnable command after turning off usage")
    }

    func testDisablingUsageForgetsCachedClaudeStatisticsBeforeReenable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ClaudeCacheRevocation.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json")))
        let existing = try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":14}}}"#.utf8)))
        let replacement = try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":84}}}"#.utf8)))
        let profile = ClaudeUsageCredentialProfile.current()
        // Settings creates its parent with ordinary permissions. The usage cache owns a private directory.
        let usageRoot = root.appendingPathComponent("usage", isDirectory: true)
        let cache = ClaudeCLIUsageCache(root: usageRoot)
        try cache.save(existing, profileID: profile.id)
        XCTAssertTrue(settings.usageLimitsDisplayEnabled())
        var source: ClaudeCLIUsageSource?
        let runtime = ProviderQuotaRuntime(
            accountIDProvider: { nil },
            managedAuthTransitions: { AsyncStream { $0.finish() } },
            settingsStore: settings,
            claudeSourceFactory: { readConsent, advisoryConsent in
                let value = ClaudeCLIUsageSource(root: usageRoot, collect: { _, _ in replacement }, consentProvider: readConsent, advisoryConsentProvider: advisoryConsent)
                source = value
                return value
            }
        )
        let connected = try XCTUnwrap(source)
        let before = await connected.cachedSnapshot()
        XCTAssertEqual(before, existing.snapshot(profileID: profile.id))
        settings.setUsageLimitsDisplayEnabled(false)
        runtime.applyAcquisitionConsent()
        try await AsyncTestWait.waitUntil("Claude cache removed after disabling usage") {
            !FileManager.default.fileExists(atPath: usageRoot.appendingPathComponent("cache.json").path)
        }
        settings.setUsageLimitsDisplayEnabled(true)
        runtime.applyAcquisitionConsent()
        let after = await connected.cachedSnapshot()
        XCTAssertNil(after)
        let refreshed = try await connected.read(.init(userInitiated: true))
        XCTAssertEqual(refreshed, replacement.snapshot(profileID: profile.id))
        let recached = await connected.cachedSnapshot()
        XCTAssertEqual(recached, refreshed)
        withExtendedLifetime(runtime) {}
    }

    func testAdvisoryRevalidatesGrantAfterCollectionBeforeCaching() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = ClaudeUsageCredentialProfile.current()
        let consent = OneUseConsent(profileID: profile.id)
        let source = ClaudeCLIUsageSource(root: root, collect: { _, _ in
            try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":7}}}"#.utf8)))
        }, consentProvider: { profile.id }, advisoryConsentProvider: { await consent.next() })
        do {
            _ = try await source.read(.init(userInitiated: false, isAdvisory: true))
            XCTFail("A withdrawn advisory grant was replaced by display consent")
        } catch { XCTAssertEqual(error as? ProviderQuotaReadError, .needsConsent) }
        let cached = await source.cachedSnapshot()
        XCTAssertNil(cached)
        let display = try await source.read(.init(userInitiated: false))
        XCTAssertFalse(display.buckets.isEmpty)
    }

    func testCancellationDuringFinalConsentCheckCannotRepopulateCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = ClaudeUsageCredentialProfile.current()
        let consent = OneUseConsent(profileID: profile.id)
        let source = ClaudeCLIUsageSource(root: root, collect: { _, _ in
            try XCTUnwrap(ClaudeCLIUsageRecord.extract(Data(#"{"rate_limits":{"five_hour":{"used_percentage":7}}}"#.utf8)))
        }, consentProvider: {
            if await consent.next() == nil { withUnsafeCurrentTask { $0?.cancel() } }
            return profile.id
        })
        let read = Task { try await source.read(.init(userInitiated: false)) }
        do {
            _ = try await read.value
            XCTFail("A cancelled read survived final validation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("cache.json").path))
    }

    func testTerminalFailureRetainsCopyableQuotedManualCommandAndSuccessClearsError() async throws {
        let action = ClaudeUsageSetupAction()
        let script = URL(fileURLWithPath: "/fixture/helper's folder/Set up Claude usage.command")
        await action.open(prepare: { script }, launch: { _ in throw NSError(domain: "Terminal", code: 42, userInfo: [NSLocalizedDescriptionKey: "Automation denied"]) })
        XCTAssertTrue(try XCTUnwrap(action.error).contains("Automation denied"))
        XCTAssertEqual(action.manualCommand, "/bin/zsh '/fixture/helper'\\''s folder/Set up Claude usage.command'")
        await action.open(prepare: { script }, launch: { XCTAssertEqual($0, script) })
        XCTAssertNil(action.error)
        XCTAssertFalse(action.isOpening)
    }

    func testPreparationFailureNeverLaunchesOrOffersStaleCommand() async {
        let action = ClaudeUsageSetupAction()
        action.script = URL(fileURLWithPath: "/stale/setup.command")
        await action.open(prepare: { throw ProviderQuotaReadError.needsConsent }, launch: { _ in XCTFail("No authorized setup script") })
        XCTAssertNil(action.manualCommand)
        XCTAssertEqual(action.error, ProviderQuotaReadError.needsConsent.message)
        XCTAssertFalse(action.isOpening)
    }

    func testMissingCLIProvidesPreparationFailureWithoutLaunching() async {
        let profile = ClaudeUsageCredentialProfile.current()
        let source = ClaudeCLIUsageSource(consentProvider: { profile.id }, setupCommandProvider: { "not-an-executable" })
        do {
            _ = try await source.prepareSetup()
            XCTFail("Missing CLI accepted")
        } catch { XCTAssertEqual(error as? ProviderQuotaReadError, .cliUnavailable) }
    }

    func testSetupRevalidatesConsentAfterPreparingFiles() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = ClaudeUsageCredentialProfile.current()
        let consent = OneUseConsent(profileID: profile.id)
        let source = ClaudeCLIUsageSource(root: root, consentProvider: { await consent.next() }, setupCommandProvider: { "/usr/bin/false" })
        let action = ClaudeUsageSetupAction()
        await action.open(prepare: { try await source.prepareSetup() }, launch: { _ in XCTFail("Revoked consent launched setup") })
        XCTAssertEqual(action.error, ProviderQuotaReadError.needsConsent.message)
        XCTAssertNil(action.manualCommand)
    }

    private actor OneUseConsent {
        let profileID: String
        var calls = 0
        init(profileID: String) {
            self.profileID = profileID
        }

        func next() -> String? {
            calls += 1
            return calls == 1 ? profileID : nil
        }
    }
}

final class ClaudeNativeRunnerSettlementTests: XCTestCase {
    @MainActor
    func testGroupedCompletionTraversesRealRunnerConsumer() async throws {
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let session = harness.makeSession(agent: .claudeCode)
        harness.host.test_installLiveSession(session)
        let runID = UUID()
        session.installRunID(runID)
        session.runState = .running
        let owner = session.beginRunAttempt(source: "correlation-consumer-test")
        let b = UUID(), c = UUID(), d = UUID()
        session.claudeExpectedTurnIDs = [b, c, d]
        let runner = try ClaudeIntegratedAgentModeRunner(claudeCoordinator: harness.host.claudeCoordinator, hooks: XCTUnwrap(harness.hooks), terminalCommitBarrier: AgentRunTerminalCommitBarrier())
        let partial = await runner.testConsumeTurnStatus([.turnsCompleted(turnIDs: [b, c], status: .completed)], session: session, runID: runID, owner: owner)
        XCTAssertNotEqual(partial, .completed)
        XCTAssertEqual(session.claudeExpectedTurnIDs, [d])
        let terminal = await runner.testConsumeTurnStatus([.turnsCompleted(turnIDs: [d], status: .completed)], session: session, runID: runID, owner: owner)
        XCTAssertEqual(terminal, .completed)
    }

    @MainActor
    func testRunnerRetainsStrongestUnprotectedOutcomeAcrossCompletionOrders() async throws {
        typealias Status = NativeAgentRuntimeTurnStatus
        let cases: [(Status, Status, Status)] = [
            (.failed, .completed, .failed), (.completed, .failed, .failed),
            (.cancelled, .completed, .cancelled), (.completed, .cancelled, .cancelled),
            (.failed, .cancelled, .failed), (.cancelled, .failed, .failed)
        ]
        for (first, second, expected) in cases {
            let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
            let session = harness.makeSession(agent: .claudeCode)
            harness.host.test_installLiveSession(session)
            let runID = UUID()
            session.installRunID(runID)
            session.runState = .running
            let owner = session.beginRunAttempt(source: "mixed-outcome-consumer-test")
            let b = UUID(), c = UUID()
            session.claudeExpectedTurnIDs = [b, c]
            let runner = try ClaudeIntegratedAgentModeRunner(claudeCoordinator: harness.host.claudeCoordinator, hooks: XCTUnwrap(harness.hooks), terminalCommitBarrier: AgentRunTerminalCommitBarrier())
            let actual = await runner.testConsumeTurnStatus([
                .turnsCompleted(turnIDs: [b], status: first),
                .turnsCompleted(turnIDs: [c], status: second)
            ], session: session, runID: runID, owner: owner)
            switch (actual, expected) {
            case (.failed, .failed), (.cancelled, .cancelled): break
            default: XCTFail("Outcomes \(first), \(second) must settle as \(expected), not \(actual)")
            }
            XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty, "One consumer invocation must settle both inputs")
        }
    }

    @MainActor
    func testRunnerExcludesProtectedPredecessorOutcomesFromAggregate() async throws {
        let predecessorStatuses: [NativeAgentRuntimeTurnStatus] = [.failed, .cancelled]
        for explicitlyProtected in [true, false] {
            for predecessorStatus in predecessorStatuses {
                let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
                let session = harness.makeSession(agent: .claudeCode)
                harness.host.test_installLiveSession(session)
                let runID = UUID()
                session.installRunID(runID)
                session.runState = .running
                let owner = session.beginRunAttempt(source: "protected-outcome-consumer-test")
                let predecessor = UUID(), b = UUID(), c = UUID()
                session.claudeExpectedTurnIDs = [predecessor, b, c]
                if explicitlyProtected { session.claudeSupersedingProtectedTurnIDs = [predecessor] }
                session.pendingSupersedingTurnCompletions = 1
                let runner = try ClaudeIntegratedAgentModeRunner(claudeCoordinator: harness.host.claudeCoordinator, hooks: XCTUnwrap(harness.hooks), terminalCommitBarrier: AgentRunTerminalCommitBarrier())
                let actual = await runner.testConsumeTurnStatus([
                    .turnsCompleted(turnIDs: [predecessor], status: predecessorStatus),
                    .turnsCompleted(turnIDs: [b], status: .completed),
                    .turnsCompleted(turnIDs: [c], status: .completed)
                ], session: session, runID: runID, owner: owner)
                if case .completed = actual {} else {
                    XCTFail("Protected predecessor \(predecessorStatus) must not poison successful replacements")
                }
                XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
                XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.isEmpty)
                XCTAssertEqual(session.pendingSupersedingTurnCompletions, 0)
            }
        }
    }

    @MainActor
    func testRunnerSettlesGroupBeforeTerminalDecision() {
        let b = UUID(), c = UUID(), d = UUID()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.claudeExpectedTurnIDs = [b, c, d]
        XCTAssertEqual(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([b, c], session: session), false)
        XCTAssertEqual(session.claudeExpectedTurnIDs, [d])
        XCTAssertEqual(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([c, d], session: session), true)
        session.claudeExpectedTurnIDs = [b, c]
        session.claudeSupersedingProtectedTurnIDs = [b]
        session.pendingSupersedingTurnCompletions = 1
        XCTAssertEqual(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([b, c], session: session), true)
        XCTAssertEqual(session.pendingSupersedingTurnCompletions, 0)
        XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
        XCTAssertNil(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([b], session: session))
        session.claudeExpectedTurnIDs = [b, c]
        XCTAssertEqual(ClaudeIntegratedAgentModeRunner.settleCompletedTurnIDs([b], session: session, waitForAllUnprotected: false), true, "Legacy settlement keeps its prior first-unprotected boundary")
    }
}

@MainActor
final class ClaudeNativeProviderTurnLifecycleTests: XCTestCase {
    private struct Fixture {
        let harness: AgentSessionLinkRunnerHarness
        let session: AgentTabSession
        let controller: ClaudeNativeProcessSessionController
        let listener: ClaudeControllerEventListener
    }

    private func fixture(
        mcp: Bool = false,
        config: ClaudeCodeAgentConfig = .discovery(commandName: "/usr/bin/false"),
        write: @escaping @Sendable (Data) throws -> Void = { _ in }
    ) async throws -> Fixture {
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let session = harness.host.session(for: UUID())
        // A live provider conversation already has a persistent runtime writer, whether or
        // not its turn is MCP-controlled. Unbound local creation is covered separately.
        let persistentSessionID = UUID()
        XCTAssertNil(harness.host.runtimeSessionStore.bindingRejection(persistentSessionID, on: session))
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: persistentSessionID, workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertNotNil(try harness.host.runtimeCommand(sessionID: persistentSessionID))
        let controlledSessionID = mcp ? persistentSessionID : nil
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        session.runState = .completed
        let runID = UUID()
        session.installRunID(runID)
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: runID, tabID: session.tabID, windowID: 1, workspacePath: nil,
            config: config
        )
        await controller.test_installConfigurationTransport(write: write)
        session.claudeController = controller
        if let id = controlledSessionID {
            let registration = await AgentRunSessionStore.register(sessionID: id)
            session.mcpControlContext = try .init(
                sessionID: id,
                activationID: UUID(),
                writerIdentity: controlWriterIdentity(for: session),
                registration: registration,
                currentEpoch: nil,
                preparedEpoch: nil,
                pendingEpochTransition: nil,
                originatingConnectionID: nil,
                interactionTransport: .mcp(sessionID: id, originatingConnectionID: nil),
                suppressUserNotifications: true,
                forceAutoEditEnabled: false,
                autoEditEnabledBeforeOverride: false,
                taskLabelKind: .pair, autoEditOverride: nil
            )
        }
        let installed = await harness.host.claudeCoordinator.test_installEventListener(for: session)
        let listener = try XCTUnwrap(installed)
        try await feed(["type": "system", "subtype": "init", "claude_code_version": "2.1.292", "capabilities": ["msg_lifecycle_v1"]], controller)
        return Fixture(harness: harness, session: session, controller: controller, listener: listener)
    }

    private func cleanup(_ fixture: Fixture) async {
        await fixture.harness.host.claudeCoordinator.shutdownClaudeSession(fixture.session)
        if let context = fixture.session.mcpControlContext { await AgentRunSessionStore.cleanup(registration: context.registration) }
        fixture.harness.host.mcpRuntime.test_afterEpochBegan = nil
    }

    private func feed(_ payload: [String: Any], _ controller: ClaudeNativeProcessSessionController) async throws {
        try await controller.test_receiveConfigurationResponseLine(JSONSerialization.data(withJSONObject: payload))
    }

    private func assistant(_ text: String) -> [String: Any] {
        ["type": "assistant", "message": ["id": UUID().uuidString, "role": "assistant", "content": [["type": "text", "text": text]]]]
    }

    private func result(_ text: String = "done") -> [String: Any] {
        ["type": "result", "subtype": "success", "result": text, "usage": ["input_tokens": 5, "output_tokens": 7]]
    }

    private func until(_ message: String, timeout: Duration = .seconds(5), _ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !predicate(), ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertTrue(predicate(), message)
    }

    func testTwoProviderAttemptsKeepProcessAndPublishRelatedEpochsWithoutUserRows() async throws {
        let f = try await fixture(mcp: true)
        let runID = f.session.runID
        var epochs: [AgentRunTurnEpoch] = []
        for index in 0 ..< 2 {
            try await feed(assistant("provider-\(index)"), f.controller)
            await until("provider work adopts") { f.session.runState == .running }
            let owner = try XCTUnwrap(f.session.activeRunOwnership)
            try epochs.append(XCTUnwrap(owner.turnEpoch))
            XCTAssertEqual(f.session.runID, runID)
            XCTAssertEqual(f.session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens, 0)
            XCTAssertFalse(f.session.items.contains { $0.kind == .user })
            if case .none = f.session.terminalAnchor(for: owner) {} else { XCTFail("Pure provider attempt has no user anchor") }
            try await feed(result("provider-final-\(index)"), f.controller)
            await until("terminal publication completes") { f.session.runState == .completed && !f.session.runLifecycle.terminalCommitInProgress }
            guard case .accepted = f.session.runLifecycle.lastTerminalPublicationResult else { XCTFail("Epoch must accept exactly one terminal")
                break
            }
            XCTAssertNil(f.session.agentTask)
            XCTAssertTrue(f.session.pendingTurnRuntimeAnchors.isEmpty)
        }
        XCTAssertEqual(epochs.count, 2)
        XCTAssertNotEqual(epochs.first?.id, epochs.last?.id)
        XCTAssertEqual(epochs.map(\.transitionKind), [.relatedFollowUp, .relatedFollowUp])
        XCTAssertEqual(epochs.first?.continuityGeneration, epochs.last?.continuityGeneration)
        XCTAssertTrue(f.session.items.contains { $0.text.contains("provider-final-0") })
        XCTAssertTrue(f.session.items.contains { $0.text.contains("provider-final-1") })
        XCTAssertFalse(f.listener.isBusy)
        await cleanup(f)
    }

    func testFinalOnlyProviderReplyDoesNotReplaceCompletedAssistant() async throws {
        let f = try await fixture()
        f.session.appendItem(.user("earlier question", sequenceIndex: f.session.nextSequenceIndex))
        let previous = AgentChatItem.assistant("earlier answer", sequenceIndex: f.session.nextSequenceIndex)
        f.session.appendItem(previous)
        let providerInput = UUID()
        try await feed(["type": "command_lifecycle", "state": "started", "command_uuid": providerInput.uuidString], f.controller)
        await until("provider turn is adopted") { f.session.runState == .running }
        try await feed([
            "type": "result", "subtype": "success", "result": "new provider answer",
            "user_message_uuid": providerInput.uuidString
        ], f.controller)
        await until("provider attempt completes") { f.session.runState == .completed && f.session.agentTask == nil }
        XCTAssertEqual(f.session.items.first(where: { $0.id == previous.id })?.text, previous.text)
        XCTAssertEqual(f.session.items.count(where: { $0.kind == .user }), 1)
        let answers = f.session.items.filter { $0.kind == .assistant }
        XCTAssertEqual(answers.count, 2)
        XCTAssertNotEqual(answers.last?.id, previous.id)
        XCTAssertEqual(answers.last?.text, "new provider answer")
        await cleanup(f)
    }

    func testApprovalFirstAdoptsBeforePermissionAndStopRetiresListener() async throws {
        let f = try await fixture(config: .agentMode(commandName: "/usr/bin/false", permissionMode: "default"))
        try await feed(["type": "control_request", "request_id": "permission-first", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]], f.controller)
        await until("Approval-first cannot hang invisibly") { f.session.runState == .waitingForApproval }
        if case let .claudeControl(receipt) = f.session.pendingApproval?.requestID {
            XCTAssertNotNil(UUID(uuidString: receipt))
        } else { XCTFail("Expected an opaque Claude approval response receipt") }
        XCTAssertEqual(f.session.pendingApproval?.itemID, "permission-first")
        XCTAssertNotNil(f.session.activeRunOwnership)
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID, completion: .terminalTeardownCompleted)
        XCTAssertEqual(f.session.runState, .cancelled)
        XCTAssertNil(f.session.claudeController)
        XCTAssertNil(f.listener.subscription)
        XCTAssertFalse(f.listener.isBusy)
        try await feed(assistant("late"), f.controller)
        XCTAssertEqual(f.session.runState, .cancelled)
        await cleanup(f)
    }

    func testMCPSafeDefaultsRejectsClaudeSessionGrantAndAllowsOneRequest() async throws {
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        let f = try await fixture(mcp: true, config: .agentMode(commandName: "/usr/bin/false", permissionMode: "default"), write: { writes.append($0) })
        f.session.permissionProfile = .mcpSafeDefaults
        func permission(_ id: String) -> [String: Any] {
            ["type": "control_request", "request_id": id, "request": [
                "subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"],
                "permission_suggestions": [["type": "addRules", "destination": "userSettings"]]
            ]]
        }
        try await feed(permission("first"), f.controller)
        await until("First request is presented for approval") { f.session.pendingApproval?.itemID == "first" }
        let first = try XCTUnwrap(f.session.pendingApproval)
        let host = f.harness.host
        let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
        let interaction = try XCTUnwrap(host.mcpRuntime.mcpPendingInteraction(for: f.session))
        XCTAssertEqual(interaction.id, first.id)
        XCTAssertEqual(interaction.options.map(\.label), ["accept", "decline", "cancel"])
        let command = try XCTUnwrap(host.runtimeCommand(sessionID: sessionID))
        XCTAssertFalse(host.interactionRuntime.submitApprovalDecision(
            command: command, requestID: first.id, decision: .acceptForSession, rememberExplicitSessionApproval: true
        ))
        XCTAssertEqual(f.session.pendingApproval?.id, first.id)
        XCTAssertEqual(writes.count, 0)

        let dispatch = try await host.mcpResolvePendingInteraction(
            sessionID: sessionID, interactionID: first.id,
            payload: .init(
                suppliedArgumentNames: ["response"], text: "accept", skip: false,
                responseArgument: .scalar("accept"), amendment: nil, answersByQuestionID: [:]
            )
        )
        XCTAssertNil(dispatch)
        await until("Provider receives the one-time decision") { writes.count == 1 }
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let envelope = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(envelope["request_id"] as? String, "first")
        let response = try XCTUnwrap(envelope["response"] as? [String: Any])
        XCTAssertEqual(response["behavior"] as? String, "allow")
        XCTAssertNil(response["updatedPermissions"])

        try await feed(permission("second"), f.controller)
        await until("Same tool still needs a fresh approval") { f.session.pendingApproval?.itemID == "second" }
        XCTAssertEqual(writes.count, 1, "Safe Defaults must not remember the tool locally")
        await cleanup(f)
    }

    func testNoiseSubagentsAndReconnectWithoutReplayDoNotCreateAttempts() async throws {
        let f = try await fixture()
        let historical = AgentChatItem.error("persisted history", sequenceIndex: f.session.nextSequenceIndex)
        f.session.appendItem(historical)
        var child = assistant("child")
        child["parent_tool_use_id"] = "parent-tool"
        for frame in [child, ["type": "system", "subtype": "task_notification"], ["type": "system", "subtype": "task_progress"], ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "orphan", "content": "tool output"]]]]] {
            try await feed(frame, f.controller)
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertEqual(f.session.items.map(\.id), [historical.id])
        let repeated = await f.harness.host.claudeCoordinator.test_installEventListener(for: f.session)
        XCTAssertTrue(repeated === f.listener)
        await f.controller.resetEventsStreamForNewRun()
        let replacement = await f.harness.host.claudeCoordinator.test_installEventListener(for: f.session)
        XCTAssertTrue(replacement === f.listener)
        XCTAssertEqual(f.session.items.map(\.id), [historical.id])
        try await feed(assistant("new live work"), f.controller)
        try await feed(result("new live work final"), f.controller)
        await until("Only live work is admitted") { f.session.lastTerminalCommitRevision != nil }
        XCTAssertEqual(f.session.items.count(where: { $0.text.contains("new live work") }), 1)
        await cleanup(f)
    }

    func testSameChunkTailSurvivesTerminalAndAttemptCancellationDoesNotKillReader() async throws {
        let f = try await fixture()
        try await feed(assistant("one"), f.controller)
        await until("first starts") { f.session.runState == .running }
        let first = f.session.activeRunOwnership
        // A single controller ingress hop leaves no runner scheduling opportunity between frames.
        let frames = try [result("one-final"), assistant("two"), result("two-final")].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        await f.controller.test_handleConfigurationStdoutChunk(frames)
        await until("next execution survives unread-tail handback") { f.session.lastTerminalCommitRevision?.ownership != first && f.session.lastTerminalCommitRevision != nil && f.session.runState == .completed }
        XCTAssertTrue(f.session.items.contains { $0.text.contains("one") })
        XCTAssertTrue(f.session.items.contains { $0.text.contains("two") })
        XCTAssertNil(f.listener.subscription)
        await cleanup(f)
    }

    func testConsumedProviderStartKeepsHostAttemptAliveThroughDeferredCompletion() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let providerID = UUID()
        var deliveredStart = false
        listener.test_onDelivery = { event in
            if case .providerTurnStarted = event { deliveredStart = true }
        }
        // The controller has already resolved A, but its completion is deferred until idle/fallback.
        await controller.emit(.stream(.init(type: "final_content", text: "host answer")))
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("U's start was consumed by A's inbox") { deliveredStart }
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("A's completion is consumed") { !session.claudeExpectedTurnIDs.contains(hostID) }
        XCTAssertTrue(session.runState.isActive, "U must retain an owner after A completes")
        await controller.emit(.approvalRequest(.init(
            requestID: .claudeControl("provider-approval"), method: "control/can_use_tool",
            kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
        )))
        await until("U's approval is presented") { session.runState == .waitingForApproval }
        XCTAssertEqual(session.pendingApproval?.requestID, .claudeControl("provider-approval"))
        await controller.emit(.stream(.init(type: "final_content", text: "provider output")))
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        await until("provider work settles once") { session.runState == .completed && session.agentTask == nil }
        XCTAssertTrue(session.items.contains { $0.kind == .assistant && $0.text == "host answer" })
        XCTAssertEqual(session.items.count(where: { $0.text.contains("provider output") }), 1)
        XCTAssertEqual(session.items.count(where: { $0.kind == .assistant }), 2)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testChainedConsumedProviderStartsKeepTheSameOwner() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        await controller.emit(.providerTurnStarted(turnID: firstProviderID))
        await until("first provider start is consumed") { session.claudeExpectedTurnIDs.contains(firstProviderID) }
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("host result is retained for provider work") { !session.claudeExpectedTurnIDs.contains(hostID) }
        XCTAssertTrue(session.runState.isActive)
        await controller.emit(.providerTurnStarted(turnID: secondProviderID))
        await until("second provider start is consumed") { session.claudeExpectedTurnIDs.contains(secondProviderID) }
        await controller.emit(.turnsCompleted(turnIDs: [firstProviderID], status: .completed))
        await until("first provider completion is consumed") { !session.claudeExpectedTurnIDs.contains(firstProviderID) }
        XCTAssertTrue(session.runState.isActive)
        await controller.emit(.stream(.init(type: "final_content", text: "second provider answer")))
        await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
        await until("second provider work settles") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.items.count(where: { $0.kind == .assistant && $0.text == "second provider answer" }), 1)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStaleManagedResourceAdmissionDoesNotRestoreTheLocalClaudeSibling() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let initial = AgentChatItem.user("host input", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(initial)
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: initial.text,
            initialMessageForRun: initial.text, attachments: [], initialUserItemID: initial.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let originalMessages = await controller.sentMessages
        h.host.storeDraftText(for: session.tabID, "private composer")
        let managedRow = AgentChatItem.user("managed recovery witness", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(managedRow)
        session.pendingClaudeSteeringInstructions.append(.init(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
            providerText: managedRow.text, attachments: [], taggedFileAttachments: [], draftText: "",
            optimisticUserItemID: managedRow.id, createdAt: Date(),
            runtimeInputAdmission: .init(isCurrent: { false }, ownsCleanup: { true })
        ))
        try queueSteer("healthy local sibling", in: session, service: service)
        session.pendingNonCodexUserInputTokenQueue = [11, 17]
        let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await session.claudeSteeringFlushTask?.task.value
        let sent = await controller.sentMessages
        XCTAssertEqual(sent, originalMessages + ["healthy local sibling"])
        XCTAssertEqual(h.host.draftRuntime.text(for: session.tabID), "private composer")
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertTrue(session.items.contains { $0.id == managedRow.id }, "The accepted managed row remains the recovery witness, never a composer draft")
        await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testWithdrawnClaudeFlushCannotRecoverOrClearItsReplacement() async throws {
        for releaseThrows in [false, true] {
            let (h, session, controller, _) = try await spyFixture()
            let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let originalOwner = try XCTUnwrap(session.activeRunOwnership)
            let originalMessages = await controller.sentMessages
            let firstGate = Gate(), secondGate = Gate()
            var waits = 0
            h.host.test_beforeACPToolIdleWait = {
                waits += 1
                if waits == 1 {
                    await firstGate.wait()
                    if releaseThrows { throw CancellationError() }
                } else {
                    await secondGate.wait()
                }
            }
            addTeardownBlock { @MainActor in
                firstGate.open()
                secondGate.open()
                h.host.test_beforeACPToolIdleWait = nil
                await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
                await h.host.claudeCoordinator.shutdownClaudeSession(session)
            }

            try queueSteer("withdrawn draft", in: session, service: service)
            session.pendingNonCodexUserInputTokenQueue = [17]
            let acceptedFirst = await service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(acceptedFirst)
            await until("first flush is held") { firstGate.isWaiting }
            let first = try XCTUnwrap(session.claudeSteeringFlushTask)
            service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
            XCTAssertNil(session.claudeSteeringFlushTask)
            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
            XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            XCTAssertEqual(session.draftText, "withdrawn draft")
            XCTAssertEqual(session.activeRunOwnership, originalOwner, "Withdraw alone does not end the attempt")

            try queueSteer("replacement B", in: session, service: service)
            session.pendingNonCodexUserInputTokenQueue = [29]
            let acceptedSecond = await service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(acceptedSecond)
            await until("replacement flush is held") { secondGate.isWaiting }
            let second = try XCTUnwrap(session.claudeSteeringFlushTask)
            let replacementQueue = session.pendingClaudeSteeringInstructions
            XCTAssertNotEqual(first.id, second.id)
            firstGate.open()
            await first.task.value
            XCTAssertEqual(session.claudeSteeringFlushTask?.id, second.id)
            XCTAssertEqual(session.pendingClaudeSteeringInstructions, replacementQueue)
            XCTAssertEqual(session.pendingNonCodexUserInputTokenQueue, [29])
            XCTAssertEqual(session.draftText, "withdrawn draft", "Old recovery must not prepend the replacement")
            let messagesBeforeRelease = await controller.sentMessages
            XCTAssertEqual(messagesBeforeRelease, originalMessages, "Only the installed flush may release B")

            await controller.setTurnInFlight(false)
            secondGate.open()
            await second.task.value
            let messages = await controller.sentMessages
            XCTAssertEqual(messages, originalMessages + ["replacement B"])
            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
            XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            XCTAssertNil(session.claudeSteeringFlushTask)
            h.host.test_beforeACPToolIdleWait = nil
            await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testClaudeSteeringPreparationKeepsRecoverableInputUntilAdmission() async throws {
        for withdraw in [false, true] {
            let (h, session, controller, _) = try await spyFixture()
            let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let originalMessages = await controller.sentMessages
            let gate = Gate()
            let catalog = h.host.test_providerSwitchSkillCatalog
            catalog.markDirty()
            catalog.test_beforePublish = { await gate.wait() }
            addTeardownBlock { @MainActor in
                gate.open()
                catalog.test_beforePublish = nil
                await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
                await h.host.claudeCoordinator.shutdownClaudeSession(session)
            }
            session.pendingHandoff = .init(payload: "<forked_session>Retained continuity</forked_session>", createdAt: Date())
            let draft = "/fixture-skill prepared steer"
            try queueSteer(draft, in: session, service: service)
            session.pendingNonCodexUserInputTokenQueue = [17]
            let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)
            await until("real skill discovery is held") { gate.isWaiting }
            let first = try XCTUnwrap(session.claudeSteeringFlushTask)
            XCTAssertEqual(session.pendingClaudeSteeringInstructions.map(\.draftText), [draft])
            XCTAssertEqual(session.pendingNonCodexUserInputTokenQueue, [17])
            XCTAssertFalse(session.pendingHandoff.isStagedForSend)
            if withdraw {
                service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
                XCTAssertEqual(session.draftText, draft)
                XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
                XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            }
            catalog.test_beforePublish = nil
            await controller.setTurnInFlight(false)
            gate.open()
            await first.task.value
            let messages = await controller.sentMessages
            if withdraw {
                XCTAssertEqual(messages, originalMessages)
                XCTAssertFalse(session.pendingHandoff.isStagedForSend, "Refused discovery must not stage handoff continuity")
                XCTAssertTrue(session.pendingHandoff.hasPayload)
                XCTAssertEqual(session.draftText, draft)
                // The next installed drain can use the retained handoff exactly once.
                try queueSteer("replacement B", in: session, service: service)
                let replacementAccepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
                XCTAssertTrue(replacementAccepted)
                let replacement = try XCTUnwrap(session.claudeSteeringFlushTask)
                await replacement.task.value
                let replacementMessages = await controller.sentMessages
                XCTAssertEqual(replacementMessages.count, originalMessages.count + 1)
                XCTAssertTrue(try XCTUnwrap(replacementMessages.last).contains("replacement B"))
                XCTAssertTrue(try XCTUnwrap(replacementMessages.last).contains("Retained continuity"))
            } else {
                XCTAssertEqual(messages.count, originalMessages.count + 1)
                XCTAssertTrue(try XCTUnwrap(messages.last).contains(draft))
                XCTAssertTrue(try XCTUnwrap(messages.last).contains("Retained continuity"))
                XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
                XCTAssertTrue(session.pendingNonCodexUserInputTokenQueue.isEmpty)
            }
            XCTAssertNil(session.claudeSteeringFlushTask)
            await service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testSteeringRetainedProviderSuccessorDoesNotCancelReplacement() async throws {
        for successorFinishesBeforeSend in [true, false] {
            let (h, session, controller, _) = try await spyFixture()
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let providerID = UUID()
            await controller.emit(.providerTurnStarted(turnID: providerID))
            await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
            await until("host completion is retained") { !session.claudeExpectedTurnIDs.contains(hostID) }
            XCTAssertTrue(session.runState.isActive)
            await controller.setTurnInFlight(true)
            await controller.setInterruptedTurnID(providerID)
            let gate = Gate()
            await controller.setSendSuspension { await gate.wait() }
            try queueSteer("replacement B", in: session, service: h.service)
            let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)
            await until("replacement write is held") { gate.isWaiting }
            if successorFinishesBeforeSend {
                await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .cancelled))
                await until("interrupted provider completes") { !session.claudeExpectedTurnIDs.contains(providerID) }
                XCTAssertTrue(session.runState.isActive)
            }
            gate.open()
            await until("replacement input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            if !successorFinishesBeforeSend {
                await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .cancelled))
                await until("interrupted provider completes") { !session.claudeExpectedTurnIDs.contains(providerID) }
                XCTAssertTrue(session.runState.isActive)
            }
            await controller.completeLastTurn(status: .completed)
            await until("replacement completes") { session.runState == .completed && session.agentTask == nil }
            XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testAcceptedReplacementSurvivesQueuedNoWriteSteerAfterProviderCancellation() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("A registers") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let providerID = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("U starts inside A's inbox") { session.claudeExpectedTurnIDs.contains(providerID) }
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("A completes while U remains") { !session.claudeExpectedTurnIDs.contains(hostID) }
        XCTAssertTrue(session.runState.isActive)
        XCTAssertTrue(session.claudeExpectedTurnIDs.contains(providerID))
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(providerID)
        try queueSteer("replacement B", in: session, service: h.service)
        let acceptedB = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(acceptedB)
        await until("B registers") { !session.claudeExpectedTurnIDs.subtracting([providerID]).isEmpty }
        let replacementID = try XCTUnwrap(session.claudeExpectedTurnIDs.subtracting([providerID]).first)
        let gate = Gate()
        h.host.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, _ in await gate.wait()
                return .unavailable
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true }, recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in }, acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: h.host.providerBindingService)
        try queueSteer("refused C", in: session, service: h.service)
        let acceptedC = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(acceptedC)
        await until("C protects B while waiting on route") {
            gate.isWaiting && session.claudeSupersedingProtectedTurnIDs.contains(replacementID)
        }
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .cancelled))
        await controller.emit(.turnsCompleted(turnIDs: [replacementID], status: .completed))
        await until("B result is consumed") { !session.claudeExpectedTurnIDs.contains(replacementID) }
        XCTAssertTrue(session.runState.isActive)
        gate.open()
        await until("refused C releases B") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        let sentCount = await controller.sentCount
        XCTAssertEqual(sentCount, 2, "Only A and B were written")
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testQueuedSteerBeforeReplacementRegistrationCannotRestoreProviderCancellation() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("A registers") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let providerID = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("U starts inside A's inbox") { session.claudeExpectedTurnIDs.contains(providerID) }
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("A completes while U remains") { !session.claudeExpectedTurnIDs.contains(hostID) }
        await controller.setTurnInFlight(true)
        let sendGate = Gate()
        await controller.setSendSuspension { await sendGate.wait() }
        try queueSteer("replacement B", in: session, service: service)
        let acceptedB = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(acceptedB)
        await until("B send is held before registration") { sendGate.isWaiting }
        let preparationGate = Gate()
        h.host.test_beforeACPToolIdleWait = { await preparationGate.wait() }
        defer { h.host.test_beforeACPToolIdleWait = nil }
        h.host.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, _ in .unavailable },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true }, recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in }, acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: h.host.providerBindingService)
        try queueSteer("refused C", in: session, service: service)
        let acceptedC = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(acceptedC)
        XCTAssertTrue(
            session.pendingClaudeSteeringInstructions.last?.supersedingProtectedTurnIDs.contains(providerID) == true,
            "C claims U before B is accepted"
        )
        sendGate.open()
        await until("B registers and C waits before interrupt") {
            preparationGate.isWaiting && !session.claudeExpectedTurnIDs.subtracting([providerID]).isEmpty
        }
        let replacementID = try XCTUnwrap(session.claudeExpectedTurnIDs.subtracting([providerID]).first)
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.contains(replacementID))
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .cancelled))
        await controller.emit(.turnsCompleted(turnIDs: [replacementID], status: .completed))
        await until("U and B results are consumed") { session.claudeExpectedTurnIDs.isEmpty }
        await controller.setTurnInFlight(false)
        preparationGate.open()
        await until("refused C releases only B") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        let sentCount = await controller.sentCount
        XCTAssertEqual(sentCount, 2, "Only A and B were written")
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testProviderStartAfterReplacementWriteSurvivesDeferredCompletion() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        await controller.emit(.providerTurnStarted(turnID: firstProviderID))
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("host result is retained") { !session.claudeExpectedTurnIDs.contains(hostID) }
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(firstProviderID)
        try queueSteer("replacement B", in: session, service: h.service)
        let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("replacement input is registered") {
            !session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs).isEmpty
        }
        let replacementID = try XCTUnwrap(session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs).first)
        await controller.emit(.turnsCompleted(turnIDs: [firstProviderID], status: .cancelled))
        await until("interrupted provider result is consumed") { !session.claudeExpectedTurnIDs.contains(firstProviderID) }
        await controller.emit(.stream(.init(type: "final_content", text: "replacement answer")))
        await controller.emit(.providerTurnStarted(turnID: secondProviderID))
        await controller.emit(.turnsCompleted(turnIDs: [replacementID], status: .completed))
        await until("replacement completion is retained for later provider work") {
            !session.claudeExpectedTurnIDs.contains(replacementID)
        }
        XCTAssertTrue(session.runState.isActive)
        XCTAssertTrue(session.claudeExpectedTurnIDs.contains(secondProviderID))
        await controller.emit(.stream(.init(type: "final_content", text: "later provider answer")))
        await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
        await until("later provider work settles") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.items.filter { $0.kind == .assistant }.map(\.text), ["replacement answer", "later provider answer"])
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testAdoptedProviderFinalOnlySuccessorKeepsBothAnswers() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        await controller.emit(.providerTurnStarted(turnID: firstProviderID))
        await until("first provider turn is adopted") { session.runState == .running }
        await controller.emit(.stream(.init(type: "final_content", text: "first provider answer")))
        await controller.emit(.providerTurnStarted(turnID: secondProviderID))
        await until("second provider start is consumed") { session.claudeExpectedTurnIDs.contains(secondProviderID) }
        await controller.emit(.turnsCompleted(turnIDs: [firstProviderID], status: .completed))
        await until("first provider result is consumed") { !session.claudeExpectedTurnIDs.contains(firstProviderID) }
        XCTAssertTrue(session.runState.isActive)
        await controller.emit(.stream(.init(type: "final_content", text: "second provider answer")))
        await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
        await until("second provider work settles") { session.runState == .completed && session.agentTask == nil }
        XCTAssertEqual(session.items.filter { $0.kind == .assistant }.map(\.text), ["first provider answer", "second provider answer"])
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testQueuedSteerDoesNotMergeAdoptedProviderFinalOnlyAnswers() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        await controller.emit(.providerTurnStarted(turnID: firstProviderID))
        await until("first provider turn is adopted") { session.runState == .running }
        try queueSteer("queued replacement", in: session, service: h.service)
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.contains(firstProviderID))
        await controller.emit(.stream(.init(type: "final_content", text: "first provider answer")))
        await controller.emit(.providerTurnStarted(turnID: secondProviderID))
        await controller.emit(.stream(.init(type: "final_content", text: "second provider answer")))
        await until("both final-only answers are visible") {
            session.items.count(where: { $0.kind == .assistant }) == 2
        }
        XCTAssertEqual(session.items.filter { $0.kind == .assistant }.map(\.text), ["first provider answer", "second provider answer"])
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testLaterProviderFailureOrCancellationOutranksDeferredHostSuccess() async throws {
        for status: NativeAgentRuntimeTurnStatus in [.failed, .cancelled] {
            let (h, session, controller, _) = try await spyFixture()
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let providerID = UUID()
            await controller.emit(.stream(.init(type: "final_content", text: "host answer")))
            await controller.emit(.providerTurnStarted(turnID: providerID))
            await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
            await until("host result is retained for later provider work") { !session.claudeExpectedTurnIDs.contains(hostID) }
            XCTAssertTrue(session.runState.isActive)
            await controller.emit(.turnsCompleted(turnIDs: [providerID], status: status))
            await until("later provider result publishes") { session.agentTask == nil }
            XCTAssertEqual(session.runState, status == .failed ? .failed : .cancelled)
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testDeferredEmptyHostResultSeparatesLaterProviderDelta() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
            initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
        )
        await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let providerID = UUID()
        await controller.emit(.stream(.init(type: "content", text: "host partial")))
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .completed))
        await until("deferred A is consumed") { !session.claudeExpectedTurnIDs.contains(hostID) }
        await controller.emit(.stream(.init(type: "content", text: "provider continuation")))
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        await until("later provider settles") { session.agentTask == nil }
        let answers = session.items.filter { $0.kind == .assistant }
        XCTAssertEqual(answers.map(\.text), ["host partial", "provider continuation"])
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testRefusedEpochDeniesPendingApprovalAndRecordsOnce() async throws {
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        let f = try await fixture(mcp: true, write: { writes.append($0) })
        let context = try XCTUnwrap(f.session.mcpControlContext)
        // Replace the store registration without replacing the captured control activation.
        let successor = await AgentRunSessionStore.register(sessionID: context.sessionID)
        try await feed(["type": "control_request", "request_id": "refused-permission", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]], f.controller)
        await until("failed preparation cancels exact provider work") { f.session.claudeController == nil }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertNil(f.session.mcpControlContext?.pendingEpochTransition)
        await until("refused permission is explicitly denied") { writes.count == 1 }
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        XCTAssertEqual(frame["type"] as? String, "control_response")
        let response = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(response["request_id"] as? String, "refused-permission")
        let decision = try XCTUnwrap(response["response"] as? [String: Any])
        XCTAssertEqual(decision["behavior"] as? String, "deny")
        XCTAssertEqual(decision["interrupt"] as? Bool, true)
        XCTAssertEqual(f.session.items.count(where: { $0.text == "RepoPrompt stopped Claude work because it could not attach it to this session." }), 1)
        await AgentRunSessionStore.cleanup(registration: successor)
        await cleanup(f)
    }

    @MainActor
    private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        var isWaiting: Bool {
            continuation != nil
        }

        func wait() async {
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            continuation?.resume()
            continuation = nil
        }
    }

    private func spyFixture(replacement: MonitorFakeNativeController? = nil, mcp: Bool = false) async throws -> (AgentSessionLinkRunnerHarness, AgentTabSession, MonitorFakeNativeController, ClaudeControllerEventListener) {
        let controller = MonitorFakeNativeController()
        let tabID = UUID()
        var creations = 0
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, claudeControllerFactory: { _, _, _, _ in
            creations += 1
            return creations > 1 ? replacement ?? controller : controller
        }, initialWorkspaceTabID: tabID)
        // Local composer startup needs the real workspace carrier as well as a restored writer.
        // Reuse the existing positive runner fixture instead of inventing a detached workspace ID.
        let session = try harness.makeBoundSession(agent: .claudeCode, tabID: tabID)
        let persistentSessionID = try XCTUnwrap(session.activeAgentSessionID)
        XCTAssertEqual(session.persistentSessionBindingIdentity?.workspaceID, harness.host.workspaceManager?.activeWorkspaceID)
        XCTAssertNotNil(try harness.host.runtimeCommand(sessionID: persistentSessionID))
        let controlledSessionID = mcp ? persistentSessionID : nil
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        session.runState = .completed
        let runID = UUID()
        session.installRunID(runID)
        session.providerSessionID = "monitor-native-session"
        let outcome = await harness.host.claudeCoordinator.test_ensureClaudeNativeSession(session: session, intent: .reconnect(runID: runID, providerSessionID: "monitor-native-session", currency: session.persistentBindingTransitionToken()))
        XCTAssertEqual(outcome, .ready)
        let installed = await harness.host.claudeCoordinator.test_installEventListener(for: session)
        if let id = controlledSessionID {
            let registration = await AgentRunSessionStore.register(sessionID: id)
            session.mcpControlContext = try .init(
                sessionID: id, activationID: UUID(), writerIdentity: controlWriterIdentity(for: session), registration: registration,
                currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                originatingConnectionID: nil, interactionTransport: .mcp(sessionID: id, originatingConnectionID: nil),
                suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false, taskLabelKind: .pair, autoEditOverride: nil
            )
        }
        return try (harness, session, controller, XCTUnwrap(installed))
    }

    private func queueSteer(
        _ text: String, in session: AgentTabSession, service: AgentModeRunService,
        files: [AgentFileAttachment] = [], tags: [AgentTaggedFileAttachment] = []
    ) throws {
        let owner = try XCTUnwrap(session.activeRunOwnership)
        let row = AgentChatItem.user(text, attachments: files, taggedFileAttachments: tags, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let id = UUID()
        session.pendingClaudeSteeringInstructions.append(.init(
            id: id,
            targetRunID: session.runID,
            targetRunAttemptID: owner.attemptID,
            providerText: text,
            attachments: files,
            taggedFileAttachments: tags,
            draftText: text,
            optimisticUserItemID: row.id,
            createdAt: Date()
        ))
        service.protectCurrentClaudeTurnForAcceptedSteeringIfNeeded(session: session, steeringID: id)
    }

    func testViewModelAdoptionRaceAugmentsLocalAttachmentOnceAndDoesNotConvertLaneWake() async throws {
        let (h, session, controller, _) = try await spyFixture(mcp: true)
        let gate = Gate()
        h.host.mcpRuntime.test_afterEpochBegan = { await gate.wait() }
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider epoch preparation is held") { gate.isWaiting }
        let row = AgentChatItem.user("local race input", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let attachmentURL = "https://example.invalid/synthesized-attachment.png"
        let attachment = AgentFileAttachment(source: .url(attachmentURL), title: "synthetic attachment")
        let localOutcome = AgentRunStartOutcomeRecorder()
        let local = Task { @MainActor in
            await h.host.startAgentRun(
                tabID: session.tabID, initialMessage: row.text, attachments: [attachment],
                directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id),
                startOutcome: localOutcome
            )
        }
        let laneOutcome = AgentRunStartOutcomeRecorder()
        let lane = Task { @MainActor in
            await h.host.startAgentRun(tabID: session.tabID, initialMessage: "", directStartOptions: .laneUpdate(wakeID: UUID()), startOutcome: laneOutcome)
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        await controller.setInterruptedTurnID(providerID)
        await controller.setImmediateReplyDuringSend(true)
        gate.open()
        _ = await local.value
        _ = await lane.value
        await until("one local steer completes the adopted owner") { session.runState == .completed && session.agentTask == nil }
        let messages = await controller.sentMessages
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.components(separatedBy: attachmentURL).count, 2, "The attachment is rendered exactly once")
        XCTAssertTrue(messages.first?.contains(row.text) == true)
        XCTAssertEqual(localOutcome.outcome, .accepted)
        XCTAssertFalse(laneOutcome.outcome.didStart)
        XCTAssertEqual(session.items.count { $0.kind == .user }, 1, "The lane wake must not create a synthetic input")
        let owner = try XCTUnwrap(session.lastTerminalCommitRevision?.ownership)
        if case let .exact(id) = session.terminalAnchor(for: owner) { XCTAssertEqual(id, row.id) } else { XCTFail("The transferred real user row owns the terminal anchor") }
        h.host.mcpRuntime.test_afterEpochBegan = nil
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
        if let context = session.mcpControlContext { await AgentRunSessionStore.cleanup(registration: context.registration) }
    }

    func testAdoptedLocalStartSteersWithoutConsumingFollowUpEstimates() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(providerID)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider adopted") { session.runState == .running && listener.adoptionTask == nil }

        let adoptedOwner = try XCTUnwrap(session.activeRunOwnership)
        // MCP owns the steering drain until both later submissions have been admitted.
        session.isMCPInstructionDispatchInProgress = true
        let row = AgentChatItem.user("Direct input", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let outcome = AgentRunStartOutcomeRecorder()
        await h.host.startAgentRun(
            tabID: session.tabID, initialMessage: row.text,
            directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id),
            startOutcome: outcome
        )
        XCTAssertEqual(outcome.outcome, .accepted)
        session.runState = .waitingForApproval
        let first = String(repeating: "first", count: 5)
        let second = String(repeating: "second", count: 13)
        for message in [first, second] {
            XCTAssertEqual(h.host.submitUserTurn(text: message, tabID: session.tabID), .submitted)
        }
        XCTAssertEqual(session.pendingInstructions.map(\.providerText), [first, second])

        session.runState = .running
        session.isMCPInstructionDispatchInProgress = false
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        await session.claudeSteeringFlushTask?.task.value
        let sent = await controller.sentMessages
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.contains(row.text) == true)
        await controller.setTurnInFlight(false)
        await controller.completeLastTurn()
        await until("first follow-up owns the next Claude turn") {
            session.activeRunOwnership != nil && session.activeRunOwnership != adoptedOwner && !session.claudeExpectedTurnIDs.isEmpty
        }
        let messages = await controller.sentMessages
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.last?.contains(first) == true)
        XCTAssertEqual(session.pendingInstructions.map(\.providerText), [second])
        XCTAssertEqual(session.providerSessionID, "monitor-native-session")
        XCTAssertEqual(session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens, AgentSessionUsageRuntime.estimateRuntimeTokens(for: first))
        XCTAssertEqual(session.pendingNonCodexUserInputTokenQueue, [AgentSessionUsageRuntime.estimateRuntimeTokens(for: second)])
        await h.host.cancelAgentRun(tabID: session.tabID, origin: .internalLifecycle)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testFileBearingStartupRejectsStaleClaudeEventsWithoutAddingTranscriptError() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let scope = try XCTUnwrap(h.host.runtimeCommand(sessionID: binding.sessionID)).writer.scope
        let workspaceID = binding.workspaceID
        let links = try XCTUnwrap(scope.linkExecution)
        let attachment = AgentFileAttachment(source: .url("https://example.invalid/unsent.png"))
        let row = AgentChatItem.user("Unsent input", attachments: [attachment], sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let outcome = AgentRunStartOutcomeRecorder()
        var preparations = 0
        var successor: AgentRunOwnership?
        let environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { workspaceID },
            prepareSession: { exact in
                preparations += 1
                guard preparations == 2 else { return }
                XCTAssertTrue(listener.isCurrent())
                XCTAssertNotNil(listener.subscription, "Startup has already reserved the original events")
                exact.installRunID(UUID())
                successor = exact.beginRunAttempt(source: "test.claude.successor")
                exact.runState = .running
                XCTAssertFalse(listener.isCurrent())
            },
            availabilityFailure: { _ in nil },
            bindSession: { _ in .init(sessionID: binding.sessionID, creation: nil) },
            providerSwitchRefusal: { _ in "Unexpected switch" },
            input: AgentSessionProviderInputRuntime(skillCatalog: AgentSkillCatalog()),
            workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
            composition: {
                XCTFail("The stale startup must not reach the provider")
                return h.host.test_composeRunService(h.service)
            }
        )
        let result = await scope.startup.start(
            session: session, initialMessage: row.text, attachments: [attachment],
            directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id),
            startOutcome: outcome, claudeCoordinator: h.host.claudeCoordinator, links: links, environment: environment
        )
        if case let .preDispatchRejected(message)? = result {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Unsent files need a pre-dispatch rejection for composer recovery")
        }
        XCTAssertEqual(preparations, 2)
        XCTAssertEqual(session.activeRunOwnership, try XCTUnwrap(successor))
        XCTAssertEqual(session.items.map(\.id), [row.id])
        let sends = await controller.sentMessages
        XCTAssertTrue(sends.isEmpty)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testAlreadyAdoptedLocalSendSteersAndCompetingStartupCannotClaimAcceptance() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider adoption has already finished") { session.runState == .running && listener.adoptionTask == nil }
        let owner = try XCTUnwrap(session.activeRunOwnership)
        let refused = AgentRunStartOutcomeRecorder()
        try await h.host.test_composeRunService(h.service).startRun(tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: "contending startup", initialMessageForRun: "contending startup", attachments: [], startOutcome: refused)
        XCTAssertFalse(refused.outcome.didStart, "Another active owner must not overwrite a startup refusal as accepted")
        XCTAssertEqual(session.activeRunOwnership, owner)
        let row = AgentChatItem.user("local after adoption", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        await controller.setInterruptedTurnID(providerID)
        await controller.setImmediateReplyDuringSend(true)
        let accepted = AgentRunStartOutcomeRecorder()
        _ = await h.host.startAgentRun(tabID: session.tabID, initialMessage: row.text, directStartOptions: .init(localComposerCandidate: candidate, initialUserItemID: row.id), startOutcome: accepted)
        await until("late local send completes the adopted owner") { session.runState == .completed && session.agentTask == nil }
        XCTAssertTrue(accepted.outcome.didStart)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner)
        let messages = await controller.sentMessages
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.contains(row.text) == true)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testSupersededProviderAdoptionDetachesTerminalAdapterAndJoinsBeforeRestart() async throws {
        for action in ["restart", "replacement", "stop"] {
            let runID = UUID(), tabID = UUID()
            let settings = ClaudeControllerLaunchSettings(
                runtimeVariant: .standard, workspacePath: nil, permissionMode: nil,
                allowNativeBashTool: nil, mcpStrictMode: nil
            )
            let original = try XCTUnwrap(ClaudeAgentModeCoordinator.test_makeDefaultController(runID: runID, tabID: tabID, windowID: 1, launchSettings: settings) as? ClaudeCompatibleNativeSessionAdapter)
            let replacement = try XCTUnwrap(ClaudeAgentModeCoordinator.test_makeDefaultController(runID: runID, tabID: tabID, windowID: 1, launchSettings: settings) as? ClaudeCompatibleNativeSessionAdapter)
            let originalProcess = await original.test_processController()
            let process = try XCTUnwrap(originalProcess)
            let replacementProcess = await replacement.test_processController()
            let nextProcess = try XCTUnwrap(replacementProcess)
            await process.test_installConfigurationTransport(write: { _ in })
            await nextProcess.test_installConfigurationTransport(write: { _ in })
            var creations = 0
            let h = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, claudeControllerFactory: { _, _, _, _ in
                creations += 1
                return creations == 1 ? original : replacement
            }, initialWorkspaceTabID: tabID)
            let session = try h.makeBoundSession(agent: .claudeCode, tabID: tabID)
            session.runState = .completed
            session.installRunID(runID)
            session.providerSessionID = "application-proof-session"
            let coordinator = h.host.claudeCoordinator
            let initial = await coordinator.test_ensureClaudeNativeSession(session: session, intent: .reconnect(runID: runID, providerSessionID: "application-proof-session", currency: session.persistentBindingTransitionToken()))
            XCTAssertEqual(initial, .ready)
            XCTAssertTrue(session.claudeController === original)
            let installed = await coordinator.test_installEventListener(for: session)
            let listener = try XCTUnwrap(installed)
            let id = try XCTUnwrap(session.activeAgentSessionID)
            let registration = await AgentRunSessionStore.register(sessionID: id)
            session.mcpControlContext = try .init(
                sessionID: id, activationID: UUID(), writerIdentity: controlWriterIdentity(for: session), registration: registration,
                currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                originatingConnectionID: nil, interactionTransport: .mcp(sessionID: id, originatingConnectionID: nil),
                suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false, taskLabelKind: .pair, autoEditOverride: nil
            )
            let epoch = Gate(), shutdown = Gate()
            defer { epoch.open()
                shutdown.open()
                h.host.mcpRuntime.test_afterEpochBegan = nil
            }
            addTeardownBlock {
                await coordinator.shutdownClaudeSession(session)
                await original.shutdown()
                await replacement.shutdown()
                await AgentRunSessionStore.cleanup(registration: registration)
            }
            try await feed(["type": "system", "subtype": "init", "claude_code_version": "2.1.292", "capabilities": ["msg_lifecycle_v1"]], process)
            h.host.mcpRuntime.test_afterEpochBegan = { await epoch.wait() }
            await process.test_setBeforeShutdownCompletion { await shutdown.wait() }
            try await feed(assistant("unadopted production-adapter work"), process)
            await until("actual provider adoption waits at epoch preparation") { epoch.isWaiting }
            let adoption = try XCTUnwrap(listener.adoptionTask)
            let command = try XCTUnwrap(h.host.runtimeCommand(sessionID: id))
            let sessions = command.writer.scope.sessions
            command.writer.scope.replaceSessions([:])
            command.writer.scope.replaceSessions(sessions)
            let successor = try XCTUnwrap(h.host.runtimeCommand(sessionID: id))
            XCTAssertNotEqual(successor.writer.identity, command.writer.identity)
            session.providerSessionID = "successor-conversation"
            session.mcpFollowUpRunPending = true
            if action == "replacement" { session.claudeController = replacement }
            epoch.open()
            await until("actual original shutdown producer is held") { shutdown.isWaiting }
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertEqual(session.providerSessionID, "successor-conversation")
            XCTAssertTrue(session.mcpFollowUpRunPending, "Stale adoption cannot overwrite successor follow-up state")
            if action == "replacement" {
                XCTAssertTrue(session.claudeController === replacement)
                let alive = await replacement.hasActiveSession
                XCTAssertTrue(alive, "Old retirement cannot shut down the successor adapter")
                shutdown.open()
                await adoption.value
                XCTAssertTrue(session.claudeController === replacement)
                XCTAssertEqual(session.providerSessionID, "successor-conversation")
            } else {
                XCTAssertNil(session.claudeController, "A terminal adapter must be detached before its first shutdown await")
                XCTAssertTrue(coordinator.hasPendingResumeTransfer(for: session), "A later start must join the exact old producer")
                if action == "stop" {
                    let fence = AgentRunStartStopFence(session: session)
                    var returned = false
                    let stop = Task { await h.host.cancelAgentRun(tabID: tabID)
                        returned = true
                    }
                    await until("Stop advances its admission fence") { !fence.permitsStart(of: session) }
                    XCTAssertFalse(returned, "Stop must join the superseded producer even after its listener retired")
                    shutdown.open()
                    await stop.value
                    await adoption.value
                    XCTAssertNil(session.claudeController)
                    XCTAssertEqual(session.providerSessionID, "successor-conversation", "An unadopted producer cannot transfer identity after Stop")
                    XCTAssertEqual(creations, 1)
                } else {
                    let owner = session.beginRunAttempt(source: "superseded-adapter-restart")
                    session.runState = .running
                    var entered = false, returned = false
                    let restart = Task {
                        entered = true
                        let outcome = await coordinator.test_ensureClaudeNativeSession(session: session, intent: .runAttempt(ownership: owner, runID: runID))
                        returned = true
                        return outcome
                    }
                    await until("the next start enters while old shutdown is held") { entered }
                    XCTAssertFalse(returned)
                    XCTAssertEqual(creations, 1, "Replacement construction must wait for actual original producer cleanup")
                    XCTAssertNil(session.claudeController)
                    shutdown.open()
                    await adoption.value
                    let ready = await restart.value
                    XCTAssertEqual(ready, .ready, "The next start must construct a fresh adapter, not reuse a terminal one")
                    XCTAssertEqual(creations, 2)
                    XCTAssertTrue(session.claudeController === replacement)
                    XCTAssertEqual(session.activeRunOwnership, owner)
                    let restarted = await replacement.hasActiveSession
                    XCTAssertTrue(restarted)
                }
            }
            do {
                _ = try await original.startOrResume(existingSessionID: nil, model: nil, effortLevel: nil, systemPromptOverride: nil)
                XCTFail("The original adapter must stay terminal; do not clear its shutdown latch")
            } catch is CancellationError {} catch { XCTFail("Unexpected original-adapter error: \(error)") }
        }
    }

    func testProviderAdoptionCannotCrossWriterIncarnationsDuringEpochPreparation() async throws {
        for change in ["reacquire", "replaceController", "retire"] {
            let retires = change == "retire"
            let replacement = change == "replaceController" ? MonitorFakeNativeController() : nil
            let f = try await fixture(mcp: true)
            let command = try XCTUnwrap(f.harness.host.runtimeCommand(sessionID: XCTUnwrap(f.session.activeAgentSessionID)))
            let writer = command.writer
            let binding = f.session.currentRestorationBindingToken
            let gate = Gate()
            f.harness.host.mcpRuntime.test_afterEpochBegan = { await gate.wait() }
            defer { gate.open()
                f.harness.host.mcpRuntime.test_afterEpochBegan = nil
            }
            try await feed(assistant("provider work held at epoch acknowledgement"), f.controller)
            await until("provider epoch preparation is held") { gate.isWaiting }
            let adoption = try XCTUnwrap(f.listener.adoptionTask)
            XCTAssertTrue(f.session.mcpFollowUpRunPending)
            if retires {
                writer.scope.beginRetirement()
            } else {
                let sessions = writer.scope.sessions
                writer.scope.replaceSessions([:])
                writer.scope.replaceSessions(sessions)
                let successor = try XCTUnwrap(f.harness.host.runtimeCommand(sessionID: writer.identity.sessionID))
                XCTAssertNotEqual(successor.writer.identity, writer.identity)
                // This now belongs to the successor, even with copied binding/context values.
                f.session.mcpFollowUpRunPending = true
                if let replacement { f.session.claudeController = replacement }
            }
            XCTAssertFalse(command.isCurrent)
            XCTAssertEqual(f.session.currentRestorationBindingToken, binding)
            gate.open()
            await adoption.value
            XCTAssertNil(f.session.activeRunOwnership)
            XCTAssertNil(f.listener.subscription)
            XCTAssertNil(f.session.agentTask)
            XCTAssertEqual(
                f.session.runState,
                retires ? .failed : .completed,
                "The still-current retiring writer may refuse; a successor must not receive its failure"
            )
            if retires { XCTAssertNil(f.session.claudeController) }
            else if let replacement {
                XCTAssertTrue(f.session.claudeController === replacement)
                let shutdowns = await replacement.shutdownCount
                XCTAssertEqual(shutdowns, 0, "Old adoption cleanup must never cancel the replacement controller")
            } else { XCTAssertNil(f.session.claudeController, "A terminal unadopted controller cannot remain selected for reuse") }
            XCTAssertNil(f.listener.pendingProviderTurnID)
            XCTAssertFalse(f.listener.isBusy)
            XCTAssertFalse(f.harness.host.claudeCoordinator.hasPendingProviderWork(for: f.session))
            if !retires {
                let hasTurn = await f.controller.hasTurnInFlight
                XCTAssertFalse(hasTurn, "The exact unadopted controller must not strand provider work")
                XCTAssertFalse(f.session.items.contains { $0.kind == .error })
            }
            XCTAssertEqual(f.session.mcpFollowUpRunPending, !retires)
            XCTAssertEqual(
                f.session.mcpControlContext?.preparedEpoch != nil,
                retires,
                "Only the still-current retiring writer may acknowledge the accepted epoch"
            )
            let epoch = try await AgentRunSessionStore.currentEpoch(for: XCTUnwrap(f.session.mcpControlContext).registration)
            XCTAssertNotNil(epoch, "Domain acceptance is not dispatch permission")
            await cleanup(f)
        }
    }

    func testProviderAdmissionRefusalRetiresPendingPermissionsInsteadOfStrandingThem() async throws {
        for retires in [false, true] {
            let f = try await fixture(mcp: true)
            let command = try XCTUnwrap(f.harness.host.runtimeCommand(sessionID: XCTUnwrap(f.session.activeAgentSessionID)))
            if retires { command.writer.scope.beginRetirement() }
            else { f.session.recordRestorationTerminal(.loadFailed) }
            XCTAssertTrue(command.writer.isCurrent)
            XCTAssertFalse(command.isCurrent)
            try await feed(["type": "control_request", "request_id": "inadmissible-provider", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]], f.controller)
            await until("inadmissible provider permissions are retired") { f.session.claudeController == nil }
            XCTAssertFalse(f.session.mcpFollowUpRunPending)
            XCTAssertEqual(f.session.runState, .failed)
            XCTAssertNil(f.session.activeRunOwnership)
            XCTAssertNil(f.listener.pendingProviderTurnID)
            XCTAssertFalse(f.listener.isBusy)
            let epoch = try await AgentRunSessionStore.currentEpoch(for: XCTUnwrap(f.session.mcpControlContext).registration)
            XCTAssertNil(epoch)
            await cleanup(f)
        }
    }

    func testProviderEpochKeepsControlContextAmbiguityVetoWithoutPresentation() async throws {
        let f = try await fixture(mcp: true)
        let command = try XCTUnwrap(f.harness.host.runtimeCommand(sessionID: XCTUnwrap(f.session.activeAgentSessionID)))
        let writer = command.writer
        let other = writer.scope.makeSession(tabID: UUID())
        other.mcpControlContext = f.session.mcpControlContext
        var sessions = writer.scope.sessions
        sessions[other.tabID] = other
        writer.scope.replaceSessions(sessions)
        XCTAssertTrue(command.isCurrent, "An unbound control-context copy is not a competing persistent writer")
        let refused = await writer.scope.mcp.prepareClaudeProviderEpoch(command: command, fence: .init(session: f.session))
        XCTAssertFalse(refused)
        XCTAssertFalse(f.session.mcpFollowUpRunPending, "A control-context veto must not advertise an admitted follow-up")
        let registration = try XCTUnwrap(f.session.mcpControlContext).registration
        let before = await AgentRunSessionStore.currentEpoch(for: registration)
        XCTAssertNil(before)
        sessions.removeValue(forKey: other.tabID)
        writer.scope.replaceSessions(sessions)
        let attachment = writer.scope.presentation.attach(f.session, presenter: TestAgentSessionPresenter())
        writer.scope.presentation.detach(attachment)
        let prepared = await writer.scope.mcp.prepareClaudeProviderEpoch(command: command, fence: .init(session: f.session))
        XCTAssertTrue(prepared, "Runtime epoch preparation does not require a presentation sink")
        XCTAssertEqual(f.session.mcpControlContext?.preparedEpoch, f.session.mcpControlContext?.currentEpoch)
        await cleanup(f)
    }

    func testInternalCancellationDuringPendingAdoptionPreservesQueuedLocalWork() async throws {
        let f = try await fixture(mcp: true)
        let gate = Gate()
        f.harness.host.mcpRuntime.test_afterEpochBegan = { await gate.wait() }
        try await feed(assistant("pending provider"), f.controller)
        await until("provider epoch preparation is held") { gate.isWaiting }
        f.session.pendingInstructions.append("queued local input")
        let adoption = f.listener.adoptionTask
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID, origin: .internalLifecycle)
        gate.open()
        await adoption?.value
        XCTAssertEqual(f.session.pendingInstructions.map(\.providerText), ["queued local input"])
        XCTAssertNil(f.session.claudeController)
        XCTAssertFalse(f.listener.isBusy)
        await cleanup(f)
    }

    func testRetiredPreparationInboxCannotLoseFreshProcessAnswer() async throws {
        let replacement = MonitorFakeNativeController()
        let (h, session, _, oldListener) = try await spyFixture(replacement: replacement)
        let oldRunID = session.runID
        let reservation = try XCTUnwrap(h.host.claudeCoordinator.reserveEventsForHostPreparation(for: session))
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
        await replacement.setImmediateReplyDuringSend(true)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: "fresh replacement input",
            initialMessageForRun: "fresh replacement input", attachments: [], preparedClaudeEvents: reservation
        )
        await until("fresh process answer reaches its replacement reservation") { session.runState == .completed && session.agentTask == nil }
        XCTAssertNotEqual(session.runID, oldRunID)
        XCTAssertFalse(oldListener.isCurrent())
        XCTAssertTrue(reservation.subscription.isClosed)
        XCTAssertEqual(session.claudeController.map { ObjectIdentifier($0) }, ObjectIdentifier(replacement))
        XCTAssertTrue(session.items.contains { $0.text.contains("immediate-steer-reply") })
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testHostPreparationReservationOwnsProviderStartBeforeRunnerDispatch() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let reservation = try XCTUnwrap(h.host.claudeCoordinator.reserveEventsForHostPreparation(for: session))
        var presentedDeniedApproval = false
        listener.test_onDelivery = { event in
            if case .approvalRequest = event { presentedDeniedApproval = true }
        }
        XCTAssertNil(h.host.claudeCoordinator.reserveEventsForHostPreparation(for: session), "A competing startup fails closed without replacing the inbox")
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(providerID)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(requestID: .claudeControl("parked-host-start"), method: "control/can_use_tool", kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool")))
        await until("host-preparation approval is parked") { listener.pendingApprovalIDs == ["parked-host-start"] }
        XCTAssertNil(session.activeRunOwnership, "Async host preparation retains admission; provider work cannot adopt over it")
        XCTAssertNil(listener.adoptionTask)
        XCTAssertTrue(listener.subscription === reservation.subscription)
        await controller.setImmediateReplyDuringSend(true)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: "host start",
            initialMessageForRun: "host start", attachments: [], preparedClaudeEvents: reservation
        )
        await until("host answer completes its sole attempt") { session.runState == .completed && session.agentTask == nil }
        let calls = await controller.inputBoundaryCalls
        XCTAssertEqual(calls, ["permission:parked-host-start:cancel", "interrupt:interrupt", "send"])
        XCTAssertFalse(presentedDeniedApproval)
        XCTAssertNil(session.pendingApproval)
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        XCTAssertNil(listener.subscription)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testApprovalSteerProtectsProviderWorkAndImmediateAnswerWaitsForHostIDRegistration() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(requestID: .claudeControl("steer-permission"), method: "control/can_use_tool", kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool")))
        await until("provider approval is visible") { session.runState == .waitingForApproval }
        let owner = try XCTUnwrap(session.activeRunOwnership)
        try queueSteer("replacement instruction", in: session, service: h.service)
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.contains(providerID))
        let gate = Gate()
        await controller.setInterruptedTurnID(providerID)
        await controller.setImmediateReplyDuringSend(true)
        await controller.setSendSuspension { await gate.wait() }
        let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("write receipt is held after immediate reply") { gate.isWaiting }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertEqual(session.activeRunOwnership, owner, "An immediate reply cannot outrun expected-ID registration")
        XCTAssertNil(session.pendingApproval)
        XCTAssertEqual(session.runState, .running, "The replacement must not wait on a cancelled approval")
        let calls = await controller.inputBoundaryCalls
        XCTAssertEqual(calls, ["permission:steer-permission:cancel", "interrupt:interrupt", "send"])
        gate.open()
        await until("host result finishes the same attempt") { session.runState == .completed && session.agentTask == nil }
        XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner)
        if case .exact = session.terminalAnchor(for: owner) {} else { XCTFail("A real steer supplies its exact user anchor") }
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testClaudeSizeFailureCommitsOneErrorAndHoldsTheFailedConversation() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let conversation = "overfull-conversation"
        session.providerSessionID = conversation
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }
        let failure = ClaudeTurnSizeFailure(kind: .inputContextRejected, source: .localCLIRejection, conversationID: conversation)
        await controller.emit(.turnCompleted(turnID: providerID, status: .claudeSizeFailure(failure)))
        await until("typed size rejection settles") { session.runState == .failed && session.agentTask == nil }
        XCTAssertEqual(session.lastTerminalCommitRevision?.failureReason, .contextExhausted)
        XCTAssertEqual(session.activeClaudeContextAutoWakeHold?.failure, failure)
        let errors = session.items.filter { $0.kind == .error }
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(try XCTUnwrap(errors.first).text.contains("Auto-wake is paused"))
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    private func reportOverflowFixtureLoad(_ used: Int, to session: AgentTabSession) {
        _ = AgentSessionUsageRuntime().ingestNonCodexUsageReport(
            promptTokens: nil, completionTokens: nil, contextUsedTokens: used,
            modelContextWindow: 100_000, session: session
        )
    }

    private func startOverflowFixtureRun(_ h: AgentSessionLinkRunnerHarness, session: AgentTabSession, execution: AgentModeRunService) async throws {
        try await h.host.test_composeRunService(execution).startRun(
            tabID: session.tabID, session: session, origin: h.startCommand(for: session),
            initialUserMessage: "oversized input", initialMessageForRun: "oversized input", attachments: []
        )
    }

    func testOverflowOriginUsesOnlyTheExactAcceptedInputsPriorOccupancy() async throws {
        for behavior in ["exact", "unknown", "low", "fresh-low", "fresh-withdrawn", "fresh-during-write", "compact-signal", "compact-boundary", "replace-before-write", "grouped-input", "steer", "throw"] {
            let replacement = behavior == "replace-before-write" ? MonitorFakeNativeController() : nil
            let (h, session, controller, listener) = try await spyFixture(replacement: replacement)
            let conversation = try XCTUnwrap(session.providerSessionID)
            let failure = ClaudeTurnSizeFailure(kind: .inputContextRejected, source: .localCLIRejection, conversationID: conversation)
            if behavior != "unknown" { reportOverflowFixtureLoad(behavior == "low" ? 20000 : 95000, to: session) }
            if behavior == "throw" { await controller.setFailSendAfterRecord(true) }
            let installation = listener.installationWitness
            let sendGate = Gate()
            defer { sendGate.open() }
            if behavior == "fresh-during-write" { await controller.setSendSuspension { await sendGate.wait() } }
            if replacement != nil {
                let coordinator = h.host.claudeCoordinator
                let oldSettings = try XCTUnwrap(coordinator.test_controllerLaunchSettings(for: session))
                coordinator.test_setControllerLaunchSettings(.init(
                    runtimeVariant: oldSettings.runtimeVariant, workspacePath: "/retired-claude-fixture",
                    permissionMode: oldSettings.permissionMode, allowNativeBashTool: oldSettings.allowNativeBashTool,
                    mcpStrictMode: oldSettings.mcpStrictMode
                ), for: session)
            }
            try await startOverflowFixtureRun(h, session: session, execution: h.service)
            if behavior == "fresh-during-write" {
                await until("ordinary send suspended before returning its ID") { sendGate.isWaiting }
                XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
                reportOverflowFixtureLoad(20000, to: session)
                sendGate.open()
            }
            if behavior == "throw" {
                await until("refused write settles") { session.agentTask == nil }
                XCTAssertNil(session.activeClaudeContextAutoWakeHold)
                let count = await controller.sentCount
                XCTAssertEqual(count, 1, "An attempted write that throws cannot stamp a witness")
                await h.host.claudeCoordinator.shutdownClaudeSession(session)
                continue
            }
            await until("ordinary input is registered") { session.claudeExpectedTurnIDs.count == 1 }
            let input = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let attempt = try XCTUnwrap(session.activeRunAttemptID)
            XCTAssertEqual(session.observationContextLoad?.usedTokens, behavior == "fresh-during-write" ? 20000 : nil, behavior)
            if let replacement {
                XCTAssertTrue(session.claudeController === replacement)
                let next = await h.host.claudeCoordinator.test_installEventListener(for: session)
                XCTAssertNotNil(next)
                XCTAssertFalse(next?.hasInstallation(installation) ?? true)
            }
            switch behavior {
            case "fresh-low", "fresh-withdrawn":
                reportOverflowFixtureLoad(20000, to: session)
                XCTAssertEqual(session.observationContextLoad?.usedTokens, 20000)
                if behavior == "fresh-withdrawn" { session.invalidateClaudeWakeUsage() }
            case "compact-signal", "compact-boundary":
                let estimator = ClaudeContextUsageEstimator(tokenEstimator: { _ in 0 }, contextUsageBuilder: { _, _ in nil })
                if behavior == "compact-signal" { estimator.ingestStatusSignal("Compacting context", session: session) }
                else { estimator.ingestSystemSignal("Context compacted", session: session) }
            case "steer":
                try queueSteer("replacement instruction", in: session, service: h.service)
                await controller.setTurnInFlight(true)
                await controller.setInterruptedTurnID(input)
                let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
                XCTAssertTrue(accepted)
                await until("replacement input accepted") { session.claudeAcceptedHostTurnIDs.count == 2 }
            default:
                break
            }
            if behavior == "grouped-input" {
                await controller.emit(.turnsCompleted(turnIDs: [input, UUID()], status: .claudeSizeFailure(failure)))
            } else {
                await (replacement ?? controller).completeLastTurn(status: .claudeSizeFailure(failure))
            }
            await until("ordinary terminal finishes") { session.agentTask == nil }
            XCTAssertEqual(session.lastTerminalCommitRevision?.failureReason, .contextExhausted, behavior)
            XCTAssertNotNil(session.activeClaudeContextAutoWakeHold, behavior)
            XCTAssertEqual(session.activeClaudeContextAutoWakeHold?.recoveryOriginAttemptID, behavior == "exact" ? attempt : nil, behavior)
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testCapturedClaudeOverflowRunsOneNativeMaintenanceWriteOnlyAfterToolsDrain() async throws {
        try await assertCapturedOverflowRecovery(keyed: false)
    }

    func testKeyedClaudeOverflowRunsOneNativeMaintenanceWriteOnlyAfterToolsDrain() async throws {
        try await assertCapturedOverflowRecovery(keyed: true)
    }

    private func assertCapturedOverflowRecovery(keyed: Bool) async throws {
        let runID = UUID(), tabID = UUID()
        let conversation = "application-proof-session"
        let settings = ClaudeControllerLaunchSettings(
            runtimeVariant: .standard, workspacePath: nil, permissionMode: nil,
            allowNativeBashTool: nil, mcpStrictMode: nil
        )
        let adapter = try XCTUnwrap(ClaudeAgentModeCoordinator.test_makeDefaultController(
            runID: runID, tabID: tabID, windowID: 1, launchSettings: settings
        ) as? ClaudeCompatibleNativeSessionAdapter)
        let native = await adapter.test_processController()
        let controller = try XCTUnwrap(native)
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        await controller.test_installConfigurationTransport(write: { writes.append($0) })
        let h = AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            claudeControllerFactory: { _, _, _, _ in adapter }, initialWorkspaceTabID: tabID
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeOverflow-\(UUID())")
        let manager = try XCTUnwrap(h.host.workspaceManager)
        var workspace = try XCTUnwrap(manager.activeWorkspace)
        workspace.ephemeralFlag = false
        workspace.customStoragePath = root
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        h.host.test_setSuppressesAgentSessionPersistence(false)
        let session = try h.makeBoundSession(agent: .claudeCode, tabID: tabID)
        let coordinator = h.host.claudeCoordinator
        session.installRunID(runID)
        session.providerSessionID = conversation
        session.runState = .completed
        let ready = await coordinator.test_ensureClaudeNativeSession(
            session: session, intent: .reconnect(runID: runID, providerSessionID: conversation, currency: session.persistentBindingTransitionToken())
        )
        XCTAssertEqual(ready, .ready)
        let installed = await coordinator.test_installEventListener(for: session)
        let listener = try XCTUnwrap(installed)
        addTeardownBlock {
            await coordinator.shutdownClaudeSession(session)
            try? FileManager.default.removeItem(at: root)
        }
        defer { session.saveDebounceTask?.cancel() }
        var initObserved = false
        var terminalInputIDs: [UUID]?
        var terminalStatus: NativeAgentRuntimeTurnStatus?
        listener.test_onReceive = { event in
            switch event {
            case .runtimeInit: initObserved = true
            case let .turnCompleted(id, status): (terminalInputIDs, terminalStatus) = ([id], status)
            case let .turnsCompleted(ids, status): (terminalInputIDs, terminalStatus) = (ids, status)
            default: break
            }
        }
        defer { listener.test_onReceive = nil }
        try await feed([
            "type": "system", "subtype": "init", "claude_code_version": "2.1.330",
            "session_id": conversation, "capabilities": keyed ? ["msg_lifecycle_v1"] : []
        ], controller)
        await until("native init observed before seeding occupancy") { initObserved }

        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let links = h.host.linkExecutionRuntime
        var toolsAreActive = true
        var checkedDrain = false
        links.activeMCPToolProbe = { id in
            guard id == runID else { return false }
            checkedDrain = true
            return toolsAreActive
        }
        defer { links.activeMCPToolProbe = { _ in false } }
        seedCompletedOverflowFixtureTurn(session)
        let sendGate = Gate()
        defer { sendGate.open() }
        await controller.test_setBeforeConfigurationSend { await sendGate.wait() }
        try await startOverflowFixtureRun(h, session: session, execution: service)
        await until("native send reaches the configured write boundary") { sendGate.isWaiting }
        let priorLoad = session.observationContextLoad
        XCTAssertEqual(priorLoad?.usedTokens, 95000)
        XCTAssertEqual(priorLoad?.windowTokens, 100_000)
        XCTAssertEqual(priorLoad?.confidence, .exact)
        await controller.test_setBeforeConfigurationSend {}
        sendGate.open()
        await until("native user write is accepted") { session.claudeExpectedTurnIDs.count == 1 }
        let input = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        let origin = session.activeRunAttemptID
        XCTAssertEqual(session.runID, runID)
        try await feedCapturedOverflow(to: controller, conversation: conversation, answering: keyed ? input : nil)
        await until("native rejection terminal commits") { session.agentTask == nil }
        XCTAssertEqual(terminalInputIDs, [input])
        XCTAssertEqual(terminalStatus, .claudeSizeFailure(.init(kind: .inputContextRejected, source: .localCLIRejection, conversationID: conversation)))
        let hold = try XCTUnwrap(session.activeClaudeContextAutoWakeHold)
        XCTAssertEqual(hold.recoveryOriginAttemptID, origin)
        guard hold.recoveryOriginAttemptID == origin else { return }
        await until("real link scheduler reaches the originating drain") { checkedDrain }
        XCTAssertEqual(session.items.count(where: { $0.kind == .error }), 1)
        XCTAssertNil(session.observationContextLoad?.usedTokens)
        XCTAssertEqual(writes.count, 1, "No maintenance before the original tools drain")

        toolsAreActive = false
        await until("one native compact write is accepted") { writes.count == 2 && session.claudeExpectedTurnIDs.count == 1 }
        let compact = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 1))) as? [String: Any])
        let message = try XCTUnwrap(compact["message"] as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(content.compactMap { $0["text"] as? String }, ["/compact"])
        try await feed([
            "type": "system", "subtype": "compact_boundary", "session_id": conversation,
            "compact_metadata": ["trigger": "manual", "pre_tokens": 95000, "post_tokens": 10000]
        ], controller)
        try await feed([
            "type": "result", "subtype": "success", "session_id": conversation,
            "local_command": "compact", "queued_turn_count": 0, "is_error": false
        ], controller)
        await until("maintenance and its settlement drain") { session.agentTask == nil && !links.hasPendingSelfCompactEffects(for: session) }
        XCTAssertEqual(session.selfCompactState.latest?.outcome, .compacted)
        XCTAssertEqual(session.selfCompactState.latest?.noteDelivery, .notSent)
        XCTAssertNil(session.activeClaudeContextAutoWakeHold)
        XCTAssertNil(session.observationContextLoad?.usedTokens)
        XCTAssertEqual(writes.count, 2, "No rejected text replay or continuation write")

        seedCompletedOverflowFixtureTurn(session)
        try await startOverflowFixtureRun(h, session: session, execution: service)
        await until("second ordinary input accepted") { writes.count == 3 && session.claudeExpectedTurnIDs.count == 1 }
        let second = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        XCTAssertNotEqual(second, input)
        try await feedCapturedOverflow(to: controller, conversation: conversation, answering: keyed ? second : nil)
        await until("second rejection settles") { session.runState == .failed && session.agentTask == nil }
        XCTAssertNotNil(session.activeClaudeContextAutoWakeHold)
        XCTAssertNil(session.activeClaudeContextAutoWakeHold?.recoveryOriginAttemptID)
        XCTAssertFalse(links.hasPendingSelfCompactEffects(for: session))
        XCTAssertEqual(writes.count, 3, "No second compact in the same conversation")
    }

    private func seedCompletedOverflowFixtureTurn(_ session: AgentTabSession) {
        // The previous turn completed with real measured usage. Result accounting rebuilds
        // the display snapshot from those completed usage rows, not an in-progress accumulator.
        XCTAssertTrue(AgentSessionUsageRuntime().ingestNonCodexTurnFinalization(
            promptTokens: 95000, completionTokens: 120, contextUsedTokens: 95000,
            modelContextWindow: 100_000, session: session
        ))
        XCTAssertEqual(session.providerTokenUsageByTurn.last?.contextUsedTokens, 95000)
    }

    private func feedCapturedOverflow(to controller: ClaudeNativeProcessSessionController, conversation: String, answering input: UUID?) async throws {
        let repo = (0 ..< 5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let fixture = repo.appendingPathComponent("Packages/RepoPromptAgentProviders/Tests/RepoPromptClaudeCompatibleProviderTests/Fixtures/claude-cli-2.1.330-prompt-too-long.fixture.ndjson")
        let lines = try Data(contentsOf: fixture).split(separator: 10)
        XCTAssertEqual(lines.count, 2)
        for line in lines {
            var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            frame["session_id"] = conversation
            // The capture is legacy/unkeyed; adapt only identity for the keyed test transport.
            if let input, frame["type"] as? String == "result" { frame["user_message_uuid"] = input.uuidString }
            try await feed(frame, controller)
        }
    }

    func testLateApprovalCancellationDoesNotReopenWaitingStateAfterSteer() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(
            requestID: .claudeControl("late-steer-permission"), method: "control/can_use_tool",
            kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
        )))
        await until("provider approval is visible") { session.runState == .waitingForApproval }
        try queueSteer("replacement instruction", in: session, service: h.service)
        await controller.setInterruptedTurnID(providerID)
        let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("replacement send is registered") {
            !session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs).isEmpty
                && session.pendingApproval == nil
        }
        XCTAssertEqual(session.runState, .running)
        var deliveredLateCancellation = false
        listener.test_onDelivery = { event in
            if case .approvalCancelled = event { deliveredLateCancellation = true }
        }
        await controller.emit(.approvalCancelled(requestID: "late-steer-permission"))
        await until("late cancellation is delivered") { deliveredLateCancellation }
        XCTAssertNil(session.pendingApproval)
        XCTAssertEqual(session.runState, .running)
        await controller.completeLastTurn(status: .completed)
        await until("replacement completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStopRestoresHeldClaudeFilesAndTagsOnceWithoutSending() async throws {
        try await assertHeldClaudeStop(includeTaggedMessage: false)
        try await assertHeldClaudeStop(includeTaggedMessage: true)
    }

    private func assertHeldClaudeStop(includeTaggedMessage: Bool) async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: UUID()))
        await until("provider starts") { session.runState == .running }
        let image = AgentFileAttachment(source: .url("https://example.invalid/held.png"))
        let newer = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
        let tag = AgentTaggedFileAttachment(relativePath: "Note.swift", displayName: "Note.swift")
        session.isMCPInstructionDispatchInProgress = true
        session.pendingFileAttachments = [image]
        XCTAssertEqual(h.host.submitUserTurn(text: "", tabID: session.tabID), .submitted)
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.first?.attachments, [image])
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        if includeTaggedMessage { try queueSteer("tagged", in: session, service: service, tags: [tag]) }
        let expectedTags = includeTaggedMessage ? [tag] : []
        let expectedDraft = includeTaggedMessage ? "tagged\nnewer typing" : "newer typing"
        session.draftText = "newer typing"
        session.pendingFileAttachments = [newer]

        await service.cancelRun(tabID: session.tabID, session: session, intent: .userStop, completion: .terminalTeardownCompleted)
        session.isMCPInstructionDispatchInProgress = false
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        XCTAssertEqual(session.pendingFileAttachments, [image, newer])
        XCTAssertEqual(session.pendingTaggedFileAttachments, expectedTags)
        XCTAssertEqual(session.draftText, expectedDraft)
        session.pendingFileAttachments = [newer]
        service.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(session.pendingFileAttachments, [newer])
        XCTAssertEqual(session.pendingTaggedFileAttachments, expectedTags)
        XCTAssertEqual(session.draftText, expectedDraft)
        let sends = await controller.sentCount
        XCTAssertEqual(sends, 0)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testDefinitivelyUnsentSteerReleasesCompletedProviderWork() async throws {
        try await assertUnsentSteerRecovery(superseded: false)
    }

    func testSupersededSteerRestoresDequeuedFileAndDraftExactlyOnce() async throws {
        try await assertUnsentSteerRecovery(superseded: true)
    }

    private func assertUnsentSteerRecovery(superseded: Bool) async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }
        let gate = Gate()
        // Refuse the real coordinator's route gate, before its physical input boundary.
        h.host.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, _ in await gate.wait()
                return superseded ? .superseded : .unavailable
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true }, recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in }, acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: h.host.providerBindingService)
        let held = AgentFileAttachment(source: .url("https://example.invalid/held.png"))
        let newer = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
        try queueSteer("never sent", in: session, service: service, files: [held])
        _ = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        await until("route qualification is held") { gate.isWaiting }
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        await until("protected answer is consumed") { session.claudeExpectedTurnIDs.isEmpty }
        XCTAssertEqual(session.runState, .running)
        XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        session.draftText = "new typing"
        session.pendingFileAttachments = [newer]
        gate.open()
        await until("definite refusal releases retained answer") { session.runState == .completed && session.agentTask == nil }
        let count = await controller.sentCount
        XCTAssertEqual(count, 0)
        XCTAssertEqual(session.pendingFileAttachments, [held, newer])
        XCTAssertEqual(session.draftText, "never sent\nnew typing")
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testNoWriteSteerReleasesChainedProviderWorkWithoutHidingHostFailure() async throws {
        for secondCompletesBeforeRefusal in [true, false] {
            let (h, session, controller, _) = try await spyFixture()
            let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            try await h.host.test_composeRunService(service).startRun(
                tabID: session.tabID, session: session, origin: h.startCommand(for: session), initialUserMessage: row.text,
                initialMessageForRun: row.text, attachments: [], initialUserItemID: row.id
            )
            await until("host input is registered") { !session.claudeExpectedTurnIDs.isEmpty }
            let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let firstProviderID = UUID()
            let secondProviderID = UUID()
            await controller.emit(.providerTurnStarted(turnID: firstProviderID))
            await controller.emit(.turnsCompleted(turnIDs: [hostID], status: .failed))
            await until("failed host answer is retained") { !session.claudeExpectedTurnIDs.contains(hostID) }
            XCTAssertTrue(session.runState.isActive)
            let gate = Gate()
            h.host.claudeCoordinator.installHostCapabilities(.init(
                isSessionCurrent: { $0 === session }, requestUIRefresh: { _, _ in }, scheduleSave: { _ in },
                stageClaudeResumeRecoveryHandoff: { _ in true }, prependPendingHandoff: { text, _ in text },
                qualifyAgentSessionLinkProviderInputRoute: { _, _ in await gate.wait()
                    return .unavailable
                },
                hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
                decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
                acquireAgentSessionLinkPhysicalDispatch: { _, _ in true }, recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
                recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in }, acceptAgentSessionLinkPromptClaim: { _, _, _ in }
            ), providerBindingService: h.host.providerBindingService)
            try queueSteer("never sent", in: session, service: h.service)
            let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)
            await until("route qualification is held") { gate.isWaiting }
            await controller.emit(.providerTurnStarted(turnID: secondProviderID))
            await controller.emit(.turnsCompleted(turnIDs: [firstProviderID], status: .completed))
            await until("first provider result is consumed") { !session.claudeExpectedTurnIDs.contains(firstProviderID) }
            if secondCompletesBeforeRefusal {
                await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
                await until("second provider result is consumed") { !session.claudeExpectedTurnIDs.contains(secondProviderID) }
            }
            gate.open()
            if !secondCompletesBeforeRefusal {
                await until("definite refusal releases second provider") {
                    !session.claudeSupersedingProtectedTurnIDs.contains(secondProviderID)
                        && session.claudeSteeringFlushTask == nil
                }
                await controller.emit(.turnsCompleted(turnIDs: [secondProviderID], status: .completed))
            }
            await until("host failure remains authoritative") { session.runState == .failed && session.agentTask == nil }
            let sentCount = await controller.sentCount
            XCTAssertEqual(sentCount, 1, "Only the original host input reached the controller")
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testTypedZeroWriteSteerRefusalReleasesCompletedProviderWork() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }
        let gate = Gate()
        await controller.setRejectBeforeWrite(true)
        await controller.setSendSuspension { await gate.wait() }
        try queueSteer("never written", in: session, service: h.service)
        _ = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
        await until("controller validation is held") { gate.isWaiting }
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        gate.open()
        await until("typed zero-write refusal releases provider success") { session.runState == .completed && session.agentTask == nil }
        let count = await controller.sentCount
        XCTAssertEqual(count, 0)
        XCTAssertNotNil(session.claudeController)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStopWithdrawsProviderApprovalParkedInHostPreparationReservation() async throws {
        let writes = ClaudeNativeApprovalAndResumeTests.WrittenLines()
        let f = try await fixture(write: { writes.append($0) })
        let reservation = try XCTUnwrap(f.harness.host.claudeCoordinator.reserveEventsForHostPreparation(for: f.session))
        try await feed(["type": "control_request", "request_id": "parked-permission", "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo fixture"]]], f.controller)
        await until("unowned provider work and its approval reach the reserved inbox") {
            f.session.mcpFollowUpRunPending && f.listener.pendingApprovalIDs.count == 1
        }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertTrue(f.harness.host.claudeCoordinator.hasPendingProviderAdoption(for: f.session))
        let receipt = try XCTUnwrap(f.listener.pendingApprovalIDs.first)
        XCTAssertNotNil(UUID(uuidString: receipt))
        XCTAssertNotEqual(receipt, "parked-permission", "The reserved inbox retains opaque response authority, not a wire ID")
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID)
        await until("parked approval is denied") { writes.count == 1 }
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.line(at: 0))) as? [String: Any])
        let response = try XCTUnwrap(frame["response"] as? [String: Any])
        XCTAssertEqual(response["request_id"] as? String, "parked-permission")
        let decision = try XCTUnwrap(response["response"] as? [String: Any])
        XCTAssertEqual(decision["behavior"] as? String, "deny")
        XCTAssertEqual(decision["interrupt"] as? Bool, true)
        XCTAssertFalse(f.listener.isBusy)
        XCTAssertNil(f.session.claudeController)
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertTrue(reservation.subscription.isClosed)
        await cleanup(f)
    }

    func testPendingProviderCancellationWaitsForWithdrawnControllerTeardown() async throws {
        for (hasSettledPredecessor, explicitStop) in [(false, false), (true, false), (false, true), (true, true)] {
            let (h, session, controller, listener) = try await spyFixture()
            if hasSettledPredecessor {
                let predecessorID = UUID()
                await controller.emit(.providerTurnStarted(turnID: predecessorID))
                await until("predecessor starts") { session.activeRunOwnership != nil }
                await controller.emit(.turnsCompleted(turnIDs: [predecessorID], status: .completed))
                await until("predecessor settles") {
                    session.runState == .completed && !session.runLifecycle.terminalCommitInProgress && session.activeRunOwnership == nil
                }
                XCTAssertNotNil(session.lastTerminalCommitRevision)
            } else {
                XCTAssertNil(session.lastTerminalCommitRevision)
            }
            let reservation = try XCTUnwrap(h.host.claudeCoordinator.reserveEventsForHostPreparation(for: session))
            let providerID = UUID()
            await controller.emit(.providerTurnStarted(turnID: providerID))
            await controller.emit(.approvalRequest(.init(
                requestID: .claudeControl("parked-teardown-approval"), method: "control/can_use_tool",
                kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
            )))
            await until("provider approval is parked in host preparation") {
                listener.pendingApprovalIDs == ["parked-teardown-approval"] && listener.isBusy
            }
            XCTAssertTrue(listener.subscription === reservation.subscription)
            XCTAssertNil(session.activeRunOwnership)
            let predecessorOwnership = session.lastTerminalCommitRevision?.ownership
            let shutdownGate = Gate()
            await controller.setShutdownSuspension { await shutdownGate.wait() }
            let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
            // A retained settled Oracle drain must not bypass pending provider-adoption teardown.
            if explicitStop { session.oracleBackgroundDrain = Task {} }
            var returned = false
            let cancellation = Task { @MainActor in
                await service.cancelRun(
                    tabID: session.tabID, session: session, intent: explicitStop ? .userStop : .runtimeShutdown,
                    completion: .terminalTeardownCompleted, origin: explicitStop ? .explicitStop : .internalLifecycle
                )
                returned = true
            }
            await until("withdrawn controller shutdown is held") { shutdownGate.isWaiting }
            XCTAssertNil(session.claudeController)
            XCTAssertNil(session.activeRunOwnership, "Withdrawal must not invent a provider attempt")
            XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, predecessorOwnership)
            XCTAssertFalse(returned, "Teardown-completed cancellation must join this provider, not just the predecessor")
            let shutdownsBeforeRelease = await controller.shutdownCount
            XCTAssertEqual(shutdownsBeforeRelease, 0)
            let calls = await controller.inputBoundaryCalls
            XCTAssertTrue(calls.contains("permission:parked-teardown-approval:cancel"))
            shutdownGate.open()
            await cancellation.value
            XCTAssertTrue(returned)
            let shutdownsAfterRelease = await controller.shutdownCount
            XCTAssertEqual(shutdownsAfterRelease, 1)
            XCTAssertTrue(reservation.subscription.isClosed)
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testRevisionlessSecondCancellationJoinsWithdrawnProviderWithoutSyntheticAttempt() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        XCTAssertNil(session.lastTerminalCommitRevision)
        let reservation = try XCTUnwrap(h.host.claudeCoordinator.reserveEventsForHostPreparation(for: session))
        let providerID = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(
            requestID: .claudeControl("revisionless-teardown-approval"), method: "control/can_use_tool",
            kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
        )))
        await until("provider approval is parked in host preparation") {
            listener.pendingApprovalIDs == ["revisionless-teardown-approval"] && listener.isBusy
        }
        let shutdownGate = Gate()
        await controller.setShutdownSuspension { await shutdownGate.wait() }
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })

        await service.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown,
            completion: .terminalPublished
        )
        await until("withdrawn controller shutdown is held") { shutdownGate.isWaiting }
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertNil(session.lastTerminalCommitRevision)
        XCTAssertTrue(reservation.subscription.isClosed)

        var returned = false
        let teardown = Task { @MainActor in
            await service.cancelRun(
                tabID: session.tabID, session: session, intent: .runtimeShutdown,
                completion: .terminalTeardownCompleted
            )
            returned = true
        }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertFalse(returned, "The second cancellation must join the held withdrawn provider")
        XCTAssertNil(session.activeRunOwnership, "No attempt should be active while retirement is held")
        XCTAssertNil(session.lastTerminalCommitRevision, "The second cancellation must not commit a synthetic attempt")

        shutdownGate.open()
        await teardown.value
        XCTAssertTrue(returned)
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertNil(session.lastTerminalCommitRevision, "The second cancellation must not commit after retirement")
        let shutdownCount = await controller.shutdownCount
        XCTAssertEqual(shutdownCount, 1)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testSecondCancellationJoinsPreviouslyWithdrawnPendingProviderShutdown() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        let predecessorID = UUID()
        await controller.emit(.providerTurnStarted(turnID: predecessorID))
        await until("predecessor starts") { session.activeRunOwnership != nil }
        await controller.emit(.turnsCompleted(turnIDs: [predecessorID], status: .completed))
        await until("predecessor settles") {
            session.runState == .completed && !session.runLifecycle.terminalCommitInProgress && session.activeRunOwnership == nil
        }
        let predecessorOwnership = try XCTUnwrap(session.lastTerminalCommitRevision?.ownership)
        let reservation = try XCTUnwrap(h.host.claudeCoordinator.reserveEventsForHostPreparation(for: session))
        let providerID = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await controller.emit(.approvalRequest(.init(
            requestID: .claudeControl("repeated-teardown-approval"), method: "control/can_use_tool",
            kind: .commandExecution, threadID: "fixture", turnID: providerID.uuidString, itemID: "tool"
        )))
        await until("provider approval is parked in host preparation") {
            listener.pendingApprovalIDs == ["repeated-teardown-approval"] && listener.isBusy
        }
        let shutdownGate = Gate()
        await controller.setShutdownSuspension { await shutdownGate.wait() }
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })

        // Publication-only cancellation withdraws the provider and detaches its listener
        // without waiting for retirement.
        await service.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown,
            completion: .terminalPublished
        )
        await until("withdrawn controller shutdown is held") { shutdownGate.isWaiting }
        XCTAssertFalse(h.host.claudeCoordinator.hasPendingProviderAdoption(for: session))

        var returned = false
        let teardown = Task { @MainActor in
            await service.cancelRun(
                tabID: session.tabID, session: session, intent: .runtimeShutdown,
                completion: .terminalTeardownCompleted
            )
            returned = true
        }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertFalse(returned, "A later teardown-completed cancellation must still join the withdrawn provider")
        let shutdownsBeforeRelease = await controller.shutdownCount
        XCTAssertEqual(shutdownsBeforeRelease, 0)
        XCTAssertNil(session.activeRunOwnership, "Withdrawal must not invent a provider attempt")
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, predecessorOwnership)
        let calls = await controller.inputBoundaryCalls
        XCTAssertEqual(calls.count(where: { $0 == "permission:repeated-teardown-approval:cancel" }), 1)

        shutdownGate.open()
        await teardown.value
        XCTAssertTrue(returned)
        let shutdownsAfterRelease = await controller.shutdownCount
        XCTAssertEqual(shutdownsAfterRelease, 1)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testReplacementTransportReopensTheExistingAttemptInboxAfterEOF() async throws {
        let f = try await fixture()
        let inbox = try XCTUnwrap(f.listener.reserve())
        inbox.finish()
        f.listener.detachTransport()
        await f.controller.resetEventsStreamForNewRun()
        _ = await f.harness.host.claudeCoordinator.test_installEventListener(for: f.session)
        XCTAssertTrue(f.listener.subscription === inbox)
        var returned = false
        let waiter = Task { @MainActor in
            let event = await inbox.next()
            returned = true
            return event
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertFalse(returned, "An old transport EOF must not end the replacement reservation")
        inbox.append(.settlementRecheck)
        let event = await waiter.value
        if case .settlementRecheck = event {} else { XCTFail("Replacement event must reach the retained reservation") }
        f.listener.close(inbox, returningTail: false)
        await cleanup(f)
    }

    func testUncertainSteerWriteCannotReplayProtectedProviderSuccess() async throws {
        let (h, session, controller, _) = try await spyFixture()
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let providerID = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: providerID))
        await until("provider starts") { session.runState == .running }
        let owner = try XCTUnwrap(session.activeRunOwnership)
        let image = AgentFileAttachment(source: .url("https://example.invalid/attempted.png"))
        try queueSteer("replacement instruction", in: session, service: service, files: [image])
        let gate = Gate()
        await controller.setFailSendAfterRecord(true)
        await controller.setSendSuspension { await gate.wait() }
        let accepted = await service.submitQueuedClaudeSteeringIfSupported(session: session)
        XCTAssertTrue(accepted)
        await until("physical write receipt is held") { gate.isWaiting }
        await controller.emit(.turnsCompleted(turnIDs: [providerID], status: .completed))
        XCTAssertEqual(session.activeRunOwnership, owner)
        session.draftText = "newer user edit"
        gate.open()
        await until("uncertain write fails and retires instead of replaying success") { session.runState == .failed && session.claudeController == nil && session.agentTask == nil }
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertEqual(session.draftText, "newer user edit")
        XCTAssertTrue(session.items.contains { $0.text == "replacement instruction" && $0.attachments == [image] })
        XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner)
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .failed)
        try await AsyncTestWait.waitUntil("retired controller cleanup finishes", timeout: 2) { await controller.shutdownCount == 1 }
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 1)
    }

    private func seedHydratedHistory(_ history: AgentTranscript, harness: AgentSessionLinkRunnerHarness, session: AgentTabSession, pendingUser: AgentChatItem? = nil) {
        // Mirror preparePersistedHydration's structured branch and hydrateSession: normalize
        // frozen caps, derive canonical working rows, install cold presentation and cursor.
        var saved = history
        if let pendingUser {
            saved.turns += AgentTranscriptIO.buildTranscript(from: [pendingUser], terminalState: .running, nextSequenceIndex: pendingUser.sequenceIndex + 1, policy: .liveSession(hidePendingQuestionToolCall: false)).turns
            saved.nextSequenceIndex = pendingUser.sequenceIndex + 1
            saved = AgentTranscriptCompactor.compact(saved, mode: .preserveDurableFrontier)
        }
        let transcript = AgentTranscriptProjectionBuilder.normalizedFrozenDetailedToolTailLimits(in: saved)
        let canonicalItems = AgentTranscriptIO.workingSourceItems(from: transcript)
        session.setItemsSilently(canonicalItems, reason: .persistedSessionHydration)
        AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(transcript, sourceItems: canonicalItems, to: session, isColdLoad: true)
        session.nextSequenceIndex = transcript.nextSequenceIndex
        session.hasSentFirstMessage = transcript.turns.contains { $0.request != nil }
        XCTAssertEqual(session.transcript, transcript)
    }

    /// The large-transcript settlement predicate's inputs, captured together so a failed wait reports every value.
    private struct LargeTranscriptSettlement: CustomStringConvertible {
        let preparationCount: Int
        let uniqueDeliveries: Int
        let runState: AgentSessionRunState
        let terminalCommitInProgress: Bool
        let listenerBusy: Bool

        var isSettled: Bool {
            preparationCount == 2 && uniqueDeliveries == 1996 && runState == .completed && !terminalCommitInProgress && !listenerBusy
        }

        var description: String {
            "settled=\(isSettled) preparationCount=\(preparationCount) uniqueDeliveries=\(uniqueDeliveries) runState=\(runState.rawValue) terminalCommitInProgress=\(terminalCommitInProgress) listenerBusy=\(listenerBusy)"
        }
    }

    func testLargeSavedTranscriptDoesNotMultiplyLiveRoutingWork() async throws {
        // Seed the retention tiers left by live compaction, then let the real compactor
        // trim and normalize once. Replaying every intermediate compaction is quadratic.
        let setupStarted = ContinuousClock.now
        var history = AgentTranscript.empty
        for index in stride(from: 0, to: 20000, by: 2) {
            history.turns += AgentTranscriptIO.buildTranscript(
                from: [.user("saved-user-\(index)", sequenceIndex: index), .assistant("saved-answer-\(index + 1)", sequenceIndex: index + 1)],
                terminalState: .completed, nextSequenceIndex: index + 2,
                policy: .liveSession(hidePendingQuestionToolCall: false)
            ).turns
            history.nextSequenceIndex = index + 2
        }
        // Keep 34 summary turns plus the final full turn, matching the measured live
        // fixture's 9,999 frozen turns, 2 working rows, and 70 working units.
        for index in history.turns.indices.dropLast() {
            history.turns[index].retentionTier = index < 9965 ? .archived : .summary
        }
        history = AgentTranscriptCompactor.compact(history, mode: .recomputeAll)
        XCTAssertEqual(history.nextSequenceIndex, 20000)
        XCTAssertEqual(history.turns.count, 10000)
        XCTAssertEqual(AgentTranscriptIO.workingSourceItems(from: history).count, 2)
        XCTAssertEqual(history.compactionFrontier?.frozenPrefixTurnCount, 9999)
        XCTAssertEqual(AgentTranscriptCompactor.estimatedWorkingUnitCount(for: history), 70)
        print("C2 compacted setup=\(setupStarted.duration(to: .now)) seededItems=20000 turns=\(history.turns.count) workingRows=\(AgentTranscriptIO.workingSourceItems(from: history).count) frozenPrefix=\(history.compactionFrontier?.frozenPrefixTurnCount ?? 0) workingUnits=\(AgentTranscriptCompactor.estimatedWorkingUnitCount(for: history))")
        var counts: [Int] = []
        for seedCount in [0, 20000] {
            let setupStarted = ContinuousClock.now
            print("C2 routing fixture begin seed=\(seedCount)")
            let f = try await fixture(mcp: true)
            f.harness.host.test_setAllowsScheduledDerivedTranscriptRefreshWithoutPromptManager(true)
            seedHydratedHistory(seedCount == 0 ? .empty : history, harness: f.harness, session: f.session)
            let baseline = f.session.transcriptPerformanceSnapshot
            var terminalStarted: ContinuousClock.Instant?
            var terminalDurations: [Duration] = []
            print("C2 routing fixture ready seed=\(seedCount) setup=\(setupStarted.duration(to: .now))")
            var resume: CheckedContinuation<Void, Never>?
            var preparationCount = 0
            f.harness.host.mcpRuntime.test_afterEpochBegan = {
                preparationCount += 1
                if preparationCount == 2, let terminalStarted { terminalDurations.append(terminalStarted.duration(to: .now)) }
                if preparationCount == 1 { await withCheckedContinuation { resume = $0 } }
            }
            var receivedCompletions = 0
            f.listener.test_onReceive = { event in
                if case .turnsCompleted = event { receivedCompletions += 1 }
            }
            var deliveries: [String: Int] = [:]
            f.listener.test_onDelivery = { event in
                if case .turnsCompleted = event {
                    terminalStarted = .now
                }
                if case let .stream(value) = event, value.type == "task_progress", let text = value.text {
                    deliveries[text, default: 0] += 1
                }
            }
            var frames: [[String: Any]] = []
            for i in 0 ..< 998 {
                frames.append(["type": "system", "subtype": "task_progress", "description": "progress-\(i)"])
            }
            frames += [result("first-terminal"), assistant("second-live")]
            for i in 998 ..< 1996 {
                frames.append(["type": "system", "subtype": "task_progress", "description": "progress-\(i)"])
            }
            frames.append(result("second-terminal"))
            XCTAssertEqual(frames.count + 1, 2000)
            var bytes = Data()
            for frame in frames {
                try bytes.append(JSONSerialization.data(withJSONObject: frame))
                bytes.append(10)
            }
            let started = ContinuousClock.now
            try await feed(assistant("first-live"), f.controller)
            await until("hold the adoption gap", timeout: .seconds(120)) { resume != nil }
            let busy = !f.harness.host.runtimeSessionStore.settlement(for: f.session).canJoinHostDrain
            XCTAssertTrue(busy)
            await f.controller.test_handleConfigurationStdoutChunk(bytes)
            await until("the whole burst is parked", timeout: .seconds(120)) { receivedCompletions == 2 }
            XCTAssertGreaterThan(f.listener.test_handoffCount, 1996, "One input burst is retained losslessly, not count-capped")
            resume?.resume()
            resume = nil
            func settlement() -> LargeTranscriptSettlement {
                LargeTranscriptSettlement(
                    preparationCount: preparationCount,
                    uniqueDeliveries: deliveries.count,
                    runState: f.session.runState,
                    terminalCommitInProgress: f.session.runLifecycle.terminalCommitInProgress,
                    listenerBusy: f.listener.isBusy
                )
            }
            // A generous watchdog detects hangs without treating CI performance as a correctness requirement.
            await until("both bursts settle", timeout: .seconds(120)) { settlement().isSettled }
            let elapsed = started.duration(to: .now)
            // No suspension separates this from the wait's final evaluation, so these are the values it judged.
            let settlementAtDeadline = settlement()
            print("C2 settlement seed=\(seedCount) phase=deadline elapsed=\(elapsed) \(settlementAtDeadline)")
            try terminalDurations.append(XCTUnwrap(terminalStarted).duration(to: .now))
            XCTAssertEqual(terminalDurations.count, 2)
            XCTAssertEqual(deliveries.count, 1996)
            XCTAssertTrue(deliveries.values.allSatisfy { $0 == 1 })
            counts.append(deliveries.values.reduce(0, +))
            XCTAssertNil(f.listener.subscription)
            XCTAssertEqual(f.listener.test_handoffCount, 0)
            XCTAssertFalse(f.listener.isBusy)
            let metrics = f.session.transcriptPerformanceSnapshot
            print("C2 routing seed=\(seedCount) frames=2000 deliveredProgress=\(counts.last!) elapsed=\(elapsed) terminals=\(terminalDurations) incrementalAttempts=\(metrics.incrementalImportAttemptCount - baseline.incrementalImportAttemptCount) successes=\(metrics.incrementalImportSuccessCount - baseline.incrementalImportSuccessCount) fallbacks=\(metrics.incrementalImportFallbackCount - baseline.incrementalImportFallbackCount) importMS=\(String(describing: metrics.lastImportDurationMS))")
            print("C2 refresh cost seed=\(seedCount) requests=\(metrics.refreshRequestCount - baseline.refreshRequestCount) immediate=\(metrics.refreshImmediateCount - baseline.refreshImmediateCount) coalesced=\(metrics.refreshCoalescedCount - baseline.refreshCoalescedCount) lastTotalMS=\(String(describing: metrics.lastRefreshTotalDurationMS)) maxTotalMS=\(String(describing: metrics.maxRefreshTotalDurationMS))")
            await cleanup(f)
        }
        XCTAssertEqual(counts, [1996, 1996])
    }

    func testAdoptedTurnsKeepRealMCPRouteUntilStopAndLateCleanupCannotRevokeSuccessor() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let manager = ServerNetworkManager.shared
            let window = WindowState(domainRuntime: AppDomainRuntimeComposition.shared.runtime)
            WindowStatesManager.shared.registerWindowState(window)
            let registration = try await AppDomainRuntimeComposition.shared.register(window.mcpServer.windowMCPToolCatalogService)
            let vm = window.agentModeViewModel
            var connections: [PersistentMCPTestEndpoint] = []
            var policies: [MCPRunRoutingCleanupReceipt] = []
            var fixtureWorkspace: WorkspaceModel?
            var session: AgentTabSession?
            var storeRegistration: AgentRunSessionStore.Registration?
            let authority = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: window.windowID)
            let cleanup: @MainActor () async -> Void = {
                if let session { await vm.claudeCoordinator.shutdownClaudeSession(session) }
                if let storeRegistration { await AgentRunSessionStore.cleanup(registration: storeRegistration) }
                for connection in connections {
                    connection.client.close()
                    await connection.connectionManager.stop()
                    await manager.debugRemoveConnection(connection.connectionID)
                }
                for policy in policies {
                    await manager.cleanupRunRoutingState(ownedBy: policy)
                }
                await vm.test_retireAndCancelFixture()
                await window.tearDown()
                if let fixtureWorkspace {
                    let deleted = await authority.delete(workspaceID: fixtureWorkspace.id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                    XCTAssertEqual(deleted.disposition, .applied)
                    let directory = window.workspaceManager.workspaceFileURL(for: fixtureWorkspace).deletingLastPathComponent()
                    if FileManager.default.fileExists(atPath: directory.path) {
                        do { try FileManager.default.removeItem(at: directory) }
                        catch { XCTFail("Remove Claude route fixture storage: \(error)") }
                    }
                }
                await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            do {
                await window.workspaceManager.awaitInitialized()
                let tabID = UUID(), sessionID = UUID()
                var workspace = WorkspaceModel(name: "Claude adopted route fixture", repoPaths: [])
                workspace.composeTabs = [ComposeTabState(id: tabID, name: "Claude route", activeAgentSessionID: sessionID)]
                workspace.activeComposeTabID = tabID
                let created = try await authority.create(workspace, fileURL: window.workspaceManager.workspaceFileURL(for: workspace))
                _ = try XCTUnwrap(created.disposition == .applied ? created : nil)
                fixtureWorkspace = workspace
                let persisted = AgentSession(id: sessionID, workspaceID: workspace.id, composeTabID: tabID, name: "Claude route", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
                let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let refreshed = await projection.refreshForAgentAdmission()
                XCTAssertTrue(refreshed)
                let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                XCTAssertTrue(switched.didSwitch)
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                let host = try XCTUnwrap(adopted ? vm.runtimeHost : nil)
                XCTAssertNotEqual(host.routeID, window.windowID)
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)
                let live = await vm.ensureSessionReady(tabID: tabID, reconnectActiveProviders: false)
                session = live
                let registered = await AgentRunSessionStore.register(sessionID: sessionID)
                storeRegistration = registered
                live.mcpControlContext = try .init(sessionID: sessionID, activationID: UUID(), writerIdentity: controlWriterIdentity(for: live), registration: registered, currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil, originatingConnectionID: nil, interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil), suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false, taskLabelKind: .pair, autoEditOverride: nil)
                let controller = MonitorFakeNativeController()
                let runID = UUID()
                live.installRunID(runID)
                live.claudeController = controller
                let originalListener = await vm.claudeCoordinator.test_installEventListener(for: live)
                @MainActor func connect(_ runID: UUID) async throws -> (PersistentMCPTestEndpoint, MCPRunRoutingCleanupReceipt) {
                    let policy = await manager.installClientConnectionPolicy(
                        for: AgentProviderKind.claudeMCPClientID, windowID: host.routeID,
                        restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                        reason: "Claude adoption route regression", ttl: 60, tabID: tabID, runID: runID,
                        additionalTools: [MCPWindowToolName.getFileTree], purpose: .agentModeRun, taskLabelKind: .pair,
                        allowsAgentExternalControlTools: false, routingOwner: host.route,
                        originatingContextSource: host.originatingContextSource
                    )
                    let receipt = try XCTUnwrap(policy)
                    policies.append(receipt)
                    await manager.setEnabled(true)
                    let endpoint = try await PersistentMCPTestEndpoint.make(label: "claude-adoption-route", networkManager: manager, clientName: AgentProviderKind.claudeMCPClientID, requiredToolNames: [MCPWindowToolName.getFileTree])
                    connections.append(endpoint)
                    return (endpoint, receipt)
                }
                @MainActor func callTree(_ connection: PersistentMCPTestEndpoint, runID: UUID) async throws {
                    let response = try await connection.callTool(name: MCPWindowToolName.getFileTree, arguments: ["type": "roots"], timeoutSeconds: 3)
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                    XCTAssertNil(object["error"])
                    let result = try XCTUnwrap(object["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true)
                    let routed = await manager.debugCachedRunID(for: connection.connectionID)
                    XCTAssertEqual(routed, runID)
                    XCTAssertEqual(host.route.runRouteBindings.connectionID(forRunID: runID), connection.connectionID)
                }
                // The process connection is initially admitted during a scheduled attempt. Its
                // committed read route survives returning the controller to the idle listener.
                let initial = live.beginRunAttempt(source: "Claude scheduled process connection")
                let (connection, originalPolicy) = try await connect(runID)
                try XCTUnwrap(originalListener).routingCleanup = AgentSessionRuntimeHost.RunRoutingCleanup.registered([originalPolicy])
                XCTAssertTrue(live.endRunAttempt(ifCurrent: initial, source: "Claude process now idle"))
                var epochs: [AgentRunTurnEpoch] = []
                for index in 0 ..< 2 {
                    let turnID = UUID()
                    await controller.emit(.providerTurnStarted(turnID: turnID))
                    await until("real-route provider turn adopts") { live.runState == .running }
                    try epochs.append(XCTUnwrap(live.activeRunOwnership?.turnEpoch))
                    XCTAssertEqual(live.runID, runID)
                    try await callTree(connection, runID: runID)
                    await controller.emit(.stream(.init(type: "content", text: "route answer \(index)")))
                    await controller.emit(.turnsCompleted(turnIDs: [turnID], status: .completed))
                    await until("real-route terminal publishes") { live.runState == .completed && !live.runLifecycle.terminalCommitInProgress }
                    XCTAssertEqual(host.route.runRouteBindings.connectionID(forRunID: runID), connection.connectionID)
                }
                XCTAssertNotEqual(epochs[0], epochs[1])
                let preparation = Gate()
                vm.mcpRuntime.test_afterEpochBegan = { await preparation.wait() }
                defer { preparation.open()
                    vm.mcpRuntime.test_afterEpochBegan = nil
                }
                let installedListener = await vm.claudeCoordinator.test_installEventListener(for: live)
                let listener = try XCTUnwrap(installedListener)
                await controller.emit(.providerTurnStarted(turnID: UUID()))
                await until("third turn waits in fresh epoch preparation") { preparation.isWaiting }
                XCTAssertEqual(vm.mcpRuntime.mcpSnapshot(for: live)?.status, .running)
                let adoption = listener.adoptionTask
                let execution = try XCTUnwrap(host.scope.linkExecution)
                let endpoint = try XCTUnwrap(execution.agentSessionLinkObserverEndpoint(tabID: tabID))
                let candidate = try XCTUnwrap(execution.agentSessionLinkRuntimeCandidate(for: endpoint, displayName: "Claude route"))
                let observer = DomainAgentSessionLinkEndpointIdentity(windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(), persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1)
                let stop = await execution.agentSessionLinkPerformStop(
                    to: candidate,
                    request: .init(requestID: UUID(), linkID: UUID(), linkGeneration: 1, observerEndpoint: observer, observerDisplayName: "Overseer"),
                    liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                    commitAuthorization: { .committed }
                )
                if case let .settled(receipt) = stop {
                    XCTAssertEqual(receipt.result, .stopped)
                    XCTAssertEqual(receipt.stopRequested, true)
                    XCTAssertEqual(receipt.resultingRunState, "pending_start_withdrawn")
                } else { XCTFail("Pending adoption must produce an attributed managed Stop receipt") }
                preparation.open()
                await adoption?.value
                XCTAssertNil(live.activeRunOwnership)
                XCTAssertFalse(live.mcpFollowUpRunPending)
                try await AsyncTestWait.waitUntil("Stop retires the process route", timeout: 3) {
                    await manager.debugCachedRunID(for: connection.connectionID) == nil
                }
                XCTAssertNil(host.route.runRouteBindings.connectionID(forRunID: runID))
                XCTAssertTrue(originalPolicy.isConsumed)
                let successorID = UUID()
                live.installRunID(successorID)
                let successorAttempt = live.beginRunAttempt(source: "Claude successor process connection")
                let (successor, successorPolicy) = try await connect(successorID)
                await vm.cleanupMCPRunRoutingForDiscardedSession(boundSessionID: sessionID, liveSession: live, explicitRunID: runID, reason: "late retired Claude cleanup fixture")
                await manager.cleanupRunRoutingState(ownedBy: originalPolicy)
                XCTAssertFalse(successorPolicy.isConsumed)
                try await callTree(successor, runID: successorID)
                XCTAssertTrue(live.endRunAttempt(ifCurrent: successorAttempt, source: "Claude route fixture complete"))
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }

    func testAdoptedTurnCleanupRetainsRegistrationBeforeListenerReplacement() async throws {
        let f = try await fixture()
        var receipts: [MCPRunRoutingCleanupReceipt] = []
        do {
            let manager = ServerNetworkManager.shared
            let route = f.harness.host.runtimeHost.route
            let runID = try XCTUnwrap(f.session.runID)
            let client = "adopted-cleanup-\(UUID().uuidString)"
            let installed = await manager.installClientConnectionPolicy(
                for: client, windowID: route.identity.routeID, restrictedTools: [], runID: runID,
                purpose: .agentModeRun, routingOwner: route
            )
            let original = try XCTUnwrap(installed)
            receipts.append(original)
            f.listener.routingCleanup = AgentSessionRuntimeHost.RunRoutingCleanup.registered([original])
            try await feed(assistant("original provider turn"), f.controller)
            await until("registered provider turn adopts") { f.session.runState == .running }
            XCTAssertNil(route.runRouteBindings.connectionID(forRunID: runID), "Adopting a provider turn does not turn pending policy into a connection")
            let ownership = try XCTUnwrap(f.session.activeRunOwnership)
            let teardown = try XCTUnwrap(f.session.claimRunAttemptTerminalTeardown(ownership: ownership, terminalState: .cancelled))
            let replaced = await manager.installClientConnectionPolicy(
                for: client, windowID: route.identity.routeID, restrictedTools: ["edit_file"], runID: runID,
                purpose: .agentModeRun, routingOwner: route
            )
            let successor = try XCTUnwrap(replaced)
            receipts.append(successor)
            f.listener.routingCleanup = AgentSessionRuntimeHost.RunRoutingCleanup.registered([successor])
            // Model the existing synchronous controller-detach boundary. Teardown already captured
            // the original terminal resources, so it must not consult the listener again after this.
            f.session.claudeController = nil
            await teardown()
            await teardown()
            f.session.claudeController = f.controller
            XCTAssertTrue(original.isConsumed)
            XCTAssertFalse(successor.isConsumed)
            let policy = await manager.debugRunPolicyState(for: runID)
            XCTAssertEqual(policy?.restrictedTools, ["edit_file"])
            try await feed(result("original-final"), f.controller)
            await until("original provider turn publishes") { f.session.runState == .completed && !f.session.runLifecycle.terminalCommitInProgress }
            await f.harness.host.runtimeHost.cleanupRunRouting(.registered([successor]), reason: "fixture_complete")
            let finalPolicy = await manager.debugRunPolicyState(for: runID)
            XCTAssertNil(finalPolicy)
        } catch {
            for receipt in receipts {
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
            }
            await cleanup(f)
            throw error
        }
        await cleanup(f)
    }

    func testNextProviderAttemptWaitsForPriorTerminalPublication() async throws {
        let f = try await fixture(mcp: true)
        let gate = Gate()
        f.harness.host.test_setTerminalPublicationOverride { revision, successor, session in
            await gate.wait()
            f.harness.host.test_setTerminalPublicationOverride(nil)
            return await f.harness.host.test_publishTerminalCommit(revision, successorKind: successor, for: session)
        }
        try await feed(assistant("first"), f.controller)
        await until("first attempt starts") { f.session.runState == .running }
        let first = try XCTUnwrap(f.session.activeRunOwnership)
        let epochPreparation = Gate()
        f.harness.host.mcpRuntime.test_afterEpochBegan = { await epochPreparation.wait() }
        let bytes = try [result("first-final"), assistant("second")].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        await f.controller.test_handleConfigurationStdoutChunk(bytes)
        await until("prior publication is held") { gate.isWaiting && f.listener.pendingProviderTurnID != nil }
        XCTAssertTrue(f.session.runLifecycle.terminalCommitInProgress)
        XCTAssertEqual(f.session.mcpControlContext?.currentEpoch, first.turnEpoch)
        XCTAssertNil(f.session.activeRunOwnership)
        gate.open()
        await until("handed-back turn is preparing its fresh epoch") { epochPreparation.isWaiting }
        XCTAssertTrue(f.session.mcpFollowUpRunPending)
        XCTAssertEqual(f.harness.host.mcpRuntime.mcpSnapshot(for: f.session)?.status, .running)
        epochPreparation.open()
        await until("second starts after publication") { f.session.runState == .running && f.session.activeRunOwnership?.attemptID != first.attemptID }
        XCTAssertNotEqual(f.session.activeRunOwnership?.turnEpoch, first.turnEpoch)
        try await feed(result("second-final"), f.controller)
        await until("second publishes") { f.session.runState == .completed && !f.session.runLifecycle.terminalCommitInProgress }
        await cleanup(f)
    }

    func testQueuedFollowUpIsRetainedWhenHandedBackProviderWorkWinsAdmission() async throws {
        try await assertQueuedFollowUpSurvivesHandback(duringPublication: false)
    }

    func testQueuedFollowUpSurvivesProviderArrivalDuringTerminalPublication() async throws {
        try await assertQueuedFollowUpSurvivesHandback(duringPublication: true)
    }

    func testHandedBackProviderTurnKeepsQueuedComposerAndFollowUpInOrder() async throws {
        try await assertQueuedFollowUpSurvivesHandback(duringPublication: true, withComposerTurn: true)
    }

    func testDeferredComposerAndFollowUpAreSentOnceInOrderAfterProviderFinishes() async throws {
        let (h, session, controller, listener) = try await spyFixture()
        h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        let first = UUID(), next = UUID()
        await controller.setTurnInFlight(true)
        await controller.emit(.providerTurnStarted(turnID: first))
        await until("first provider turn is active") { session.claudeExpectedTurnIDs == [first] && listener.adoptionTask == nil }

        let turn = AgentQueuedComposerTurn(displayText: "local composer", tags: [], workflow: nil, workflowGeneration: 0)
        let fence = AgentRunStartStopFence(session: session)
        let composer = AgentTabSession.PendingInstruction(providerText: "first queued input", localDraftText: turn.displayText, stopFence: fence, queuedTurn: turn)
        let followUp = AgentTabSession.PendingInstruction(providerText: "second queued input", localDraftText: "another draft", stopFence: fence)
        session.pendingInstructions = [composer, followUp]
        let publication = Gate()
        h.host.test_setTerminalPublicationOverride { revision, successor, session in
            await publication.wait()
            h.host.test_setTerminalPublicationOverride(nil)
            return await h.host.test_publishTerminalCommit(revision, successorKind: successor, for: session)
        }
        await controller.emit(.turnCompleted(turnID: first, status: .completed))
        await until("previous terminal result is held") { publication.isWaiting }
        await controller.emit(.providerTurnStarted(turnID: next))
        await until("provider has started its own second turn") { listener.pendingProviderTurnID == next }
        publication.open()
        await until("second provider turn takes over") { session.claudeExpectedTurnIDs == [next] && listener.adoptionTask == nil }
        let before = await controller.sentMessages
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(session.pendingInstructions, [composer, followUp])

        await controller.setTurnInFlight(false)
        await controller.emit(.turnCompleted(turnID: next, status: .completed))
        let ordered = [composer, followUp]
        var previous = next
        for (index, input) in ordered.enumerated() {
            let remaining = Array(ordered.dropFirst(index + 1))
            await until("the next queued input has its own turn") {
                session.pendingInstructions == remaining && session.claudeExpectedTurnIDs.count == 1
                    && !session.claudeExpectedTurnIDs.contains(previous)
            }
            previous = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
            let sent = await controller.sentMessages
            XCTAssertEqual(sent.count, index + 1)
            XCTAssertTrue(sent.last?.contains(input.providerText) == true)
            XCTAssertEqual(session.items.count(where: { $0.id == turn.id }), 1)
            await controller.completeLastTurn()
        }
        await until("queue settles") { session.runState == .completed && session.agentTask == nil && !session.runLifecycle.terminalCommitInProgress }
        let settled = await controller.sentMessages
        XCTAssertEqual(settled.count, ordered.count)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testFreshProviderTurnCannotTakePriorityOverUnrelatedQueuedWork() async throws {
        let f = try await fixture(mcp: true)
        let queued = AgentTabSession.PendingInstruction.providerOnly("unrelated queued work")
        f.session.pendingInstructions = [queued]
        try await feed(assistant("unrelated provider turn"), f.controller)
        await until("unrelated provider work is refused") { f.session.claudeController == nil }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertEqual(f.session.pendingInstructions, [queued])
        XCTAssertNil(f.session.mcpControlContext?.currentEpoch)
        await cleanup(f)
    }

    private func assertQueuedFollowUpSurvivesHandback(duringPublication: Bool, withComposerTurn: Bool = false) async throws {
        let f = try await fixture(mcp: true)
        let publication = Gate()
        f.harness.host.test_setTerminalPublicationOverride { revision, successor, session in
            await publication.wait()
            f.harness.host.test_setTerminalPublicationOverride(nil)
            return await f.harness.host.test_publishTerminalCommit(revision, successorKind: successor, for: session)
        }
        try await feed(assistant("first"), f.controller)
        await until("first provider attempt starts") { f.session.runState == .running }
        let first = try XCTUnwrap(f.session.activeRunOwnership)
        let queued = AgentTabSession.PendingInstruction(providerText: "queued follow-up M", localDraftText: "local draft M", stopFence: .init(session: f.session), skipsSlashExpansion: true)
        var expected = [queued]
        if withComposerTurn {
            let turn = AgentQueuedComposerTurn(displayText: "next draft", tags: [], workflow: nil, workflowGeneration: 0)
            expected.insert(.init(providerText: "expanded draft", localDraftText: turn.displayText, stopFence: .init(session: f.session), queuedTurn: turn), at: 0)
        }
        f.session.pendingInstructions = expected
        if duringPublication {
            // Deliver the next turn only after the barrier owns the queued follow-up.
            try await feed(result("first-final"), f.controller)
            await until("prior attempt released its owner during publication") {
                publication.isWaiting && f.session.activeRunOwnership == nil
            }
            XCTAssertTrue(f.session.mcpFollowUpRunPending)
            try await feed(assistant("second"), f.controller)
        } else {
            let bytes = try [result("first-final"), assistant("second")].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
            await f.controller.test_handleConfigurationStdoutChunk(bytes)
        }
        await until("prior publication and provider handback are held") { publication.isWaiting && f.listener.pendingProviderTurnID != nil }
        let pendingTurn = f.listener.pendingProviderTurnID
        publication.open()
        let nextTurn = try XCTUnwrap(pendingTurn)
        await until("provider adoption wins and the follow-ups remain owed") {
            guard let current = f.session.activeRunOwnership else { return false }
            return f.session.runState == .running && current.attemptID != first.attemptID && f.session.pendingInstructions == expected
        }
        XCTAssertEqual(f.session.claudeExpectedTurnIDs, [nextTurn])
        XCTAssertFalse(f.session.items.contains { $0.kind == .user }, "No queued input has been sent")
        XCTAssertEqual(f.session.pendingInstructions, expected, "Order, drafts, original Stop fences and expansion policy must survive together")
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID)
        XCTAssertTrue(f.session.pendingInstructions.isEmpty, "Only explicit Stop withdraws the retained follow-up")
        await cleanup(f)
    }

    func testStopWithdrawsHandedBackWorkWithoutBypassingPriorTerminalPublication() async throws {
        let f = try await fixture(mcp: true)
        let publication = Gate()
        f.harness.host.test_setTerminalPublicationOverride { revision, successor, session in
            await publication.wait()
            f.harness.host.test_setTerminalPublicationOverride(nil)
            return await f.harness.host.test_publishTerminalCommit(revision, successorKind: successor, for: session)
        }
        try await feed(assistant("first"), f.controller)
        await until("first provider attempt starts") { f.session.runState == .running }
        let first = try XCTUnwrap(f.session.activeRunOwnership)
        let bytes = try [result("first-final"), assistant("second")].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        await f.controller.test_handleConfigurationStdoutChunk(bytes)
        await until("prior publication and next adoption are held") { publication.isWaiting && f.listener.pendingProviderTurnID != nil }
        var stopReturned = false
        let stop = Task { @MainActor in
            await f.harness.host.cancelAgentRun(tabID: f.session.tabID, completion: .terminalTeardownCompleted)
            stopReturned = true
        }
        await until("pending provider work is detached") { f.session.claudeController == nil }
        XCTAssertFalse(stopReturned)
        XCTAssertEqual(f.session.runState, .completed, "Stop of unadopted work must not rewrite its predecessor's terminal outcome")
        publication.open()
        await stop.value
        XCTAssertFalse(f.session.runLifecycle.terminalCommitInProgress)
        XCTAssertEqual(f.session.lastTerminalCommitRevision?.ownership, first)
        if case .accepted = f.session.runLifecycle.lastTerminalPublicationResult {} else { XCTFail("The predecessor still publishes its one accepted terminal result") }
        XCTAssertFalse(f.listener.isBusy)
        XCTAssertNil(f.session.activeRunOwnership)
        await cleanup(f)
    }

    func testUnexpectedStreamEndFailsOwnedProviderAttempt() async throws {
        let f = try await fixture()
        try await feed(assistant("unfinished"), f.controller)
        await until("provider attempt starts") { f.session.runState == .running }
        let owner = f.session.activeRunOwnership
        await f.controller.test_handleStdoutEOF()
        await until("EOF fails rather than silently idling or restarting") { f.session.runState == .failed && f.session.claudeController == nil }
        XCTAssertEqual(f.session.lastTerminalCommitRevision?.ownership, owner)
        XCTAssertNil(f.listener.subscription)
        await cleanup(f)
    }

    func testPreparedSuccessorIsConsumedWithoutAnotherEpochTransition() async throws {
        let f = try await fixture(mcp: true)
        await f.harness.host.mcpRuntime.prepareWaitTrackingForRunStart(session: f.session, stopFence: .init(session: f.session))
        let prepared = try XCTUnwrap(f.session.mcpControlContext?.preparedEpoch)
        var preparations = 0
        f.harness.host.mcpRuntime.test_afterEpochBegan = { preparations += 1 }
        try await feed(assistant("prepared successor"), f.controller)
        await until("successor is adopted") { f.session.runState == .running }
        XCTAssertEqual(f.session.activeRunOwnership?.turnEpoch, prepared)
        XCTAssertNil(f.session.mcpControlContext?.preparedEpoch)
        XCTAssertNil(f.session.mcpControlContext?.pendingEpochTransition)
        XCTAssertEqual(preparations, 0)
        try await feed(result(), f.controller)
        await until("successor terminal is published") { f.session.runState == .completed && !f.session.runLifecycle.terminalCommitInProgress }
        await cleanup(f)
    }

    func testRebindRetiresPendingOwnerWithoutWritingIntoReplacementOrSecondWindow() async throws {
        let f = try await fixture(mcp: true)
        let other = try await fixture()
        let gate = Gate()
        f.harness.host.mcpRuntime.test_afterEpochBegan = { await gate.wait() }
        try await feed(assistant("old binding"), f.controller)
        await until("old epoch preparation is held") { gate.isWaiting }
        let adoption = f.listener.adoptionTask
        _ = f.harness.host.test_installPersistentSessionBinding(sessionID: UUID(), on: f.session)
        gate.open()
        await adoption?.value
        try await feed(assistant("stale work"), f.controller)
        try await feed(assistant("other window"), other.controller)
        try await feed(result("other-window-final"), other.controller)
        await until("other window independently settles") { other.session.runState == .completed && other.session.lastTerminalCommitRevision != nil }
        XCTAssertNil(f.session.claudeController)
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertTrue(f.session.items.isEmpty, "No refusal or stale output may write into the replacement binding")
        XCTAssertFalse(f.listener.isCurrent())
        XCTAssertTrue(other.session.items.contains { $0.text.contains("other-window-final") })
        await cleanup(f)
        await cleanup(other)
    }

    func testStopDuringEpochPreparationCannotReadoptOrRetainRunningMask() async throws {
        let f = try await fixture(mcp: true)
        var resume: CheckedContinuation<Void, Never>?
        f.harness.host.mcpRuntime.test_afterEpochBegan = {
            await withCheckedContinuation { resume = $0 }
        }
        try await feed(assistant("pending adoption"), f.controller)
        await until("epoch preparation is suspended") { resume != nil }
        XCTAssertTrue(f.listener.isBusy)
        XCTAssertTrue(f.session.mcpFollowUpRunPending)
        XCTAssertEqual(f.harness.host.mcpRuntime.mcpSnapshot(for: f.session)?.status, .running)
        let busy = !f.harness.host.runtimeSessionStore.settlement(for: f.session).canJoinHostDrain
        XCTAssertTrue(busy)
        let adoption = f.listener.adoptionTask
        await f.harness.host.cancelAgentRun(tabID: f.session.tabID)
        resume?.resume()
        resume = nil
        await adoption?.value
        await until("pending owner is retired") { !f.listener.isBusy && f.session.claudeController == nil }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertNil(f.session.activeRunOwnership)
        XCTAssertNil(f.session.agentTask)
        XCTAssertFalse(f.session.mcpFollowUpRunPending)
        XCTAssertNil(f.session.mcpControlContext?.pendingEpochTransition)
        XCTAssertEqual(f.session.runState, .cancelled)
        XCTAssertNil(f.session.lastTerminalCommitRevision, "Withdrawing preparation must not synthesize a terminal attempt under the old epoch")
        if let context = f.session.mcpControlContext {
            let epoch = await AgentRunSessionStore.currentEpoch(for: context.registration)
            XCTAssertEqual(context.currentEpoch, epoch, "Accepted-but-cancelled preparation cannot strand the store ahead of its owner")
            XCTAssertEqual(context.preparedEpoch, epoch)
        }
        await cleanup(f)
    }

    // MARK: - PR 2: Cooperative Mid-Turn Steering Integration Tests

    private func startCooperativeSpyRun(
        cooperative: Bool = true,
        replacement: MonitorFakeNativeController? = nil
    ) async throws -> (
        harness: AgentSessionLinkRunnerHarness,
        session: AgentTabSession,
        controller: MonitorFakeNativeController,
        hostTurnID: UUID
    ) {
        let (h, session, controller, _) = try await spyFixture(replacement: replacement)
        await controller.setSupportsCooperativeSteering(cooperative)
        let row = AgentChatItem.user("host A", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let service = h.host.test_initializeRunService(expectedPIDPolicyArmer: { _ in true })
        try await h.host.test_composeRunService(service).startRun(
            tabID: session.tabID,
            session: session,
            origin: h.startCommand(for: session),
            initialUserMessage: row.text,
            initialMessageForRun: row.text,
            attachments: [],
            initialUserItemID: row.id
        )
        await until("host turn A is registered") { !session.claudeExpectedTurnIDs.isEmpty }
        if cooperative {
            await controller.emit(.runtimeInit(.init(
                sessionID: "monitor-native-session",
                tools: [],
                mcpServerStatuses: [:],
                initializeResponse: nil,
                supportsCooperativeSteering: true
            )))
            await until("cooperative capability is observed on session") {
                session.supportsClaudeCooperativeSteeringForCurrentController
            }
        }
        let hostID = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        return (h, session, controller, hostID)
    }

    @discardableResult
    private func queueProductionClaudeSteer(
        _ text: String,
        in session: AgentTabSession,
        harness: AgentSessionLinkRunnerHarness,
        files: [AgentFileAttachment] = [],
        inputAdmission: AgentSessionProviderInputRuntime.Admission? = nil
    ) -> Bool {
        let row = AgentChatItem.user(text, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        return harness.host.runtimeSessionStore.startup.queueClaudeSteering(
            session: session,
            service: harness.host.runService,
            wrappedText: text,
            attachments: files,
            taggedFiles: [],
            draftText: text,
            userItem: row,
            localComposerCandidate: nil,
            skipsSlashExpansion: false,
            inputAdmission: inputAdmission
        )
    }

    private func installCooperativePreparationGate(
        _ gate: Gate,
        for session: AgentTabSession,
        harness: AgentSessionLinkRunnerHarness
    ) {
        harness.host.claudeCoordinator.installHostCapabilities(.init(
            isSessionCurrent: { $0 === session },
            requestUIRefresh: { _, _ in },
            scheduleSave: { _ in },
            stageClaudeResumeRecoveryHandoff: { _ in true },
            prependPendingHandoff: { text, _ in text },
            qualifyAgentSessionLinkProviderInputRoute: { _, _ in
                await gate.wait()
                return .notRequired
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in true },
            decorateAgentSessionLinkPrompt: { text, _, _ in .init(text: text, claim: nil, mustAbortDispatch: false) },
            acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
            recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in },
            recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
            acceptAgentSessionLinkPromptClaim: { _, _, _ in }
        ), providerBindingService: harness.host.providerBindingService)
    }

    func testCooperativeSteerRecoversDequeuedDraftOnlyForTheOwnerAfterPredecessorCompletes() async throws {
        for ownsCleanup in [true, false] {
            let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
            await controller.setTurnInFlight(true)
            let gate = Gate()
            installCooperativePreparationGate(gate, for: session, harness: h)
            let original = AgentFileAttachment(source: .url("https://example.invalid/original.png"))
            let newer = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
            var current = true
            XCTAssertTrue(queueProductionClaudeSteer(
                "never sent", in: session, harness: h, files: [original],
                inputAdmission: .init(isCurrent: { current }, ownsCleanup: { ownsCleanup })
            ))
            await until("B leaves the queue and suspends in route preparation") { gate.isWaiting }
            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
            await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .completed))
            await until("A completes with B still held") { !session.claudeExpectedTurnIDs.contains(hostA) }
            XCTAssertTrue(session.hasActiveClaudeCooperativeSettlementHolds())
            session.draftText = "new text"
            session.pendingFileAttachments = [newer]
            current = false
            gate.open()
            await until("B refused without dispatch and A settled") {
                session.runState == .completed && session.agentTask == nil && session.claudeSteeringFlushTask == nil
            }
            XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds())
            XCTAssertEqual(session.draftText, ownsCleanup ? "never sent\nnew text" : "new text")
            XCTAssertEqual(session.pendingFileAttachments, ownsCleanup ? [original, newer] : [newer])
            let count = await controller.sentCount
            XCTAssertEqual(count, 1)
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testCooperativeSteerDefersSettlementWhenACompletesDuringSuspendedBPreparation() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let prepGate = Gate()
        installCooperativePreparationGate(prepGate, for: session, harness: h)

        XCTAssertTrue(queueProductionClaudeSteer("coop B", in: session, harness: h))
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.isEmpty, "Cooperative steering must not claim superseding protection")
        XCTAssertTrue(session.hasActiveClaudeCooperativeSettlementHolds(), "Cooperative hold must be acquired synchronously on acceptance")

        // Suspended in preparation BEFORE beginInputHandoff, so A's completion is consumed immediately.
        await until("B is suspended in cooperative preparation") { prepGate.isWaiting }
        await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .completed))
        await until("A is removed from expected turns while hold keeps run active") {
            !session.claudeExpectedTurnIDs.contains(hostA)
        }
        XCTAssertTrue(session.runState.isActive, "Cooperative hold must keep run active while B is preparing")

        prepGate.open()
        await until("B registers in expected turns and releases hold") {
            !session.claudeExpectedTurnIDs.isEmpty && !session.hasActiveClaudeCooperativeSettlementHolds()
        }
        let hostB = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        await controller.emit(.turnsCompleted(turnIDs: [hostB], status: .completed))
        await until("run settles completed") { session.runState == .completed && session.agentTask == nil }

        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        let deliveries = await controller.sentDeliveries
        XCTAssertEqual(deliveries, [.standard, .cooperativeNext])
        let calls = await controller.inputBoundaryCalls
        XCTAssertFalse(calls.contains { $0.hasPrefix("interrupt:") }, "Cooperative steering must not interrupt")
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerPreservesPredecessorFailureWhenBSucceeds() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let prepGate = Gate()
        installCooperativePreparationGate(prepGate, for: session, harness: h)

        XCTAssertTrue(queueProductionClaudeSteer("coop B", in: session, harness: h))
        // Suspended in preparation BEFORE beginInputHandoff, so A's failure is consumed immediately.
        await until("B is suspended in cooperative preparation") { prepGate.isWaiting }

        // A fails before B registers; cooperative B must NOT mask or wipe A's failure.
        await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .failed))
        await until("A failure is consumed while hold keeps run active") {
            !session.claudeExpectedTurnIDs.contains(hostA)
        }
        XCTAssertTrue(session.runState.isActive)

        prepGate.open()
        await until("B registers") { !session.claudeExpectedTurnIDs.isEmpty }
        let hostB = try XCTUnwrap(session.claudeExpectedTurnIDs.first)
        await controller.emit(.turnsCompleted(turnIDs: [hostB], status: .completed))
        await until("aggregate outcome settles as failed") { session.runState == .failed && session.agentTask == nil }

        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .failed)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeTwoHoldsWithdrawingOneKeepsRunActiveUntilSecondSettles() async throws {
        for predecessorStatus in [NativeAgentRuntimeTurnStatus.completed, .failed] {
            let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
            await controller.setTurnInFlight(true)
            let prepGate = Gate()
            installCooperativePreparationGate(prepGate, for: session, harness: h)

            let b1Current = false
            var b2Current = true
            // Hold flush while both B1 and B2 are queued so both acquire cooperative holds via production admission.
            session.isMCPInstructionDispatchInProgress = true
            XCTAssertTrue(queueProductionClaudeSteer(
                "coop B1",
                in: session,
                harness: h,
                inputAdmission: .init(isCurrent: { b1Current }, ownsCleanup: { false })
            ))
            XCTAssertTrue(queueProductionClaudeSteer(
                "coop B2",
                in: session,
                harness: h,
                inputAdmission: .init(isCurrent: { b2Current }, ownsCleanup: { false })
            ))
            XCTAssertEqual(session.claudeCooperativeSettlementHolds?.holdIDs.count, 2)
            let b2ID = try XCTUnwrap(session.pendingClaudeSteeringInstructions.last?.id)

            // A completes while both holds are active.
            await controller.emit(.turnsCompleted(turnIDs: [hostA], status: predecessorStatus))
            await until("A is consumed while 2 holds are active") {
                !session.claudeExpectedTurnIDs.contains(hostA)
            }
            XCTAssertTrue(session.runState.isActive)

            // Run production flush: B1 is stale and withdrawn by production restoreQueuedClaudeSteeringDrafts;
            // B2 proceeds to preparation and holds on prepGate.
            session.isMCPInstructionDispatchInProgress = false
            let started = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(started)
            await until("B1 withdrawn via production flush while B2 holds in preparation") {
                prepGate.isWaiting && session.claudeCooperativeSettlementHolds?.holdIDs == [b2ID]
            }
            XCTAssertTrue(session.runState.isActive, "Second cooperative hold must keep run active after B1's production withdrawal")

            // Invalidate B2's admission and release preparation gate so production withdrawal releases the final hold.
            b2Current = false
            prepGate.open()

            let expectedState: AgentSessionRunState = predecessorStatus == .failed ? .failed : .completed
            await until("final production hold withdrawal settles retained outcome") {
                session.runState == expectedState && session.agentTask == nil
            }
            XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, expectedState)
            XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds())
            let sentCount = await controller.sentCount
            XCTAssertEqual(sentCount, 1, "Neither withdrawn cooperative instruction may write")
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testCooperativeCompletionRacingHostRegistrationSettlesViaInputHandoff() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        await controller.setImmediateReplyDuringSend(true)

        XCTAssertTrue(queueProductionClaudeSteer("coop racing B", in: session, harness: h))
        await until("B immediate completion is delivered after handoff registration") {
            session.items.contains { $0.text.contains("immediate-steer-reply") }
        }
        // A is still outstanding; run must stay active until A completes.
        XCTAssertTrue(session.runState.isActive)
        XCTAssertTrue(session.claudeExpectedTurnIDs.contains(hostA))

        await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .completed))
        await until("run settles cleanly once A completes") {
            session.runState == .completed && session.agentTask == nil
        }
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .completed)
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerPreservesPendingApprovalActionable() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)

        let approval = AgentApprovalRequest(
            id: UUID(),
            requestID: .claudeControl("approval-receipt-1"),
            method: "control/can_use_tool",
            kind: .commandExecution,
            threadID: "monitor-native-session",
            turnID: "turn-1",
            itemID: "toolu_approval",
            reason: "Run command",
            command: "echo hi",
            cwd: nil,
            grantRoot: nil,
            details: []
        )
        await controller.emit(.approvalRequest(approval))
        await until("session enters waitingForApproval") {
            session.runState == .waitingForApproval && session.pendingApproval?.id == approval.id
        }

        XCTAssertTrue(queueProductionClaudeSteer("coop while waiting approval", in: session, harness: h))
        await until("cooperative steer is sent") {
            session.claudeAcceptedHostTurnIDs.count == 2
        }

        XCTAssertEqual(session.runState, .waitingForApproval, "Cooperative steering must not synthesize .running over .waitingForApproval")
        XCTAssertEqual(session.pendingApproval?.id, approval.id, "Pending approval must remain actionable")
        let responses = await controller.permissionResponses
        XCTAssertTrue(responses.isEmpty, "Cooperative steering must not cancel pending permissions")

        // User can still approve the preserved permission request.
        await controller.respondToPermissionRequest(id: "approval-receipt-1", decision: .accept)
        let afterApprove = await controller.permissionResponses
        XCTAssertEqual(afterApprove.count, 1)
        XCTAssertEqual(afterApprove.first?.id, "approval-receipt-1")
        XCTAssertEqual(afterApprove.first?.decision, .accept)

        let expectedIDs = Array(session.claudeExpectedTurnIDs)
        XCTAssertTrue(expectedIDs.contains(hostA))
        await controller.emit(.turnsCompleted(turnIDs: expectedIDs, status: .completed))
        await until("run completes after approval") { session.runState == .completed && session.agentTask == nil }
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerPreservesActiveToolTrackingState() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)

        let providerInvocationID = UUID()
        let trackerInvocationID = UUID()
        h.host.claudeCoordinator.handleClaudeProviderRepoPromptToolCall(
            invocationID: providerInvocationID,
            toolName: "mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__read_file",
            argsJSON: #"{"path":"a"}"#,
            session: session
        )
        h.host.claudeCoordinator.handleClaudeTrackerToolCall(
            invocationID: trackerInvocationID,
            toolName: "read_file",
            args: ["path": .string("a")],
            session: session
        )
        let toolItemsBeforeSteer = session.items.filter { $0.kind == .toolCall || $0.kind == .toolResult }
        XCTAssertEqual(toolItemsBeforeSteer.count, 1)
        XCTAssertEqual(toolItemsBeforeSteer.first?.toolInvocationID, providerInvocationID)

        XCTAssertTrue(queueProductionClaudeSteer("coop during active tool", in: session, harness: h))
        await until("cooperative steer is sent") {
            session.claudeAcceptedHostTurnIDs.count == 2
        }

        // Because cooperative steering skips handler.resetTurnState, the tracker-to-provider
        // invocation mapping survives and updates the existing tool item in place.
        h.host.claudeCoordinator.handleClaudeTrackerToolResult(
            invocationID: trackerInvocationID,
            toolName: "read_file",
            args: nil,
            resultJSON: "{\"ok\":true}",
            isError: false,
            session: session
        )
        let toolItemsAfterResult = session.items.filter { $0.kind == .toolCall || $0.kind == .toolResult }
        XCTAssertEqual(toolItemsAfterResult.count, 1, "Active tool tracking must update the existing correlated tool card without duplicating")
        XCTAssertEqual(toolItemsAfterResult.first?.kind, .toolResult)
        XCTAssertEqual(toolItemsAfterResult.first?.toolInvocationID, providerInvocationID)

        let expectedIDs = Array(session.claudeExpectedTurnIDs)
        XCTAssertTrue(expectedIDs.contains(hostA))
        await controller.emit(.turnsCompleted(turnIDs: expectedIDs, status: .completed))
        await until("run completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testCooperativeSteerPreservesLiveProviderOwnedSuccessor() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let providerU = UUID()
        await controller.emit(.providerTurnStarted(turnID: providerU))
        await until("provider successor U is tracked") {
            session.claudeLiveSuccessorTurnIDs.contains(providerU)
        }

        XCTAssertTrue(queueProductionClaudeSteer("coop B with live U", in: session, harness: h))
        await until("cooperative B registers") {
            session.claudeAcceptedHostTurnIDs.count == 2
        }
        XCTAssertTrue(session.claudeLiveSuccessorTurnIDs.contains(providerU), "Cooperative B registration must not wipe live provider successor U")

        let hostB = try XCTUnwrap(session.claudeAcceptedHostTurnIDs.subtracting([hostA]).first)
        await controller.emit(.turnsCompleted(turnIDs: [hostA, hostB], status: .completed))
        await until("A and B settle while U remains live") {
            !session.claudeExpectedTurnIDs.contains(hostA) && !session.claudeExpectedTurnIDs.contains(hostB)
        }
        XCTAssertTrue(session.runState.isActive, "Run must wait for live provider successor U")

        await controller.emit(.turnsCompleted(turnIDs: [providerU], status: .completed))
        await until("run settles once U completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testExplicitStopOverridesCooperativeHoldsAndInterruptsRetires() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        let writeGate = Gate()
        await controller.setSendSuspension { await writeGate.wait() }

        XCTAssertTrue(queueProductionClaudeSteer("coop B before stop", in: session, harness: h))
        await until("B is held") { writeGate.isWaiting }
        XCTAssertTrue(session.hasActiveClaudeCooperativeSettlementHolds())

        await h.host.cancelAgentRun(tabID: session.tabID, completion: .terminalTeardownCompleted)
        writeGate.open()

        XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds(), "Explicit Stop must clear cooperative holds")
        XCTAssertEqual(session.runState, .cancelled)
        let calls = await controller.inputBoundaryCalls
        XCTAssertTrue(calls.contains { $0.hasPrefix("interrupt:") }, "Explicit Stop must still interrupt")
        let shutdowns = await controller.shutdownCount
        XCTAssertGreaterThanOrEqual(shutdowns, 1, "Explicit Stop must retire the controller")
    }

    func testUnsupportedCLIRetainsLegacyInterruptAndResend() async throws {
        let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: false)
        await controller.setTurnInFlight(true)
        await controller.setInterruptedTurnID(hostA)

        XCTAssertTrue(queueProductionClaudeSteer("legacy B", in: session, harness: h))
        XCTAssertFalse(session.hasActiveClaudeCooperativeSettlementHolds(), "Legacy steering must not acquire cooperative holds")
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.contains(hostA), "Legacy steering must claim superseding protection")

        await until("legacy B is sent") {
            session.claudeAcceptedHostTurnIDs.count == 2
        }
        let calls = await controller.inputBoundaryCalls
        XCTAssertTrue(calls.contains("interrupt:interrupt"), "Unsupported CLI must retain interrupt-and-resend")
        let deliveries = await controller.sentDeliveries
        XCTAssertEqual(deliveries, [.standard, .standard])

        await controller.completeLastTurn(status: .completed)
        await until("legacy run completes") { session.runState == .completed && session.agentTask == nil }
        await h.host.claudeCoordinator.shutdownClaudeSession(session)
    }

    func testStaleCooperativeControllerIsDefinitiveZeroWriteRefusalWithoutInterruptFallback() async throws {
        for replaceControllerInstance in [false, true] {
            let (h, session, controller, hostA) = try await startCooperativeSpyRun(cooperative: true)
            await controller.setTurnInFlight(true)

            // Queue cooperative B while capability is advertised, then either revoke capability
            // on the same controller or replace the controller instance before write.
            session.isMCPInstructionDispatchInProgress = true
            XCTAssertTrue(queueProductionClaudeSteer("stale coop B", in: session, harness: h))
            var replacementController: MonitorFakeNativeController?
            if replaceControllerInstance {
                let replacement = MonitorFakeNativeController()
                await replacement.setSupportsCooperativeSteering(true)
                session.claudeController = replacement
                replacementController = replacement
            } else {
                await controller.setSupportsCooperativeSteering(false)
            }
            session.isMCPInstructionDispatchInProgress = false
            let accepted = await h.service.submitQueuedClaudeSteeringIfSupported(session: session)
            XCTAssertTrue(accepted)

            await until("stale cooperative refusal releases hold and restores draft") {
                !session.hasActiveClaudeCooperativeSettlementHolds()
                    && session.pendingClaudeSteeringInstructions.isEmpty
                    && session.claudeSteeringFlushTask == nil
            }
            let sentCount = await controller.sentCount
            XCTAssertEqual(sentCount, 1, "Stale cooperative selection must perform zero writes on original controller")
            let calls = await controller.inputBoundaryCalls
            XCTAssertFalse(calls.contains { $0.hasPrefix("interrupt:") }, "Zero-write refusal must never fall back to interrupt")
            if let replacementController {
                let replacementSentCount = await replacementController.sentCount
                XCTAssertEqual(replacementSentCount, 0, "Stale cooperative selection must perform zero writes on replacement controller")
                let replacementCalls = await replacementController.inputBoundaryCalls
                XCTAssertFalse(replacementCalls.contains { $0.hasPrefix("interrupt:") }, "Replacement controller must not be interrupted")
                session.claudeController = controller
            }

            await controller.emit(.turnsCompleted(turnIDs: [hostA], status: .completed))
            await until("A still settles cleanly") { session.runState == .completed && session.agentTask == nil }
            await h.host.claudeCoordinator.shutdownClaudeSession(session)
        }
    }

    func testUncertainCooperativeWriteFailsClosedWithoutInterruptFallback() async throws {
        let (h, session, controller, _) = try await startCooperativeSpyRun(cooperative: true)
        await controller.setTurnInFlight(true)
        await controller.setFailSendAfterRecord(true)

        XCTAssertTrue(queueProductionClaudeSteer("uncertain coop B", in: session, harness: h))
        await until("uncertain write fails closed and retires session") {
            session.runState == .failed && session.agentTask == nil
        }
        try await AsyncTestWait.waitUntil("retired controller cleanup finishes", timeout: 2) {
            await controller.shutdownCount >= 1
        }
        await h.host.claudeCoordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)

        XCTAssertFalse(session.draftText.contains("uncertain coop B"))
        XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .failed)
        let sentCount = await controller.sentCount
        XCTAssertEqual(sentCount, 2, "Uncertain cooperative write must never auto-resend or fall back to a standard send")
        let deliveries = await controller.sentDeliveries
        XCTAssertEqual(deliveries, [.standard, .cooperativeNext])
        let calls = await controller.inputBoundaryCalls
        let preCooperativeCalls = calls.prefix(while: { $0 != "send:cooperative" })
        XCTAssertFalse(preCooperativeCalls.contains { $0.hasPrefix("interrupt:") }, "Cooperative send must not interrupt before attempting write")
        let shutdowns = await controller.shutdownCount
        XCTAssertGreaterThanOrEqual(shutdowns, 1, "Uncertain write must retire and shut down the controller")
    }
}
