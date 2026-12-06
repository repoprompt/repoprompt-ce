# RepoPrompt CE concurrency patterns

Read the live implementation and tests before reusing or modifying any primitive.

## Existing primitives (`Sources/RepoPromptFoundation/Concurrency/`)

- `AsyncMutex` — cancellation-aware async mutual exclusion (`Tests/RepoPromptFoundationTests/`)
- `AsyncScope` — awaited setup/cleanup lifetime management
- `BoundedOrderedConcurrentMap` — bounded parallel mapping preserving result order
- `TaskSemaphore` — actor-backed concurrency limiting

Reuse a proven primitive when its contract matches; never introduce a duplicate synchronization authority.

## Repo-specific invariants

- **Task ownership:** For every escaping/unstructured task, identify creator, owner, cancellation trigger, completion observation, and teardown behavior (workspace/window/provider close). Prefer structured concurrency; document any intentional `Task.detached`.
- **Continuations & streams:** Handle synchronous callback completion, pre/post-registration cancellation, duplicate callbacks, teardown without callback, backpressure, and exactly-once resumption. Never block cooperative executors.
- **UI publication:** Compute off-main with immutable/`Sendable` snapshots or `sending` transfers; publish app-visible state at explicit `MainActor` sync points (coalesced when frequent). Do not move an entire headless/provider service onto `MainActor` just because one callback updates UI.
- **Locks & serial queues:** Valid for short synchronous state or imported C/ObjC APIs when there is one authority, no `await`/unknown callback inside the critical section, documented lock order if multiple locks exist, and no main-thread or cooperative-pool blocking.
- **Testing:** Verify with conductor-coordinated commands (`make dev-test MODULE=<Target>Tests`, `make dev-test FILTER=<Suite>`, `make dev-provider-test`). Use gates, continuations, or controllable clocks instead of arbitrary sleeps.
