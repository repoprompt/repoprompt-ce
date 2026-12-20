import Foundation
import RepoPromptProcess
import RepoPromptShared

/// Singleton actor that manages the cache of broken Codex MCP servers.
/// Shared across all Codex provider instances (CLI and Exec Agent).
/// Broken servers are those that have malformed configurations (e.g., missing command field)
/// and cause "invalid transport" errors when we try to disable them.
package actor CodexBrokenServersCache {
    package static let shared = CodexBrokenServersCache()

    private var brokenServers: Set<String> = []

    private init() {}

    package func add(_ serverName: String) {
        brokenServers.insert(serverName)
    }

    package func getAll() -> Set<String> {
        brokenServers
    }
}

/// Helper utilities for Codex providers
package enum CodexProviderHelpers {
    package typealias CodexExecutableResolution = CodexProviderExecutableResolution

    package struct CodexRuntimeSettingsPreflight: Equatable {
        package let bundledResolution: CodexExecutableResolution
        package let activeResolution: CodexExecutableResolution
        package let pendingResolution: CodexExecutableResolution
        package let ignoredLegacyEnvironmentOverride: Bool

        package init(
            bundledResolution: CodexExecutableResolution,
            activeResolution: CodexExecutableResolution,
            pendingResolution: CodexExecutableResolution,
            ignoredLegacyEnvironmentOverride: Bool
        ) {
            self.bundledResolution = bundledResolution
            self.activeResolution = activeResolution
            self.pendingResolution = pendingResolution
            self.ignoredLegacyEnvironmentOverride = ignoredLegacyEnvironmentOverride
        }
    }

    package static func resolveCodexExecutable(
        commandName: String = CLILaunchProfiles.codex.commandName,
        environment: [String: String],
        additionalPathHints: [String] = CLILaunchProfiles.codex.supplementalSearchPaths,
        resourcesURL: URL?,
        logger: ((String) -> Void)? = nil,
        selection: @autoclosure () -> CodexRuntimePreferences.Selection,
        versionReader: CodexRuntimeAuthority.VersionReader
    ) -> CodexExecutableResolution {
        _ = additionalPathHints // Kept for source compatibility; PATH fallback is intentionally disabled.
        let injectedOverride = commandName == CLILaunchProfiles.codex.commandName ? nil : commandName
        switch CodexRuntimeAuthority.resolveConfigured(
            environment: environment,
            resourcesURL: resourcesURL,
            explicitExecutableOverride: injectedOverride,
            selection: selection(),
            versionReader: versionReader
        ) {
        case let .success(runtime):
            let debugMessage = runtime.redactedDiagnosticSummary
            logger?(debugMessage)
            return CodexExecutableResolution(
                commandName: commandName,
                resolvedCommand: runtime.executableURL.path,
                status: .available,
                runtime: runtime,
                userMessage: "",
                debugMessage: debugMessage
            )
        case let .failure(failure):
            let status: CodexExecutableResolution.Status = switch failure {
            case .unsupportedArchitecture:
                .unsupportedArchitecture
            case .externalOverrideTooOld:
                .externalOverrideIncompatible
            case .externalPreferenceMalformed,
                 .externalOverrideMustBeAbsolute,
                 .externalOverrideMissing,
                 .externalOverrideNotExecutable,
                 .externalOverrideVersionUnreadable:
                .externalOverrideInvalid
            default:
                .bundledRuntimeUnavailable
            }
            let debugMessage = "Codex runtime authority: status=\(status), failure=\(failureDiagnosticCode(failure))"
            logger?(debugMessage)
            return CodexExecutableResolution(
                commandName: commandName,
                resolvedCommand: "",
                status: status,
                runtime: nil,
                userMessage: failure.localizedDescription,
                debugMessage: debugMessage
            )
        }
    }

    package static func preflightCodexExecutable(
        commandName: String = CLILaunchProfiles.codex.commandName,
        additionalPathHints: [String] = CLILaunchProfiles.codex.supplementalSearchPaths,
        enableDebugLogging: Bool = false,
        logCollector: CLIProcessLogCollector? = nil,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        shellEnvironmentProvider: ProcessEnvironmentBuilder.ShellEnvironmentProvider? = nil,
        resourcesURL: URL?,
        environmentFilter: @escaping @Sendable ([String: String]) async -> [String: String] = { $0 },
        selection readSelection: @escaping @Sendable () -> CodexRuntimePreferences.Selection,
        versionReader: @escaping @Sendable (URL, [String: String]) -> CodexRuntimeAuthority.Version?
    ) async -> CodexExecutableResolution {
        let environment = await codexPreflightEnvironment(
            enableDebugLogging: enableDebugLogging,
            inheritedEnvironment: inheritedEnvironment,
            shellEnvironmentProvider: shellEnvironmentProvider,
            environmentFilter: environmentFilter
        )
        // Detached work does not inherit task locals. Carry only this explicit fixture permit.
        let allowsFixtureProcess = ProviderProcessLaunchPolicy.allowsLaunchForTesting
        let resolution = await Task.detached(priority: .utility) {
            ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(allowsFixtureProcess) {
                resolveCodexExecutable(
                    commandName: commandName,
                    environment: environment,
                    additionalPathHints: additionalPathHints,
                    resourcesURL: resourcesURL,
                    selection: readSelection(),
                    versionReader: versionReader
                )
            }
        }.value
        logPreflightResolution(
            resolution,
            enableDebugLogging: enableDebugLogging,
            logCollector: logCollector
        )
        return resolution
    }

    package static func preflightCodexRuntimeSettings(
        enableDebugLogging: Bool = false,
        logCollector: CLIProcessLogCollector? = nil,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        shellEnvironmentProvider: ProcessEnvironmentBuilder.ShellEnvironmentProvider? = nil,
        resourcesURL: URL?,
        environmentFilter: @escaping @Sendable ([String: String]) async -> [String: String] = { $0 },
        activeSelection: CodexRuntimePreferences.Selection,
        pendingSelection readPendingSelection: @Sendable () -> CodexRuntimePreferences.Selection,
        versionReader: @escaping @Sendable (URL, [String: String]) -> CodexRuntimeAuthority.Version?
    ) async -> CodexRuntimeSettingsPreflight {
        let environment = await codexPreflightEnvironment(
            enableDebugLogging: enableDebugLogging,
            inheritedEnvironment: inheritedEnvironment,
            shellEnvironmentProvider: shellEnvironmentProvider,
            environmentFilter: environmentFilter
        )
        let pendingSelection = readPendingSelection()
        let allowsFixtureProcess = ProviderProcessLaunchPolicy.allowsLaunchForTesting
        let preflight = await Task.detached(priority: .utility) {
            ProviderProcessLaunchPolicy.$allowsLaunchForTesting.withValue(allowsFixtureProcess) {
                CodexRuntimeSettingsPreflight(
                    bundledResolution: resolveCodexExecutable(
                        environment: environment,
                        resourcesURL: resourcesURL,
                        selection: .bundled,
                        versionReader: versionReader
                    ),
                    activeResolution: resolveCodexExecutable(
                        environment: environment,
                        resourcesURL: resourcesURL,
                        selection: activeSelection,
                        versionReader: versionReader
                    ),
                    pendingResolution: resolveCodexExecutable(
                        environment: environment,
                        resourcesURL: resourcesURL,
                        selection: pendingSelection,
                        versionReader: versionReader
                    ),
                    ignoredLegacyEnvironmentOverride: CodexRuntimeAuthority.ignoredLegacyEnvironmentOverride(
                        environment: environment,
                        selection: activeSelection
                    )
                )
            }
        }.value
        logPreflightResolution(
            preflight.pendingResolution,
            enableDebugLogging: enableDebugLogging,
            logCollector: logCollector
        )
        return preflight
    }

    private static func codexPreflightEnvironment(
        enableDebugLogging: Bool,
        inheritedEnvironment: [String: String],
        shellEnvironmentProvider: ProcessEnvironmentBuilder.ShellEnvironmentProvider?,
        environmentFilter: @escaping @Sendable ([String: String]) async -> [String: String]
    ) async -> [String: String] {
        let request = ProcessEnvironmentRequest(
            purpose: .codexPreflight,
            inheritedEnvironment: inheritedEnvironment,
            enableDebugLogging: enableDebugLogging
        )
        let environmentResult: ProcessEnvironmentResult = if let shellEnvironmentProvider {
            await ProcessEnvironmentBuilder.build(
                request,
                shellEnvironmentProvider: shellEnvironmentProvider
            )
        } else {
            await ProcessEnvironmentBuilder.build(request)
        }
        return await environmentFilter(environmentResult.environment)
    }

    private static func logPreflightResolution(
        _ resolution: CodexExecutableResolution,
        enableDebugLogging: Bool,
        logCollector: CLIProcessLogCollector?
    ) {
        logCollector?.append(resolution.debugMessage)
        if enableDebugLogging {
            print("[CodexPreflight] \(resolution.debugMessage)")
        }
    }

    package static func isCodexExecutableUnavailableMessage(_ message: String) -> Bool {
        CodexProviderRuntime.isCodexExecutableUnavailableMessage(message)
    }

    /// Extracts the name of a broken MCP server from Codex CLI stderr output.
    /// Parses error messages like:
    /// - "Error: invalid transport\nin `mcp_servers.ServerName`"
    /// - "Error: invalid transport in `mcp_servers.ServerName`"
    ///
    /// - Parameter stderr: The stderr string from Codex CLI
    /// - Returns: The server name (e.g., "datadog") if found, nil otherwise
    package static func extractBrokenServerName(from stderr: String) -> String? {
        let nsString = stderr as NSString
        let range = NSRange(location: 0, length: nsString.length)

        // First try to match MCP client startup failures (e.g., timeout, connection errors)
        // - "MCP client for `ServerName` failed to start: request timed out"
        // - "MCP client for `ServerName` failed to start"
        let mcpFailurePattern = #"MCP client for [`'"]?([^`'"]+)[`'"]? failed to start"#
        if let mcpFailureRegex = try? NSRegularExpression(pattern: mcpFailurePattern, options: [.caseInsensitive]),
           let match = mcpFailureRegex.firstMatch(in: stderr, range: range),
           match.numberOfRanges >= 2
        {
            let serverNameRange = match.range(at: 1)
            if serverNameRange.location != NSNotFound {
                return nsString.substring(with: serverNameRange)
            }
        }

        // Fall back to invalid transport pattern:
        // - "Error: invalid transport\nin `mcp_servers.ServerName`"
        // - "Error: invalid transport in 'mcp_servers.ServerName'"
        // - "Error: invalid transport in \"mcp_servers.Server Name\""
        // - "Error: invalid transport in mcp_servers.ServerName"
        let transportPattern = #"invalid transport(?:\s+in)?[\s\S]*?['"`]?mcp_servers\.([^'"`\r\n]+)"#
        guard let transportRegex = try? NSRegularExpression(pattern: transportPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }

        guard let match = transportRegex.firstMatch(in: stderr, range: range), match.numberOfRanges >= 2 else {
            return nil
        }

        let serverNameRange = match.range(at: 1)
        guard serverNameRange.location != NSNotFound else { return nil }

        return nsString.substring(with: serverNameRange)
    }

    /// Returns a fallback model when Codex reports that a GPT-5.3 Codex model is unavailable.
    /// Maps reasoning tiers from gpt-5.3-codex-* to gpt-5.2-codex-* for a single retry.
    package static func codexFallbackModelIfNeeded(attemptedModel: String?, errorDetail: String) -> String? {
        guard let attemptedModel, attemptedModel != "default" else { return nil }
        guard attemptedModel.hasPrefix("gpt-5.3-codex") else { return nil }

        let lowerDetail = errorDetail.lowercased()
        let indicatesMissingModel = lowerDetail.contains("model_not_found") ||
            (lowerDetail.contains("requested model") && lowerDetail.contains("does not exist")) ||
            (lowerDetail.contains("404") && lowerDetail.contains("model"))
        guard indicatesMissingModel else { return nil }

        // Ensure this is the expected gpt-5.3-codex mismatch and not an unrelated model error.
        guard lowerDetail.contains("gpt-5.3-codex") || attemptedModel.contains("gpt-5.3-codex") else {
            return nil
        }

        if attemptedModel.hasSuffix("-xhigh") {
            return "gpt-5.2-codex-xhigh"
        }
        if attemptedModel.hasSuffix("-high") {
            return "gpt-5.2-codex-high"
        }
        if attemptedModel.hasSuffix("-medium") {
            return "gpt-5.2-codex-medium"
        }
        if attemptedModel.hasSuffix("-low") {
            return "gpt-5.2-codex-low"
        }

        return "gpt-5.2-codex"
    }

    private static func failureDiagnosticCode(_ failure: CodexRuntimeAuthority.Failure) -> String {
        switch failure {
        case .unsupportedArchitecture: "unsupported-architecture"
        case .bundledResourcesUnavailable: "bundled-resources-unavailable"
        case .bundledPackageMissing: "bundled-package-missing"
        case .bundledMetadataUnreadable: "bundled-metadata-unreadable"
        case .bundledMetadataMismatch: "bundled-metadata-mismatch"
        case .bundledLayoutIncomplete: "bundled-layout-incomplete"
        case .externalPreferenceMalformed: "external-preference-malformed"
        case .externalOverrideMustBeAbsolute: "override-not-absolute"
        case .externalOverrideMissing: "override-missing"
        case .externalOverrideNotExecutable: "override-not-executable"
        case .externalOverrideVersionUnreadable: "override-version-unreadable"
        case .externalOverrideTooOld: "override-version-too-old"
        }
    }

    package static func normalizedAssistantDeltaForAppend(existingText: String, delta: String) -> String {
        var state = CodexAssistantNormalizationState()
        state.append(existingText)
        return state.normalizedDelta(delta, row: existingText)
    }
}

/// Code parity through the last complete Character. Only the final grapheme can grow on append.
package struct CodexAssistantNormalizationState: Sendable {
    private var last: Character?
    private var previousIsLowercase = false
    private var oddFences = false
    private var oddInlineTicks = false
    private var remainingTicks = 0
    private var needsFoundation = false

    #if DEBUG
        /// UTF-8 input to code detection, including any boundary replay or full fallback.
        package static let recordScan = BoxedTaskLocal<(@Sendable (Int) -> Void)?>(nil)
    #endif

    package init() {}

    package mutating func append(_ text: String) {
        guard let first = text.utf8.first else { return }
        if let last, !last.isASCII || first >= 128 || (last == "\r" && first == 10) {
            self.last = nil
            scan(String(last) + text)
        } else {
            scan(text)
        }
    }

    private mutating func scan(_ text: String) {
        #if DEBUG
            Self.recordScan.get()?(text.utf8.count)
        #endif
        for character in text {
            if let last {
                previousIsLowercase = last.isLowercase
                if last == "`" {
                    remainingTicks += 1
                    if remainingTicks == 3 {
                        oddFences.toggle()
                        remainingTicks = 0
                    }
                } else {
                    if remainingTicks == 1 { oddInlineTicks.toggle() }
                    remainingTicks = 0
                }
                // Foundation delimiter search can differ from Character equality for a
                // decorated tick, a prepend scalar, or the canonically equivalent U+1FEF.
                if !last.isASCII, last.unicodeScalars.contains(where: { $0 == "`" || $0 == "\u{1FEF}" }) {
                    needsFoundation = true
                }
            }
            last = character
        }
    }

    /// The tail guards imply the preceding lowercase character already closed any tick run.
    /// Borrow the source segments only for the rare ambiguous Foundation search.
    package func normalizedDelta(_ delta: String, row: String, pending: String = "") -> String {
        guard last == ".", previousIsLowercase, Self.startsWithSentenceLikeWord(delta) else { return delta }
        if needsFoundation {
            let text = pending.isEmpty ? row : row + pending
            #if DEBUG
                Self.recordScan.get()?(text.utf8.count)
            #endif
            guard !Self.isInsideFencedCodeBlock(text), !Self.isInsideInlineCodeSpan(text) else { return delta }
        } else if oddFences || oddInlineTicks {
            return delta
        }
        return "\n" + delta
    }

    private static func startsWithSentenceLikeWord(_ text: String) -> Bool {
        guard let firstCharacter = text.first, !firstCharacter.isWhitespace, firstCharacter.isUppercase else {
            return false
        }
        var sawLowercase = false
        var sawLetter = false
        for character in text {
            if character.isLetter {
                sawLetter = true
                if character.isLowercase {
                    sawLowercase = true
                }
                continue
            }
            if character == "'" || character == "’" {
                continue
            }
            if character.isWhitespace {
                return sawLetter && sawLowercase
            }
            return false
        }
        return sawLetter && sawLowercase
    }

    private static func isInsideFencedCodeBlock(_ text: String) -> Bool {
        let fenceCount = text.components(separatedBy: "```").count - 1
        return fenceCount.isMultiple(of: 2) == false
    }

    private static func isInsideInlineCodeSpan(_ text: String) -> Bool {
        let backtickCount = text.replacingOccurrences(of: "```", with: "").count(where: { $0 == "`" })
        return backtickCount.isMultiple(of: 2) == false
    }
}
