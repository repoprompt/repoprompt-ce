# Concurrency migration inventory

Keep live inventories in a task plan or unignored local `docs/investigations/` file (never commit investigation artifacts unless explicitly requested). Keep raw build logs in conductor storage; summarize only durable evidence.

## Entry fields

| Field | What to record |
| --- | --- |
| Target & symbol | Package, target, file, declaration |
| Settings | Language mode, strict checking, default isolation, upcoming features |
| Category & boundary | Isolation, `Sendable`, global state, task/continuation, lock/interop; source → destination domain |
| Runtime risk & confidence | Concrete failure mode (race, stale state, deadlock, leak, ordering, compile-only) + `confirmed` / `plausible` / `unknown` |
| Fix class & escape hatch | Static isolation, value snapshot, ownership, synchronization, API change; any escape hatch's invariant + removal condition |
| Status & evidence | `baseline` / `active` / `fixed` / `deferred` / `blocked`; conductor ticket/log and focused test suite |

## Phase entry / exit checklist

- **Entry:** scope (one target + diagnostic family), settings before, runtime invariant, non-goals, baseline conductor ticket/log, exit gate.
- **Exit:** settings after, diagnostics fixed/deferred/exposed, API/sendability changes, escape-hatch delta with invariants, validation evidence, blockers, next phase.
