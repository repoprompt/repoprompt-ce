# RepoPrompt CE — Agent Instructions

SwiftPM macOS app (`RepoPrompt`) and MCP CLI (`repoprompt-mcp`).

## Architecture & Module Boundaries

RepoPrompt CE is modularized into app-free SwiftPM targets beneath a thin app/composition shell. Check [`Scripts/modularization/modules.json`](Scripts/modularization/modules.json) (enforced by `make guardrails`) for exact allowed dependencies and test targets.

| Layer | Targets / Paths | Owns |
| --- | --- | --- |
| Thin executables | `Sources/RepoPromptExecutable`, `Sources/RepoPromptMCP` | App `@main` delegates to `RepoPromptApp`. CLI `main.swift` wires the process and dispatches to `RepoPromptMCPCore`. |
| App composition & product flow | `RepoPromptApp` (`Sources/RepoPrompt/{App,Features,Infrastructure}`) | App lifecycle, UI, product flows, platform wiring, composition — **never** a dumping ground for reusable non-UI logic |
| App-free UI | `RepoPromptDesignSystem`, `RepoPromptSettingsUI` | Reusable SwiftUI/AppKit primitives and decoupled Settings panes (zero `RepoPromptApp` dependency) |
| Headless runtime & domain | `RepoPromptDomainRuntime`, `RepoPromptAgentRuntime`, `RepoPromptWorkspaceContext`, `RepoPromptWorkspaceCore` | MCP domain runtime, canonical tool catalog, session/run lifecycle, context/indexing, workspace path policies |
| Core & platform substrate | `RepoPromptFoundation`, `RepoPromptFileSystem`, `RepoPromptVCS`, `RepoPromptPersistence`, `RepoPromptSettingsCore`, `RepoPromptCodeMapCore`, `RepoPromptRegexCore`, `RepoPromptProcess`, `RepoPromptInstrumentation`, `RepoPromptSecureStorage` | Reusable non-UI mechanics; never depend on `RepoPromptApp` |
| MCP & shared wire | `RepoPromptShared` (`MCP/`, `Workflows/`), `RepoPromptMCPCore`, `RepoPromptMCPServer`, `RepoPromptMCPToolOutput` | Shared app/CLI protocol (`MCPControlMessages.swift` stays single-sourced here), CLI implementation, server transport, output DTOs |
| AI providers | `RepoPromptAIContracts`, `RepoPromptAgentProviderContracts`, `RepoPromptProviderQuota`, `RepoPromptClaudeProvider`, `RepoPromptCodexProvider`, `RepoPromptACPProviders`, `RepoPromptHTTPProviders`, `Packages/RepoPromptAgentProviders` | Provider contracts, codecs, launch/polling, quota models |
| C / binary support | `RepoPromptC`, `CSwiftPCRE2`, `TreeSitterScannerSupport`, `Sparkle` | Leaf C/binary support; **no Objective-C bridging headers** anywhere |

Key layout invariants:
- Put reusable non-UI logic in its owning app-free module and its unit tests in `Tests/<Module>Tests` (`app_free_tests: true` in `modules.json`). Put tests in `Tests/RepoPromptTests` only when they exercise `RepoPromptApp`.
- Never add wrong-way edges into `RepoPromptApp`, compatibility facades, or legacy top-level `Sources/RepoPrompt/{Views,ViewModels,Services,Models,Utils,Shared}` buckets.
- Keep test doubles, fixtures, and parser inputs under `Tests/`, never under `Sources/RepoPrompt`.
- Read focused architecture docs before editing sensitive subsystems: [`docs/architecture/modules.md`](docs/architecture/modules.md), [`docs/architecture/source-layout.md`](docs/architecture/source-layout.md), [`docs/architecture/provider-plugins.md`](docs/architecture/provider-plugins.md), and [`docs/architecture/agent-session-oversight-auto-wake.md`](docs/architecture/agent-session-oversight-auto-wake.md).

## Engineering & Bug-Fixing Principles

- **Trace authority first:** Read the owning module, store, and real execution path before proposing or writing a fix. Preserve a single source of truth — never duplicate state or invent a parallel authority in a ViewModel or adapter when a lower runtime owns it.
- **Fix root causes, not symptoms:** Reject blind retries, arbitrary `Task.sleep` synchronization, broad error swallowing, or silent fallbacks that mask broken state. Any fallback must handle a specific, demonstrated failure mode explicitly.
- **Protect user state and lifecycles:** Workspaces, settings, credentials, sessions, and migrations are high-risk boundaries. Unknown or future schema fields must never cause silent data loss. Audit cancellation, teardown, reentrancy across `await`, and off-main synchronization (`@MainActor` for UI publication only).
- **Keep work incremental and bounded:** Prefer deltas and caches over whole-root scans or per-item disk writes.
- **Stay minimal and scoped:** Fix what was asked cleanly without drive-by refactors, speculative abstractions, or unrequested rewrites.
- **Write discriminating tests:** Test at the lowest faithful layer (`Tests/<Module>Tests` before `Tests/RepoPromptTests`) with assertions that fail on the defect and pass on the fix; avoid no-crash, constant-restatement, or timing-sleep tests (see [`docs/testing.md`](docs/testing.md)).

## Build, Test & Validate (Narrowest First)

Use the coordinated developer daemon (`make dev-*`, backed by `./conductor`) for builds, tests, lint, and app runs so concurrent agents serialize `.build` and live-app access instead of colliding. If a job reports `global-wait`, wait on its ticket (`./conductor job wait`) instead of bypassing conductor with parallel raw `swift`/`xcodebuild` commands. Use raw `swift` only when the daemon is unavailable.

**Do not run the full test suite (`make dev-test` with no `MODULE`/`FILTER`) or a full `.app` package (`make dev-build`) for routine changes.** Hosted CI runs the full sharded suite automatically. Validate at the narrowest boundary that proves your change:

| What changed | Fast coordinated command |
| --- | --- |
| Non-Swift, scripts, layout, or docs | `make check-fast` (or `make guardrails`) |
| Module with `app_free_tests: true` | `make dev-test MODULE=<test_target>` from `modules.json` (add `FILTER=<Suite>` for one suite) |
| App code (`Sources/RepoPrompt/`) | `make dev-test FILTER=<Suite>` (or `Suite/testMethod`) |
| Nested provider package (`Packages/RepoPromptAgentProviders/`) | `make dev-provider-test FILTER=<Suite>` |
| Compile check without a targeted suite | `make dev-swift-build PRODUCT=RepoPrompt` or `PRODUCT=repoprompt-mcp` |
| Any Swift files (before handoff) | `make dev-lint` (run `make dev-format` only when intending to rewrite formatting) |
| Codex app-server schema assumptions | `make dev-codex-schema-check` |
| Packaging, live MCP, or UI verification | `make dev-build`, `make dev-run`, or `make dev-smoke` |

Validation notes:
- `FILTER` matches Swift suite/method names, **never** filenames. Always check that executed test count is `> 0` (zero matches exits `0`).
- Broaden to full `make dev-test` or `.agents/skills/rpce-contribution-check/scripts/preflight.sh pr-ready` only when changing shared test infrastructure, `Package.swift`, or cross-cutting boundaries — or when explicitly asked.
- Conductor output is concise by default; inspect the printed log path or pass `--full-log` on failure. Use `./conductor build --async --request-key <key>` and `./conductor job wait --request-key <key>` for detached jobs.
- **Debug app & CLI:** Use `make dev-run` / `./conductor app relaunch` / `make dev-smoke-launch` freely when your task requires live app testing or the user asks to run the debug app. Prefer non-disruptive `make dev-smoke` if an up-to-date debug app is already running, and avoid needlessly disrupting a running app during headless or unit-only work. Always use the CE debug CLI `rpce-cli-debug` (never non-CE `rp-cli`); check `make debug-cli-status` before using `make install-debug-cli` (which builds the app). For ad-hoc debug signing without an Apple Development identity, set `ALLOW_ADHOC_SIGNING=1` (ephemeral in-memory secure storage).

## Git, Preflight & Safety Gates

Run the fast repository preflight before committing and pushing (whitespace, redacted `gitleaks` scan, `make guardrails` — no Swift builds):

```bash
.agents/skills/rpce-contribution-check/scripts/preflight.sh commit   # stage intended files first; rerun if staging changes
.agents/skills/rpce-contribution-check/scripts/preflight.sh push     # requires clean worktree; scans outgoing commits
```

- Local `docs/investigations/*.md` reports are unignored so RepoPrompt can read them; do not stage or commit them unless explicitly requested.
- **Get explicit user confirmation immediately before each** force-push, history rewrite, branch or fork deletion, credential rotation, public release or tag change, or other destructive GitHub action. For production apps at any path, confirm before stopping or replacing the app and again before launching or relaunching it.

## Deeper References (Read Only When Relevant)

- Module graph & placement rules: [`docs/architecture/modules.md`](docs/architecture/modules.md), [`docs/architecture/source-layout.md`](docs/architecture/source-layout.md)
- Testing fixtures, sandboxing & diagnostics: [`docs/testing.md`](docs/testing.md)
- Disposable Xcode workspace (`make xcode`, `make xcode-validate`): [`docs/architecture/xcode-workspace.md`](docs/architecture/xcode-workspace.md)
- Release candidates & production releases: [`docs/releasing.md`](docs/releasing.md)
- Environment & style tool setup: `make doctor`, `make dev-install-format-tools`, `make clean`
