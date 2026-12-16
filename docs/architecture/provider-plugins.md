# Agent Provider Plugin Seam

M8 ownership update: 2026-11-07. This document is contributor-facing: use it when you are wiring a new autonomous-agent provider, editing the Claude-compatible runtime, or moving code across the app, root-package provider, and external-plugin boundaries.

## Current M8 ownership

The root package now separates construction from consumption:

| Owner | Responsibility |
| --- | --- |
| `RepoPromptAIContracts` | Shared model/provider identities, effort values, option semantics and mappings |
| `RepoPromptAgentProviderContracts` | `NativeAgentRuntimeControlling`, native event/status/configuration values, `HeadlessAgentProvider` and `AIProvider` |
| `RepoPromptClaudeProvider`, `RepoPromptCodexProvider`, `RepoPromptACPProviders`, `RepoPromptHTTPProviders` | Concrete provider execution, transports and injected dependencies |
| `RepoPromptDomainRuntime` | Shared provider content/approval values, diffing and generic `ModelCatalogRuntime` (including M8 additions); no upward provider dependency |
| `RepoPromptApp` | Composition, persisted settings/credentials, approval/UI policy and app-specific adapters |
| `Packages/RepoPromptAgentProviders` | Existing Claude-compatible plugin DTOs, codec and pure rules; reused, not replaced |

Runtime consumers use the neutral contracts and values. For example,
`ClaudeIntegratedAgentModeRunner` consumes `NativeAgentRuntimeTurnStatus` and
must not import `RepoPromptClaudeProvider` merely to name a controller alias.
Concrete imports belong at construction/adaptation sites such as
`AgentRuntimeProviderService` and provider-specific adapters, not in neutral
consumers. `ACPIntegratedAgentModeRunner` is still a provider-specific app adapter:
it consumes `ACPAgentSessionController` receipts and errors through injected
factories, not the neutral native interface. The app catalog also still exposes
Codex transport discovery values and concrete Cursor/Devin/Antigravity catalog or
availability helpers (including `DevinRuntimeLocator` and `AntigravityRuntimeManager`). Removing these remaining concrete dependencies
is part of the runtime preparation in [M9 / #1406](https://github.com/repoprompt/repoprompt-ce/issues/1406),
not a claim made by this extraction. App-free targets do not by themselves establish a headless product,
portable OS support, or credentialed live-provider validation.

The Claude infrastructure bridge is split: its package-facing pure implementation
is `Sources/RepoPromptClaudeProvider/ClaudeCompatibleProviderRuntimeBridgeCore.swift`;
`Sources/RepoPrompt/Infrastructure/AI/Providers/ClaudeCode/ClaudeCompatibleProviderRuntimeBridge.swift`
contains app configuration adapters. Both may import the compatible-provider
package. The Agent Mode facade remains app-owned. Provider-specific persistence
destinations remain in the app and are injected; do not restore registry
singletons or create another advertised-model catalog.

The family-specific guide below describes the original compatible-provider
extraction. References to “core” include today's root-package provider owners;
use the ownership table above, not the historical diagram, for target placement.

## Scope and goals

RepoPrompt CE keeps a provider-neutral runtime contract in `RepoPromptAgentProviderContracts` and places provider-specific protocol/codec/runtime logic in the root-package provider targets and the existing compatible-provider package. The first plugin product is `RepoPromptClaudeCompatibleProvider`, which owns the Claude-compatible family (Claude Code, GLM/Zai, Kimi, custom Claude-compatible). The seam preserves:

- public `AgentProviderKind` raw values;
- `AgentProviderBindingID.claude` settings/permission grouping;
- persisted `AgentModel` raw values, option ordering, and provider defaults;
- secure permission documents in `AgentPermissionSecureStore`;
- `.claude` legacy/mirror keys for tool/permission settings.

The seam intentionally stops short of dynamic plugin loading. It is static SwiftPM composition and an internal DTO-based plugin API.

## High-level layering

```
+-------------------------- core (RepoPromptApp target) --------------------------+
|                                                                                |
| AgentMode/UI · transcript · tool tracking · MCP permission · run state         |
|     │                                                                          |
|     │  NativeAgentRuntimeControlling (provider-neutral core contract)          |
|     ▼                                                                          |
| ClaudeCompatibleNativeSessionAdapter ─┐                                        |
| ClaudeCompatibleHeadlessProviderAdapter ├─ Agent Mode adapter trio             |
| ClaudeCompatibleModelCatalogAdapter ──┘                                        |
|     │                                                                          |
|     │  ClaudeCompatiblePluginBridge (feature bridge / Agent-Mode mappings)     |
|     │                                                                          |
|     │  ClaudeCompatibleProviderRuntimeBridge (infrastructure / package import) |
|     ▼                                                                          |
+--------------------- package (RepoPromptClaudeCompatibleProvider) -------------+
|                                                                                |
| Plugin DTOs · prompt delivery · environment builder · catalog · headless args ·|
| launch env resolver · Claude SDK codec/translator (pure logic)                 |
|                                                                                |
+--------------------------------------------------------------------------------+
```

Two thin facades sit between core and the package so lower-level infrastructure files (for example `ClaudeCodeLaunchEnvironmentResolver`) do not depend upward on Agent Mode:

- **`ClaudeCompatibleProviderRuntimeBridge`** (`Sources/RepoPrompt/Infrastructure/AI/Providers/ClaudeCode/ClaudeCompatibleProviderRuntimeBridge.swift`) supplies app configuration conversions. Its extracted counterpart, `Sources/RepoPromptClaudeProvider/ClaudeCompatibleProviderRuntimeBridgeCore.swift`, owns pure DTO aliases and runtime helpers. Both bridge halves may import `RepoPromptClaudeCompatibleProvider`; neutral consumers may not.
- **`ClaudeCompatiblePluginBridge`** (`Sources/RepoPrompt/Features/AgentMode/Providers/ClaudeCompatible/ClaudeCompatiblePluginBridge.swift`) is the Agent-Mode-facing facade. It maps `AgentProviderKind` to the package's `ClaudeCompatibleProviderPluginID`, derives availability, builds runtime configs from Agent Mode / discovery contexts, and forwards every other helper to the infrastructure bridge.

The bridge responsibilities above predate the M8 split described earlier. Keep plugin DTO conversion at the package-facing bridge and app adapters; neutral runtime consumers use `RepoPromptAgentProviderContracts`, not raw plugin DTOs.

## Static dependency setup

The root `Package.swift` declares `RepoPromptClaudeCompatibleProvider` as a target over `Packages/RepoPromptAgentProviders/Sources/RepoPromptClaudeCompatibleProvider`. `RepoPromptClaudeProvider` and `RepoPromptApp` depend on that target by name. Both manifests use the same source files and Swift 5 language mode.

The package itself exposes a single library product today:

```swift
// Packages/RepoPromptAgentProviders/Package.swift
products: [
    .library(
        name: "RepoPromptClaudeCompatibleProvider",
        targets: ["RepoPromptClaudeCompatibleProvider"]
    ),
],
```

The package target is Foundation-only and intentionally does **not** import any RepoPrompt app code, persistence layer, or secure storage.

### Test commands

```bash
# Coordinated root build and focused contract tests:
make dev-swift-build PRODUCT=RepoPrompt
make dev-test MODULE=RepoPromptAgentProviderContractsTests

# Existing compatible-provider package tests:
make dev-provider-test
```

### Future external repository

When the provider package is later moved to its own repository, the plan is:

1. Replace the root target in `Package.swift` with a versioned remote package and depend on its library product:
   ```swift
   .package(url: "https://github.com/.../RepoPromptAgentProviders.git", from: "x.y.z"),
   ```
2. Document a SwiftPM/Xcode local override for sibling-checkout development rather than re-introducing a required `.package(path:)` in the shared manifest. Two equivalent override options:
   - Xcode → File → Add Package Dependencies → Add Local… pointing at the sibling checkout (Xcode-only override).
   - `swift package edit RepoPromptAgentProviders --path ../RepoPromptAgentProviders` (writes the override into `.swiftpm/`).
3. Keep `Packages/RepoPromptAgentProviders/` in the open-source repo as long as it is the canonical staging location; once split out, mirror updates with versioned releases instead of in-tree edits.

The remote-by-default policy avoids breaking checkouts that do not have a sibling clone, while still giving contributors a low-friction local edit workflow.

## Optional provider environment filtering

Settings → Agent Mode → Overview exposes a name-only opt-in mitigation. By default the
withhold and pass-through lists are empty: existing native authentication, dynamic backend
selection, and toolchain environment behavior are unchanged. No backend is inferred from
an optional model string.

- **Withhold ambient names** applies globally to new app-managed provider processes,
  including ACP sessions, native Claude/Codex, CLI probes, and headless launches.
- **Pass-through exceptions** let a specific provider retain selected withheld ambient
  names. Names are exact and case-sensitive POSIX identifiers; values and wildcards are
  not accepted. Only names are persisted, and credential values are not inspected or logged.
- Filtering runs after ambient/login-shell reconstruction. Explicit app-owned launch
  additions and per-invocation overrides retain their existing precedence. Copied ambient
  snapshots are not treated as explicit credentials. Dynamic-loader and caller-declared
  sanitizer removals still win, even over explicit overrides or pass-through exceptions.
- Changes apply on the next covered provider process launch, not to already-running
  sessions. Interactive user terminals and generic tool runners do not opt into this policy.
  Synchronous installation/provisioning runtime-identity checks and provider-managed
  subprocesses remain outside this app-managed policy; it is not a global process filter.

This is **partial, opt-in mitigation**, not closed least privilege or credential-file
sandboxing. Users must choose the names relevant to their environment; withholding a
required name can break authentication or provider tools. A same-user child can still
access credential files, native settings, shell profiles, and other capabilities. Provider
configuration can independently supply credentials. The policy deliberately does not
attempt to resolve every native backend/auth contract or constrain dynamic model changes.

The settings live as optional fields in the existing raw-preserving global Agent Mode
settings document. Unknown sibling fields and unknown provider exception entries survive
edits; leaving the feature unconfigured emits no new filtering fields.

## Core vs plugin ownership

| Concern | Owner |
| --- | --- |
| `AgentProviderKind`, `AgentProviderBindingID`, runtime kind strings | core |
| Persisted settings (`UserDefaults`, secure store, `.claude` documents) | core |
| `ClaudeAgentToolPreferences`, `ClaudeCodeCompatibleBackendConfig`, `ClaudeCodeCompatibleBackendStore` | core |
| MCP permission policies, RepoPrompt MCP auto-approval, tool tracking | core |
| Agent Mode transcript mutation, tool-card UI, run-state ownership | core |
| Native process control (`ClaudeNativeProcessSessionController`) | core (this wave) |
| Provider-neutral runtime contract (`NativeAgentRuntimeControlling`) | core |
| Provider-neutral RepoPrompt workflow prompt catalog and renderers (`RepoPromptShared/Workflows`) | core |
| Headless wrapper (`ClaudeCodeAgentProvider`) | core (delegates pure rules to package) |
| `AgentModel` raw values, option DTOs, defaults | core (adapter forwards plugin DTOs back to these) |
| Plugin IDs (`ClaudeCompatibleProviderPluginID`), runtime variants, backend IDs | package DTOs |
| Claude SDK protocol codec and NDJSON translator | package |
| Prompt delivery rules (XML wrapping, system-prompt overrides) | package |
| Compatible-backend environment builder, removed env keys, no-model raw values | package |
| Launch-environment resolver (slot mapping, model normalization, GLM legacy aliases) | package |
| Headless CLI argument construction | package |
| Model catalog snapshot (string options, default raws, supported effort levels) | package |
| Stream-result DTO (`ClaudeProviderStreamResult`, `ClaudeProviderJSONValue`) | package |

The package never touches `UserDefaults`, `Keychain`, or `AgentPermissionSecureStore`. Secrets and persisted backend configs are read in core, sanitized into plugin DTOs (`ClaudeCompatibleBackendConfig`, `ClaudeCompatibleLaunchEnvironment`), and handed to the package at launch/catalog time through bridge functions and provider closures.

## Bridge responsibilities

### `ClaudeCompatibleProviderRuntimeBridge` (infrastructure)

Path: `Sources/RepoPrompt/Infrastructure/AI/Providers/ClaudeCode/ClaudeCompatibleProviderRuntimeBridge.swift`.

This app extension and `Sources/RepoPromptClaudeProvider/ClaudeCompatibleProviderRuntimeBridgeCore.swift` form the infrastructure bridge. Both may import `RepoPromptClaudeCompatibleProvider`: the app extension owns configuration conversion; the extracted core owns pure DTO aliases, mappings and forwarding. Together they provide:

- declaring `ClaudeCompatiblePlugin…` type aliases for every package DTO and pure rule core code references, so other files can refer to plugin types without importing the package (for example `ClaudeCompatiblePluginAutoCompactWindow`, the `CLAUDE_CODE_AUTO_COMPACT_WINDOW` launch-environment rule);
- converting core enums/structs to plugin DTOs and back (`pluginRuntimeVariant(for:)`, `pluginBackendID(for:)`, `pluginBackendConfig(from:)`, `runtimeConfig(from:)`, `launchEnvironment(from:)`, `coreLaunchEnvironment(from:)`, etc.);
- forwarding pure runtime helpers from the package: `ClaudeCompatiblePromptDelivery`, `ClaudeCompatibleBackendEnvironmentBuilder`, `ClaudeCompatibleHeadlessRuntime`, `ClaudeCompatibleLaunchEnvironmentResolver`, `ClaudeCompatibleModelCatalog`, `ClaudeCompatibleModelNormalizer`;
- translating package errors (`ClaudeCompatibleProviderError.invalidConfiguration`) into core errors (`AIProviderError.invalidConfiguration`);
- mapping `ClaudeProviderStreamResult` to `AIStreamResult` and back, so plugin DTOs never leak into Agent Mode and core stream results never leak into the package.

Files that depend on this bridge (illustrative):

- `Sources/RepoPromptClaudeProvider/ClaudeSDKNDJSONTranslator.swift` (stream mapping)
- `Infrastructure/AI/Providers/ClaudeCode/ClaudeCodeLaunchEnvironmentResolver.swift` (model normalization, slot mapping, launch resolution)
- `Infrastructure/AI/Providers/ClaudeCode/ClaudeCodeCompatibleBackendStore.swift` (env builder)
- `Infrastructure/AI/Providers/ClaudeCode/ClaudeCodePromptDelivery.swift` (decorated user message)
- `Infrastructure/AI/Providers/ClaudeCode/ClaudeAgentToolPreferences.swift` (prompt delivery rules)
- `Sources/RepoPromptClaudeProvider/ClaudeCodeAgentProvider.swift` (headless arguments, user-message decoration)

### `ClaudeCompatiblePluginBridge` (Agent Mode feature facade)

Path: `Sources/RepoPrompt/Features/AgentMode/Providers/ClaudeCompatible/ClaudeCompatiblePluginBridge.swift`.

Responsibilities the infrastructure bridge cannot cleanly own because they require Agent-Mode-only concepts:

- `pluginID(for: AgentProviderKind)` / `agentKind(for: ClaudeCompatiblePluginID)` – the only place Agent Mode's provider kind talks to package IDs.
- `agentModeRuntimeConfig(...)` and `discoveryRuntimeConfig(...)` – build a `ClaudeCompatibleRuntimeConfig` from `ClaudeCodeAgentConfig.agentMode(...)` / `.discovery(...)` while staying tied to `AgentProviderKind`.
- `availability(for:)` – combines `AgentModelCatalog.isAgentAvailable(...)` with package availability shapes.
- `streamResult(from:)` / `providerStreamResult(from:)` – Agent-Mode-facing wrappers re-exported for the native and catalog adapters.

Everything else is a thin pass-through to `ClaudeCompatibleProviderRuntimeBridge`.

## App adapters and direct headless provider

The Agent Mode side of the bridge keeps native and catalog adapters under `Sources/RepoPrompt/Features/AgentMode/Providers/ClaudeCompatible/`.

### `ClaudeCompatibleNativeSessionAdapter`

- Carries a `ClaudeCompatiblePluginRuntimeConfig` and delegates `NativeAgentRuntimeControlling` to a controller factory closure.
- Today the factory returns a `ClaudeNativeProcessSessionController` (`RepoPromptClaudeProvider`-owned process control). A future slice can replace the factory body with a package-driven controller without changing the adapter's public shape.
- `AgentModeViewModel.makeClaudeCompatibleNativeController(...)` is the single call site that constructs and hands the adapter to `ClaudeAgentModeCoordinator`.

### Canonical Claude headless provider

- `AgentRuntimeProviderService.makeProvider(...)` returns `ClaudeCodeAgentProvider` directly for `.claudeCode | .claudeCodeGLM | .kimiCode | .customClaudeCompatible`; the delegation-only `ClaudeCompatibleHeadlessProviderAdapter` is retired.
- App composition supplies synchronous policy and the existing MCP tool tracker; the provider retains process, stream-task, and cleanup ownership. The feature facade still delegates package-value translation through the infrastructure bridge.

### `ClaudeCompatibleModelCatalogAdapter`

- Asks the package for a `ClaudeCompatibleModelCatalogSnapshot`, then canonicalizes raw values back onto `AgentModel.resolvedModel(...)` and existing GLM legacy aliases.
- Owns the public Agent-Mode-facing helpers `AgentModelCatalog` forwards to for Claude-compatible branches: `defaultModelRaw(for:)`, `options(for:)`, `isValid(rawModel:for:availability:)`, `claudeEffort(...)`, plus compatible-backend display/description lookups.
- Keeps `AgentModel` raw values and validation semantics stable so persisted user selections survive the seam.

## Provider-neutral native runtime contract

Path: `Sources/RepoPromptAgentProviderContracts/NativeAgentRuntimeContracts.swift`.

This is a **package-scoped, app-free** contract, not the external plugin API. It uses shared contract/domain values (`AIStreamResult`, `AgentApprovalRequest`, `AgentApprovalDecision`); adapters translate plugin DTOs before delivery. The current shape:

```swift
protocol NativeAgentRuntimeControlling: Actor {
    var hasActiveSession: Bool { get async }
    var hasTurnInFlight: Bool { get async }
    var events: AsyncStream<NativeAgentRuntimeEvent> { get async }

    func ensureEventsStreamReady() async
    func resetEventsStreamForNewRun() async
    func startOrResume(
        existingSessionID: String?,
        model: String?,
        effortLevel: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride: String?
    ) async throws -> NativeAgentRuntimeSessionRef
    func currentSessionRef() async -> NativeAgentRuntimeSessionRef
    func applyModelAndEffort(model: String?, effortLevel: NativeAgentRuntimeEffortLevel?) async throws
    func sendUserMessage(_ text: String) async throws -> UUID
    func interruptTurn(reason: String) async -> NativeAgentRuntimeInterruptOutcome
    func shutdown() async
    func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) async
}
```

The associated event/session/turn values are owned by `RepoPromptAgentProviderContracts/NativeAgentRuntimeValues.swift`. They are neutral values, not aliases that require consumers to import the concrete Claude controller. Concrete providers and app adapters map through this contract.

`ClaudeSessionControlling` is retained as a backwards-compatible alias for existing Claude call sites.

## ACP provider MCP tool-call timeouts

RepoPrompt CE cannot impose one MCP tool-call timeout across external ACP providers; configure the provider where supported.

- **OpenCode:** Timeout values are milliseconds. For a 10,000-second call, set `"timeout": 10000000` on the existing RepoPrompt MCP server entry, preserving its `type`, `command`, and `environment` fields.
- **Cursor Agent:** Current builds expose no supported ACP, CLI, environment, or configuration override that RepoPrompt CE can set to 10,000 seconds. Do not add a speculative CE timeout control; add one only if Cursor documents a supported configuration surface.
- **Grok Build:** RepoPrompt CE does not set a timeout for its session-injected `RepoPromptCEGrokRuntime` server. Without a valid same-named Grok configuration override, Grok's default applies. A per-server `tool_timeout_sec` override requires a server entry with a transport; a timeout-only `[mcp_servers.RepoPromptCEGrokRuntime]` table is rejected ("has no transport", Grok 1.0.46).

### Grok Build provider notes

`AgentProviderKind.grokBuild` drives `grok agent --no-leader stdio` (ACP protocolVersion 1). Verified wire facts as of grok 1.0.3 (2026-08-13):

- Model advertisement is a top-level `SessionModelState` (`models` in `session/new`/`session/load` responses), not modern `configOptions`; explicit selection goes through `session/set_model` (`{sessionId, modelId}`). When Grok advertises both `models` and `configOptions`, the direct provider reads `models` to preserve exact effort values. Later configuration reports can update the applied effort.
- The Grok provider parses the reply to `session/set_model`. Grok 1.0.x returns `_meta.model` with `{"Ok": id}` or `{"Err": …}`. A success confirms only the base model. The unified Grok CLI (observed on 2.0.13 and 2.0.21) returns `_meta.modelState`. Its `currentModelId` must match the requested base. For an effort selection, the matching entry in `availableModels` must be unique. An omitted effort leaves the effort unconfirmed. A present `_meta.reasoningEffort` must match the exact value sent, since Grok can echo the previous value when it ignores a requested effort.
- A malformed or conflicting reply clears the current model and effort and stops the prompt. This includes a reply carrying both acknowledgement formats or both `result` and `error`. A legacy refusal or the unified CLI’s `-32602` error with `Invalid params` and a nonempty `Cannot use this model: …` detail preserves the existing selection. An unknown session also uses `-32602`, so the code alone is insufficient.
- On 2.0.21 the acknowledgement precedes the `model_changed` and `config_option_update` notifications. A newer same-model effort report takes precedence over the acknowledgement. A selection still pending at shutdown cannot replace or clear the published model.
- Usage arrives in the `session/prompt` response `_meta.usage` (same field names as the ACP-standard top-level `usage`); Grok emits no `usage_update` notifications.
- Full access is a launch flag (`grok agent --always-approve --no-leader stdio`), never controller-side permission-option auto-selection; `enable-always-approve` is denylisted from every option picker.
- Auth: RPCE never sends ACP `authenticate`. Grok checks a model key (`api_key`/`env_key`), then a configured auth-provider branch, then an eligible session token, then `XAI_API_KEY`, subject to `[auth] preferred_method` and `disable_api_key_auth`. The auth-provider branch does not fall through when its cached token is absent. RPCE reads a stored key from the existing `.grokAPI` keychain account at provider construction and passes it as the launch-environment `XAI_API_KEY`. Credential order is source-only at Grok 1.0.45 (`2bdd1d6a`), not live-tested.
- MCP client name is `grok-shell-<injected server name>`; `MCPClientIdentity` maps the `grok-shell` prefix family.

#### Grok Agent Mode permission levels

**Provenance:** Grok permission behavior below is based on Grok 1.0.45 source (`2bdd1d6a`), not observed live. Behavior on later releases has not been verified.

- **Default launch intent:** Direct Default, agents launched through MCP under Safe Managed (including top-level sessions), and Custom/Inherit settings resolving to Default use the managed Grok profile. RepoPrompt sends `_meta.yoloMode: false` and `_meta.autoMode: false` on both `session/new` and `session/load`, then `_x.ai/yolo_mode_changed {auto_mode: false}` after opening the session and before prompting.
- **Mode state is not permission rules:** These overrides turn Grok's always-approve and auto modes off; they do not clear its compiled permission rules or prior grants. An applicable Claude Code `permissions.defaultMode` of `bypassPermissions` can generate a broad allow rule for many requests, including MCP requests and shell commands subject to Grok's confirmation floor. `acceptEdits` can generate an allow rule for edit tools such as `write`, based on the request's final Edit classification—not every file-changing tool. Native `apply_patch` and MCP requests are not Edit-classified in this source. When Grok resolves an allow internally, it sends no ACP `session/request_permission` to RepoPrompt.
- **Limits still apply:** Grok's deny rules and other safeguards still apply. Ask rules, protected edit targets, hook-forced confirmation and the shell confirmation floor can restrict these allowances. A Grok requirements lock can suppress the synthetic `bypassPermissions` allow rule, but not the `acceptEdits` Edit allow rule. Default and Safe Managed are not a guarantee that every file write prompts RepoPrompt or stays confined to the workspace.
- **Configuration scope:** When Grok's Claude-settings fallback is active, home `~/.claude/settings.json` and `settings.local.json` apply regardless of project-folder trust; project `.claude` settings require Grok's trust gate to allow them. A managed `defaultMode` takes precedence over user/project modes. Grok's `[claude_compat] imported` marker skips that fallback; it does not erase native or previously imported rules. RepoPrompt's `GROK_CLAUDE_MCPS_ENABLED=0` override (below) affects only imported Claude Code MCP servers, not these permission settings. These disclosures are conditional, not a report of the active configuration.
- **Loaded and discovery sessions:** A successful cold `session/load` in a new Grok process uses the same permission-rule resolution path as `session/new`. Context Builder discovery also uses the managed mode overrides; its headless bridge can decline only permission requests that reach RepoPrompt.

#### Current Grok MCP launch policy

- Agent Mode, Context Builder discovery, model discovery and one-shot (Oracle/Chat) launches set `GROK_CLAUDE_MCPS_ENABLED=0` and `GROK_CURSOR_MCPS_ENABLED=0` as process-local overrides. This isolates Claude Code and Cursor MCP imports, including project-local Cursor imports. It does not change `HOME`, `GROK_HOME`, credentials or the user's configuration files.
- **MCP output budget:** Fresh ACP launches for Agent Mode, Context Builder and model discovery set `GROK_MAX_MCP_OUTPUT_BYTES=100000` (decimal bytes), replacing higher or lower inherited native caps; Oracle/Chat one-shots do not receive this override.
  - **Precedence:** This value wins over `MAX_MCP_OUTPUT_BYTES` and user/trusted-project `[mcp] max_output_bytes`. Grok's `requirements.toml` or session/tool truncation limits can override it. Oversized results may still be truncated and saved to files.
- Agent Mode and Context Builder inject the fixed server name `RepoPromptCEGrokRuntime`, with exact client-ID hint `grok-shell-RepoPromptCEGrokRuntime`. Grok renders its tools as `RepoPromptCEGrokRuntime__<tool>`; RPCE recognizes these aliases for known RepoPrompt tools while retaining canonical internal tool identities. Other providers keep `RepoPromptCE`.
- The Grok-only name avoids the recorded collision with an imported `RepoPromptCE`: Grok drops client servers whose names match disabled imports, on both new and loaded sessions. It is not collision-proof if the user also configured or disabled `RepoPromptCEGrokRuntime` itself. Existing Grok grants for the old server name are not migrated, so users may see renewed permission prompts.
- Model discovery injects no RPCE server and always uses the existing neutral `RepoPromptGrokBuildACPDiscovery` temporary directory, reusing one verified session there rather than following subscribed workspaces. Closing a window cancels its discovery subscription, not the shared polling service.
- **Project-config limit:** Grok's project `.mcp.json` is not controlled by the two import switches. Neutral polling avoids the user's project file, but Context Builder and Agent Mode retain their real workspace and may still load it. Grok-native MCP configuration is not filtered or rewritten by this policy.

#### Grok Context Builder discovery profile

- Context Builder discovery supplies an `_meta.agentProfile` object on both `session/new` and `session/load`, with the required `name` and `description` fields and exactly `search_tool`/`use_tool` in its native tool allowlist. Agent Mode and model polling keep their existing profiles.
- The discovery factory explicitly disables Full Access intent, independent of Grok's Agent Mode permission preference. Discovery retains managed `yoloMode: false`/`autoMode: false` metadata and the pre-prompt `_x.ai/yolo_mode_changed` notification. The provider's existing config/request Full Access OR remains unchanged.
- **Strict-harness limit:** In the pinned Grok 1.0.45 source (`2bdd1d6a`), a model-required strict harness can outrank the requested profile, including on model selection. Sending metadata alone is not containment evidence; verify the offered tools after model selection and successful RPCE dispatch on the tested release/model.

#### Grok background-feature launch policy

- Agent Mode, Context Builder discovery and model discovery set `GROK_MEMORY=0`, `GROK_SUBAGENTS=0`, `GROK_WORKFLOWS=0` and `GROK_AUTO_WAKE=0` to disable Grok's memory, subagents, workflows and auto-wake. Switch behavior is source-verified against Grok 1.0.45 (`2bdd1d6a`), not live-proven; pinned/remote settings can affect feature-specific resolution, and auto-wake requirements pins can override the environment. Imported hooks are separate and not controlled by these switches. In the pinned source, an explicit `/workflow resume` of an existing resumable workflow record in a loaded session is not gated by `GROK_WORKFLOWS` ([`ManageOp::Resume`](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-shell/src/session/acp_session_impl/workflow.rs)); this is not observed live, and passive or model-initiated restart is not established.
- `GrokBuildAgentConfig.backgroundFeatureEnvironment` defaults to empty; managed callers, including Context Builder discovery, explicitly supply the four overrides. One-shot (Oracle/Chat) is a separate path that never reads this field and remains unchanged. No user configuration or global environment is changed.
- The ACP launch adapter merges this policy once; the MCP import-isolation overrides above win on a collision, and stored-key injection as `XAI_API_KEY` remains unchanged. Headless and polling config reconstructions preserve the caller's background-feature environment.

#### Grok one-shot safety policy

- One-shot (Oracle/Chat) request children additionally set `GROK_CLAUDE_HOOKS_ENABLED=0` and `GROK_CURSOR_HOOKS_ENABLED=0` as process-local overrides. These disable imported Claude/Cursor hook-file discovery, not Grok-native or config-layer hooks.
- `GROK_SESSION_SEARCH=0` requests indexing off for that child; higher-priority requirements/MDM pins can override it. `GROK_STORAGE_MODE=local` prevents account-history writeback, including after late settings arrive. It does not erase earlier uploads or change inference traffic, and is not a blanket upload/network prohibition.
- The overrides do not erase existing index rows or prevent other Grok processes from indexing retained files. Successful request cleanup removes its owned artifacts; cleanup failures can leave them behind. Missing-source rows can be pruned both at bootstrap and through queued updates, not necessarily immediately. These control semantics are source-verified at Grok 1.0.45 (`2bdd1d6a`), not live-proven.

#### Grok cancellation boundaries

- **Turn cancellation:** stopping or steering an active ACP turn sends a bare `session/cancel` with only `sessionId`. [Grok's cancellation handler](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-shell/src/session/acp_session_impl/cancel.rs) cancels every non-workflow subagent in that session, including earlier turns' background children, and kills running foreground commands. These effects are source-verified at Grok 1.0.45, not limited to the current turn.
- **Idle `stop_session`:** MCP `agent_manage.stop_session` cancels only an active RPCE run. For an idle session it returns `stop_requested: false`, sends no `session/cancel` and leaves the controller alive; it is not background-work cleanup.
- **Controller teardown:** `ACPAgentSessionController.shutdown()` calls `cancelPrompt()` whenever a session ID exists, including when idle. It attempts the same bare cancellation before closing stdio and terminating the provider process, so a received cancel has the subagent and foreground-command effects above. Teardown is distinct from an idle `stop_session`; the launch policy does not change either path.

## How a new provider plugs in

The recommended pattern when adding (for example) a hypothetical `acmeAgent` family:

1. **Decide the runtime shape.**
   - Interactive native CLI: implement `NativeAgentRuntimeControlling` for the new family, building an adapter analogous to `ClaudeCompatibleNativeSessionAdapter`.
   - Headless-only CLI: build a `HeadlessAgentProvider` and return it directly from composition.
   - ACP-based: follow `Sources/RepoPromptACPProviders/ACPAgentProvider.swift` instead — ACP runtimes do not yet flow through the Claude-compatible plugin seam.

2. **Add (or reuse) a provider package.**
   - For an external family with its own SDK/codec, add a new library product under `Packages/RepoPromptAgentProviders/Sources/RepoPromptAcmeProvider/` and register a Swift target in the package manifest.
   - Keep DTOs Foundation-only. Use a `Sendable` JSON value type rather than `[String: Any]`.
   - Add package-level tests under `Packages/RepoPromptAgentProviders/Tests/RepoPromptAcmeProviderTests/` covering codec, translator, prompt delivery, and catalog snapshots.

3. **Wire the package into core through a bridge.**
   - Add one infrastructure file that imports the new package and declares `Acme…` type aliases, DTO conversions, and pure-helper forwarders. Mirror `ClaudeCompatibleProviderRuntimeBridge`.
   - Add an Agent-Mode-facing facade if the new family needs `AgentProviderKind` mappings, availability rules, or runtime-config builders.

4. **Add only the adapters needed at the app boundary.**
   - Add native and catalog adapters when app policy requires them. A provider that already implements `HeadlessAgentProvider` can be returned directly; M8 removed the redundant Claude-compatible headless wrapper.
   - The native adapter conforms to `NativeAgentRuntimeControlling` from `RepoPromptAgentProviderContracts`. Keep concrete controller construction in the app adapter/composition boundary; runtime consumers use neutral contract values, never concrete controller type aliases.

5. **Extend the runtime/factory wiring.**
   - Add the new cases to `AgentProviderKind` and the supporting maps (`commandName`, `displayName`, `mcpClientNameHint`, `runtimeKind`, `usesClaudeNativeRuntime` / new flags, `claudeRuntimeVariant` if relevant, `agentDescription`).
   - Extend `AgentProviderBindingID` if the new family needs its own permission/settings grouping; otherwise reuse an existing binding ID and keep secure-store documents grouped accordingly.
   - Add a branch in `AgentRuntimeProviderService.makeProvider(...)` that builds and returns the headless provider, injecting app policy without a redundant forwarding wrapper.
   - For interactive runs, add a sibling of `AgentModeViewModel.makeClaudeCompatibleNativeController(...)` that constructs the adapter; pass it through `ClaudeAgentModeCoordinator`'s factory or add a coordinator analogue if the new family needs distinct steering rules.

6. **Plug into the model catalog.**
   - Forward the new family's branches in `AgentModelCatalog` to `AcmeModelCatalogAdapter` so option ordering, defaults, validation, display names, and discovery payloads come from the package while preserving `AgentModel` raw values for persisted user selections.

7. **Keep persistence in core.**
   - Settings/backend stores live under `Infrastructure/AI/Providers/Acme/` and are sanitized into plugin DTOs at launch time.
   - Secrets pass through `@Sendable` provider closures (see `ClaudeCompatibleLaunchEnvironmentResolver`'s `zaiSecretProvider`/`backendSecretProvider`) rather than being read inside the package.

8. **Add tests.**
   - Package-level tests for pure logic in the new product.
   - Root app tests under `Tests/RepoPromptTests/` for: adapter-to-controller wiring, model catalog snapshots (option order, defaults, raw values), launch-environment resolution, and any new permission/binding rules.

## Subscription account authority in MCP and delegation

Provider and model roles, model parameters, workspace/worktree provenance and delegation
grants do not authorize a subscription account. The dark rollout leaves ordinary legacy
starts unchanged; no MCP operation enumerates or selects a saved subscription profile.
Authorized status and transcript reads remain available for managed records. Input,
control activation and provider execution on those records refuse while verification is
closed; a missing or unreadable binding must not trigger an ambient retry.

Before managed activation, same-provider child starts must carry the caller's verified
admission, not the provider's Settings default. Cross-provider delegated starts must not
select a managed default. App-backed external starts may use a managed default only after
an explicit local opt-in on that already-authorized surface; headless hosts remain
legacy-only. Steering or resuming an existing session must use the target's saved binding
and exact existing grant, not the caller's account or the current default. These are
activation requirements, not capabilities provided by the dark rollout.

## Validation

Standard checks for changes that touch the seam:

```bash
# Root build (includes the path-dependency package)
swift build --product RepoPrompt

# Focused suites used during Work Items 1–9
swift test --filter 'ClaudeSDKNDJSONTranslatorTests|ClaudeCompatibleBackendEnvironmentTests|ClaudeNativeApprovalAndResumeTests|ClaudeCompatibleModelCatalogTests|ClaudeCompatiblePluginBridgeTests'

# Package-only iteration
cd Packages/RepoPromptAgentProviders && swift test
```

Add the relevant focused suite before any catalog/codec change, and snapshot model catalogs across `claudeCode`, `claudeCodeGLM`, `kimiCode`, and `customClaudeCompatible` before touching `AgentModelCatalog` branches.

## References

- `Package.swift` — root manifest and product wiring.
- `Packages/RepoPromptAgentProviders/Package.swift` — provider package manifest.
- `Packages/RepoPromptAgentProviders/Sources/RepoPromptClaudeCompatibleProvider/` — plugin DTOs, codec, translator, prompt delivery, environment builder, catalog, headless arg builder, launch-env resolver.
- `Sources/RepoPrompt/Infrastructure/AI/Providers/ClaudeCode/ClaudeCompatibleProviderRuntimeBridge.swift` — app configuration half of the infrastructure bridge.
- `Sources/RepoPrompt/Features/AgentMode/Providers/ClaudeCompatible/` — Agent-Mode facade, native adapter and catalog adapter.
- `Sources/RepoPromptAgentProviderContracts/NativeAgentRuntimeContracts.swift` — provider-neutral runtime contract.
- `Sources/RepoPromptClaudeProvider/ClaudeCompatibleProviderRuntimeBridgeCore.swift` — package-facing bridge implementation.
- `Sources/RepoPromptShared/Workflows/` — provider-neutral RepoPrompt workflow IDs, catalog metadata, variants, and renderers shared by the app, installs, MCP prompt registration, and direct headless execution.
- `Sources/RepoPrompt/Features/AgentMode/Runtime/Providers/AgentRuntimeProviderService.swift` — app-owned headless factory.
- `Sources/RepoPromptAIContracts/AgentRuntimeProviderKinds.swift` — provider-kind vocabulary.
- `Sources/RepoPrompt/Features/AgentMode/ViewModels/AgentModeViewModel.swift` — `makeClaudeCompatibleNativeController(...)`.
- `Sources/RepoPrompt/Features/AgentMode/Runtime/Claude/ClaudeAgentModeCoordinator.swift` — interactive Claude-compatible coordinator.
- SwiftPM package manifest docs: <https://docs.swift.org/package-manager/PackageDescription/PackageDescription.html>
- Xcode local package override workflow: <https://developer.apple.com/documentation/xcode/editing-a-package-dependency-as-a-local-package>

## Managed subscription rollback gate

This procedure is for a **pre-activation backup restored into a separate app profile**. It does not support opening a newer profile in an older binary. Keep the newer profile and all provider state intact; never share the old and new ones.

1. Before enabling any account adapter, capture the quiesced app profile, its preference domain, and a complete inventory of app-owned and custom workspace/session directories. Record the older build, target profile and effective preference domain, every retained root (including external volumes), and the build’s maximum settings schema in the same capture receipt. Do not assume a settings backup covers externally stored sessions.
2. Restore copies into an isolated app profile. Materialize custom workspace data under the snapshot's app-owned workspace directory, remove custom storage overrides from the copied preferences and workspace index/documents, and rehome catalog file URLs. Do not symlink or hard-link retained storage into the snapshot. Keep a separate list of every retained active storage root, including external storage.
3. Export the isolated preference domain into the snapshot, then run the static refusal precheck against the exact files to be used:

   ```sh
   python3 -B Scripts/audit_subscription_rollback.py \
     --snapshot /isolated/profile \
     --preferences /isolated/profile/old-preferences.plist \
     --retained-root /current/profile \
     --retained-root /current/external-workspaces \
     --max-settings-schema 14
   ```

   Use the schema supported by the exact binary, not necessarily 14. The tool is intentionally conservative: it accepts only rehomed app-owned workspace storage, validates workspace indexes, catalog pointers, and working-journal destinations, and rejects known managed account/session metadata. It does not edit files or alter preferences, copy data, scan live provider stores, or authorize execution. Use a canonical, quiesced snapshot, preferably mounted read-only for the audit. The tool cannot discover omitted retained roots or verify preference-domain provenance from plist contents. The operator must attest these from the capture receipt and use the same inputs in the signed rehearsal. The schema check covers the known CE lineage rules and the supplied ceiling, not all decoder-compatibility conditions.
4. With separate approval, rehearse on signed macOS: launch the exact older binary under the isolated preference domain and verify a legacy session can be opened and continued. Use a post-backup managed fixture in retained storage (including a previously external workspace) and prove it is absent from the older binary's lookup, resume, and deletion paths. Verify retained bytes are unchanged. Record the exact head, signing/profile identities, and redacted results. A static precheck pass does not replace this rehearsal or the per-provider verification gate.

Fixture-only validation: `python3 -B Scripts/test_audit_subscription_rollback.py`.
