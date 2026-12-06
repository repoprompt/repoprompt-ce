---
name: rpce-swift-6-concurrency-migration
description: Plan, inventory, stage, execute, or review RepoPrompt CE's project-wide migration to Swift 6 language mode and Swift 6.2 concurrency semantics. Use when auditing packages, target settings, unsafe escape hatches, migration phases, blockers, or rollout sequencing across the root and provider packages. Do not use for a bounded compiler-diagnostic fix unless it changes migration policy or sequencing (use `rpce-swift-concurrency-fix` instead).
---

# RepoPrompt CE Swift 6 Concurrency Migration

Treat repository source, current compiler output, `AGENTS.md`, and official Swift documentation as authority. Never assume a Swift 6.x compiler means a target is in Swift 6 language mode—verify each target's manifest settings directly.

## References (load on demand)

- Start with [references/repository-concurrency-profile.md](references/repository-concurrency-profile.md) for current target settings, primitives, and risk seams.
- Load [references/official-swift-6-2.md](references/official-swift-6-2.md) before changing language modes or upcoming concurrency features.
- Load [references/migration-inventory.md](references/migration-inventory.md) when creating or updating a phase inventory.
- Load [references/validation-matrix.md](references/validation-matrix.md) before running builds or closing a phase.

## Workflow

### 1. Verify current state
1. Confirm active Xcode/Swift versions (`make doctor` or `swift --version`).
2. Inspect `Package.swift` and `Packages/RepoPromptAgentProviders/Package.swift` for each affected target's language mode, strict checking, default isolation, and upcoming features.
3. Capture a clean conductor-coordinated baseline before changing settings; record pre-existing warnings separately from migration diagnostics.

### 2. Inventory before editing
Record findings using [references/migration-inventory.md](references/migration-inventory.md) (keep live inventories in a plan or unignored local `docs/investigations/` note; do not commit investigation artifacts unless requested). Audit:
- global/static mutable state;
- `@unchecked Sendable`, `nonisolated(unsafe)`, `@preconcurrency`, and `MainActor.assumeIsolated` (verify each invariant before judging it);
- unstructured/detached tasks and their lifecycle owners;
- continuations, streams, and cancellation handlers;
- locks, queues, and actor reentrancy across `await`;
- C/Objective-C and delegate/callback crossings.

### 3. Sequence phases by dependency graph
Prefer leaf/headless targets first, then MCP/provider boundaries, then app infrastructure and runtime features, then main-actor UI/composition, and finally deliberate Swift 6.2 semantic opt-ins (`NonisolatedNonsendingByDefault`, `InferIsolatedConformances`, target-scoped `defaultIsolation`).

**Rule:** Never apply default `MainActor` isolation package-wide. Headless core, MCP, shared protocol, and provider targets have distinct isolation needs.

### 4. Execute one coherent batch
1. Pick one target boundary and one settings change or diagnostic family; state the invariant and explicit non-goals.
2. Use `rpce-swift-concurrency-fix` for bounded diagnostic repairs.
3. Validate with the narrowest conductor command (`make dev-test MODULE=<Target>Tests`, `make dev-test FILTER=<Suite>`, `make dev-provider-test`, or `make dev-swift-build PRODUCT=...`).
4. Stop once the batch is green—do not bundle unrelated refactors.

### 5. Close a phase
Require:
- coordinated builds for every affected product and passing focused behavioral tests (see `rpce-test-quality` before adding concurrency tests);
- written invariants and audit/removal conditions for any new escape hatch;
- reviewed public API and `Sendable` boundary changes;
- updated inventory, blockers, and non-goals.

## Non-negotiables
- Fix ownership and isolation causes; never silence diagnostics with blind annotations.
- Every `await` inside an actor is a reentrancy boundary; continuations must resume exactly once across success, failure, and cancellation.
- Keep proven locks/queues unless there is a demonstrated defect.
- Never launch, relaunch, or stop the visible app without immediate explicit user approval.

## Handoff
Report active compiler/package settings, baseline command/ticket, diagnostic delta, completed vs. remaining phases, escape-hatch changes, validation evidence, blockers, and non-goals.
