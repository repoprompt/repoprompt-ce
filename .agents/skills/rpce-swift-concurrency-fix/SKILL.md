---
name: rpce-swift-concurrency-fix
description: Diagnose and repair a bounded set of Swift concurrency compiler errors or warnings in RepoPrompt CE (actor isolation, Sendable crossings, task captures, continuations, cancellation, global mutable state, Objective-C/C interop). Use for a specific diagnostic, file, target, or coherent diagnostic family. Do not use for project-wide Swift 6 rollout settings, inventory, or sequencing (use `rpce-swift-6-concurrency-migration` instead).
---

# RepoPrompt CE Concurrency Fix

Resolve the requested diagnostics with the smallest semantic change that makes runtime ownership explicit. A compiling annotation is not proof of safety.

## References (load on demand)

- [references/diagnostic-playbook.md](references/diagnostic-playbook.md) — boundary classification and fix-review checklist.
- [references/repository-patterns.md](references/repository-patterns.md) — existing RepoPrompt CE concurrency primitives (`Sources/RepoPromptFoundation/Concurrency/`) and repo-specific invariants.
- [../rpce-swift-6-concurrency-migration/references/official-swift-6-2.md](../rpce-swift-6-concurrency-migration/references/official-swift-6-2.md) — only when Swift 6.2 settings or semantics (`@concurrent`, `NonisolatedNonsendingByDefault`, isolated conformances) are involved.

## Workflow

### 1. Capture the exact diagnostic and target settings
Record the exact compiler error/warning, package/target/file/symbol, and the target's actual `Package.swift` language mode and concurrency settings. Distinguish first-party code from imported/dependency limits.

### 2. Trace the runtime boundary
Follow the value, closure, or mutable state through its real execution path:
- source → destination isolation domains;
- owning actor, task, lock, queue, or immutability invariant;
- `await` suspension/reentrancy points and task cancellation owners;
- callback/continuation completion paths (sync completion, duplicate calls, cancellation, teardown).

State the runtime invariant the compiler cannot see. If it is unknown, investigate rather than adding an escape hatch.

### 3. Pick the smallest semantic fix (in preference order)
1. Express the true actor or global-actor isolation.
2. Keep non-`Sendable` state inside one isolation domain.
3. Transfer immutable or genuinely `Sendable` snapshots (or compiler-proven `sending` regions).
4. Replace unstructured/detached work with structured concurrency or give it an explicit owner.
5. Protect short synchronous mutable state with one established actor/lock/queue authority (never hold locks across `await` or unknown callbacks).
6. Adjust a boundary API when the existing contract is the root cause.

Use `@concurrent` only for intentional off-actor work after checking Swift 6.2 target settings and sendability crossings.

### 4. Verify at the narrowest boundary
Use conductor (`AGENTS.md`):
- App-free modularized target: `make dev-test MODULE=<Target>Tests`
- Root app target: `make dev-swift-build PRODUCT=RepoPrompt` and `make dev-test FILTER=RepoPromptTests.<Suite>`
- MCP target: `make dev-swift-build PRODUCT=repoprompt-mcp` and `make dev-test MODULE=RepoPromptMCPCoreTests`
- Provider package: `make dev-provider-test FILTER=<Suite>`

Check `rpce-test-quality` before adding concurrency tests—use gates, continuations, or controllable clocks rather than arbitrary sleeps. Stop once the requested diagnostic family is resolved; defer unrelated diagnostics to the migration inventory.

## Escape-hatch gate
Never add `@unchecked Sendable`, `nonisolated(unsafe)`, `@preconcurrency`, `MainActor.assumeIsolated`, `Task.detached`, or a new lock merely to silence the compiler. When no checked alternative is practical, document: protected state, synchronization/ownership authority, why concurrent invalid access is prevented, cancellation/reentrancy behavior, why checked options are impractical, focused verification, and the audit/removal condition.

## Anti-refactor rules
- Do not rename, reorganize, or reformat adjacent code, or modernize unrelated async APIs.
- Do not blanket-apply `@MainActor` or convert neighboring types to actors without a traced invariant.
- Do not replace proven GCD/lock/detached patterns without a demonstrated defect.

## Handoff
Report the exact diagnostic, traced boundary, runtime invariant, minimal fix, any escape-hatch justification, focused build/test evidence, and deferred unrelated findings.
