# RepoPrompt CE concurrency profile

Reverify manifest settings and target lists against `Package.swift` and `Scripts/modularization/modules.json` before starting a migration phase.

## Current manifest state

- Root `Package.swift` and `Packages/RepoPromptAgentProviders/Package.swift` both declare `swift-tools-version: 6.2` with package-level default `swiftLanguageModes: [.v5]`.
- Target-level `.swiftLanguageMode(.v6)` (`swift6LanguageMode`) is already active on leaf and core targets:
  - Production: `RepoPromptShared`, `RepoPromptRegexCore`, `RepoPromptCodeMapCore`, `RepoPromptDomainRuntime`, `RepoPromptProviderQuota`
  - Tests: `RepoPromptProviderQuotaTests`, `RepoPromptDomainRuntimeTests`, `RepoPromptRegexCoreTests`, `RepoPromptRegexPublicAPITests`, `RepoPromptCodeMapCoreTests`, `RepoPromptCodeMapPublicAPITests`
- Remaining targets (including `RepoPromptApp`, `RepoPromptWorkspaceCore`, `RepoPromptWorkspaceContext`, `RepoPromptMCPCore`, `RepoPromptMCPServer`, `RepoPromptDesignSystem`, provider adapters, and `Packages/RepoPromptAgentProviders`) remain on `.v5` until migrated.
- No manifest enables package-wide default `MainActor` isolation, `NonisolatedNonsendingByDefault`, or `InferIsolatedConformances`.

## Concurrency domains

The repository spans distinct isolation domains—do not apply one default-isolation policy across them:

- **Headless / leaf libraries:** `RepoPromptFoundation`, `RepoPromptShared`, `RepoPromptRegexCore`, `RepoPromptCodeMapCore`, `RepoPromptWorkspaceCore`, `RepoPromptPersistence`, `RepoPromptProcess`, `RepoPromptVCS`, `RepoPromptFileSystem`, `RepoPromptSecureStorage`, `RepoPromptSettingsCore`, `RepoPromptInstrumentation`, `RepoPromptDomainRuntime`, `RepoPromptProviderQuota`.
- **MCP & CLI:** `RepoPromptMCP` (entry shell), `RepoPromptMCPCore`, `RepoPromptMCPServer`.
- **Agent providers:** Root provider adapters (`RepoPromptAIContracts`, `RepoPromptAgentProviderContracts`, `RepoPromptAgentRuntime`, `RepoPromptClaudeProvider`, `RepoPromptCodexProvider`, `RepoPromptACPProviders`, `RepoPromptHTTPProviders`) plus the separate package `Packages/RepoPromptAgentProviders`.
- **App & UI:** `RepoPrompt` (one-file executable shell), `RepoPromptApp` (composition, features, runtime), `RepoPromptWorkspaceContext`, `RepoPromptDesignSystem`.
- **C interop:** Explicit `import RepoPromptC` (and `CSwiftPCRE2`, `Cuchardet`, `CCodexZstdDecoder`); no Objective-C bridging headers exist.

## Existing concurrency primitives

Reusable primitives live in `Sources/RepoPromptFoundation/Concurrency/` (with tests in `Tests/RepoPromptFoundationTests/`):

- `AsyncMutex.swift` — cancellation-aware async mutual exclusion
- `AsyncScope.swift` — awaited setup/cleanup lifetime scoping
- `BoundedOrderedConcurrentMap.swift` — bounded parallel mapping preserving order
- `TaskSemaphore.swift` — actor-backed concurrency limiting

Inspect the current implementation and tests before reusing a primitive; reuse does not replace cancellation or ownership analysis.

## Repository-specific risk seams

- **Long-lived Agent Mode & MCP work:** cancellation, task ownership, and observable status are correctness requirements.
- **Indexing, Git, file I/O, persistence, and subprocesses:** bound concurrency and never block Swift cooperative executors or the main actor.
- **UI publication:** compute off-main with immutable or `Sendable` snapshots and publish at explicit `MainActor` sync points (coalesced when frequent).
- **Actor reentrancy:** state read before `await` may change before resumption; validate invariants or generation tokens after `await`.
- **Continuation bridges:** handle synchronous callback completion, cancellation races, duplicate callbacks, and teardown so every continuation resumes exactly once.
- **Mixed-mode boundaries:** distinguish dependency or Swift 5/6 module-boundary limits from first-party ownership defects.
