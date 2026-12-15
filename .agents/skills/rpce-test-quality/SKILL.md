---
name: rpce-test-quality
description: Select, design, review, consolidate, or remove RepoPrompt CE tests, diagnostic harnesses, and smoke checks by regression value and maintenance cost. Use when the task centers on test, diagnostic, or smoke coverage—including whether a regression test is worth committing. Do not use for ordinary feature/bug-fix work merely because it needs a test, or for routine test execution.
---

# RepoPrompt CE Test Quality

Protect meaningful contracts at the lowest faithful layer—optimize for regression signal per maintenance cost, not line coverage or test count. Follow `AGENTS.md` and `docs/testing.md`.

## Decision gate (before writing)

1. **Contract & defect:** Name the current contract and concrete failure mode (data loss, user-visible break, race, protocol/security regression, malformed input, or costly operational failure).
2. **Existing coverage:** Search existing direct and outcome-level tests so you consolidate instead of duplicating.
3. **Discriminating oracle:** Define an observable assertion that fails on the broken behavior and passes on the fix. If you cannot name one, do not add a test.
4. **Lowest faithful layer:** Pick the narrowest layer below that reproduces the risk, then add, consolidate, redesign, classify as diagnostics, or omit.

## Layer selection

| Layer | Best for | Fast coordinated command |
| --- | --- | --- |
| **App-free modularized target** (`Tests/RepoPrompt*Tests`, `app_free_tests: true` in `Scripts/modularization/modules.json`) | Deterministic core logic, parsers, CodeMap, DesignSystem, settings, VCS, domain runtime, MCP core, and provider adapters | `make dev-test MODULE=<Target>Tests` |
| **Provider package** (`Packages/RepoPromptAgentProviders/Tests`) | Provider protocol, codec, translation, launch args, model mapping | `make dev-provider-test FILTER=<Suite>` |
| **Root app tests** (`Tests/RepoPromptTests`) | App-coupled view models, actors, persistence, fixtures, subprocess adapters, in-process MCP, deterministic concurrency | `make dev-test FILTER=RepoPromptTests.<Suite>/testMethod` |
| **App-backed Sentry privacy** (`Tests/RepoPromptSentryTests`) | Sentry-enabled integration privacy | `REPOPROMPT_ENABLE_SENTRY=1 ./conductor test --module RepoPromptSentryTests --full-log` |
| **Runtime diagnostics** (`Sources/RepoPrompt/Features/Diagnostics`) | Assembled-app-only rendering, routing churn, or performance probes lacking a hard pass/fail threshold (require bounded scenario, redacted machine-readable output, entry point, and cleanup) | Explicit diagnostic entry point |
| **Live / packaged smoke** | Real app/MCP wiring, bundle layout, embedded helpers, signing, provenance | `make dev-smoke` (or `make dev-smoke-launch` if a fresh debug build is needed) |
| **Structural guardrail** | Narrow invariants unenforceable by compiler/lint/tests | `make guardrails` |

Never rely on live smoke as the sole protection for deterministic logic.

## Authoring & quality bar

- **Commit only** tests that assert exact observable outcomes (including negative boundaries), cover one coherent contract (use labeled tables only for equivalent cases), control time/randomness/env/resources, and clean up temporary state.
- **Avoid / redesign:** invocation-only, no-crash, non-nil-only, source-shape, constant-restatement, arbitrary-sleep (`Task.sleep` for synchronization), coverage-chasing, and omnibus tests—unless that exact property is the contract and no stronger oracle exists. Use gates, continuations, or controllable clocks for concurrency.
- **Broadening validation:** Run the focused module/suite first (`make dev-test MODULE=<Target>Tests` or `FILTER=<Suite>`). Only broaden to full `make dev-test` when touching shared infrastructure, package boundaries, generated surfaces, or the test harness — hosted CI runs the full sharded suite.
- **Performance work:** Define workload, acceptance threshold, comparable environment, and sample validity before measuring; keep diagnostics separate from benchmarks and never invent a repo-wide test-count scoreboard.

## Handoff

Report: protected contract, defect, layer, and oracle; exact added/renamed/consolidated/removed test IDs; focused and broader validation commands/results; and any coverage omitted, moved to diagnostics, or replaced by a guardrail (with rationale).
