# Concurrency migration validation

Use the coordinated developer daemon (`AGENTS.md`). If a job reports `global-wait`, wait on its conductor ticket instead of bypassing conductor with direct `swift` or `xcodebuild` commands.

## Narrowest loop per batch

| Changed target | Fast coordinated validation |
| --- | --- |
| App-free modularized target (`app_free_tests: true` in `Scripts/modularization/modules.json`) | `make dev-test MODULE=<Target>Tests` (builds only that target's dependency slice) |
| Root app (`Sources/RepoPrompt/**`) | `make dev-swift-build PRODUCT=RepoPrompt` and `make dev-test FILTER=RepoPromptTests.<Suite>` |
| MCP CLI (`Sources/RepoPromptMCP*`, `Sources/RepoPromptShared`) | `make dev-swift-build PRODUCT=repoprompt-mcp` and `make dev-test MODULE=RepoPromptMCPCoreTests` (or `FILTER=<Suite>`) |
| Provider package (`Packages/RepoPromptAgentProviders/**`) | `make dev-provider-test FILTER=<Suite>` |

## Phase boundary & language-mode exit gate

Before closing a phase or switching a target from `.v5` to `.v6`:

1. Confirm target-level `.swiftLanguageMode(.v6)` flags apply cleanly in SwiftPM and `make xcode-validate` if `Package.swift` changed.
2. Run the affected boundary checks (avoid running unrelated full suites on a cold build — hosted CI runs the full sharded suite):

```bash
make dev-lint
make guardrails
# plus the affected target's tests and owning product build:
# make dev-test MODULE=<Target>Tests     (app-free targets)
# make dev-test FILTER=<AffectedSuites>  (root app suites)
# make dev-provider-test                 (only if Packages/RepoPromptAgentProviders changed)
# make dev-swift-build PRODUCT=<RepoPrompt|repoprompt-mcp>
```

3. Run `make dev-build` for packaging or assembled-app changes. For MCP, CLI or Agent Mode changes, use `make dev-smoke` with a current running CE debug app or `make dev-smoke-launch` when a fresh debug build is needed.
4. Review public API/`Sendable` changes and verify every new escape hatch has a documented invariant and removal condition.
5. Run `.agents/skills/rpce-contribution-check/scripts/preflight.sh commit` before committing and `push` before pushing.
