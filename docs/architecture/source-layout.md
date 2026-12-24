# Source Layout Ownership Map

Current as of 2026-07-19 after the source-layout refactor, provider extraction, upstream Tree-sitter grammar migration, the thin-executable split, and the workspace, regex, and CodeMap core boundaries. This document is contributor-facing: use it to decide where new source, tests, fixtures, diagnostics, shared protocol code, and guardrail checks belong.

## Current source tree shape

```text
Sources/
  RepoPromptExecutable/          # thin shipped RepoPrompt executable target; sole @main and delegation only
    RepoPromptExecutable.swift
  RepoPrompt/                    # internal RepoPromptApp implementation library target (not a package product)
    App/                         # lifecycle, launch/configuration, commands, composition wiring, app notifications, root app views/view models
      Notifications/
      Sparkle/
      ViewModels/
      Views/
    Features/
      AgentMode/                 # Agent Mode UI, models, view models, onboarding, recommendations, and shared agent runtime ownership
        Views/ContextDrawer/     # Context Composer shell, tabs, selected-context rows, previews, and click-time export context
        Runtime/Providers/       # provider/runtime enum and provider factory shared by Context Builder, Agent Mode, MCP, and recommendations
        History/                 # cross-workspace session history scanner, MCP tool service (history.list_sessions / search / time / get_session)
      Chat/                      # chat/oracle models, services, diff state, view models, and views
      CodeMap/                   # app CodeMap orchestration, persistence, provenance/decoding, presentation, and selection policy
      ContextBuilder/            # Context Builder product UI/runtime, view models, settings, prompts, budget defaults, and response-type mapping
      Diagnostics/               # app-integrated benchmark/debug/stress/diagnostic surfaces
      Prompt/                    # prompt UI, copy/prompt models, packaging, accounting, compact selected-files components, and view models
      Search/                    # product search adapters/models backed by WorkspaceContext search; no retired SearchFileTreeViewModel layer
      Settings/                  # settings models, view models, and views
      WorkspaceFiles/            # workspace root shell, selection, and file-list projection view models; no native tree visualization
      Workspaces/                # workspace manager UI and view models
    Infrastructure/
      AI/                        # AI provider/model/prompt/query substrate
        Prompts/Workflows/       # provider-neutral RepoPrompt workflow prompt catalog and renderers
      Concurrency/               # cross-cutting async primitives
      Diffing/                   # diff parsing/application/generation substrate
      FileSystem/                # filesystem seams/services
      MCP/                       # app-side MCP infrastructure, app-local MCP helpers, and MCP view model adapters
      Networking/                # HTTP and decoding substrate
      Persistence/               # shared persistence helpers such as preset file storage
      Process/                   # process/CLI launch substrate
      Regex/                     # reusable regex adapters/toolkit
      Security/                  # keychain, signing, and secure storage
      SyntaxParsing/             # syntax parsing and tree-sitter query infrastructure
      UI/                        # app-coupled UI adapters/overlays still awaiting extraction; reusable primitives live in RepoPromptDesignSystem
      Utilities/                 # narrow generic utilities/extensions
      VCS/                       # git/VCS substrate
      WorkspaceContext/          # context store, indexing, path lookup, slices, search, token accounting
    ThirdParty/                  # vendored SwiftPCRE2 wrapper
  RepoPromptDesignSystem/        # reusable SwiftUI/AppKit primitives, typography, tooltips, markdown, text fields, composer chrome, and reusable agent cards (no RepoPromptApp dependency)
  RepoPromptSettingsUI/          # standalone Settings SwiftUI panes, components, and view-state over narrow injected protocols (no RepoPromptApp dependency)
  RepoPromptFileSystem/       # filesystem/FSEvents/ignore matching and injected serialized disk writer
  RepoPromptVCS/              # repository/worktree query contracts and reusable VCS substrate
  RepoPromptPersistence/      # CodeMap and durable artifact storage; presets remain app-owned
  RepoPromptSettingsCore/     # app-only persisted settings values/store and global-ignore facet
  RepoPromptProviderQuota/    # account quota values, injected acquisition coordination, cached consumer signals; no concrete IO
  RepoPromptAIContracts/      # Foundation-only model and provider vocabulary, ACP canonicalization; no catalog or storage authority
  RepoPromptACPProviders/    # app-free ACP registry, Devin catalog, Cursor probing and ACP polling
  RepoPromptCodeMapCore/        # standalone deterministic parsing/query/extraction core exposed via the `RepoPromptCodeMap` library product (`Public/` facade over `package` internals)
  RepoPromptRegexCore/          # standalone PCRE2 wrapper/JIT runtime exposed via the `RepoPromptRegex` library product (`Public/` facade over `package` internals)
  RepoPromptWorkspaceCore/      # internal Foundation + Swift System workspace path values and deterministic policies
  RepoPromptDomainRuntime/      # internal AppKit-free MCP runtime, workspace/context persistence, routing, and diff application
  RepoPromptShared/
    MCP/                         # shared app/CLI MCP control protocol definitions
  RepoPromptMCP/                 # thin repoprompt-mcp executable; main.swift entry only
  RepoPromptMCPCore/             # MCP CLI implementation library (tested by RepoPromptMCPCoreTests)
  RepoPromptMCPToolOutput/       # app-free MCP tool result DTOs, auto-slice selection, Oracle export markdown, and wire output formatters (no RepoPromptApp dependency)
  RepoPromptC/                   # C support target
  CSwiftPCRE2/                   # C PCRE2 target
  TreeSitterScannerSupport/      # narrow exact-snapshot JavaScript/Python scanner ABI fallback
Tests/
  RepoPromptDesignSystemTests/   # app-free design-system, markdown, tooltip, text-direction, and mention-overlay owner tests
  RepoPromptSettingsUITests/     # app-free Settings UI and view-model owner tests
  RepoPromptCodeMapCoreTests/    # sole owner of pure CodeMap fixtures, goldens, and deterministic core tests
  RepoPromptCodeMapPublicAPITests/ # public-API-only consumer verification for the `RepoPromptCodeMap` library product (no `@testable import`)
  RepoPromptRegexCoreTests/      # direct reusable regex runtime tests
  RepoPromptRegexPublicAPITests/ # public-API-only consumer verification for the `RepoPromptRegex` library product (no `@testable import`)
  RepoPromptWorkspaceCoreTests/  # direct deterministic tests owned by RepoPromptWorkspaceCore
  RepoPromptDomainRuntimeTests/  # direct headless runtime, workspace/context, and diff-application owner tests
  RepoPromptProviderQuotaTests/  # direct quota model/mapper/coordination/consumer tests; injected transports only
  RepoPromptAIContractsTests/    # direct model interpretation and compatibility tests; no app dependency
  RepoPromptACPProvidersTests/   # ACP registry, Devin catalog and Cursor/Grok/OpenCode owner tests; no app dependency
  RepoPromptMCPCoreTests/        # MCP CLI owner tests; no RepoPromptApp dependency
  RepoPromptMCPToolOutputTests/  # app-free MCP tool output formatter and DTO owner tests
  RepoPromptTests/               # app integration, persistence, workspace, presentation, UI, and MCP tests
```

The external target graph is intentionally stable at its boundary: the executable product and emitted binary remain `RepoPrompt`, while the `RepoPrompt` executable target contains only the process entry and delegates to the internal `RepoPromptApp` target. `RepoPromptApp` is not declared as a library product or separate Xcode convenience scheme. `RepoPromptCodeMapCore` is published as the standalone embeddable `.library(name: "RepoPromptCodeMap", targets: ["RepoPromptCodeMapCore"])` product via a small, stable `public` facade (`Sources/RepoPromptCodeMapCore/Public/`) layered over its `package` internals, with `RepoPromptCodeMapCoreTests` owning internal/golden coverage and `RepoPromptCodeMapPublicAPITests` verifying external public-only consumption (zero `@testable import`, zero app/UI/MCP dependencies). `RepoPromptRegexCore` follows the same pattern as `.library(name: "RepoPromptRegex", targets: ["RepoPromptRegexCore"])` (`Sources/RepoPromptRegexCore/Public/` facade, `RepoPromptRegexCoreTests` for internal PCRE2 coverage, and `RepoPromptRegexPublicAPITests` for public-only consumption with zero app/UI/MCP dependencies). `RepoPromptWorkspaceCore` and `RepoPromptDomainRuntime` remain internal dependencies of `RepoPromptApp`, are not exposed as package products, and have direct owning test targets. `RepoPromptDomainRuntime` owns the AppKit-free, Sendable MCP runtime identity/lifecycle values, the canonical 30-tool name/capability/admission/client-policy catalog, immutable definitions and fingerprints, and the actor registry. App registration is process composition over that registry; no app-local registry facade or second schema authority remains. `RepoPromptCodeMapCoreTests` is the sole resource owner for pure CodeMap parser fixtures and goldens. Root app tests import `RepoPromptApp`. The MCP CLI follows the same thin-entry pattern: `RepoPromptMCP` is a one-file `main.swift` executable over the internal `RepoPromptMCPCore` library, and CLI owner tests live in `RepoPromptMCPCoreTests` without depending on the app.

`RepoPromptDomainRuntime/ProviderContent` owns MCP server configuration values, wire serialization and tool-result retention policy; app composition retains the default CLI path, launch validation and tool-tracking lifecycle.

`RepoPromptDomainRuntime/Diffing` owns XML diff parsing, `FileChange`, change application, grouping and line search. The app supplies live workspace reads and retains UI styling; parsing does not write files.

`RepoPromptAIContracts` is an internal, Foundation-only owner of neutral model selection/parameter values and the shared Codex model/effort interpretation kernel. SettingsCore depends on these values and retains configured Cursor identity policy and persistence. The app retains persisted lookup, remote conversion and configured catalog authority; lookup remains injected and lazy.

`RepoPromptACPProviders` owns the existing ACP model registry, its derived Devin catalog, the Cursor and OpenCode launch resolvers and probe coordination, neutral launch values, configuration, and the existing Cursor, Grok and OpenCode polling services, including OpenCode's demand-scoped observation queue. App composition supplies persistence and invalidation operations, environment filtering, telemetry, and the controller-backed discovery client; it remains the authority for those effects. It also owns ACP provider run/session contracts, shared event normalization and the OpenCode ACP provider and event normalizer. App composition supplies the existing tool-name authority and OpenCode overlay preparation; controller lifecycle and physical workspace effects stay app-side. It depends on AIContracts, DomainRuntime, Foundation and Process, not RepoPromptApp.

`RepoPromptAgentRuntime` owns session incarnation, input routing, message delivery, and run
settlement. `AgentSessionMessageDelivery` orders transcript publication and provider queue handoff.
The macOS host supplies the exact writer, prepared provider payload, Stop fence, and persistence
operations. Its provider tasks remain tracked by originating session through window detachment
and retirement. The composer issues Send and observes the result. The runtime restores unsent
input only while its original recovery receipt still applies, and records uncertain delivery for
review when a provider write may have occurred.

New Session opens an unbound editor. A first Send from that editor supplies the draft carrier to
the originating host. The host publishes the carrier, commits the configured payload, and retains
the same writer through dispatch. The accepted input owns this work across changes in presentation.

The host's workspace receipt carries canonical chat and storage identity separately from project
file authority. An unavailable folder allows a plain conversation in a private temporary working
directory. File tools and worktree operations still require the exact project catalog lease.

`RepoPromptProviderQuota` is an internal, Foundation-only owner with no first-party target dependencies. It owns provider/account/window quota facts, pure mapping and presentation, injected acquisition ports/coordinators, and cached advisory signals. Concrete HTTP, credential access, and app-server adapters remain in the app's `Infrastructure/AI/Providers/` owners; composition stays in `App/ProviderQuotaRuntime.swift`. Settings projections depend on the quota owner, not the generic MCP runtime. Acquisition consent and presentation preferences are independent. Router policy is not part of this quota module, and cached lookup never acquires data.

The legacy top-level layer buckets under `Sources/RepoPrompt` have been pruned and must not be recreated:

- `Models`
- `Notifications`
- `Services`
- `Shared`
- `Utils`
- `ViewModels`
- `Views`
- `Features/SynthaxParsing`
- `Features/Benchmark`

## Using CodeMap from a Swift package

Use Swift tools 6.2 and a macOS deployment target of 14 or later. Add RepoPrompt CE
by Git revision, then select the `RepoPromptCodeMap` library in your target's
dependencies. The root manifest uses revision-pinned dependencies, which
SwiftPM rejects when it resolves RepoPrompt CE by semantic version.

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CodeMapClient",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(
            url: "https://github.com/repoprompt/repoprompt-ce.git",
            revision: "<commit containing the CodeMap product>"
        )
    ],
    targets: [
        .executableTarget(
            name: "CodeMapClient",
            dependencies: [.product(name: "RepoPromptCodeMap", package: "repoprompt-ce")]
        )
    ]
)
```

Import `RepoPromptCodeMapCore` in your source and call the public engine.

```swift
import RepoPromptCodeMapCore

let summary = try CodeMapEngine.shared.extract(
    source: "struct Item { let id: Int }",
    language: .swift
)
print(summary.apiDescription)
```

## Post-native-tree terminology

The old native file-tree visualization is no longer a live product surface. Do not add back `AgentFileTreeBottomPanelView`, `FileTreeViewWrapper`, `FileTreeViewController`, `NativeFileTree`, or `SearchFileTreeViewModel` source paths/symbols.

“File tree” remains valid when it refers to compatibility or textual context contracts, including the MCP `get_file_tree` tool, tool result cards, API/persisted symbols such as `FileTreeOption`, historical plans, and prompt/context output such as `<file_map>` / project structure maps. Contributor-facing UI and docs should prefer “project structure map” when describing generated textual context so it is not confused with the removed native UI.

The old IDE-era Prompt selected-files panel is also removed. Do not add back `PresetBottomBar`, `SelectedFilesContentView`, `SelectedFilesPanelViewModel`, or the Prompt-owned copy/chat preset picker helpers. Agent Mode owns its current selected-context workflow in Context Composer under `Features/AgentMode/Views/ContextDrawer`; see [`context-composer.md`](context-composer.md). The Settings chat preset picker lives under `Features/Settings`. Textual file previews use the read-only `TextKitView`; app syntax queries remain a separate parsing and validation concern rather than a colored preview renderer.

## Placement rules for new files

- `Sources/RepoPromptExecutable` is restricted to the shipped executable entry. Do not add lifecycle, feature, infrastructure, startup, or composition logic there.
- Deterministic workspace path values and policies with no app, UI, persistence, filesystem, process, or mutable authority may go under `Sources/RepoPromptWorkspaceCore`; direct tests go under `Tests/RepoPromptWorkspaceCoreTests`. The target is not a general non-UI bucket. Its only package dependency is the existing pinned Swift System `SystemPackage` product for native path representation; imports are restricted to Foundation and SystemPackage.
- AppKit-free MCP runtime identity/lifecycle configuration, canonical tool names, capability/admission/client classification, normalized schema fingerprints, Sendable tool definitions/bindings, the actor registry, workspace/context document and journal persistence, revision/CAS/event publication, connection/context routing, and run-launch-token authority belong under `Sources/RepoPromptDomainRuntime`; owner tests belong under `Tests/RepoPromptDomainRuntimeTests`. Application-scoped app-settings and routing registration is process-lifetime composition owned: AppDelegate startup explicitly registers canonical bindings and starts transport independently of window count, while catalog readiness only observes the canonical registry with a bounded fail-closed wait. App-side window and active-context values are presentation affinity, never domain identity or mutation authority. `RepoPromptDomainRuntime` must contain no `@MainActor`, AppKit, SwiftUI, Combine, window, or view-model dependency.
- Deterministic synchronous CodeMap grammar descriptors, CodeMap-only queries, invocation-local parsing/extraction, provenance-free decoded source values, pipeline/key canonical encoding, artifact outcomes, and path-free canonical rendering belong under `Sources/RepoPromptCodeMapCore`; pure fixtures/goldens and owner tests belong only under `Tests/RepoPromptCodeMapCoreTests`.
- Keep CodeMap decoding and raw-digest construction, validation/Git/worktree provenance, permits/cancellation, environment/performance aggregation, workspace authority, token/path/import presentation, syntax-query validation, UI/MCP, and selection-graph policy in `RepoPromptApp`. CodeMap artifact CAS/catalog/manifests/leases and durable artifact storage live in `RepoPromptPersistence`; app source/capability convenience adapters validate authority before handing persistence neutral values. App syntax parsing retains direct `SwiftTreeSitter` linkage; it may consume immutable core grammar descriptors but must not share parser/cursor state.
- Reusable PCRE2 wrapper/JIT construction belongs under `Sources/RepoPromptRegexCore`; app search policy, limits, repair, and presentation remain app-owned.
- New product-flow code goes under `Sources/RepoPrompt/Features/<FeatureName>`.
- New app lifecycle, launch/configuration, command, root view/view-model, notification-name, and composition-root wiring goes under `Sources/RepoPrompt/App` in the `RepoPromptApp` target.
- Release-note history lives in the bundled JSON resource `AppResources/changelog.json` (copied into `Contents/Resources/` by `Scripts/package_app.sh`), parsed by the app-free `ChangelogResourceLoader` under `Sources/RepoPromptFoundation/Utilities/ChangelogResource.swift` (with unit tests in `Tests/RepoPromptFoundationTests/ChangelogResourceTests.swift`) and exposed through `Sources/RepoPrompt/App/Changelog.swift`; do not store static changelog prose in compiled Swift files.
- Do not add an Objective-C bridging header to any target. Declare C APIs in a C target's public headers (for example `Sources/RepoPromptC/include`) and `import` that module from the Swift files that use it; `Sources/RepoPrompt/Support` is retired.
- New cross-cutting service/platform code goes under `Sources/RepoPrompt/Infrastructure/<Area>`.
- Provider-neutral workflow IDs, catalog metadata, and prompt renderers go under `Sources/RepoPromptShared/Workflows/`; do not add new workflow prompts under provider-specific command names or bundled `AppResources/Services/AI/Prompts` mirrors.
- New reusable SwiftUI components, typography, tooltips, text/markdown helpers, and UI services belong in `Sources/RepoPromptDesignSystem/` with owner tests in `Tests/RepoPromptDesignSystemTests/` (zero dependency on `RepoPromptApp`, `Features/`, or `App/`). Keep genuinely app-coupled overlays/pickers in their owning feature or `Sources/RepoPrompt/Infrastructure/UI/<Area>` until decoupled.
- Decoupled Settings SwiftUI panes, components, and view-state belong in `Sources/RepoPromptSettingsUI/` with app-free owner tests in `Tests/RepoPromptSettingsUITests/` (depends only on `RepoPromptDesignSystem` and headless core modules, injecting narrow protocols/closures for app-owned behavior).
- New generic extensions/helpers should prefer a narrow feature or infrastructure owner first; otherwise use `Sources/RepoPrompt/Infrastructure/Utilities`.
- New app-visible diagnostic surfaces go under `Sources/RepoPrompt/Features/Diagnostics` and must have a documented purpose and entry point.
- New app/CLI protocol definitions shared by both executables go under `Sources/RepoPromptShared`.
- MCP filesystem/product/build-flavor identity and external-client event wire DTOs are single-sourced under `Sources/RepoPromptShared/MCP`; app/helper targets may keep only local compile-flavor selection and app-only presentation behavior.
- New app-local MCP/socket/routing helpers go under `Sources/RepoPrompt/Infrastructure/MCP`, not `Sources/RepoPrompt/Shared`. App tool providers receive only the typed physical capability families they require; `MCPAppPhysicalCapabilityAdapters` is a namespace, not an umbrella dependency bag or dynamic-member façade.
- Reusable AppKit-free physical workspace operations used by direct MCP belong in `RepoPromptDomainRuntime`; `RepoPromptMCP` may adapt them but must not copy read/search/tree/selection implementations. App presentation adapters may add UI-specific policy without becoming domain identity authority.
- New CLI-only implementation code goes under `Sources/RepoPromptMCPCore`; `Sources/RepoPromptMCP` holds only the `main.swift` entry. Tests of CLI behavior go in `Tests/RepoPromptMCPCoreTests` unless they also need the app. Direct backend selection and stdio composition stay in the CLI targets; canonical schemas, workspace state roots, and reusable physical workspace operations do not.
- App-owned test doubles, integration fixtures, sample projects, benchmark-only data, and XCTest-only helpers go under `Tests/RepoPromptTests`, not the app target. Pure CodeMap parser fixtures/goldens are the documented exception and belong only to `RepoPromptCodeMapCoreTests`.
- Do not create directories named `Tests`, `TestSupport`, or `Fixtures` under `Sources/RepoPrompt`.
- Do not put parser fixtures or sample parser inputs under `Sources/RepoPrompt/Infrastructure/SyntaxParsing`; keep only production parser/query code there.
- Keep `App/WindowState.swift` in `App` until there is a separate composition-root refactor; physical moves must preserve initialization order.

## Platform extraction boundaries

`RepoPromptFileSystem` owns filesystem and ignore mechanics, neutral catalog/file values, FSEvents, secure removal, and a policy-injected disk writer. The app retains repository topology/defaults migration, diagnostic-hook composition, authenticated seed-plan adaptation, and workspace decoding/selection merge policy. One process-owned writer is injected across workspace managers; the library has no singleton.

`RepoPromptVCS` owns reusable query contracts/values, pure repository resolution, GitDiff substrate (including unified diff splitting), `JujutsuBackend`, `GitReadSafety`, `GitError`, branch-switch models, worktree path planning/include copying/merge-preview publishing, and process/clone mechanics. `GitService`, `GitBackend`, `VCSService`, `GitStatusActor`, and workspace authority/receipt orchestration remain in the app for subsequent VCS consolidation slices. App adapters translate loaded roots and provide existing backend operations; no second Git authority is introduced.

`RepoPromptSettingsCore` owns persisted value/document/file-store codecs and the settings store, retains `.shared`, and offers typed change events and a global-ignore facet. App catalog/router/notification/telemetry policy stays in the app. It is app-only and may use the allowlisted main-bundle identity, but contains no UI framework dependency.

## Exception policy

Exceptions must be explicit, narrow, and documented here before they become precedent.

### App-visible diagnostics retained in the RepoPromptApp target

These files are intentionally compiled as app-integrated diagnostics and live under `Sources/RepoPrompt/Features/Diagnostics`:

- `Features/Diagnostics/Benchmark`: the Settings-visible Repo Bench surface, including benchmark core, settings UI/view model, run store, reporting, and local rankings. If Repo Bench needs a headless/CI runner, create a separate executable-target plan rather than hiding target churn in this layout cleanup.
- `Features/Diagnostics/AgentMode`: debug-only Agent Mode performance instrumentation and text-derivation diagnostics. Release admission timing is owned by the workspace runtime as documented below; this does not enable the DEBUG-only instrumentation in release.
- `Features/Diagnostics/AgentMode/Stress`: debug-only Agent chat stress launch configuration, harness, overlay panel, and stress support extensions on `AgentModeViewModel`, launched with `-RP_AGENT_CHAT_STRESS` and `RP_AGENT_STRESS_*` environment variables.
- `Features/Diagnostics/MCP`: hidden DEBUG MCP diagnostics, transport diagnostics, Sparkle diagnostics, and memory sampling exposed through `__repoprompt_debug_diagnostics` / legacy debug transport tools.
- `Features/Diagnostics/Prompt`: DEBUG prompt/token recount event forwarding, selection signatures, and selected-path watchdog state surfaced through restore performance diagnostics.
- `Features/Diagnostics/CodeMap`: DEBUG CodeMap graph-status payload models surfaced through `__repoprompt_debug_diagnostics` (`codemap_graph_status`).
- `Features/Diagnostics/App`: app-wide font-scale metrics, workspace/window restore performance logging, and DEBUG root-load trace correlation (`WorkspaceRootLoadDiagnostics`) surfaced through restore/workspace loading diagnostics.

### Documented wiring exceptions outside Diagnostics

- `RepoPromptInstrumentation/MCPToolCallTiming.swift` also ships in release. It is app-free per-call bookkeeping that wraps the existing handler-phase recorder; the `tools/call` registration in `ServerNetworkManager` starts it, and the owner of each boundary marks its own stage. See [MCP tool-call timing](../testing.md#mcp-tool-call-timing).
- `Features/Workspaces/Runtime/WorkspaceAgentAdmissionTiming.swift` intentionally ships in release beside `WorkspaceAgentAdmissionCoordinator`: it is per-admission runtime bookkeeping, not a DEBUG harness. Admission callers must not depend upward on the Diagnostics feature. `WorkspaceManagerViewModel.withAgentSessionAdmission` is its automatic entry point, emitting `event=agentAdmission.slow` in the `WorkspaceAgentAdmission` OSLog category on scope exit at five seconds or more. Fresh/existing tab admission explicitly propagates its recorder; retained recovery and discard have distinct kinds. See [diagnostic fields and interpretation](../testing.md#agent-admission-slow-phase-diagnostics). This narrow placement exception does not move other app-integrated diagnostic harnesses out of Diagnostics.

- `App/SessionAdminWindowsHosts.swift` owns the concrete session-administration adapters over open windows, saved-session preparation, and target-owned workspace/worktree routing. The feature retains its host protocols and operation handlers; the app-level adapters compose them with `WindowStatesManager`, `WindowState`, and the UI view models. Keep these concrete window dependencies out of feature service implementations.

- `Features/AgentMode/Services/BecomeOverseerMCPToolService.swift` owns the targeted activation → approval → saved-session/link/task product flow. Its MCP adapter in `Infrastructure/MCP/ViewModels/MCPServerViewModel.swift` wires this feature service; keeping the flow in Infrastructure would invert its dependencies on Agent Mode's runtime and message digest. This is a narrow composition exception, not a placement rule for other transport-only MCP services.

- `App/AppLaunchConfiguration.swift` remains in `App` because it owns process arguments/environment interpretation for launch behavior. It still routes DEBUG-only Agent chat stress settings, but harness-specific configuration lives under `Features/Diagnostics/AgentMode/Stress`.
- `App/WindowState.swift` remains the composition root and continues to instantiate/pause the DEBUG-only `AgentChatStressHarness`. This is wiring only; harness implementation lives under Diagnostics.
- `Infrastructure/Security/EphemeralSecureKeyValueStore.swift` remains with security storage code, not Diagnostics, because it is a required debug-app secure-storage backend rather than a fixture or visible diagnostic harness. It is `#if DEBUG`, in-memory only, and preserves existing debug behavior for ad-hoc/ephemeral secure storage.

No top-level `Sources/RepoPrompt/Notifications` exception remains; app-wide notification-name extensions now live under `Sources/RepoPrompt/App/Notifications`.

### Tree-sitter scanner linker compatibility target

- `Sources/TreeSitterScannerSupport` is an internal C linker compatibility target, not a restored local grammar target. It contains byte-for-byte exact-snapshot copies of the pinned upstream JavaScript and Python `scanner.c` implementations plus their required `tree_sitter` helper headers. It does not contain parser copies, grammar definitions, queries, or CE-authored scanner code.
- Although the upgraded grammar manifests list `scanner.c`, their `FileManager.default.fileExists` source probes evaluate false in this root package graph. A clean coordinated link without this target fails on the JavaScript/Python external-scanner ABI symbols, so `TreeSitterScannerSupport` remains necessary while CE continues linking the upstream grammar products directly.
- [`ThirdPartyLicenses/tree-sitter/scanner-support.sha256`](../../ThirdPartyLicenses/tree-sitter/scanner-support.sha256) protects the exact snapshots from drift. Do not expand this target, restore retired local grammar directories, or mutate `.build/checkouts`. Remove the target, guardrails, checksums, and this exception together only after a future clean coordinated link proves the pinned upstream products compile their scanners.

## Generated IDE artifacts

The generated Xcode workspace lives under `.build/xcode` and is not part of the
source layout or a second target graph. `Package.swift` continues to own source,
target, dependency, and test-resource membership. Edit the generator and
workflow wrapper under `Scripts`, then regenerate; never edit or track generated
workspace files. See [`xcode-workspace.md`](xcode-workspace.md).

## Guardrails

Run the source-layout guardrails before or after source-layout-sensitive changes:

```bash
make guardrails
# or
./Scripts/source_layout_guardrails.sh
```

The guardrail script verifies:

- the shipped `RepoPrompt` executable source root contains only its entry file, declares exactly one `@main`, and the `RepoPromptApp` implementation declares none;
- `RepoPromptCodeMapCore` exposes the standalone `RepoPromptCodeMap` library product with UI-free imports, `RepoPromptCodeMapCoreTests` remains the sole owner of copied CodeMap fixtures/goldens, and `RepoPromptCodeMapPublicAPITests` depends only on `RepoPromptCodeMapCore` without `@testable import`; `RepoPromptRegexCore` exposes the standalone `RepoPromptRegex` library product with UI-free imports and `RepoPromptRegexPublicAPITests` depends only on `RepoPromptRegexCore` without `@testable import`; `RepoPromptWorkspaceCore`, `RepoPromptDomainRuntime`, and their owning test targets retain internal manifest topology and remain unexposed as products; the domain runtime remains AppKit/MainActor/provider/workspace-authority free, and app composition registers directly with its canonical registry without a compatibility facade; the CodeMap core owns grammar/scanner edges while the app retains direct `SwiftTreeSitter` syntax/query linkage;
- `Package.swift` keeps the `RepoPrompt` executable as a thin dependency on the internal `RepoPromptApp` target at `Sources/RepoPrompt`;
- old top-level layer buckets are absent or contain no files;
- no `Tests`, `TestSupport`, or `Fixtures` directories exist under `Sources/RepoPrompt`;
- no target uses an Objective-C bridging header (`-import-objc-header`), and the retired `Sources/RepoPrompt/Support` directory stays absent;
- `MCPControlMessages.swift` and `MCPFilesystemIdentity.swift` exist only under `Sources/RepoPromptShared/MCP`, and the `MCPExternalClientEvent` wire DTO is declared only there;
- parser fixtures/sample inputs do not live under app syntax parsing source;
- the RepoPrompt `SwiftTreeSitter` fork revision, exact runtime, and complete grammar requirement/resolved-revision set remain pinned in `Package.swift` and `Package.resolved`, `RepoPromptCodeMapCore` imports the grammar modules directly, `SyntaxManager` retains direct `SwiftTreeSitter` linkage for query compilation and validation, retired local grammar directories remain absent, and the narrow `TreeSitterScannerSupport` target contains only its approved exact-snapshot files with matching checksums;
- Agent/MCP runtime code does not depend on `WorkspaceFilesViewModel`, `FileViewModel`, or `FolderViewModel`;
- removed native-tree/search artifact paths are not tracked again;
- removed native-tree/search/eager-loading symbols such as `AgentFileTreeBottomPanelView`, `FileTreeViewWrapper`, `FileTreeViewController`, `NativeFileTree`, `SearchFileTreeViewModel`, `RootDescendantMaterialization`, `legacyMaterializedRootKeys`, `legacyMaterializeDescendantsRecursively`, and `legacyEager` are not referenced from app source;
- removed Prompt UI cleanup artifacts (`PresetBottomBar.swift`, `SelectedFileView.swift`, `SelectedFilesPanelViewModel.swift`) and unique stale symbols (`PresetBottomBar`, `SelectedFilesContentView`, `SelectedFilesPanelViewModel`, `PresetTwoPanePopover_Copy`, `CopyPresetPreviewView`, `PresetTwoPanePopover_Chat`) are not referenced from app source;
- `App/WindowState.swift` does not reintroduce scoped `searchViewModel` wiring;
- `WorkspaceFilesViewModel.swift` does not reintroduce the removed `loadContentsRecursively` eager-loading seam.

## Historical resolved items

- `MCPControlMessages.swift`, `MCPFilesystemIdentity.swift`, and the `MCPExternalClientEvent` wire DTO now have one source of truth in `Sources/RepoPromptShared/MCP`; the app and CLI targets depend on `RepoPromptShared`.
- The old production dependency on a test-named filesystem seam was renamed to `FileSystemProviding`; test doubles/support live under tests.
- The dead Dart parser fixture under app source was removed rather than retained as production code.
- Workspace, Agent Mode, MCP infrastructure, workspace context/files, Prompt, Context Builder, Chat, Search, Settings, Code Map, and syntax parsing were moved toward the hybrid feature/infrastructure layout.
- Benchmark, debug, and stress harnesses were classified as app-integrated diagnostics or documented wiring exceptions.
- The old top-level layer buckets were pruned as part of Work Item 11.
- The native file-tree visualization, IDE-era search view-model layer, and eager root materialization seams were removed. Textual project structure maps and MCP `get_file_tree` output remain supported compatibility surfaces.
- The Claude-compatible Agent Mode provider family was extracted into the `RepoPromptClaudeCompatibleProvider` package product under `Packages/RepoPromptAgentProviders/`; see `docs/architecture/provider-plugins.md` for the bridge/adapter layout and rules for adding new providers.
- Workflow prompt generation now lives in the provider-neutral catalog under `Sources/RepoPromptShared/Workflows/`; the old provider-specific `ClaudeCodeCommands` surface and duplicated bundled prompt mirror under `AppResources/Services/AI/Prompts/` should not be restored.

## Contributor validation commands

Run the narrowest focused validation that covers your change (see [`AGENTS.md`](../../AGENTS.md)); hosted CI runs the full sharded suite:

```bash
make guardrails
make dev-lint                                 # Swift changes
make dev-test MODULE=<Target>Tests            # app-free modularized targets
make dev-test FILTER=<Suite>                  # focused app test suites
make dev-swift-build PRODUCT=RepoPrompt       # or PRODUCT=repoprompt-mcp
```

Use `make dev-run` when live debug-app verification is needed.

## MCP server adapter boundary (M7)

`Sources/RepoPromptMCPServer` is the app-free owner of Unix/bootstrap transports,
request timelines and delivery fences, neutral invocation context, execution
supervision, resource admission adapters, and publication/failure classification.
Its tests live in `Tests/RepoPromptMCPServerTests`; they may not import the app.
The app's `Infrastructure/MCP` retains live window/run/connection authority,
settings and consent adaptation, SDK handler registration, and response formatting.
Transport callbacks use `MCPServerConnectionHost`; execution callbacks carry typed
identity values and narrowly scoped effects, never app view models.
DomainRuntime continues to own canonical catalogs, physical permits, host
invocations, cancellation and settlement. Do not recreate these owners in either
the app manager or server adapter.
