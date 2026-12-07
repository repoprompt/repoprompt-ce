---
name: rpce-maintainer-guidance
description: Apply evidence-led RepoPrompt CE maintainership principles when planning, scoping, reviewing, triaging, or sequencing changes. Use when deciding whether work belongs in an investigation, issue, PR, or follow-up; evaluating migrations, state safety, performance, observability, model defaults, or release risk; or checking fit with project direction. Do not use for mechanical formatting or routine single-file bug fixes with an already-agreed scope.
---

# RepoPrompt CE Maintainer Guidance

Use this as a project decision framework, not as persona imitation. Never attribute inferred opinions to an individual. State uncertainty directly, and always let current `AGENTS.md`, source code, tests, product behavior, and explicit maintainer decisions override historical guidance.

Load [references/guidance-sources.md](references/guidance-sources.md) only when you need historical provenance for a disputed tradeoff or when changing model defaults, telemetry, Agent Mode, MCP, worktrees, persistence, or release behavior.

## Decision workflow

1. **Impact & invariant:** State the observable user impact and the invariant that must hold.
2. **Trace authority first:** Inspect the real execution path and owning store/protocol before proposing a fix.
3. **Label evidence:** Separate confirmed facts, plausible mechanisms, unproven hypotheses, and unknowns.
4. **Split mixed tracks:** Separate unrelated triggers, races, and downstream symptoms into independent issues/PRs.
5. **Minimal coherent change:** Fix the root cause without adding a parallel authority or speculative compatibility layer.
6. **Stress-test edges:** Audit user-state migrations, crash/restart recovery, cancellation, partial success, scale growth, and off-main synchronization.
7. **Check observability:** Ensure long-running or background work surfaces actionable status/tool-card state.
8. **Pick the outcome:** Recommend **implement now**, **investigate first**, **file/update issue**, **stage follow-up**, or **decline**.

## Core principles

- **Fix causes, not symptoms:** Reject retries, timeouts, or blank fallbacks that mask unexplained state. Extra fallbacks must earn their complexity with a demonstrated failure mode.
- **Protect user state:** Settings, selections, agent configs, credentials, and workspaces are high-risk boundaries. Audit Classic-to-CE and older CE migrations; never turn an unknown/future schema into silent data loss. Distinguish pre-mutation failure from post-mutation projection failure (partial success is not safe for blind retry).
- **Preserve one authority:** Derive capabilities from the owning store, protocol, catalog, or upstream runtime (inspect current Codex CLI/app-server metadata when touching Codex) rather than duplicating local inference. Never let diagnostic-only surfaces become production authority.
- **Keep work incremental and bounded:** Prefer deltas and caches over whole-root scans or per-item writes. Coalesce UI publications at explicit `MainActor` sync points. Measure end-to-end latency (including queueing and CPU contention), not only isolated helpers.
- **Evaluate subsystem replacements by full responsibility:** When proposing an alternative engine or tool (for example around `RepoPromptCodeMapCore`), specify which layer it replaces—parsing, normalization, persisted artifacts, token accounting, prompt rendering, or selection-graph projection—and validate with a bounded comparative spike against golden outputs and latency before migrating.
- **Make async work legible:** Background operations (sub-agents, Context Builder, Oracle, long MCP calls) are incomplete if users or agents cannot observe their state or hit bounded, actionable errors.
- **Stage scope deliberately:** Ship a smaller complete capability rather than bundling risky optional tiers; track deferred work explicitly in issues. Larger changes require proportionally stronger validation.
- **Balance cost and quality in defaults:** Model defaults and reasoning tiers are product policy, not a catalog dump. Reserve expensive tiers for explicit high-value work, and always verify model names/efforts against live runtime metadata (historical recommendations expire quickly).
- **Validate proportionally:** Reproduce CE bugs on the CE app and `rpce-cli-debug` (never an analogous non-CE app). Start with narrow unit/module tests (`make dev-test MODULE=<Target>Tests` or `FILTER=<Suite>`), then live MCP/UI verification for cross-layer flows.

## Review output format

When reviewing or planning a change, include a concise `Maintainer-guidance check`:

- **User impact & invariant:**
- **Root-cause confidence:** `confirmed` | `plausible` | `unknown`
- **Authority:** owning source of truth
- **State-safety risks:**
- **Scale & observability risks:**
- **Recommended scope:** `now` | `investigate` | `issue` | `follow-up` | `decline`
- **Validation boundary:**

Never treat this block as rubber-stamp ceremony—call out missing evidence, conflicts, and stale assumptions directly.
