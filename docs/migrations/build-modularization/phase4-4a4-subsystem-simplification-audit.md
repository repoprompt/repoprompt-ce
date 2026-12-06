# Phase 4A-4: Subsystem Simplification Audit

Status: **Audit report (read-only analysis, no production or test code modified)**
Baseline: `origin/main` at `b4ff06ecb` (post-#1970, Phase 3 complete)
Tracks: `Refs #1406, #1877`

---

## Executive Summary

Phase 3 eliminated all Swift files over 2,000 lines in `RepoPromptApp` (`43 -> 0`) and trimmed the app target to 567,127 LOC, but decomposition alone preserved two large structural tax centers:

1. **SessionLinks / Oversight & Delegation:** **152 source files (66,352 LOC)** across 7 targets/areas—comprising a **~116-file (~50K LOC)** SessionLinks/Oversight core plus **~36 files (~16K LOC)** of Delegation/SessionAdmin—backed by **79 test files (122,046 LOC)**. The `@MainActor` `AgentSessionLinkRuntimeBridge` alone spans **9 files (9,165 LOC)**, paired with a **66-requirement** `AgentSessionLinkEndpointHost` protocol (986 LOC), `WindowStatesManager+AgentSessionLinks.swift` (1,352 LOC), `SessionAdminWindowsHosts.swift` (1,219 LOC), and a **20-file (8,510 LOC)** `AgentSessionLinkExecutionRuntime` closure-adapter layer.
2. **MCP 5-Layer Stack:** **456 source files (191,496 LOC)** across `RepoPromptDomainRuntime`, `RepoPromptMCPServer`, `RepoPromptShared`, `Sources/RepoPrompt/Infrastructure/MCP`, `RepoPromptMCP`, and `RepoPromptMCPCore`. Tool calls regularly traverse 4–5 type boundaries with double/triple DTO projections, hand-duplicated schemas (`MCPAgentControlToolProvider` vs `MCPDomainCanonicalToolDefinitions`), `JSONEncoder`/`JSONDecoder` schema round-trips, and parallel headless vs. app read implementations.

Neither subsystem can be safely simplified by blind file merging. Both reflect real concurrency and security invariants documented in [`docs/architecture/agent-session-oversight-auto-wake.md`](../../architecture/agent-session-oversight-auto-wake.md) and [`docs/architecture/modules.md`](../../architecture/modules.md). The largest structural savings—**~13,000–21,000 LOC** of bridge, window-host, duplicate-schema, and DTO-projection glue—unlock only **after** Phase 4C-1 (single-owner Agent execution in `RepoPromptAgentRuntime`) and Phase 4C-2 (MCP DTO/schema consolidation) establish single owners. Several low-fan-in oversight features are cataloged below as **"Needs maintainer approval"** candidates prior to any behavioral pruning.

---

## Part A: SessionLinks / Oversight & Delegation Audit

### A.1 File and LOC Inventory by Responsibility

Exact inventory on `b4ff06ecb` across all `Sources/` and `Tests/` Swift files matching SessionLinks, Oversight, Overseer, Delegation, SessionAdmin, and MonitorPill ownership:

#### Production Sources (152 files, 66,352 LOC)

| Responsibility Area | Directory / Target | Files | LOC | Key Owners |
| --- | --- | ---: | ---: | --- |
| **App bridge & runtime execution (SessionLinks)** | `Sources/RepoPrompt/Features/AgentMode/Runtime/SessionLinks` | 44 | 23,420 | `AgentSessionLinkRuntimeBridge*.swift` (9 files, 9,165 LOC), `AgentSessionLinkExecutionRuntime*.swift` (19 files, 8,011 LOC), `AgentSessionLinkPromptContext.swift` (1,666), `AgentSessionOversightLaunchCoordinator.swift` (1,311), `AgentSessionLinkEndpointHost.swift` (986) |
| **App self-compact wake scheduling** | `Sources/RepoPrompt/Features/AgentMode/Runtime/SelfCompact` | 1 | 499 | `AgentSessionLinkExecutionRuntime+SelfCompactScheduling.swift` (499) |
| **App delegation & authorization engine** | `Sources/RepoPrompt/Features/AgentMode/Runtime/Delegation` | 10 | 4,144 | `DelegationScopeRuntime.swift` (1,568), `DelegationMembershipProjector.swift` (522), `OverseerAuthorizationEngine*.swift` (4 files, 1,159), `BatchConfirmationCoordinator.swift` (289), `DelegationSpawnAdmission.swift` (283) |
| **App interaction & admin runtime glue** | `Sources/RepoPrompt/Features/AgentMode/Runtime` | 2 | 393 | `AgentSessionInteractionRuntime+Oversight.swift` (332), `AgentSessionAdministrationRuntime.swift` (61) |
| **App session-admin & bootstrap services** | `Sources/RepoPrompt/Features/AgentMode/Services` | 11 | 3,841 | `SessionAdminWorktreeHandler.swift` (950), `AgentSessionAdministrationFrontDoor.swift` (848), `SessionAdminRestructureHandler.swift` (638), `SessionAdminHandlerSupport.swift` (289), `SessionAdminStructureHost.swift` (272), `AgentSessionAdministrationService.swift` (257), `SessionAdminLifecycleHandler.swift` (230), `BecomeOverseerMCPToolService.swift` (134) |
| **App window-host adapters** | `Sources/RepoPrompt/App` + `App/Notifications` | 4 | 2,846 | `WindowStatesManager+AgentSessionLinks.swift` (1,352), `SessionAdminWindowsHosts.swift` (1,219), `AppOversightConfirmation.swift` (268), `AgentOverseerContinuityNotifications.swift` (7) |
| **App ViewModels & UI presentation** | `Features/AgentMode/{Models,ViewModels,ViewModels/UI,Views/Components}` | 14 | 6,227 | `AgentMonitorPillModels.swift` (1,920), `AgentMonitorPill.swift` (1,719), `AgentModeViewModel+SessionAdmin.swift` (917), `DelegationApprovalCards.swift` (507), `AgentSidebarOversightStableMenu.swift` (214), `AgentOversightSessionIDSheet.swift` (213), `AgentOversightColourAssignment.swift` (147), `AgentOversightPalette.swift` (80) |
| **App MCP tool surfaces & run-catalog bridge** | `Sources/RepoPrompt/Infrastructure/MCP` (`Agent/`, `ViewModels/`, `WindowTools/`, root) | 10 | 5,186 | `ServerNetworkManager+RunCatalogAndOverseer.swift` (1,481), `AgentSessionLinkMCPToolService*.swift` (2 files, 1,887), `SessionAdminMCPToolService.swift` (856), `AgentSessionLinkResponseRenderer.swift` (726), `AgentSessionLinkRunCatalogObservation.swift` (125) |
| **App prompts & diagnostics** | `Infrastructure/AI/Prompts` + `Features/Diagnostics/AgentMode` | 3 | 1,289 | `AgentSessionLinkPrompts.swift` (958), `AgentSessionLinkCatalogDiagnostics.swift` (270), `AgentSessionLinkAutoWakeDiagnostics.swift` (61) |
| **AgentRuntime pure SessionLinks & Delegation stores** | `Sources/RepoPromptAgentRuntime/{SessionLinks,Delegation,Session}` | 26 | 7,148 | `AgentSessionLinkPassiveStatusNotices.swift` (1,343), `AgentSessionLinkTranscriptSanitizer.swift` (942), `AgentSessionLinkSendTransaction.swift` (752), `AgentSessionOversightIntentStore.swift` (665), `AgentSessionLinkRetainedLocalInputIndex.swift` (358), `AgentSessionLinkPendingSend.swift` (328), `AgentSessionLinkDeliveryReadiness.swift` (318), `WorktreeOwnershipStore.swift` (308), `OverseerContinuityRepository.swift` (300) |
| **DomainRuntime authority, models & endpoint resolver** | `Sources/RepoPromptDomainRuntime` (+ `SessionLinks/`) | 18 | 7,936 | `DomainAgentSessionLinkAuthority.swift` (2,323), `DomainAgentSessionLinkModels.swift` (1,217), `DomainDelegationScopeAuthority.swift` (932), `AgentSidebarOversightMenuModels.swift` (695), `DomainDelegationScope.swift` (677), `AgentSessionLinkEndpointResolver.swift` (638), `DomainDelegationScopeStructure.swift` (408) |
| **Persistence, Instrumentation & MCPServer route token** | `RepoPromptPersistence/Overseer`, `RepoPromptInstrumentation`, `RepoPromptMCPServer/Context` | 5 | 1,026 | `OverseerContinuityStore.swift` (427), `AgentSessionLinkActivityRecorder.swift` (312), `OverseerContinuityModels.swift` (191), `AgentSessionLinkCatalogInstrumentation.swift` (63), `AgentSessionLinkRunCatalogRouteToken.swift` (33) |
| **Subtotal: Core SessionLinks / Oversight** | *(excluding Delegation / SessionAdmin / BecomeOverseer)* | **~116** | **~50,100** | Matches the ~114-file / ~49K LOC baseline estimate |
| **Subtotal: Delegation / SessionAdmin / Scopes** | *(Delegation runtime, handlers, MCP service, domain scope authority)* | **~36** | **~16,250** | `Delegation*`, `SessionAdmin*`, `OverseerAuthorizationEngine*`, `BecomeOverseer*` |
| **Total Oversight + Delegation (`Sources/`)** | **All 7 target/area groups** | **152** | **66,352** | |

#### Test Sources (79 files, 122,046 LOC)

| Test Target / Folder | Files | LOC | Notes |
| --- | ---: | ---: | --- |
| `Tests/RepoPromptTests/AgentMode/SessionLinks` | 59 | 88,528 | Heavy app-coupled integration & fake-host suites (1.84x production LOC) |
| `Tests/RepoPromptTests/MCP` (oversight/admin suites) | 4 | 21,955 | MCP tool surface & session-admin contract suites |
| `Tests/RepoPromptDomainRuntimeTests` | 8 | 7,171 | App-free authority & scope unit tests |
| `Tests/RepoPromptAgentRuntimeTests` | 3 | 2,768 | App-free reducer, sanitizer, continuity tests |
| `Tests/RepoPromptTests/Helpers` | 2 | 1,161 | Shared oversight test harnesses |
| `Tests/RepoPromptPersistenceTests`, `RepoPromptInstrumentationTests`, `RepoPromptTests/AgentMode` | 3 | 463 | Persistence, diagnostics, minor app suites |
| **Total Oversight + Delegation (`Tests/`)** | **79** | **122,046** | **~1.84:1 test-to-source ratio** |

---

### A.2 Why Oversight Needs ~152 Files and a 9-File (9,165 LOC) `AgentSessionLinkRuntimeBridge`

Reading [`docs/architecture/agent-session-oversight-auto-wake.md`](../../architecture/agent-session-oversight-auto-wake.md) alongside the code reveals **four structural causes** (not accidental sprawl) behind the 152-file footprint and the 9-file bridge:

1. **Four deliberately disjoint owners plus a fifth authority input.**
   - `DomainAgentSessionLinkAuthority` (`actor`, `RepoPromptDomainRuntime`, 2,323 LOC) owns grants, capabilities, generations, cursors, and revocation in process memory.
   - `AgentSessionLinkPassiveStatusNotices` (`RepoPromptAgentRuntime`, 1,343 LOC) owns the canonical observer-local coalesced status queue and separate non-lossy attention queue.
   - `AgentSessionLinkPromptContext` (`RepoPromptApp`, 1,666 LOC) owns immutable rendered claims, the 24 KiB supplement budget, and provider-acceptance receipts.
   - `AgentSessionLinkExecutionRuntime+Wake*` (`RepoPromptApp`, 2,344 LOC across `+Wake`, `+WakeAdmissionAndControls`, `+WakePolicy`) owns temporary wake admission policy (snooze, routine interval, manual wake, failure suppression, `.cancelledBeforeDispatch` transport tombstone).
   - `DelegationScopeRuntime` + `OverseerAuthorizationEngine` (`RepoPromptApp`, 2,727 LOC) sits beside links as the sole full-access vs. restricted-scope decision owner (`Scripts/overseer_authorization_guardrails.py` enforces this boundary).

2. **Split session ownership between UI windows (`WindowStatesManager` / `AgentModeViewModel`) and nonvisual saved runtimes (`AgentSessionRuntimeStore.Scope` / `PreparedAgentSessionRuntimeRegistry`).**
   - Because `RepoPromptAgentRuntime` does not yet own live session execution, a single logical session UUID can exist as: (a) a visible tab in one or more `WindowState`s, (b) a stashed tab, (c) a nonvisual prepared runtime owned by `AppSavedAgentSessionExecution`, or (d) an unloaded saved session on disk.
   - `AgentSessionLinkRuntimeBridge` cannot address sessions through one authoritative registry. Instead, it depends on the **66-requirement** `@MainActor protocol AgentSessionLinkEndpointHost` (`AgentSessionLinkEndpointHost.swift`, 986 LOC), implemented by `WindowStatesManager+AgentSessionLinks.swift` (1,352 LOC) and paralleled by `SessionAdminWindowsHosts.swift` (1,219 LOC), plus the `AgentSessionLinkExecutionRuntime.Commands` 14-closure injection struct (`AgentSessionLinkExecutionRuntime.swift`, 213 LOC) wired across 20 extension files (8,510 LOC).

3. **Repeated cross-actor re-fencing across every `await`.**
   - Every operation hops `@MainActor` (window/tab/VM state) <-> `DomainAgentSessionLinkAuthority` actor <-> `ServerNetworkManager` actor <-> `OverseerContinuityStore` / disk persistence.
   - Because any suspension can race with window close, tab rebind, session switch, Stop, or link/scope revocation, the bridge maintains explicit per-pair serial lanes, token + assertion-generation bookkeeping (`ReferenceBookkeeping`), `AddEndpointExpectations` live re-proof hooks, `TargetPublicationChain` serial monotonic sequence chains, and post-`await` re-validation before every commit point.

4. **Multi-layer continuity & launch reconciliation.**
   - Closing a window revokes live grants without discarding saved link intent, requiring `AgentSessionOversightLaunchCoordinator.swift` (1,311 LOC) to track close-parked references, duplicate-window incarnation blocks, per-launch retry budgets (`maxAutomaticEstablishmentAttempts`), hydration proofs, and nonvisual target preparation.

#### Breakdown of `AgentSessionLinkRuntimeBridge*.swift` (9 files, 9,165 LOC)

*(Phase 3 decomposed the bridge from 7 files into 9 files, all below the 2,000-line ratchet.)*

| File | LOC | Funcs | Primary Responsibility | Collapses under 4C-1? |
| --- | ---: | ---: | --- | --- |
| `AgentSessionLinkRuntimeBridge+Establishment.swift` | 1,774 | 41 | Durable Add, shared fresh establishment, delegated-Add re-proofs, Stop, Revoke, lifecycle invalidation | **Partial (~40–50%)**: window/tab incarnation matching & duplicate-window guards collapse once session ownership is unique in `RepoPromptAgentRuntime`; durable-intent + authority transactions remain. |
| `AgentSessionLinkRuntimeBridge+AuthorizationAndSend.swift` | 1,226 | 39 | Operation-time auth, sanitized read, atomic idle-only send, `set_model`, `compact`, `stop` | **High (~50–65%)**: `AgentSessionLinkEndpointHost` indirection and repeated window/VM re-lookup collapse to direct `AgentSessionRuntimeStore` / host calls; authority lease + commit fences remain. |
| `AgentSessionLinkRuntimeBridge+Projections.swift` | 1,161 | 41 | `CandidateLookup`, `EndpointProjection`, `MonitorProjection`, serial target publication chains, `Seen` commit | **High (~60%)**: cross-window `agentSessionLinkCandidates` sweeping collapses to single-registry observation; presentation-only projection moves to a thin UI observer. |
| `AgentSessionLinkRuntimeBridge+LaneTransactions.swift` | 1,153 | 41 | `create_lane` / `retire_lane` transactions, resolution preview, `AgentSessionOversightLaunchCoordinatorDelegate` | **High (~55%)**: window-destination routing, retirement claims, and hydration-proof delegation simplify when lanes live directly in `RepoPromptAgentRuntime`. |
| `AgentSessionLinkRuntimeBridge.swift` | 1,117 | 41 | Singleton state, `ProjectionRefreshScope`, `TargetPublicationChain`, `EstablishmentKey`, `ReferenceBookkeeping`, host attachment | **High (~50%)**: `attach(host:)` and window-registry bookkeeping shrink once the bridge sits inside or directly beside the runtime registry. |
| `AgentSessionLinkRuntimeBridge+Continuity.swift` | 847 | 39 | Persistence presentation, reconciliation triggers, termination freeze, durable-intent policy, deletion fence, pair lanes | **Low–Medium (~20%)**: durable intent, deletion fences, and pair lanes remain; window-close parking simplifies when session lifetime is decoupled from `NSWindow`. |
| `AgentSessionLinkRuntimeBridge+PassiveNoticesAndWake.swift` | 842 | 37 | Lane status notices, routine wake interval & `Wake now` routing, snooze routing, `ReadOnlyApprovalState` | **Medium (~35%)**: host-routing hop disappears when wake executor and runtime live in the same module. |
| `AgentSessionLinkRuntimeBridge+PendingSendQueue.swift` | 623 | 23 | One parked `when_sendable` send per link generation, slot arbitration, drain triggers, lifecycle release | **Low–Medium (~25%)**: queue semantics stay (unless feature is pruned); window-event drain wiring collapses to runtime state transitions. |
| `AgentSessionLinkRuntimeBridge+Oversee.swift` | 422 | 12 | `oversee` / bootstrap orchestration across prepared targets and approval transitions | **Medium (~40%)**: prepared-runtime vs. visible-window bifurcation disappears once all sessions use one host. |
| **Total** | **9,165** | **314** | | **Est. ~3,800–4,800 LOC collapsible post-4C-1** |

---

### A.3 What Collapses into Direct Calls Once Phase 4C-1 Lands

Phase 4C-1 moves Agent execution to a single-owner architecture in `RepoPromptAgentRuntime` (`4C-1a` provider coordinator decoupling -> `4C-1b` single-owner session host & registry in `RepoPromptAgentRuntime` -> `4C-1c` `AgentModeViewModel` / `WindowState` reduced to thin presentation adapters).

Once a session UUID has **one** canonical runtime owner independent of `NSWindow` attachment:

1. **`AgentSessionLinkEndpointHost` (986 LOC, 66 protocol requirements) and `WindowStatesManager+AgentSessionLinks.swift` (1,352 LOC) collapse by ~75–85%.**
   - Today, 66 protocol methods exist solely so `AgentSessionLinkRuntimeBridge` can query/mutate sessions without importing `WindowState`/`AgentModeViewModel`.
   - Under 4C-1b, the runtime registry directly resolves `SessionID -> SessionExecutionHost`. Only ~5–8 true UI hooks remain (`agentSessionLinkSheetWindow`, focus-free UI notification, sidebar/pill projection sink, and explicit user confirmation sheet presentation).
   - **Estimated reduction:** ~1,800–2,000 LOC.

2. **`PreparedAgentSessionRuntimeRegistry` handoff/visit-queue dance collapses.**
   - Currently `AgentSessionLinkEndpointHost.swift` (lines 135–162) and `WindowStatesManager+AgentSessionLinks.swift` coordinate `claimPreparedRuntimeVisit`, `queuePreparedRuntimeVisit`, `beginRuntimeVisitIntent`, `releasePreparedOversightOwnerForVisit`, and `prepareScopedSavedTarget` solely to arbitrate between a nonvisual prepared runtime and a visible window opening the same session.
   - When `RepoPromptAgentRuntime` owns session lifetime and windows merely attach/detach presentation leases (`docs/architecture/modules.md` lines 34–45), nonvisual vs. visual runtime handoff disappears.
   - **Estimated reduction:** ~600–900 LOC across `WindowStatesManager+AgentSessionLinks.swift`, `AgentSessionOversightLaunchCoordinator.swift`, and `+Oversee.swift`.

3. **`AgentSessionLinkExecutionRuntime.Commands` (14 closure hooks) and the 20-file `AgentSessionLinkExecutionRuntime*.swift` app wrapper (8,510 LOC) move into `RepoPromptAgentRuntime` and shed indirection.**
   - `AgentSessionLinkExecutionRuntime.swift` explicitly documents (lines 8–11): *"The legacy adapter still supplies run-start/placement admission until the independent host cutover."*
   - Once `AgentSessionRuntimeStore.Scope`, provider coordinators (`4C-1a`), and input/start/stop/compact dispatch live in `RepoPromptAgentRuntime`, `+Send`, `+Steer`, `+Compact`, `+Stop`, `+Model`, `+Readiness`, `+ManagedInput`, and `+Wake*` call the session host directly without marshalling through `Commands` closures or `AgentModeViewModel` extensions.
   - **Estimated reduction:** ~2,000–3,000 LOC of closure wiring, forwarding shells, and duplicate endpoint-currency re-checks.

4. **`SessionAdminWindowsHosts.swift` (1,219 LOC) + `AgentModeViewModel+SessionAdmin.swift` (917 LOC) shed window-scanning adapters.**
   - Cross-window run-state aggregation and duplicate-incarnation conflict resolution simplify to single-registry lookups, leaving only UI presentation/stash hooks in `RepoPromptApp`.
   - **Estimated reduction:** ~900–1,200 LOC.

5. **Invariants that MUST NOT be collapsed (load-bearing per `agent-session-oversight-auto-wake.md`):**
   - The **four disjoint owners** (`DomainAgentSessionLinkAuthority`, `AgentSessionLinkPassiveStatusNotices`, `AgentSessionLinkPromptContext`, wake coordinator).
   - **Snooze** suppresses routine admission only, never collection or delivery.
   - **`.cancelledBeforeDispatch` tombstone** transport fence across wake preparation and dispatch.
   - **Exact-grant lease re-validation** at physical commit points and `OverseerAuthorizationEngine` single-owner classification (`Scripts/overseer_authorization_guardrails.py`).
   - **Non-transitivity & untrusted-content framing** on all target-derived payloads.

---

### A.4 Candidates for Simplification or Removal (Needs Maintainer Approval)

Every candidate below is backed by direct call-site counts across `Sources/` and `Tests/` on `b4ff06ecb`. **No deletion is recommended without explicit maintainer approval.**

| Candidate Feature / Path | Files & LOC (Primary) | Source Refs (Files / Hits) | Test Refs (Files) | Why It Looks Over-Complicated or Low-Use | Risk Note | Decision Status |
| --- | --- | --- | --- | --- | --- | --- |
| **1. Oversight Colour Assignment / Palette** | `AgentOversightColourAssignment.swift` (147), `AgentOversightPalette.swift` (80) — **227 LOC** | 2 files / 3 refs | 1 file | Appears almost entirely self-contained with only 3 references across its own two files; check whether any view still binds to these types or if they were superseded by workspace colors. | Low (UI-only visual accent; confirm no storyboard/SwiftUI preview or sidebar consumer via dynamic lookup). | **Needs maintainer approval** |
| **2. Oversight Session ID Sheet** | `AgentOversightSessionIDSheet.swift` (213 LOC) | 2 files / 4 refs (`AgentSessionRows.swift` only) | 0 files | Single UI caller (`AgentSessionRows.swift`), zero test coverage; overlaps with `AgentSessionCopyIDTarget.swift` (102 LOC, 5 source files) and `become_overseer` / sidebar Add menu. | Low–Medium (user-facing manual UUID paste/copy affordance; removing changes manual link UI flow). | **Needs maintainer approval** |
| **3. Read-Only Auto-Approval Policy** | `AgentSessionLinkReadOnlyApprovalPolicy.swift` (71) + `ReadOnlyApprovalState` in `+PassiveNoticesAndWake.swift` & `AgentSessionInteractionRuntime+Oversight.swift` — **~350–450 LOC** | 5 files / 19 refs | 1 file | Extremely narrow command-shape allowlist (`git status`/`log`/`diff` with `-c core.fsmonitor= -c core.hooksPath=/dev/null`, `gh run view`, `grep`); explicitly excludes `./conductor`, ACP JSON, hooks, and shell quoting (`agent-session-oversight-auto-wake.md` lines 801–816). High security-review surface for minimal practical hit rate. | Medium–High (security-sensitive approval path; removing is fail-closed/safer, but changes managed-lane UX for read-only git/grep commands). | **Needs maintainer approval** |
| **4. Codex Catalog Repair** | `AgentSessionLinkCodexCatalogRepair.swift` (74) + hooks in `+Prompt.swift`, `AgentTabSession.swift`, `ServerNetworkManager+RunCatalogAndOverseer.swift`, `CodexAgentModeCoordinator+SessionStartup.swift` + `AgentSessionLinkCatalogDiagnostics.swift` (270) + `AgentSessionLinkCatalogInstrumentation.swift` (63) — **~650 LOC** | 7 files / 13 refs (repair); 8 files / 49 refs (with diagnostics) | 2 files | Recycles idle Codex controllers once per cycle to work around Codex clients that fail to apply `notifications/tools/list_changed`. Tightly coupled to `finalizeCodexRun.postCommit` ordering (`agent-session-oversight-auto-wake.md` lines 1603–1626). If pinned Codex `0.170.0` reliably honors `list_changed`, this entire cycle/observation/diagnostics machinery can retire. | High (silent regression if Codex still drops `tools/list_changed` mid-session; requires empirical verification against pinned Codex `0.170.0`). | **Needs maintainer approval** |
| **5. Claude Proactive Wake Compaction** | `AgentSessionLinkExecutionRuntime+ClaudeWakeCompaction.swift` (110) + `ClaudeWakeContextPressure.swift` + settings toggle — **~300 LOC** | 5 files / 7 refs | 1 file | Narrow Claude-only pre-wake `/compact` trigger inside wake admission (80% threshold, 60% rearm, separate spent reservation). Overlaps conceptually with `self_compact` (`+SelfCompactScheduling.swift` 499 LOC, `+SelfCompactAdmission.swift` 255 LOC) and `agent_session_link compact` (`+Compact.swift` 370 LOC) — **three** separate compaction coordinators in `SessionLinks`! | Medium (changing removes automatic pre-wake compaction on high-pressure Claude overseers; unifying with `self_compact` is safer than outright deletion). | **Needs maintainer approval** |
| **6. ACP Background Compaction 90s Settle Hold** | `AgentTabSession+ContextUsage.swift`, `ACPIntegratedAgentModeRunner+TurnExecution.swift`, `AgentSessionLinkResponseRenderer.swift` — **~200 LOC** | 6 files / 19 refs | 4 files | Heuristic 90-second `background_compaction_settling` send-blocker for instant silent ACP `compact` completion on Devin/Grok/Antigravity. Adds special readiness state across `poll`, `send`, `when_sendable`, and Auto-wake. | Medium (removing risks cancelling background ACP compaction on providers that return immediately before finishing). | **Needs maintainer approval** |
| **7. Passive Retained User-Input Excerpts** | `AgentSessionLinkRetainedLocalInputIndex.swift` (358), `AgentSessionLinkLocalInputDisclosure.swift` (177), `AgentModeViewModel+SessionLinkLocalInput.swift`, prompt/transcript hooks — **~850 LOC** | 13 files / 27 refs | 4 files | Adds per-session 16-record local-composer index, frontier tracking, 4,096-byte delta budget, 400/200 grapheme slicing, and batched Read proof at final provider handoff solely to decorate status `<change>` rows with `user_input_excerpt`. | Medium (oversight prompt quality feature; removing loses passive visibility into target user messages until explicit `read`). | **Needs maintainer approval** |
| **8. Quiet Routine Settlement (`self_noop` + Local Quiet Transcript Display)** | `AgentRunQuietLedger.swift`, `AgentQuietMarkerProducerLifetime.swift`, `AgentSelfNoopTool.swift`, plus major slices of `AgentSessionLinkPassiveStatusNotices.swift` (64 refs), `AgentSessionLinkPromptContext.swift` (32 refs), `AgentTranscriptIO+SummariesAndCompaction.swift` (25 refs), `AgentTranscriptServices.swift` (21 refs) — **~3,500–4,500 LOC** | 30 files / 257 refs | 26 files | Single largest complexity multiplier in oversight: adds `settledThrough`/`ordinaryThrough` debt accounting, `self_noop` offer-proof tokens, provisional masking, `quietLocal` persistence, and synthetic conclusion rewriting just to hide no-op wake turns from local UI while keeping canonical transcripts intact. | High (user-visible transcript noise reduction on active overseers; deeply intertwined with reducer & transcript tests. Simplifying—e.g., UI-only collapsing of turns whose sole tool call is `self_noop` without debt/proof ledger—would be much smaller than full removal). | **Needs maintainer approval** |
| **9. Parked Pending-Send Queue (`when_sendable`)** | `AgentSessionLinkRuntimeBridge+PendingSendQueue.swift` (623), `AgentSessionLinkPendingSend.swift` (328) + MCP parsing/rendering — **~1,200 LOC** | 19 files / 90 refs | 5 files | One-slot parked send per link generation with slot arbitration and readiness-drain hooks. Partially redundant now that `steer` delivers immediately to running Codex, Claude, and ACP sessions (`agent-session-oversight-auto-wake.md` lines 867–882). | Medium–High (part of frozen `agent_session_link` schema `delivery: "when_sendable"` & `cancel_pending_send`; removing is a tool-contract change). | **Needs maintainer approval** |
| **10. Legacy Continuity Decode Paths (`delegations` key & `compose_tab_batch` provenance)** | `AgentSessionOversightIntentStore.swift`, `OverseerContinuityModels.swift`, `DelegationScopeRuntime.swift`, `DelegationMembershipProjector.swift` — **~150–200 LOC** | 6 files / 12 refs | 1 file | Compatibility handling for historical `delegations` JSON key and legacy `compose_tab_batch` deletion provenance (`agent-session-oversight-auto-wake.md` lines 107, 818–820). | Low (safe to prune once upgrade window for pre-tombstone files passes; unknown JSON keys are already ignored by Swift `Codable`). | **Needs maintainer approval** |
| **11. `session_admin` Undo Tokens** | `AgentSessionOrganizeOperationHandler.swift`, `AgentSessionAdministrationFrontDoor.swift`, `SessionAdminMCPToolService.swift`, `MCPDomainSessionAdminToolDefinition.swift` — **~250 LOC** | 4 files / 11 refs | 3 files | Separate undo-token issuance and re-authorization flow for `organize`/`unarchive` operations inside `session_admin`. | Medium (part of `session_admin` MCP contract; check real agent/user usage before deprecating). | **Needs maintainer approval** |
| **12. `AgentSessionLinkAutoWakeDiagnostics.swift`** | `Sources/RepoPrompt/Features/Diagnostics/AgentMode/AgentSessionLinkAutoWakeDiagnostics.swift` (61 LOC) | 8 files / 49 refs (combined with catalog diagnostics) | 1 file | Narrow diagnostic helper beside `AgentSessionLinkCatalogDiagnostics.swift` (270 LOC) and `AgentSessionLinkCatalogInstrumentation.swift` (63 LOC); candidate to consolidate into `RepoPromptInstrumentation` / Unified Logging under one sink. | Low (internal observability only; preserve Unified Logging contract). | **Needs maintainer approval** |

---

## Part B: MCP 5-Layer Stack Audit

### B.1 File and LOC Inventory Across the MCP Stack

Exact inventory on `b4ff06ecb` across all 6 MCP targets/areas (**456 files, 191,496 LOC**):

| Layer | Target / Directory | Files | LOC | Share | Primary Role |
| --- | --- | ---: | ---: | ---: | --- |
| **Layer 1: CLI & Client Transport** | `Sources/RepoPromptMCP` (1 file, 179 LOC) + `Sources/RepoPromptMCPCore` (39 files, 22,230 LOC) | 40 | 22,409 | 11.7% | `repoprompt-mcp` executable, stdio/socket proxy, CLI subcommands (`CommandRunner`, `Interactive`, `Exec`, `Transports`) |
| **Layer 2: Shared Wire Protocol** | `Sources/RepoPromptShared` (`MCP/` 13 files / 3,812 LOC; `Workflows/` 17 files / 3,711 LOC; root 5 files / 390 LOC) | 35 | 7,913 | 4.1% | Control messages (`MCPControlMessages.swift`), socket/framed JSON-RPC helpers, workflow definitions shared by App & CLI |
| **Layer 3: Server Transport & Dispatch** | `Sources/RepoPromptMCPServer` (`Transport/` 5,122; `Execution/` 1,533; `Diagnostics/` 775; `Context/` 317; `Protocol/` 104; root 14) | 30 | 7,865 | 4.1% | Unix/bootstrap server transport, `ToolInvocationContext`, execution supervision, admission & publication gates |
| **Layer 4: Domain Runtime & Canonical Definitions** | `Sources/RepoPromptDomainRuntime` (root 96 files / 44,198; `Diffing/` 7,050; `ProviderContent/` 3,222; `SessionLinks/` 1,810; `ApplyEdits/` 1,459; `Attachments/` 1,379) | 166 | 59,118 | 30.9% | Canonical tool schemas (`MCPDomainCanonicalToolDefinitions.swift`), domain authorities (`DomainAgentSessionLinkAuthority`, `DomainDelegationScopeAuthority`, `DomainWorkspaceContextAuthority`), admission/settlement, headless file reader (`MCPDomainHeadlessFileReader.swift`) |
| **Layer 5: App MCP Host, Services & WindowTools** | `Sources/RepoPrompt/Infrastructure/MCP` (root 68 files / 42,158; `ViewModels/` 21 / 18,130; `Agent/` 28 / 14,141; `WindowTools/` 32 / 12,022; `AppShared/` 22 / 5,478; `Policies/` 10 / 1,002; `ApplyEdits/` 2 / 641; `WorkspaceApproval/` 2 / 619) | 185 | 94,191 | 49.2% | `ServerNetworkManager*`, `MCPConnectionManager*`, `MCPServerViewModel*`, `MCPAppToolBinder`, `MCPAppPhysicalCapabilityAdapters`, 17 `MCP*ToolProvider` classes, `Agent*MCPToolService`, `ToolResultDTOs*`, `ToolOutputFormatter*` |
| **Total** | **All 6 MCP targets/areas** | **456** | **191,496** | **100%** | |

---

### B.2 DTO Translation Chains for Three Representative Tools

#### 1. `read_file` (Read Tool — App Window Route + Parallel Headless Route)

| Hop | Layer / File | Input Type | Output / Converted Type | Translation Overhead |
| --- | --- | --- | --- | --- |
| 1 | **CLI (`RepoPromptMCPCore`)** | Client JSON-RPC `tools/call` (`[String: Value]`) | Framed Unix-socket JSON-RPC payload (`RepoPromptShared`) | Normal transport framing |
| 2 | **Server (`RepoPromptMCPServer`)** | Wire JSON-RPC request | `ToolInvocationContext` + `[String: Value]` | Context capture (intentional) |
| 3 | **App Ingress (`Infrastructure/MCP`)** | `ToolInvocationContext` + `[String: Value]` | `DomainReadInvocationContext` + `MCPServerViewModel.DomainReadAppExecutionContext` + `MCPFileToolProvider.ReadAuthority` (`MCPRequestMetadata`, `MCPFrozenFileToolAuthority`) -> `MCPFileToolProvider.ContentReadAuthority` | **Double authority wrapper**: `ReadAuthority` is immediately re-packed into `ContentReadAuthority` (`MCPFileToolProvider.swift` lines 26–67). |
| 4 | **Workspace Read (`RepoPromptWorkspaceContext` -> `WindowTools`)** | `WorkspaceInteractiveReadPreparedContent` | `WorkspaceInteractiveReadProcessor.slice(...)` -> `MCPReadFileToolProjection.PreparedReply` wrapping `ToolResultDTOs.ReadFileReply` (1st allocation) | **Projection #1** (`MCPReadFileToolProjection.makeBaseReply`, lines 12–41) |
| 5 | **Worktree Scope Projection (`WindowTools`)** | `ToolResultDTOs.ReadFileReply` + `WorkspaceRootBindingProjection` | `ToolResultDTOs.WorktreeScopeDTO` -> **2nd** `ToolResultDTOs.ReadFileReply` copy (`MCPReadFileToolProjection.projectReply`, lines 44–63) -> `MCPAppFileReadResult.workspace(reply:absolutePhysicalPath:)` (`MCPAppPhysicalCapabilityAdapters.swift` lines 20–26) | **Double DTO copy**: allocates `ReadFileReply` twice just to attach `displayPath` and `worktreeScope`, then wraps in `MCPAppFileReadResult`. |
| 6 | **Output Formatting (`Infrastructure/MCP`)** | `ToolResultDTOs.ReadFileReply` | Formatted text / `MCP.Value` via `ToolOutputFormatter+AppSettingsAndFiles.swift` -> JSON-RPC response | **Projection #3**: struct DTO -> `Value` / formatted text |
| *Parallel* | **Headless (`RepoPromptDomainRuntime`)** | `URL`, `startLine`, `limit` | `MCPDomainHeadlessFileReader.read(...) -> String` (`MCPDomainHeadlessFileReader.swift` lines 32–86) | **Parallel implementation**: bypasses `ToolResultDTOs.ReadFileReply` and `WorkspaceInteractiveReadProcessor`, duplicating line-slicing, size caps, and admission logic. |

#### 2. `agent_run` (Lifecycle Control Tool — Closure-Bag & Multi-Snapshot Chain)

| Hop | Layer / File | Input Type | Output / Converted Type | Translation Overhead |
| --- | --- | --- | --- | --- |
| 1 | **CLI & Shared (`RepoPromptMCPCore` / `RepoPromptShared`)** | JSON-RPC `tools/call` + control notifications (`RepoPromptProgressParams`) | Framed JSON-RPC request / `RepoPromptControlNotification<T>` (`MCPControlMessages.swift`) | Normal wire framing |
| 2 | **Server (`RepoPromptMCPServer`)** | Wire request | `ToolInvocationContext` + `MCPToolExecutionRuntime` active-execution & `AgentRunWaitScope` tracking (`MCPToolExecutionRuntime.swift` lines 46–84) | Bookkeeping + cancellation |
| 3 | **WindowTool Provider (`WindowTools/MCPAgentControlToolProvider.swift`)** | `MCPAppToolInvocation` + `[String: Value]` | Closure dispatch through `MCPAppToolBinder.ExecuteTool` -> `MCPAppPhysicalCapabilityAdapters.Execution` | **Indirection layer**: `MCPAgentControlToolProvider` defines a `Tool` with hand-written `JSONSchema`, forwards to `MCPAppToolBinder`, which forwards to `MCPAppPhysicalCapabilityAdapters.Execution` closures, which construct `AgentRunMCPToolService`. |
| 4 | **Service (`Infrastructure/MCP/Agent/AgentRunMCPToolService.swift`)** | `[String: Value]` + `MCPRequestMetadata` | `AgentRunMCPToolService.StartSelection` (`AgentMCPSelectionResolver.ResolvedSelection` + `AgentRoutingExecutableTarget?`) -> `AgentModeViewModel.MCPSessionTarget` -> `StartRun` 13-argument closure -> `AgentExternalMCPRunStarter.StartOutcome` | **Heavy adapter chain**: 13-parameter `StartRun` closure (lines 21–35) bridges `AgentRunMCPToolService` into `AgentModeViewModel` because execution is VM-owned. |
| 5 | **Store & Snapshot (`RepoPromptDomainRuntime` <-> `Infrastructure/MCP`)** | `DomainAgentRunSessionStore` / `AgentRunSessionStore` | `AgentRunMCPSnapshot` + `AgentRunSessionStore.WaitCursor` -> `[String: Value]` -> JSON-RPC response | **Dual store/snapshot naming** (`DomainAgentRun*` in `RepoPromptDomainRuntime` vs `AgentRunMCP*` in `Infrastructure/MCP`) with manual dictionary serialization back to `Value`. |

#### 3. `agent_session_link` (Oversight Tool — Deepest 5-Layer + Double-Schema Chain)

| Hop | Layer / File | Input Type | Output / Converted Type | Translation Overhead |
| --- | --- | --- | --- | --- |
| 1 | **CLI & Server (`RepoPromptMCPCore` -> `RepoPromptMCPServer`)** | JSON-RPC `tools/call` (`[String: Value]`) | `ToolInvocationContext` + `AgentSessionLinkRunCatalogRouteToken` (`RepoPromptMCPServer/Context`) | Route token & context capture |
| 2 | **WindowTool Catalog (`WindowTools/MCPAgentControlToolProvider.swift`)** | `MCPAppToolInvocation` + `[String: Value]` | `Tool` schema (`MCPAgentControlToolProvider.swift` lines 51–120+) -> `MCPAppToolBinder` -> `MCPAppPhysicalCapabilityAdapters.Execution` | **Duplicate tool schema**: `MCPAgentControlToolProvider.agentSessionLinkTool()` hand-declares the entire 16-op description and `inputSchema` independently of `MCPDomainCanonicalToolDefinitions.swift`! *(By contrast, `becomeOverseerTool()` at lines 32–33 reads `MCPDomainCanonicalToolDefinitions`, then runs `JSONDecoder().decode(JSONSchema.self, from: JSONEncoder().encode(definition.inputSchema))` to bridge schema types.)* |
| 3 | **MCP Tool Service (`Infrastructure/MCP/Agent/AgentSessionLinkMCPToolService.swift`)** | `[String: Value]` + `MCPRequestMetadata` | Validated op parameters + `AgentSessionLinkListCursor` + `DomainAgentSessionLinkEndpointIdentity` (via `ObserverEndpointResolver` closure) | Per-op key validation & untyped `Value` parsing (1,887 LOC across 2 files) |
| 4 | **Bridge & Window Host (`Features/AgentMode/Runtime/SessionLinks/AgentSessionLinkRuntimeBridge*.swift`)** | Endpoint identity + parsed op params | Calls `DomainAgentSessionLinkAuthority` (`actor` -> `DomainAgentSessionLinkLease`, `DomainAgentSessionObservationSnapshot`) AND `AgentSessionLinkEndpointHost` (`WindowStatesManager+AgentSessionLinks`, 66 methods) AND `AgentSessionLinkExecutionRuntime` (20 files) -> Bridge outcome enums (`SendOutcome`, `StopOutcome`, `QueueOutcome`, `AgentSessionLinkModelOutcome`, `AgentSessionLinkInteractionResponseOutcome`) | **Triple translation**: Domain authority models -> Bridge/Runtime outcome enums -> Renderer payloads. Also typealiases 8 bridge outcome types in `AgentSessionLinkRuntimeBridge.swift` lines 27–34 (`AgentSessionLinkSendOutcome`, etc.). |
| 5 | **Wire Renderer (`Infrastructure/MCP/Agent/AgentSessionLinkResponseRenderer.swift`)** | Domain snapshots + `AgentSessionLinkPendingInteractionInspection` + outcome enums | `[String: Value]` (726 LOC) -> **re-encoded via `JSONEncoder().encode(value).count`** (lines 90, 103–105) solely to enforce 64 KiB / 20 KiB byte budgets -> mutated `Value.object` with `pending_interaction` / `respond_hint` / `untrustedContentNotice` -> JSON-RPC response | **Double serialization**: constructs `Value` dictionary, encodes to JSON bytes to measure size, mutates dictionary, then MCP transport encodes `Value` to JSON bytes again. |

---

### B.3 Duplicate DTOs, Schemas, and Wrappers Targetable by Phase 4C-2

| Category | Concrete Evidence in Tree | Why It Exists Today | Collapse Action in 4C-2 | Est. LOC Savings |
| --- | --- | --- | --- | ---: |
| **1. Hand-duplicated tool schemas & `JSONEncoder`/`JSONDecoder` schema round-trips** | `MCPAgentControlToolProvider.agentSessionLinkTool()` duplicates `MCPDomainCanonicalToolDefinitions`; `becomeOverseerTool()` (line 33) encodes `definition.inputSchema` to JSON and decodes back to `JSONSchema.self` because `RepoPromptDomainRuntime` and `Ontology`/`MCP` use different schema types. Pattern repeats across `WindowTools/MCP*ToolProvider.swift` (32 files, 12,022 LOC). | `RepoPromptDomainRuntime` was extracted without depending on `Ontology` (`JSONSchema`), so every `WindowTools` provider either re-declares the schema in `JSONSchema` or JSON-round-trips it. | Provide a single deterministic `DomainToolSchema -> JSONSchema` converter in `RepoPromptMCPServer` or `AppShared` and generate all `WindowTools` `Tool` descriptors directly from `MCPDomainCanonicalToolDefinitions` (deleting hand-duplicated descriptions/schemas). | **~1,500–2,500 LOC** |
| **2. Double-projected `ToolResultDTOs` & `MCP*ToolProjection` wrappers** | `ToolResultDTOs.swift` (982 LOC + split extensions), `MCPReadFileToolProjection.swift` (constructs `ReadFileReply` twice via `makeBaseReply` + `projectReply`), `MCPGitToolProjection.swift`, `MCPAppFileReadResult`. | Incremental Phase 2/3 migration left intermediate DTO namespaces (`ToolResultDTOs` comment lines 7–9: *"avoids name collisions with existing private structs in MCPServerViewModel during the migration phase"*). | Construct `ReadFileReply` once with optional `worktreeScope` / `displayPath` directly from `WorkspaceInteractiveReadProcessor`; unify `Domain*` read/result DTOs with `ToolResultDTOs` and retire migration-era intermediate structs. | **~1,200–2,000 LOC** |
| **3. Parallel Headless vs. App Read Paths** | `MCPDomainHeadlessFileReader.swift` (258 LOC) vs. `MCPFileToolProvider.swift` (1,160 LOC) + `MCPReadFileToolProjection.swift` (64 LOC) + `MCPWorkspaceFileRead.swift`. | Headless M3 read path (`RepoPromptDomainRuntime`) was built independently of `WorkspaceFileContextStore` / `MCPFileToolProvider` (`RepoPromptApp`). | Share one bounded line-slicing & UTF-8 text-read core in `RepoPromptFileSystem` / `RepoPromptWorkspaceContext`; keep only app auto-selection side effect in `MCPFileToolProvider`. | **~400–700 LOC** |
| **4. `MCPAppPhysicalCapabilityAdapters` closure-bag proliferation** | `MCPAppPhysicalCapabilityAdapters.swift` (463 LOC) + `MCPFileToolProvider.ReadAuthority` -> `ContentReadAuthority` re-packing + `AgentRunMCPToolService.StartRun` 13-arg closure + `MCPAppToolBinder.swift`. | Created during M4/M6 so `WindowTools` would not import `MCPServerViewModel` / `WindowState` directly. | Once 4C-1 exposes single-owner runtime services in `RepoPromptAgentRuntime` and `RepoPromptWorkspaceContext`, replace multi-layer closure bags with 3–4 narrow typed protocol seams (`WorkspaceReadCapability`, `AgentExecutionCapability`, `OversightCapability`). | **~1,500–2,500 LOC** |
| **5. `ServerNetworkManager*` & `MCPServerViewModel*` residual app-layer glue** | `Sources/RepoPrompt/Infrastructure/MCP` root (42,158 LOC) + `ViewModels/` (18,130 LOC) = **60,288 LOC**, despite `RepoPromptMCPServer` (7,865 LOC) already existing as an app-free target. | Transport/admission moved to `RepoPromptMCPServer`, but run-catalog observation (`ServerNetworkManager+RunCatalogAndOverseer.swift`, 1,481 LOC), tool-call routing (`ServerNetworkManager+ToolCallHandler.swift`, 1,735 LOC), and formatting (`ToolOutputFormatter*`) remained in `RepoPromptApp`. | Move pure JSON/text wire formatters (`AgentSessionLinkResponseRenderer`, `ToolOutputFormatter` pure helpers) and run-catalog routing state into `RepoPromptMCPServer` / `RepoPromptDomainRuntime`, eliminating redundant `[String: Value]` <-> app-struct conversions. | **~2,000–3,500 LOC** |
| **Total 4C-2 / MCP Stack Potential** | | | | **~6,600–11,200 LOC** |

---

## Part C: Prioritized, PR-Sized Follow-Up Plan

Each slice below is sized as an independent, reviewable PR with explicit upstream dependencies (`4B`, `4C-1a/b/c`, `4C-2`) and zero speculative deletions.

| Priority / Slice | Scope & Concrete Changes | Dependencies | Maintainer Approval Needed? | Est. Net LOC Impact |
| --- | --- | --- | --- | ---: |
| **S1 — MCP Canonical Schema Converter (zero-behavior-change win)** | Add one deterministic `MCPDomainToolSchema -> JSONSchema` converter; replace `JSONEncoder`/`JSONDecoder` schema round-trips and delete hand-duplicated `Tool` descriptions/schemas in `MCPAgentControlToolProvider` and other `WindowTools/MCP*ToolProvider.swift` files so `MCPDomainCanonicalToolDefinitions` is the single source of truth. | **None** (can land before or as the opening PR of **4C-2**) | No (pure deduplication; schema golden tests pin byte-equivalence) | **−1,500 to −2,500 LOC** |
| **S2 — Oversight Dead/Legacy Pruning Batch (maintainer-gated)** | After maintainer review of §A.4 items 1, 2, 10, 12: retire unused `AgentOversightColourAssignment`/`AgentOversightPalette` (if confirmed unreferenced), remove legacy `delegations`/`compose_tab_batch` decode shims (if upgrade window closed), and unify `AgentSessionLinkAutoWakeDiagnostics` into `RepoPromptInstrumentation`. | **None** (independent of 4C) | **Yes** (explicit sign-off per row in §A.4) | **−450 to −700 LOC** |
| **S3 — Single-Pass `ReadFile` / `ToolResultDTOs` Projection & Read Core** | Collapse `MCPReadFileToolProjection.makeBaseReply` + `projectReply` into one single-pass `ReadFileReply` builder; eliminate `ReadAuthority -> ContentReadAuthority` re-packing in `MCPFileToolProvider`; unify bounded UTF-8 slicing between `MCPDomainHeadlessFileReader` and `WorkspaceInteractiveReadProcessor`. | **4B-1/4B-2** (settled `RepoPromptWorkspaceContext` / CodeMap boundaries); part of **4C-2** | No (behavior-preserving) | **−1,200 to −2,000 LOC** |
| **S4 — Pure Wire Renderers & Formatters into `RepoPromptMCPServer`** | Move `AgentSessionLinkResponseRenderer` (726 LOC) and pure `ToolOutputFormatter` formatting functions into `RepoPromptMCPServer` / `RepoPromptDomainRuntime`; avoid double `JSONEncoder` measurement by measuring UTF-8 size once at serialization or estimating before encoding. | **4C-2** (after S1/S3) | No | **−800 to −1,500 LOC** *(plus ~1,500–2,500 LOC shifted out of `RepoPromptApp`)* |
| **S5 — Collapse `PreparedAgentSessionRuntimeRegistry` & Window-Scanning Endpoint Host** | Once **4C-1b** establishes a single-owner session host registry in `RepoPromptAgentRuntime`, replace the 66-requirement `AgentSessionLinkEndpointHost` protocol and `WindowStatesManager+AgentSessionLinks.swift` with direct runtime-registry lookups + a ~6-method UI presentation delegate. | **4C-1a** (provider coordinators), **4C-1b** (single-owner session host in `RepoPromptAgentRuntime`) | No (preserves all four disjoint owners and exact-grant invariants) | **−2,400 to −3,000 LOC** |
| **S6 — Collapse `AgentSessionLinkRuntimeBridge` + `AgentSessionLinkExecutionRuntime` Indirection** | Move `AgentSessionLinkExecutionRuntime` (+Send/+Steer/+Compact/+Stop/+Model/+Wake*) into `RepoPromptAgentRuntime` calling the canonical session host directly; retire the 14-closure `Commands` struct and thin `AgentSessionLinkRuntimeBridge*.swift` from 9 files (9,165 LOC) down to ~4–5 focused runtime coordinators (~4,500 LOC). | **4C-1b**, **4C-1c** (`AgentModeViewModel` presentation cutover), **S5** | No (requires full SessionLinks regression suite green) | **−4,500 to −6,500 LOC** *(plus major reduction in `RepoPromptApp` lines & `tests_testable_import_app_files`)* |
| **S7 — Collapse `SessionAdminWindowsHosts` & `MCPAppPhysicalCapabilityAdapters` Closure Bags** | Replace `SessionAdminWindowsHosts.swift` (1,219 LOC), `AgentModeViewModel+SessionAdmin.swift` (917 LOC), and `AgentRunMCPToolService`'s 13-arg `StartRun` closure with direct calls to `RepoPromptAgentRuntime`'s session host and 3–4 narrow typed capability protocols. | **4C-1b**, **4C-1c**, **4C-2**, **S5** | No | **−2,000 to −3,200 LOC** |
| **S8 — Policy-Gated Oversight Feature Simplifications (optional, per maintainer verdict)** | Separately evaluate and—only if explicitly approved—simplify or retire high-maintenance niche features from §A.4: (a) Codex catalog repair after validating `tools/list_changed` on Codex `0.170.0`, (b) unify Claude proactive wake compaction with `self_compact`, (c) narrow or retire `AgentSessionLinkReadOnlyApprovalPolicy`, (d) simplify quiet routine settlement (`self_noop` UI-only collapsing vs. full debt/proof ledger). | **S6** (easier after bridge collapse); independent maintainer decision per sub-item | **Yes** (explicit product/security sign-off per item) | **−1,000 to −4,500 LOC** (depending on approved scope) |

### Summary of Projected Impact

- **Pre-4C / Early 4C-2 (S1–S4):** **~3,950 to ~6,700 LOC** direct reduction plus cleaner canonical schema/formatter boundaries, with zero architectural risk to oversight invariants.
- **Post-4C-1 Core Collapse (S5–S7):** **~8,900 to ~12,700 LOC** removed from `RepoPromptApp` (`AgentSessionLinkRuntimeBridge*`, `AgentSessionLinkEndpointHost`, `WindowStatesManager+AgentSessionLinks`, `SessionAdminWindowsHosts`, `AgentSessionLinkExecutionRuntime` closure wiring, and `MCPAppPhysicalCapabilityAdapters`), plus a major drop in app-coupled `@testable import RepoPromptApp` tests as SessionLinks tests move to `RepoPromptAgentRuntimeTests`.
- **Optional Maintainer-Approved Feature Simplifications (S8):** **~1,000 to ~4,500 LOC** additional reduction in high-complexity niche oversight features.
