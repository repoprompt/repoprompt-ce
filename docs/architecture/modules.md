# Module ownership and allowed edges

`Scripts/modularization/modules.json` is the checked first-party SwiftPM target catalog. Each row names a source root, its permitted **direct first-party** dependencies, and (where applicable) an owning test target. External package-product dependencies remain governed by `Package.swift` and SwiftPM. `make guardrails` compares the catalog with `swift package dump-package`, checks first-party imports against declared edges, and rejects new Swift files placed under a moved family's former app root. CI also builds with SwiftPM's explicit-target-dependency import check set to `error`.

The app target (`RepoPromptApp`) is the composition and product-flow owner, not the destination for new reusable infrastructure. App-free targets must not acquire an edge into `RepoPromptApp`; their owning tests use the module-scoped `make dev-test MODULE=<Target>Tests` path. An exact `FILTER=<SuiteName>` is resolved to that owning target when possible; regex or ambiguous filters retain the aggregate route (ambiguous duplicate suites require an explicit `MODULE`).

| Target family | Ownership | Direction |
| --- | --- | --- |
| `RepoPrompt`, `RepoPromptMCP` | Thin executable entries | App or MCP core respectively |
| `RepoPromptApp` | Product flow, UI, composition | May depend on lower app-free targets |
| `RepoPromptMCPCore`, `RepoPromptDomainRuntime` | Headless CLI and domain runtime | Never depend on app |
| `RepoPromptAgentRuntime` | Session incarnations, input routing, attempt identity, liveness, terminal settlement, core chat/transcript/session models, tab-session value types, session disk writer and sidecar migration, transcript/handover builders, session-link transactions, interaction policy, workflow references and sanitizers, decision/routing engine, self-compact coordinators, delegation continuity stores, codex hook trust/steering primitives, and reprompt core | AIContracts, DomainRuntime, Instrumentation, Persistence, SettingsCore, Shared and VCS |
| `RepoPromptMCPServer` | Unix/bootstrap transport, captured invocation dispatch, execution supervision and publication gates | DomainRuntime, Shared and Instrumentation; no app/UI/settings owner |
| `RepoPromptMCPToolOutput` | App-free MCP tool result DTOs, session-link rendering, model parameter parsing, auto-slice selection, Oracle export markdown, and wire output formatters | ACPProviders, AgentRuntime, AIContracts, DomainRuntime, FileSystem, Foundation, SettingsCore, Shared, WorkspaceContext and MCP; never depends on app |
| `RepoPromptCodeMapCore`, `RepoPromptRegexCore`, `RepoPromptWorkspaceCore`, `RepoPromptShared` | Narrow reusable cores (`RepoPromptCodeMapCore` published as `RepoPromptCodeMap`, `RepoPromptRegexCore` published as `RepoPromptRegex`) | Never depend on app |
| `RepoPromptFoundation`, `RepoPromptInstrumentation` | Reusable substrate and diagnostic sink contracts | Never depend on app |
| `RepoPromptAIContracts` | Foundation-only model/effort values, record mapping and string interpretation | No first-party dependencies; lookup injected by app |
| `RepoPromptProcess` | Headless process and CLI mechanics (no `Bundle.main` or `UserDefaults.standard`) | Foundation and Shared only |
| `RepoPromptSecureStorage` | App-only secure storage | Never linked into MCP CLI |
| `RepoPromptFileSystem` | File reads, FSEvents, ignore matching/compiler, catalog values, injected disk writer | No VCS or app dependency; repository authority and app defaults are supplied by adapters |
| `RepoPromptVCS` | Repository/worktree query values and resolution, GitDiff core, process/clone substrate | FileSystem and lower substrate; intact GitService and app authority orchestration remain app-owned |
| `RepoPromptPersistence` | CodeMap artifacts/catalog/manifests/leases and durable artifact storage | FileSystem, VCS values, CodeMapCore, Shared; no workspace capability or app source-provenance dependency |
| `RepoPromptSettingsCore` | Persisted settings values/document/file store, settings store and global-ignore facet | App-only deployment, with typed events; app policy and notifications remain composition-owned |
| `RepoPromptC`, `CSwiftPCRE2`, `TreeSitterScannerSupport`, `Sparkle` | C/binary support | Leaf support targets |
| `RepoPromptRemoteProtocol` | Standalone Remote wire values, replay, coalescing, and notification crypto; from the pinned RepoPrompt Remote package | App-free leaf; App, Shared, and their tests declare direct imports |
| `RepoPromptIrohSpikeMac` | Isolated Iroh transport diagnostic executable | External transport package only |
| `<Module>Tests` | Tests of their corresponding module | Production target plus explicitly cataloged test support |

Each extraction adds its production and test rows to the catalog, records its former app path(s) under `moved_families`, and lowers the matching ratchet baseline. This PR adds `RepoPromptFoundation`, `RepoPromptInstrumentation`, `RepoPromptProcess`, and `RepoPromptSecureStorage`, and extends `RepoPromptRegexCore`; the app remains the implementation owner of instrumentation diagnostics. The placement rule checks newly added paths against the PR merge base, so already-existing app adapters are not mistaken for new module code.

Agent session stabilization is tracked in [#1877](https://github.com/repoprompt/repoprompt-ce/issues/1877).
The terminal settlement implementation imported by `RepoPromptApp` runs independently with
`make dev-test MODULE=RepoPromptAgentRuntimeTests`.

| Responsibility | Owning path |
| --- | --- |
| Session incarnations, input route selection, run-attempt identity, liveness, terminal commit and teardown | `RepoPromptAgentRuntime` |
| Canonical desktop input publication and queue ownership, waiting replies, and ACP steering | The originating session host and its input-effect drain |
| File and worktree discovery | The originating host's retained workspace root lease |
| Worktree relocation admission and terminal application | The originating host's worktree runtime |
| Handover delivery acknowledgment and its durable clear | The exact link executor and the existing session persistence owner |
| Provider-switch Summary, commit, rollback and save admission | The originating host's handoff runtime |

The rest of the command boundary includes desktop input preparation, provider-switch preview and orchestration,
the host registry and mutable session access. Their extraction is part of #1877's production
cutover criteria.

`RepoPromptAIContracts` owns neutral model selection/parameter values and the shared Codex model interpretation kernel, with app-free compatibility tests. SettingsCore depends on those values; configured Cursor identity, selection normalization and persistence policy remain in SettingsCore. `ModelCatalogAppAdapters` remains app-owned for lazy persisted lookup and remote conversion; no catalog lifecycle or provider authority moves with this kernel. The target retains the root Swift 5 language mode, matching the former app owner.

`RepoPromptDomainRuntime/ProviderContent` owns app-free prompt assembly, attachment values and managed storage, attachment previews, ACP/custom-OpenAI content encoding, and provider result/cleanup values, and `RepoPromptDomainRuntime/Attachments` owns attachment kind, route capability, planning, and presentation (see [`oracle-attachments.md`](oracle-attachments.md)). The app retains model policy, SDK-specific encoders, provider networking, controllers, UI, and composition. Existing app aliases preserve source compatibility; no new target dependency is needed. The Oracle attachment feature's app-line cost is offset by this extraction, so the combined change fits the existing ceiling without changing the ratchet baseline or headroom.

Lower each of the `tests_testable_import_app_files` and `app_target_swift_lines` baselines in [`ratchets.json`](../migrations/build-modularization/ratchets.json) after the Phase 4 milestone that reduces it. The build-free check gates `app_files_over_5000_lines`, `app_files_over_2000_lines`, `app_static_shared_declarations`, and `tests_testable_import_app_files`. The App line advisory uses the baseline plus the 2,000-line `APP_LINE_HEADROOM` in the script. The JSON headroom field is metadata. `update` requires `--allow-regression` to raise the App line baseline. `tests_app_target_swift_files` and `tests_app_target_swift_lines` report the footprint of `Tests/RepoPromptTests`. Hosted CI enforces the compiler index and type-check budgets.

Platform adapters preserve the existing app initialization and authorization owners. FileSystem does not discover repository authority, persistence does not grant workspace authority, and settings change events do not replace app notification/model policy. Presets and GitService decomposition are outside this extraction.
