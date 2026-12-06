# Official Swift 6.2 concurrency settings map

Treat the active compiler, accepted Swift Evolution proposals, and the Swift 6 migration guide as semantic authority.

## Independent setting axes

| Decision | SwiftPM (`tools-version: 6.2`) | Compiler / Xcode equivalent | Behavioral impact |
| --- | --- | --- | --- |
| Swift 6 language mode | Package `swiftLanguageModes: [.v6]` or target `.swiftLanguageMode(.v6)` | `-swift-version 6` / `SWIFT_VERSION = 6` | Enforces complete data-race safety as errors. |
| Stage strict checking in Swift 5 mode | Target `.enableExperimentalFeature("StrictConcurrency")` | `SWIFT_STRICT_CONCURRENCY = complete` | Surfaces Swift 6 diagnostics as warnings before flipping `.v6`. |
| Default `MainActor` isolation | Target `.defaultIsolation(MainActor.self)` | `-default-isolation MainActor` | Infers `@MainActor` on eligible unannotated declarations; use only on truly UI-owned targets. |
| Caller-actor async execution (SE-0461) | Target `.enableUpcomingFeature("NonisolatedNonsendingByDefault")` | `SWIFT_UPCOMING_FEATURE_NONISOLATED_NONSENDING_BY_DEFAULT = YES` | Semantic change: `nonisolated async` functions inherit caller isolation instead of hopping off-actor. |
| Isolated-conformance inference (SE-0470) | Target `.enableUpcomingFeature("InferIsolatedConformances")` | `SWIFT_UPCOMING_FEATURE_INFER_ISOLATED_CONFORMANCES = YES` | Infers actor-isolated protocol conformances; restricts where the conformance can be consumed. |
| Explicit off-actor work (SE-0461) | `@concurrent` source attribute | Swift 6.2+ source feature | Moves an async function off the caller's actor onto the global concurrent executor; arguments/results must satisfy sendability or `sending`. |

## Key caveats

- Xcode's `SWIFT_APPROACHABLE_CONCURRENCY = YES` is an umbrella setting; SwiftPM configures each axis individually (there is no `ApproachableConcurrency` SwiftPM API).
- Compiler version, tools version, and language mode are separate axes—check `Package.swift` per target rather than inferring from `swift --version`.
- `async` marks suspension, not background execution. Before enabling `NonisolatedNonsendingByDefault`, audit callers that previously depended on a `nonisolated async` function leaving `MainActor`; profile before adding `@concurrent`.
- Treat compiler fix-its as leads, not proof of runtime ownership.

## Primary sources

- [Swift 6 Migration Guide](https://www.swift.org/migration/)
- [SE-0461: Run nonisolated async functions on the caller's actor by default](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md)
- [SE-0466: Control default actor isolation inference](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0466-control-default-actor-isolation.md)
- [SE-0470: Global-actor isolated conformances](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0470-isolated-conformances.md)
- [Swift Concurrency Language Guide](https://docs.swift.org/swift-book/LanguageGuide/Concurrency.html)
