# Guidance provenance and interpretation notes

Curated summary of durable maintainership principles established during project design discussions. Historical notes never override current `AGENTS.md`, source code, tests, product behavior, or a newer maintainer decision.

## Durable principles

| Principle | Provenance | Operational meaning |
| --- | --- | --- |
| Fix causes, not symptoms | `#contributors` (2026-07) | Investigate stalls and state-machine bugs before adding retries or workarounds. |
| Never ship silent state loss | Classic-to-CE settings & crash recovery reviews (2026-07) | Protect decode, migration, crash, and fallback paths with explicit preservation and user-visible handling. |
| Keep async agent work visible | Sub-agent tool-card review (2026-07) | Background modes without observable status/cards are operationally incomplete. |
| Stage optional scope | Multi-tier agent rollout review (2026-07) | Ship a complete baseline path first; track higher tiers as follow-ups. |
| Inspect upstream protocol source | Codex app-server integration review (2026-07) | Verify wire contracts against upstream source/metadata instead of guessing. |
| Balance cost and quality in defaults | Model-routing review (2026-07) | New or expensive reasoning tiers do not automatically become defaults; make the smallest justified change. |
| Measure end-to-end latency | `#contributors` performance review (2026-07) | Measure production queueing, contention, and tool latency—not isolated helpers alone. |
| Prefer incremental deltas & coalescing | `#contributors` UI/index review (2026-07) | Use deltas, caches, explicit sync points, and coalesced UI publications. |
| Scope subsystem swaps by responsibility | CodeMap / structural-core review (2026-07) | Extract clean seams (such as `RepoPromptCodeMapCore`) independently from swapping engines; spike before replacing. |
| Split mixed issues & label hypotheses | Agent triage review (2026-07) | Separate deterministic triggers, races, and static leads; never treat leads as confirmed bugs. |
| Match validation depth to change size | `#contributors` review (2026-06) | Strong design does not reduce validation requirements for large changes. |
| Treat dev tooling as product infrastructure | Conductor & packaging review (2026-07) | Keep coordinated, agent-usable workflows fast, safe, and maintainable. |
| Expose task-appropriate tool profiles | Tool-surface review (2026-06) | Prefer narrower, safer tool surfaces where raw tools are unnecessary. |

## Interpretation guardrails

- **Time-sensitive facts expire:** Model names, reasoning tiers, token economics, CLI versions, and release sequencing must always be verified against current code and runtime metadata—never copied from historical notes.
- **Preserve uncertainty:** Keep qualifiers ("optional", "worth investigating") intact; never turn a hypothesis into a mandated implementation without reproduction.
- **Privacy:** Never quote private conversation excerpts in public issues or PRs; cite only independently verified technical facts.
- **Conflict resolution:** Prefer current code/tests and the most recent explicit maintainer decision.
