# RepoPrompt CE contribution validation matrix

Use this after mandatory `commit`/`push` safety preflight to pick the narrowest sufficient focused, `pr-ready`, release, or live-smoke evidence.

## Safety gates vs. fast iteration

| Lane | Command | Scope |
| --- | --- | --- |
| Commit safety (mandatory) | `.agents/skills/rpce-contribution-check/scripts/preflight.sh commit` | Whitespace, redacted staged-index secret scan, `make guardrails`. Rerun after any staging change. |
| Push safety (mandatory) | `.agents/skills/rpce-contribution-check/scripts/preflight.sh push` | Commit safety + clean worktree + outgoing-range secret scan. No builds/lint/tests. |
| PR-ready (optional / heavy) | `.agents/skills/rpce-contribution-check/scripts/preflight.sh pr-ready` | Push safety + outgoing-range path-selected heavyweight lanes (includes full `make dev-test` when root paths match). Use only for changes to shared test infrastructure, `Package.swift` or other cross-cutting code, or when explicitly requested. Routine PRs rely on focused tests and hosted CI. |
| Fast non-Swift iteration | `make check-fast` | Whitespace, guardrails, and CI harness selftests without Swift builds. Not a replacement for preflight or Swift lint/tests. |

If a conductor-coordinated Swift/Xcode job reports `global-wait`, wait on its ticket instead of bypassing conductor.

## Boundary validation matrix

| Changed boundary | Focused iteration | Included in `pr-ready` / extra requirement |
| --- | --- | --- |
| Conductor / preflight / `Makefile` conductor wiring (`Scripts/conductor.py`, `Scripts/test_conductor_*.py`, `preflight.sh`, `preflight_timing.py`, `Scripts/test_fast_check.py`) | `make conductor-selftest` | Included in `pr-ready`. |
| Hosted CI workflows & runner (`ci.yml`, `ci-integration-products.yml`, `ci-recovery.yml`, `Scripts/ci_*.py`, `Scripts/modularization_ci_*.py`) | `make ci-app-test-runner-selftest` (includes `ci-workflow-selftest`) | Included in `pr-ready`; hosted CI follow-up still required for runner/queue/Sentry behavior (`docs/architecture/ci-admission.md`). |
| Any Swift files | `make dev-lint` (run `make dev-format` first only when formatting edits are intended) | Included in `pr-ready`. |
| App-free modularized targets (`app_free_tests: true` in `Scripts/modularization/modules.json`, including `RepoPromptDesignSystem`, `RepoPromptWorkspaceCore`, `RepoPromptCodeMapCore`, `RepoPromptDomainRuntime`, `RepoPromptAgentRuntime`, and provider adapters) | `make dev-test MODULE=<Target>Tests` (builds only that target's slice) | Usually sufficient locally; hosted CI runs the full sharded suite. |
| App-backed Sentry privacy | `REPOPROMPT_ENABLE_SENTRY=1 ./conductor test --module RepoPromptSentryTests --full-log` | Uses the Sentry-enabled App target and the dedicated Sentry CI job. |
| Root app source, root tests, or `Tests/RepoPromptTestSupport/` | `make dev-test FILTER=<Suite>` (verify executed count > 0) | Broaden to full `make dev-test` only when changing shared infrastructure or test harness; hosted CI runs the full sharded suite. |
| `Sources/RepoPrompt/**` (compile check when no suite covers it) | `make dev-swift-build PRODUCT=RepoPrompt` | Skip if a root `dev-test` run already compiled `RepoPromptApp`. |
| `Sources/RepoPromptMCP/**`, `RepoPromptMCPCore/**`, `RepoPromptShared/**` | `make dev-test MODULE=RepoPromptMCPCoreTests` and `make dev-swift-build PRODUCT=repoprompt-mcp` | Included in `pr-ready`. |
| Nested provider package (`Packages/RepoPromptAgentProviders/**`) | `make dev-provider-test FILTER=<Suite>` | Broaden to `make dev-provider-test` for broad package changes. |
| Generated Xcode workspace (`Package.swift`, `Package.resolved`, `Makefile`, `Scripts/generate_xcode_workspace.py`, `Scripts/xcode_developer_workflow.sh`, `.github/workflows/xcode-workspace.yml`) | `make xcode-validate` | Included in `pr-ready`; docs-only `docs/architecture/xcode-workspace.md` edits stay guardrails-only locally. |
| Packaging, MCP CLI/server, Agent Mode, or running-app paths | Prefer non-disruptive `make dev-smoke` if an up-to-date CE debug app + `rpce-cli-debug` are already running | Use `make dev-run` or `make dev-smoke-launch` when live verification requires rebuilding/launching the debug app. |
| Release scripts / signing / packaging workflows | `make dev-release-preflight` (and `make dev-release-artifact` when artifact proof is needed) | Explicit only; never part of default `push` or `pr-ready`. |

## Secret hygiene

- Treat encoded, obfuscated, or split credentials as secrets; never print decoded values.
- Rely on `gitleaks --redact` via `preflight.sh` for staged blobs and outgoing commits.
- Never commit local config, prompt exports, daemon logs, raw provider traces, or diagnostic artifacts unless explicitly allowed.
