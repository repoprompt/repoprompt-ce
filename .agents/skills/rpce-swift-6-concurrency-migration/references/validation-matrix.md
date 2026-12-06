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
2. Run:

```bash
make dev-format   # only if formatting changes are intended
make dev-lint
make dev-test
make dev-provider-test
make guardrails
```

3. Add `make dev-build` when packaging or assembled-app behavior changed; add non-disruptive `make dev-smoke` for MCP/Agent Mode/CLI changes when a CE debug app is already running. Launching, relaunching, or stopping the visible app requires immediate explicit user approval.
4. Review public API/`Sendable` changes and verify every new escape hatch has a documented invariant and removal condition.
5. Run `.agents/skills/rpce-contribution-check/scripts/preflight.sh commit` before committing and `push` before pushing.
