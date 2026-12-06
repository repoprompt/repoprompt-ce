# Swift concurrency diagnostic playbook

Always inspect exact compiler output and the owning target's `Package.swift` settings—similar messages have different causes across `.v5`, `.v6`, and upcoming features.

| Diagnostic family | First question | Preferred fix | Avoid |
| --- | --- | --- | --- |
| Main-actor member from nonisolated context | Is the caller actually UI-owned? Sync or async? | Isolate the caller/API, or make the boundary `async` when an actor hop is real. | Blanket `@MainActor`, scattered `assumeIsolated` |
| Non-`Sendable` value crosses isolation | Can it stay in one domain or become an immutable snapshot? | Keep in one domain, transfer a `Sendable` snapshot, or prove a `sending` transfer. | `@unchecked Sendable` without a lock/ownership invariant |
| Global/static mutable state | Who mutates and who reads it? | Express the owning global actor or encapsulate synchronization. | `nonisolated(unsafe)` by default |
| Actor-isolated protocol conformance | Do generic/nonisolated callers need it? | Use an explicit isolated conformance when restricted; otherwise redesign the witness boundary. | `nonisolated` witnesses touching isolated state |
| Task capture / task-isolated value | Who owns and cancels the task? | Use structured concurrency, immutable captures, or explicit task ownership. | `Task.detached` as a warning eraser |
| Continuation / stream warning | Can callbacks fire sync, twice, or during cancel? | Centralize exactly-once state and race-safe cancellation. | Double-resume, leaked continuation, blocking executor |
| Lock/queue-protected reference type | Single authority? Any `await` or unknown callback under lock? | Keep critical sections short, synchronous, and single-authority. | Holding locks across `await` or user callbacks |
| Objective-C / delegate callback | What queue/actor contract does the API actually guarantee? | Encode the static actor contract where possible; bridge explicitly at the boundary. | Guessing callback thread from convention |
| Nonisolated async execution change | Is `NonisolatedNonsendingByDefault` on? | Keep caller-actor execution unless measured work needs `@concurrent`. | Assuming `async` means background |
| Actor state stale after `await` | What could mutate while suspended? | Re-read/revalidate state or check a generation/operation token after `await`. | Trusting pre-`await` actor state |

## Fix-review checklist
- Does the new signature honestly communicate isolation and sendability to callers?
- Does cancellation terminate queued/long-lived work and keep continuations exactly-once?
- Can any task outlive or leak its owner?
- Is `MainActor` limited to UI-owned state and publication?
- Is focused verification deterministic (gates/continuations/clocks, no sleeps)?
