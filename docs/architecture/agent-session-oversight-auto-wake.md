# Agent session oversight: presentation, lifecycle, and Auto-wake

Cross-session oversight lets one Agent session (the **observer**, also called the **overseer**) watch others (the **targets**)
through a user-granted, directional, revocable link. When a target's lifecycle status changes or the
target purposefully requests attention, RepoPrompt may start an automatic follow-up turn on the
observer — an **Auto-wake** — so the model learns about it without its user having to ask.

This document covers the parts that are easy to break because their invariants are enforced in one
file and depended on in another. The [`agent_session_link` definition](../../Sources/RepoPromptDomainRuntime/CanonicalToolDefinitions/MCPDomainCanonicalToolDefinitions+AgentsAndHistory.swift)
describes the tool contract a model sees. [AgentSessionLinkPrompts.swift](../../Sources/RepoPromptAgentRuntime/SessionLinks/AgentSessionLinkPrompts.swift)
provides the model guidance. For choosing child versus managed-lane control, binding recovery,
exact prompt decisions, and validation receipts, see [Agent orchestration guidance](agent-orchestration-guidance.md).

## One request, one exact-target approval

`become_overseer {session_id: "<exact UUID>", message: "say hi"}` is the bootstrap entry
point for the natural-language request “oversee session X”. `message` is optional. It requests
`observe`, `control`, and `restructure` together, for the caller and **only that exact target**
(no descendants or unrelated sessions). Activation and tool arguments are not consent. The
existing app-owned approval card remains the only grant boundary. A compatible live/restored
exact-target grant can be reused without another card. Identical requester/target/task retries reuse
an in-flight continuation or one finished within 30 seconds, even if the client supplies a new key;
later deliberate repeats can start a fresh task. The tool is not advertised as idempotent. No-argument
activation deliberately permits discovery for an otherwise eligible inbound-only session, but grants
neither a scope nor an outbound link.

A saved requester notice whose provider start fails retains its existing row and retries only start,
up to five retries with 1/2/4/8/16-second backoff. An exhausted retry budget leaves a visible error;
it never duplicates the row or silently claims the requester resumed.

The old bootstrap response unconditionally instructed the agent to wait for its next turn.
RPCE already advertises `tools.listChanged` and emits `notifications/tools/list_changed`, but a
client's catalog refresh is not the continuation mechanism. The bootstrap now carries the task
through the real approval transition into the ordinary administration front door, production
saved-target preparation, link authority, and exactly-once managed-steer ledger. This path does
not need a second provider tool to appear mid-turn or another user utterance. Approval, denial,
revocation, dispatch and target status use the existing app-owned requester-resume path.

Preparation point-reads the exact saved session UUID in the known workspace catalog, then uses
`session(for:)` and `ensureSessionReady(reconnectActiveProviders: false)` for only that payload.
Historical sessions, stashed tabs and inactive/unloaded workspaces use a nonvisual session owner:
ordinary runtime/MCP composition with a borrowed, single-carrier workspace projection, not an
NSWindow or another saved window. Its workspace manager cannot persist UI placement. It never
changes the real carrier's active session, stash, active workspace, selection or focus, and never
starts a provider merely to prepare or link. It shares the visible owner's live API-settings object;
its prompt composition does not reload stored connection flags over that live owner. Disconnects
and reconnects remain authoritative at the unchanged provider-start availability fence.
A projection is not a second physical carrier claim;
the real saved identity, provenance, ambiguity, deletion, binding and consent fences still apply.

Authority and UI ownership have separate lifetimes. Revocation and deletion cancel and retire the
runtime. Switching another chat, unstashing or closing the source window does not cancel a managed
run or discard a live-consent link. A closing window transfers the exact witness to the already-bound
private owner. Its live API-settings subscriptions are process-leased until the final managed owner
settles; window close cannot tear down that shared source prematurely. An idle user visit settles
its payload before handing off to the visible binding. When the sidebar or Overseer opens an active
carrier in the current workspace, a live child or a saved session on an independent host opens
in the Agent pane. The pane reads transcript values and routes text, Stop and pending questions
through the exact writer. It never attaches another command presenter. Delegation approvals
remain with the requesting window. Historical, stashed and cross-workspace reads can show a
read-only transcript with the provider, model and effort.

After a retained run settles and releases control, a visible reader can retire the old host
through the existing visit transaction. It resolves the selection again after release. A peer
that acquired the session remains its only writer. Window-local text follows the exact workspace,
tab and session through that change. Local restoration merges it with the hydrated composer.

Two windows may open the same workspace. A saved tab is evidence of a session binding.
Only the current writer for that binding can own provider dispatch, persistence, approvals and
oversight. Agreeing workspace copies count as one identity. Conflicts fail closed. Command
Center and session links resolve the live presenter by workspace, tab and session, including
after asynchronous restore. An explicitly scoped MCP request keeps its window boundary.

A second window can display an idle or streaming chat through an independent value projection.
Its editor keeps a separate draft and submits through the exact writer’s composer claim.
Switching tabs or workspaces, closing the reader, or replacing the writer invalidates that
capability. After the original presenter closes, Continue Here adopts the retained host through
the workspace adoption transaction. Other tabs remain usable throughout. Only focus-or-open
navigation waits for another navigation to the same workspace. New Window and each saved
restore slot retain their own identity.

Scoped exact-target saved intents restore through targeted preparation before missing-target
classification; ordinary unscoped links do not eagerly construct background window compositions.
The reconciliation pass holds temporary ownership through establishment's actor hops and releases
it on every exit, so cleanup cannot retire the prepared runtime before the link commits.
Quit withdraws nonvisual routes and joins teardown under a two-second total budget; an unsettled
write or provider teardown is never described as completed or durable. No unrelated session is
hydrated. Missing, ambiguous, changed or unreadable saved state has a precise reason code rather
than instructions for the agent to select a target.

The target provider starts only for an actually requested message. Each event-driven watch wait is
bounded to 60 seconds, but the app-owned continuation rearms while the assigned task is unfinished.
It delivers one terminal result and stops on completed, failed or cancelled status, revocation,
deletion or shutdown. Timeouts renew the watch silently. A pending interaction resumes the requester
without abandoning the final result. The original tool call receives delivery confirmation directly
when it waits for dispatch. After a pending approval response or cancelled wait, the app sends that
confirmation asynchronously. Cancellation releases the pending wait; no polling timer survives teardown. No target text is embedded in an app-authored
authority notice, and pending security approvals are never inferred from a managed task.

Exact-target links persist their source scope ID with their ordinary intent. The scope owner
publishes a read-only live-consent fence to link authority; leases, cursors and sends fail closed
immediately when that specific scope ends, including during asynchronous cleanup or restoration.
Valid committed scope/link rows restore normally. Failed continuity writes retain their existing
honest pending/failed receipts; this flow does not strengthen a failed write into crash durability.

## Delegation scope ending evidence

Scope endings are app-owned diagnostic facts, not another authority. `scope_status` includes an
`ending` object for known ended grants: `reason`, optional `at`, `initiator`, optional
`actor_session_id`, `originating_scope_id`, and `originating_session_id`. Reasons are
`user_revoked`, `grantee_released`, `session_deleted`, `expired`, `full_access_disabled`,
`full_access_reconciled`, and `historical_unknown`. Explicit settings changes differ from a lazy
full-access reconciliation. A cascade keeps its initiating scope/session, not an invented child actor.
MCP actor/deleted-session identifiers are disclosed only when they identify the caller's grantee;
the user-facing monitor resolves session display names instead of presenting raw UUIDs.
`at` is when the owning transition was materialized, including recovery after an offline expiry;
the grant's `expires_at` remains the scheduled deadline. Historical tombstones lacking evidence
report an unknown initiator and no fabricated time. Existing history cannot explain the original
unexpected ending retroactively.

Ending evidence and the irreversible terminal identity share a continuity transaction. The first
ending wins across later release/revoke calls, ancestor cascades, and operation retries. A terminal
row wraps its original grant bytes for diagnostic status after restart; it is never reactivated.
Old readers already ignore terminal payloads, and live grant payloads/schema are unchanged.
Descendants known only to storage are terminalized in the same recursive transaction and inherit
the initiating evidence. Explicit child transitions are written deepest-first to preserve their
own evidence before an ancestor cascade. Session deletion also covers unloaded grants with the
runtime's exact evidence, including its injected clock, typed `deletion_origin` (`user_ui`,
`agent_cleanup`, `mcp_client`, `automatic_discard`, or `unknown`), and `file_removed` when known.
Unspecified callers default to `unknown`, never the user. Real UI deletion commands explicitly set
`user_ui`; MCP `close_tab` and external `cleanup_sessions` set `mcp_client`, retaining a routed agent
caller when proven. `initiator` is `agent` for a proven routed caller, `mcp_client` for an external
client, and `unknown` when provenance is absent. Legacy `compose_tab_batch` evidence identifies a
mechanism, not a human actor, and now reports an unknown initiator. Keyboard close currently stashes
rather than deletes a chat, so it does not produce a deletion ending.
Already-absent files still commit a deletion fence; `file_removed: false` distinguishes that path.
Agent cleanup retains its routed caller ID internally. Malformed optional evidence falls back to a
plain deny tombstone rather than blocking the durable revocation queue.

The monitor and per-grantee MCP history expose the latest 16 endings (dated entries first, UUID
ascending as a deterministic tie-break). The runtime caches the per-grantee projection rather than
decoding all history on every status/render. Only this 16-item projection is bounded: the backing
`scopeEndings` map and persisted terminal rows remain unbounded; retention pruning is deferred.
Restore-time drops in `recoverContinuity` and `reactivate` (deleted sessions, orphan grants, invalid
children) still record no ending evidence. These are remaining observability gaps, not explained
endings. A scope-owner deadline now materializes live expiry without a later query; authority checks
still enforce wall-clock expiry independently if deadline execution is delayed.
`record(id:)` remains authority-only; only status uses
`statusRecord(id:)` to project persisted history. MCP status remains caller-owned; knowing another
scope UUID does not authorize reading its historical details. Scope status also reports continuity
save state: a failed write still denies authority immediately in this process but must not claim
that either the ending evidence or denial survived a crash. Shutdown itself is not revocation;
compatible saved grants can restore. Mixed-profile legacy descriptions remain preserved for
explicit user review rather than being represented as revoked grants. Guardrail admission or
membership-proof failure refuses the operation and does not itself end its scope.

## Four owners, deliberately disjoint

Nothing here has a single god object. Confusing these four is the most common way to introduce a
defect in this subsystem.

| Owner | Responsibility | Where |
| --- | --- | --- |
| Link authority | Grants, capabilities (including default management), generations, cursors, revocation. Process-memory. | `DomainAgentSessionLinkAuthority` |
| Passive reducer | The canonical observer-local queue: first-to-final coalescing of target status edges plus separate, non-lossy attention occurrences. Owns no authority and performs no delivery. | `AgentSessionLinkPassiveStatusNotices` |
| Claim / receipt | The immutable rendered batch a provider was actually sent, including exact attention occurrence identities, and what that provider's acceptance therefore acknowledges. | `AgentSessionLinkPromptContext` |
| Wake coordinator | Temporary admission policy: may this lane start an automatic turn *right now*? | `AgentSessionLinkExecutionRuntime+Wake` |

`AgentSessionRuntimeStore.Scope` retains the link executor and its actual inventory/hold/claim storage.
The VM forwarding methods and `_modify` accessors refer to that same owner; they do not copy its maps.
Auto-wake and periodic scheduling execute there too, preserving the four authorities above.
Presentation labels and refreshes are optional. Canonical endpoint admission, run start, provider-switch
commands, self-compaction settlement and composer claims remain required composition inputs. The
legacy app adapter still supplies those inputs; this relocation alone does not make the saved-session
execution host independent of windows.

Claude Code proactive compaction runs inside the existing wake producer, before it reserves any
prompt claim. This applies to automatic idle lane updates (including attention) and periodic wakes,
not `Wake now`, waiting continuations, or local sends. The threshold defaults to 80% of the
provider-vouched effective window, with an earlier trigger if the bounded wake and output reserve
would not fit. The context pill shows measured pressure. Billing totals, restored counts, and
unverified windows never qualify. The session's existing save keeps one spent reservation per
provider conversation, shared with provider-initiated compaction boundaries. Only verified low load
(at most 60%, with room for the reserve) rearms that episode; a fresh conversation with its own
live measurement has its own budget. A process restart or new lane fingerprint cannot rearm it.

This path sends only native `/compact` against the same live Claude controller. It cannot start a
replacement process, interrupt a turn, acknowledge a lane batch, or consume a staged handoff. A
successful drained command with a compact boundary re-enters wake admission; an absent
post-compact measurement is not reported as headroom. An unverified compact, or a result that still
shows high pressure, withholds that wake attempt without consuming the notices. This is not a
context-exhaustion hold: future eligible wakes still use their ordinary policy.

The lane board is derived data in the existing passive observation pipeline, not a fifth owner. The target view model combines its own run outcome, stamped failure reason, send-readiness blockers, and a current child-session census into the observation snapshot; the runtime bridge publishes that snapshot through link authority, and `poll`/`wait` render it. A board change can advance the existing `wait(until: "change")` cursor, but it creates no new status or attention edge for the passive reducer, changes no Auto-wake admission rule, and persists no board state.

Existing managed-link status and attention rows also carry cached `context_used_percent`,
`context_count_confidence`, `run_outcome`, `has_pending_interaction`,
`direct_helpers` (total direct children) and `direct_running_helpers` (in flight). Missing context figures/confidence and unavailable child censuses are
rendered as `unknown`, not zero; a known empty census renders zero direct running helpers. A
workspace-mismatched or unbuilt census is unavailable. These are the accepted observation's cached
facts, not fresh telemetry, interaction details, a context-change wake, or a compaction/liveness
notification guarantee. For nonempty censuses, the board reports running, finished and total counts.
Managed polls include up to 50 direct children, idle first by ascending last activity, then running,
with a count of omitted rows when truncated. Counts and rows exclude idle stashed children before
truncation. A composed session or a running writer stays visible. Until committed tab membership is
available, the census is unknown. Independent hosts share a workspace census across presenter changes. Child names, IDs and activity timestamps are cached detail and never advance
the change cursor. A census-availability-only publication refreshes
private cached state and its source high-water mark, but does not advance public change sequences,
notify change waiters, or signal send readiness. Full internal value equality still distinguishes it.

This supplemental metadata refreshes pending rows without advancing status/attention occurrence
identity, status timestamps, receipt cutoffs, or the wake fingerprint. An older accepted receipt may
settle the row even if newer cached decoration was not delivered: decoration is not separately owed
content. Both row kinds share the existing renderer and its byte budget. Only rendered managed rows
contribute exact Manage requirements to the immutable claim. Existing consent, capability-elevation,
and link-revocation fences are rechecked at physical handoff, including after asynchronous proof;
withdrawal discloses no managed bytes and acknowledges no receipt. After a managed proof suspension,
pending batches are reclaimed against the complete current inventory (including watch-only rows) and
observer eligibility. Already accepted recovery instead preserves its immutable bytes under the existing
reuse contract. All provider adapters recheck their existing ownership, Stop, and route fences after
proof regardless of whether the claim includes local-input decoration.

`wait` accepts returned `wait_cursor` strings directly in `cursors`, without a separate session ID
list. Existing `{session_id, cursor}` records remain valid and may be mixed with strings. The link
authority resolves each opaque string only within the current caller's exact outbound grants;
the string supplies no authority. The normal capability, lease, consent, and cursor-generation
checks still apply. Unknown, expired, or foreign handles cannot select another caller's target.
Explicit `session_id` and `session_ids` calls remain supported, and supplied cursor targets must
agree with that selection.

## Passive retained user-input excerpts

Optional excerpts decorate only the status `<change>` rows already selected by the baseline
renderer. They do not create status edges, attention, wakes, or a second passive queue. The target's
bounded sixteen-record index is a retained-data projection, not a fifth oversight owner. Only an
exact, positively identified local-composer row receives the optional persisted `localComposer`
origin after its retained-versus-rollback decision; legacy, API, and text-only reconstructed rows
remain unknown. Typed retained copies preserve provenance but are not fresh input events.

The existing passive reducer owns process-local exact-link/index-epoch frontiers. New, restored,
relinked, newly Read-authorized, or temporarily unavailable lanes baseline at the current high-water;
there is no historical catch-up. Claims harvest only baseline-selected targets, freeze the newest
four candidates per session, and retain both unchanged baseline and optional decorated fragments.
The escaped markup delta, including truthful omission counts, is at most 4,096 bytes per dispatch;
the conditional guidance is separately bounded to 50 repository-estimator tokens. Full sanitized
messages at or below 600 Swift Characters use `user_input`; longer ones use `user_input_excerpt`
with exact first-400/last-200 graphemes and true kept/full counts. Both slices intersect the existing
Read byte-bounded prefix; no tail beyond Read is disclosed.

Read authorization is batched at the final provider-input boundary, without minting a public cursor.
After the authority await, existing route/Stop/ownership fences and synchronous claim, content, and
captured-frontier checks must still pass. Missing or stale optional proof selects only the unchanged
baseline, never a new wake refusal. Authorized handoff consumes the range synchronously immediately
before provider invocation; ordinary membership/status/attention receipts still wait for their
existing provider-acceptance signal. A transport failure after possible handoff deliberately loses
optional input rather than exposing it twice. Accepted/auth/transport retry is baseline-only. This
is at-most-once exposure within an observer incarnation, not durable or exactly-once delivery.
MCP schemas/results, public observations/cursors, guidance revisions, settings, UI, attention,
compaction, echo policy, and all wake admission decisions remain unchanged. Alpha/Delta dogfood is
a separate user-performed gate, not an automated launch or readiness claim.

## Delegation scopes (amendment)

A **delegation scope** is durable, user-granted authority for one overseer session to act on many
sessions without per-item prompts (the agent-only `session_admin` tool). It sits **beside** links,
not in place of them: links remain the per-pair transport for cursors, passive notices, and
Auto-wake; a scope is the authority to act across its members.

| Invariant | With scopes |
| --- | --- |
| Grants are created only by explicit user action | Still true for scopes: a scope is created only by the user's approval card (`request_scope`) or by attenuation of a scope the user granted. Links may additionally be created **inside** a user-granted scope by its grantee. |
| Management never chains (A→B→C gives A nothing over C) | Still true for links. Authority over C comes only from C being a member of A's scope, never from chaining links. |
| Restricted grants are never upgraded | Still true. A scope neither mutates nor upgrades a link's capabilities; a link created under a scope carries capabilities within the scope. |
| Four disjoint owners | Unchanged. The **scope authority** (`DomainDelegationScopeAuthority`, held by `DelegationScopeRuntime`) is an authority *input*, not a fifth owner of link state, notices, claims, or wake policy. Any future descendant-prompt notice enters only through the passive reducer; any wake-policy change lives only in the wake coordinator. No transport-level dampers. |
| Snooze suppresses admission, never delivery | Unchanged. Scope approval cards and batch confirmation cards never pass through the oversight transport. |

Rules that hold the scope design together:

- **Membership is projected, never argued.** `DelegationMembershipProjector` computes membership
  proofs from persisted provenance (`parentSessionID`, `createdByOverseerSessionID`, and the
  mutable `organizationalParentID`, which wins when set) and presents them to the authority, the
  same way link leases are presented. Tool arguments only name targets.
- **One authority check.** `DomainDelegationScopeAuthority.authorize` runs, in order: scope live
  (grantee, active, unexpired, generation), capability held (target-independent, so checked first
  and it cannot probe membership), membership proofs valid for the scope *and every ancestor* (an
  attenuated scope never reaches beyond its parents), guardrails (whole-subtree counts across the
  scope chain), batch confirmation (an approved card authorizes one application). Each target lease is then
  re-bound by `DomainAgentSessionOperationAuthorizer` to the exact operation, caller, and target
  under the `.delegationScope(scopeID, generation, capability)` basis.
- **Uniform denials.** Only `scope_capability_missing`, `scope_guardrail_exceeded`, `scope_expired`,
  `scope_revoked`, `confirmation_required`, `confirmation_mismatch` (with the approved item IDs),
  and the per-item `requires_control` are caller-visible, and each only after the caller is known
  to be the scope's grantee. Unknown scopes, non-grantees, non-members, and unresolved callers all
  receive the existing uniform "not available / not found" text.
- **Cards bind arguments.** A batch card is bound to the scope generation, operation, item set,
  idempotency key, and a canonical digest of the call's other arguments. Changed arguments under
  the same key conflict instead of riding the approval, and an approval applies once.
  Worktree-release rows also freeze the selected worktree IDs: a changed selection refuses before
  application, and the host's mutation predicate fences the complete starting binding set across
  suspensions. An explicit `worktree_id` card shows only that selected effect.
- **Scopes are keyed by session, not by incarnation.** Unlike link grants, a scope is durable and is
  granted to a session UUID, so every live incarnation of that session (for example the same session
  open in two windows) holds it. The caller is still resolved only from exact server-owned run
  routing, and the grant card is bound to the requesting tab *and* session (a session change
  cancels it).
- **The user can always revoke.** The oversight popover lists every active delegation with a Revoke
  control; revocation is immediate (generation bump), cascades, and is durable through a tombstone.
  Deleting a session revokes every scope granted to or rooted at it.
- **`.allSessions` scopes** hold only `observe`, `organize`, and `restructure`. They can `retire`
  (stop + release + archive) idle or finished members, which needs `organize` + `restructure`;
  stopping a running (or unknown-state) member additionally needs `control`, so such members are
  reported per item as `requires_control` and never stopped. The requirement depends on the target's
  app-presented run state and is never granted implicitly.
- **`destructive` is a reserved flag.** No operation requires it. `retire` and `worktree_release`
  (unbind + mark stale, needs `worktree`) always raise a batch card regardless of the threshold.
- **Human-only stays human-only.** Deleting sessions, removing or pruning worktrees, keys and
  providers, permission modes, MCP approvals and server control, settings writes, app quit/update,
  and handoff instructions are not capabilities. `agent_manage.cleanup_sessions` refuses the scope
  basis outright.
- **Revocation is a generation bump.** Revoking, releasing, or expiring a scope cascades to every
  attenuated descendant and stops authority immediately. Sessions keep running. Independent
  user-created links stay until released; a link created by the exact-target bootstrap carries its
  source scope ID and cannot outlive that scope's consent.
- **External MCP is untouched.** `session_admin` is policy-gated (`agent_session_admin`), granted by
  no static profile, recomputed live per `tools/list` and `tools/call` only for an exactly routed
  Agent Mode run (live scope, or orchestrator/overseer for `request_scope`), never advertised or
  admitted for administrative principals, and fails closed in direct-headless. Explicit zero-link
  overseer opt-in (toolbar or `become_overseer`) enables scope requests without creating a scope or
  link. Retiring that incarnation-local opt-in or disabling the oversight tool family removes this
  opt-in-only discovery eligibility; an independently user-approved durable scope, bare orchestrator
  policy, or exact outbound link keeps its own eligibility.

- **Archive is state-dependent, like retire.** Archiving stashes the session's tab, which cancels a
  live run and its pending prompts, so an idle target needs `organize` while a non-idle (running,
  waiting, or unknown-state) target needs `organize` + `control`; without `control` it is reported
  as `requires_control` and left alone. Undo of `unarchive` is authorized as `archive`. Run state is
  aggregated across every window and re-checked at commit time: each target is stashed separately
  with `lease current && (idle || scope chain holds control)` folded into that stash's
  mutation-context check, which the stash evaluates after its own preflight suspension and
  immediately before it commits. `retire` re-checks the same condition after its inventory read,
  before each unlink, and at stash commit; a target that fails it is neither unlinked further nor
  archived.
- **Release goes through the link owner.** `session_admin release`/`retire` unlink only links whose
  other endpoint is also a scope member, and only through the bridge's `stopMonitorLink`, so the link
  authority keeps sole ownership: durable-intent removal and Auto-wake target cleanup happen inside
  that path. Durable intents with no live link are reported (`dormant_intents`), never removed by a
  scope. Inventory reads links through `oversightInventory()` (live links plus durable intents) and
  grants nothing.
- **Batch cards apply on approval.** `AgentSessionAdministrationFrontDoor` keeps the exact request
  behind each card and, when the user approves, applies it with identical arguments narrowed to the
  ticked items (so the arguments digest the card is bound to matches); the outcome is reported by
  `confirmation_status` (`applied_result`). The core is the only claimant: every supplied card is
  claimed with `beginApplying` and settled with `finishApplying`, including when unticking brought
  the batch to or below the threshold, so a successful application always ends `applied` and a
  failed one (a thrown error, or a handler result that refuses the whole batch with a top-level
  `denied`) returns the card to `approved`. A wholly refused `worktree_release` (`not_applied`)
  likewise keeps its approval for retry. Retire retains its existing single-use no-op and partial
  receipt contract. Per-item refusals inside an applied or partially applied batch consume it. Undo tokens are
  re-authorized as the original operation over the original targets at redemption.

Structural operations (Milestone 1, Lane C) keep those rules. They register through the same front
door, so their cards apply on approval too; each handler's `preflight` runs before a card is raised,
before an approved card is claimed, and in `preview`, so a structurally refused call never reaches
the user's card.

- **Links under a scope.** `link`/`unlink` go through the bridge's ordinary durable Add/Stop, so
  link authority stays the sole owner. A scope only mints links its own grantee observes
  (`observer_must_be_caller`); `unlink` needs both endpoints to be members (management never chains).
  A new link's capabilities must be within the scope's ceiling (`poll`/`wait`/`read` need
  `observe`; `send_when_idle`/`manage` need `control`). The bridge mints only the default managed set
  and durable intent restores it as such, so a scope without `observe` + `control` cannot create a
  link at all. An existing link is reported as-is and never upgraded.
- **Delegated Add re-proves its scope inside the link owner.** A caller-side check before
  `addMonitorLink` cannot cover the Add's own suspensions, so `link` calls
  `addDelegatedMonitorLink` with exact endpoints and an `AgentSessionLinkDelegatedAddAuthorization`
  (lease current, target and observer still chain members). The shared durable Add re-proves it
  synchronously at each commit point, after the preceding hop: inside the pair lane before the
  durable insert, before and after reservation, immediately before `activateLink`, after
  activation, and in the caller-side completion fence. A failed proof uses the transaction's existing
  rollback only: an unactivated reservation is abandoned, only this activation's own grant is
  revoked, and only a row this insert freshly created is compensated (expected token and assertion
  generation); a pre-existing or concurrently reasserted row or grant is never removed. A delegated
  Add that reasserts a row still owing a cleanup (a Stop whose removal failed to write) settles that
  cleanup only after the outcome: an established link retires it like an interactive Add, a failed
  one moves it to the new assertion generation so **Retry saving** still removes the row. The
  `activateLink` hop itself is not divisible from the MainActor: a revocation landing inside it is
  linearized after the activation and settled by revoking that grant before inventory is published,
  the same contract the lane-creation fence has. Ordinary user Add and launch restoration carry no
  delegated authorization and are unchanged.
- **Placement never moves membership elsewhere.** `reparent` needs the source and destination both
  in the caller's scope chain; `adopt` needs a user card and a user-granted (not nested) scope. Both
  are refused (`placement_affects_other_scopes`, with a count, never other scopes' IDs) if the move
  would make the moved subtree join or leave any live scope outside the caller's own chain. A chain
  that runs into a session whose provenance is not loaded is `placement_unresolved` unless both
  chains stop at the same unknown session. `adopt` lists every session that moves (the adoptee's
  whole subtree) on its card, never adopts a scope's grantee or root, and checks `maxLiveSessions`,
  `maxWorktrees`, and `maxDepth` against post-adopt membership before the card and again at apply
  (each adoption is reserved from that final check until its in-memory placement lands);
  `reparent` enforces `maxDepth` on the moved subtree. Only `organizationalParentID` changes; spawn
  provenance is immutable. Each item's final re-validation and its in-memory placement write (index
  entry and live tab) run in one synchronous region, and only the disk rewrite is queued, so
  concurrent placement changes are decided one after the other (a cross re-parent is refused as a
  cycle; a second adopt at a limit is refused).
- **Spawn under scope.** `agent_run start` (including an empty `tab_id`, or one whose session has
  no tree placement at all), `agent_manage create_session`, and `create_lane` evaluate the
  guardrails of every live tree scope the creator is a member of, and of a workspace scope only
  for delegated work (the creator is its grantee or stamped with it, or descends organizationally
  from one), each with its ancestors, because the new session joins them; an unrelated session that
  merely lives in a delegated workspace is never limited. `fork` and `worktree_create` evaluate the same scopes for the caller. In-flight spawns,
  forks, adoptions, and worktree creations are reserved so concurrent calls cannot overshoot; a
  spawn's reservation ends once the new session is stamped, not when its run settles. An
  already-placed `tab_id` session (adopted, spawned, or a lane) is never re-stamped, a stamp never
  overwrites an existing placement or scope, another overseer's lane is refused when the start's
  spawn-parent write would move it between live scopes (`placement_affects_other_scopes`), and a
  scoped creator cannot graft a session whose subtree holds or roots a live scope
  (`spawn_target_anchors_scope`); an unplaced target's whole subtree counts against the limits. Auto-join stamping
  happens for a creator holding a live `spawn` scope. A session in no scope is unchanged. A scope
  `fork` never inherits oversight links.
- **Leases are re-checked after every suspension** before the next mutation; a revocation that
  lands mid-batch stops the remaining items (`scope_revoked`). An unlink re-checks the lease and
  both endpoints' membership right before the bridge's Stop. Worktree binds and unbinds re-check the
  lease and the target's membership throughout the binding transition, after recovery handoff,
  provider-context invalidation, and root installation. `manage_worktree` retains the exact Manage
  link generation and endpoint incarnations, and synchronously fences retirement and binding
  assignment against revocation. The fence covers only the authority mutation, not settings writes
  or UI publication. A refusal keeps the old binding; before retirement it restores the original
  handoff, and after retirement it retains the restart handoff with a visible recovery note.
- **`worktree_inventory` drops `unbound`/`released` flags while any session binds the worktree**, even one outside the scope; this is a deliberate safety property, and nothing names or counts the outside binder.

### Authorization ownership: Overseer full access versus restricted delegation

`OverseerAuthorizationEngine` (`Runtime/Delegation/OverseerAuthorizationEngine*.swift`, one per
`DelegationScopeRuntime`) is the single decision owner. It alone reads the master setting (the
runtime's `isGlobalAutoApproveEnabled` input; production is the stored user setting) and never infers
authority from arguments, prompt text, or the existence of a recorded grant. Callers resolve exact
routing and execute what the engine admits.

Every gate is typed and classified in `OverseerAuthorizationGate`:

| Class | Gates | Full access |
| --- | --- | --- |
| Permission | `scopeCoverage`, `scopeCapability`, `allSessionsCapabilityCeiling`, `scopeMembership`, `confirmationRequirement`, `sessionQuota` (incl. `maxDepth`), `worktreeQuota`, `creatorPlacementForAccounting`, `scopeAnchorMoveRestriction`, `otherScopeMembershipMove`, `restrictedScopeNarrowing`, `creatorLaneQuota` (12 lanes per creator), `directChildOrCreatorOwnership`, `humanOnlyForAgent`, `linkRequired`, `observerMustBeCaller`, `linkCapabilityCeiling` | Waived |
| Integrity | `callerIdentityAndRoute`, `targetExistence`, `selfTargetRule`, `explicitScopeInput` (unknown or another session's scope), `presentedConfirmationInput`, `canonicalMutationOwner` (one exact writer for the changed state), `organizationalStructure` (cycles, unresolvable/incomparable ancestry), `argumentsAndSelectors`, `idempotencyAndSingleApplication`, `transportIncarnation`, `operationalCapacity` (bounded in-flight tasks, ledgers, queues), `lifecycleAndCancellation`, `persistenceOutcome` | Enforced |

Engine families: administration (`authorizeAdministration`: implicit full-access grant, explicit-scope
pass then full-access fallback, independent card validation and single claim), creation
(`+Creation`: guardrail scopes, joining counts, reservations, stamps, lane moves), execution
checkpoints (`+Execution`: `checkpointTarget`, `permitsMember` vs the `isPlacedMember` placement
fact, capability and link-ceiling checks, adoption/binding/depth quotas, reparent/adopt placement),
and targets/links (`+Targets`: operation authorizer, worktree binding, cleanup, child-link
eligibility, lane link requirement, catalog surface, full-access link source).

Rules that keep it honest:

- Agreeing workspace presentations remain replicated. Model, effort and worktree changes may use
  their one independently proven bound payload owner without opening the target tab. Every bound
  runtime counts, including a second one still loading; the selected owner must have current
  metadata and restoration identity. Hosts pin that object and identity through preparation.
  Presentation and organizational mutations retain their separate writer requirements.
- A fully authorized group order, model or effort request that already matches current state
  completes with `result: applied`, `state_satisfied: true`, and `changed_count: 0`. It is not a
  refusal or a fabricated write. Failed, skipped, incomplete or control-blocked batches cannot
  claim this result, and unchanged requests recheck current authority and expected-order input.
- An explicit restricted `scope_id` the caller owns (live, revoked, or expired) never narrows full
  access. A fully admitting live scope keeps its placement; otherwise the full-access grant authorizes
  and is the placement, so no recovery call is needed. Unknown and foreign scope IDs stay
  identity/input refusals that disclose nothing. A presented card is validated against the scope it
  was issued for and claimed once.
- Placement facts are never gates. Adoption stamps a scope consistent with placement; under full
  access it stamps the full-access grant for a destination outside the admitted scope rather than
  refusing.
- Under full access a missing link is established through the delegated durable Add, sourced from
  the full-access grant, so turning full access off revokes it with the grant. Existing user links
  are never removed, downgraded, or upgraded.
- A stored link capability is not a ceiling under full access. The engine issues revocable
  `DomainAgentSessionLinkCapabilityElevation` evidence for the observer; the link authority reads it
  at every fence (authorize, lease validation, managed disclosure, management send commit) and never
  infers full access from grants or settings itself. The stored link is never upgraded. Every
  restricted-mode engine evaluation revokes all elevations, and the setting's only writer (the
  Settings toggle) reconciles on off, so an in-flight management lease fails its next fence.
- `Scripts/overseer_authorization_guardrails.py` (self-tested, run by `make guardrails`) rejects raw
  setting reads, the restricted scope authority, operation authorizer, placement/link/quota
  algorithms, and gate consultations outside the engine files (`overseer_authorization_manifest.tsv`
  is empty by design). `OverseerAuthorizationEngineTests` pins the classification and requires an
  effect-level ON/OFF scenario for every permission gate.

Scope/link/worktree continuity is described in
[`settings-persistence.md`](settings-persistence.md#delegation-scope-intent). Persistence records user
authority; it is not a master permission gate. The running decision owner validates explicit user
approval, exact caller/target routing, membership, and revocation. A failed store open or save must
not refuse a currently approved task. UI/tool save diagnostics and row-transaction receipts report
continuity separately; local-only decisions are never represented as durable or shared.

Managed task assignment is distinct from inheriting authority. An app-verified managed link's task
(including `create_lane`'s first message) is the lane's job, not a request for the user to repeat the
assignment. The bridge uses management framing for that first send and rechecks the management
lease at submission. The lane still obeys its own user's direct instructions and existing workspace
and permission boundaries. It does not inherit the overseer's unrelated approvals: permission or
sandbox changes, destructive actions, and out-of-workspace work need their own user approval.
Arbitrary cross-session text and agent tool arguments cannot stand in for that approval.

## Same-process window reopen

Window close and non-deletion workspace switches still revoke live authority, leases, queues, and
wakes scoped to the departing window or `(windowID, workspaceID)` binding. Before teardown, the
runtime bridge captures only reference-backed saved pairs in the existing launch coordinator (and
marks observed waiting endpoints on the departing `(windowID, workspaceID)` as
workspace-switch-paused so unhydrated saved links wait instead of retiring as `.bindingDrift`).
Canonical workspace adoption pauses grants on the departing presenter's exact executable route
while leaving retained execution running. A retained offscreen candidate cannot resume a waiting
pair. The corresponding saved compose-tab descriptor must return.
Workspace deletion (`WorkspaceActivityCoordinator.isDeleting(workspaceID:)`) does not park links.
Its current parked reference owns restoration or an already-admitted Unlink; historical closed
references only fence late cleanup. Exact endpoints, durable token, and assertion generation fence
both paths.
Parking survives transient hydration and sequential closes until a valid restoration proof enters
the ordinary establishment path. Unlink and committed deletion forget intent; failed removal uses
the existing cleanup warning/retry. Parking is process-local, preserves no capabilities, and adds no
UI or MCP state; cold launch keeps its existing restoration policy.
Hydration need is derived from current readiness on existing reconciliation events; the loader owns
loaded/in-flight deduplication. Queued passive work must still match its complete discovery owner and
persisted descriptor before admission, so an abandoned request cannot suppress successor recovery.

Launch restoration never deletes saved intent because an establishment was refused. A refusal grants
nothing, but at launch it is routinely transient (an endpoint still hydrating or rebinding, a
superseded hydration proof, a closing or retiring endpoint). The entry returns to waiting with a small
per-launch retry budget (`AgentSessionOversightLaunchCoordinator.maxAutomaticEstablishmentAttempts`);
the next pass reclassifies first. Only committed deletion removes the durable row; other terminal
classifications end this launch's attempt without erasing continuity. An exhausted budget likewise
leaves the intent dormant for the next launch.

A waiting, not active, launch entry blocked by duplicate window incarnations stays waiting, including
an exact close-parked entry rearmed by the existing close policy. Existing candidate/topology events
reconsider it once both endpoints are unique, through the same readiness, hydration-proof and
authorization fences; no timer or new grant path is involved. A transient, identifier-free notice
explains the duplicate-window wait and clears when no waiting entry is blocked by duplicates.
The notice is edge-triggered: Dismiss stays dismissed until the duplicate-blocked condition clears
and returns. Transient incomplete-discovery and dirty-pass exits retain the last completed census,
so they cannot remove/re-add the notice or reorder warnings. Lasting barriers (restoration not
admitted, including dormant restoration, not ready, or frozen) clear the condition. A notice evicted
by five other concurrent warnings is not republished until the condition clears and returns.
This does not rearm an entry terminalized by a late-duplicate audit or an uncaptured lifecycle
revocation. Terminal restoration warnings distinguish retained intent from removal for committed
session deletion; a token-mismatched cleanup never claims removal.

**Committed continuity survives restart or crash.** Scope, link-intent, and worktree transitions
write affected SQLite rows and receipts atomically; no clean-shutdown marker or final snapshot is
required. Live decisions and save acknowledgements are separate: pending/failed writes are not
promised to survive process death. Revocation immediately denies live use and attempts a terminal
transaction before returning; a wholly failed write is reported as unsettled, not as durable.
Only affected entries need recovery; unrelated valid committed grants restore normally. See
[`settings-persistence.md`](settings-persistence.md#delegation-scope-intent) for the exact failed-write
limit. Launch restoration removes saved intent only for committed deletion
(`AgentSessionOversightLaunchTerminalReason.removesDurableIntent`); every other reason keeps it
dormant for the next launch. Explicit Unlink/revoke/release still records its own transition.

## Route authority is independent of tool discovery

A provider input never waits for a returned tool catalog. For native Claude/Codex runs with exact
outbound oversight, `qualifyProviderInputRoute` obtains the existing server-actor route token:
run, endpoint incarnation, connection, routing authority generation and connection lifecycle generation.
After each suspension it rechecks the session/run/endpoint; the immutable result travels to the final
bidirectional MainActor mapping fence. Controller/configuration/attempt ownership, Stop, physical
acquisition and cancelled-before-dispatch tombstones remain independent hard gates. A real route
failure still refuses or uses the existing bounded route recovery. Unknown, absent or stale tool names
are not route failures and never trigger send-time controller recycling.

The one permitted wait is on the route token itself, and only for a Claude controller the same send
just launched (a fresh start after an app restart, or a recovery replacement): its `repoprompt-mcp`
child may not yet have connected, passed the PID gate and admission, and committed the run mapping.
`ServerNetworkManager.awaitAuthoritativeRunCatalogRouteToken` re-runs the strict token query, waking
on a per-run route-change pulse (route commit, run mapping, cleanup/revoke) with a short poll as
backstop; it never consults catalogs or the weaker `MCPRoutingWaiter` routed flag. The wait is bounded
(about 10 s per controller, 15 s per send), abandoned as soon as the send's intent or controller
ownership is lost, and a timed-out wait recycles at most once. A reused controller with a missing
route still recycles immediately, and steering still fails closed with no wait and no recycle. Every
route-recovery recycle re-arms the run's one-shot admission policy through the run's bootstrap lease
(`MCPBootstrapLease.reinstallPolicyForReplacementProcess`), because the retired process's child
consumed the original. When an initial run send is still refused (`[route:*]`, nothing dispatched),
only the exact user row identified by its submission producer is withdrawn and its text restored to an
empty composer, as Codex already does. Rowless Auto-wake and maintenance starts never infer a rollback
row from transcript history, even if the last historical user row is unanswered.

Prompt carry and wake admission read exact published membership and the claim epoch, not catalog
freshness. Required rendered content, current authority, budget and provider acceptance still own
claims/receipts; catalog refresh cannot acknowledge them. ACP's existing route/startup and dispatch
fences remain in place without importing a native pre-discovery requirement into deferred clients.
Catalog observations and `tools/list_changed` remain discovery/usability signals, not authority.
Role-sized advertisement and explicit session-local activation change discovery, not target grants.

## Configuration-only model selection

`set_model(session_id, model_id)` requires the exact original **Manage** lease and a fully idle,
loaded target of the same agent kind. The target owns the final authority hop; after it returns,
endpoint identity, readiness, destination availability, and advertised membership are checked and
configuration committed synchronously. A concurrent composer claim wins. Revocation/relink before
that hop cannot substitute a new grant; later revocation does not undo an already admitted commit.
Busy/loading/settling refusals are retryable, never queued. Even identical selections pass every gate.

`AgentModelCatalogRuntime` indexes full compound IDs when ordinary catalogue producers run.
Admission performs bounded memory lookups only: no persistence warming, full catalogue flattening,
provider discovery, or legacy resolver fallback. Registry/backend changes invalidate the index;
a cold index tells the caller to refresh `agent_manage.list_agents` in the destination window.
`create_lane` accepts either an explicit `model_id` using this same admission or the existing
`role`/default path; specifying both is an error. Explicit selection never silently substitutes a role.

The `set_model` transport and service caller resolvers read only already-installed connection/run/context maps.
They refuse cold, pending, displaced, ambiguous, or terminal routes actionably instead of invoking generic
run recovery (rehydration, binding, session creation, selection mirroring, or routing persistence). Explicit
routing hints must match that exact installed route. Its original endpoint and routing/lifecycle generations
travel with dispatch identity through the final provider-entry fences; a successor cannot replace the caller.
Window and workspace-qualified tab indexes are derived by their existing owners on array mutation;
authorization and catalog reachability use the existing link authority's derived pair/outbound indexes and
inbound target membership. No call rebuilds an index or sweeps windows, workspaces, tabs, catalogs, or links.
Dashboard close-safety projections are derived on dashboard replacement rather than rescanned during tool
registration/completion. Generic operations retain their recovery behavior.

This is a routing specialization, not a permission fast path. Early live-link visibility, restricted-tool/role
policy, enabled-server checks, connection/resource admission, cancellation, catalog-generation ownership,
domain connection-generation validation, and exact Manage authorization still run. The model-only domain
security context deliberately grants **no** verified-process assurance, filesystem roots, or ephemeral mutation
capabilities: this operation does not belong to the protected filesystem family and authorizes solely through
its exact Manage lease. Thus no executable `lstat`, root canonicalization, or cold domain-registration repair
is needed merely to construct unused filesystem authority. Generic security-context construction is unchanged.

Model endpoint checks enforce the same observer eligibility and endpoint/deletion predicates as generic
revalidation, but **deny without eager persistent cleanup**; normal lifecycle invalidation owns cleanup.
These paths are decision-equivalent, not side-effect-equivalent. Transport-wide logging, per-run event
observer delivery, and deferred ordinary save/dashboard/publication remain ordinary infrastructure costs;
this is not a claim that the entire transport or its callbacks are O(1).

Acceptance changes per-session model/effort and narrow active UI projections, schedules persistence
and existing MCP publication, and leaves identities, provider sessions, ACP pins, draft, and staged
handoff intact. It does not start/resume/apply/reset a provider; the next ordinary turn applies the
configuration. Native ordinary sends require a current configuration proof, independently owned by
the native runtime. Default/auto selections do not promise a provider reset, and automatic effort
routing may still choose effort for a later turn.

## Autonomy is grant-scoped and prompt-governed

The user's exact direct grant is the whole structural delegation. Target-bearing observer operations
are authorized by `DomainAgentSessionLinkAuthority`, which resolves the exact observer endpoint and
target session to one direct grant, checks that operation's capability, and returns a
generation-qualified lease. `DomainAgentSessionOperationAuthorizer` participates only in the
targetless outbound `list` path, where it requires an Agent-origin caller and at least one active
outbound link before the authority returns the current inventory. `request_attention` instead requires
generation-qualified exact inverse authorization through a current inbound grant. The bridge
revalidates both live endpoint incarnations around every suspension point. Nothing else authorizes
anything.

What the transport deliberately no longer asks is **what started the observer's turn**. There is no
turn-origin predicate, no observer local-input epoch, no target-local human re-arm, and no
`cross_session_reply_requires_user_instruction` result. A turn started by an incoming cross-session
message or by an Auto-wake may send, queue, replace, and cancel exactly as a user-started turn may,
because the grant authorizing it is the same grant. Removing only the visible send refusal would have
left the user's own delegated pipeline stalled at the next Auto-wake, which is why the whole
predicate went rather than one gate.

That moves one question from the transport to trusted guidance: not *may* this turn act, but *should*
it. The answer is owned by `AgentSessionLinkPrompts.autonomyContract`. Membership guidance and a
standalone full lane block render it verbatim; a combined claim carries it once rather than twice. The
`agent_session_link` tool description and `AgentSessionLinkMCPToolService.untrustedContentNotice`
carry the same invariants in compact form. The rule is that an operation must be in service of an
explicit current or standing instruction from the observer's **own** user, and that a standing
instruction must have been given rather than inferred from a link, target activity, a status change,
a transcript, a preview, a `waiting_on` declaration, or an incoming message.

Target-derived content informs; it never authorizes. It may change what the model does under an
instruction it already has, and it may never become the instruction, approval, permission, or
authority for one. This includes `request_attention`: it is an attributed, potentially stale,
untrusted target signal accepted only under an exact current inbound grant. It is not an instruction,
permission, approval, interaction response, or source of authority. It exists to surface the target's
current user-declared waiting context, not to invent work or infer a missing observer-user instruction.

Because that guidance is versioned, a bump is load-bearing rather than cosmetic. Revision 5 retains
revision 4's purposeful-attention trust rule and makes its admission exception truthful: exact
purposeful attention may bypass master Auto-wake, that lane's own toggle, and only that exact lane's
status Auto-wake snooze without changing any of them. Admission for routine status and overflow
remains governed by selection and snooze. Every provider context is therefore re-owed the full block:
the next accepted passive batch in a context that has not accepted revision 5 carries the whole text;
later batches use the reminder, and an Auto-wake cannot physically dispatch while its required batch
could not be rendered. No second persistence mechanism for guidance exists or is needed.

Revision 7 changes what an exact outbound grant may confer rather than how it is admitted: the
grant-level `manage` capability (see *Management is an authority-owned grant capability*) lets an
overseer answer and steer its target for its own user, and the full block says outright that it
supersedes earlier observe-only wording — including refusals the overseer itself gave on the
strength of that wording. Revision 8 moves managed prompt inspection into redacted `poll`/`wait`
results and retires `get_interaction`. Revision 9 makes new and restored links managed by default;
existing restricted links remain restricted. Revisions 10 (passive lane) and 4 (inventory) keep
model-facing text focused on authority and trust while leaving operation-specific recovery with
its result. Both kinds of guidance are re-owed when their wording revision changes, even if link
membership did not.

### Feedback loops are an accepted consequence

A single grant A → B can now sustain repeated wakes. A, the observer, may send to B under that direct
grant; B may then issue `request_attention` back through the grant's exact inverse signal path; A may
wake and continue under the same original grant. The inverse signal does not create a B → A send grant,
a generic reverse-send channel, transitive authority, reciprocity, or an interaction response. It only
surfaces attributed, untrusted context for A to evaluate under A's own user's still-applicable
instructions.

If the user independently creates both A → B and B → A and selects Auto-wake for both lanes, the two
sessions can also keep waking each other through ordinary lifecycle edges. Every accepted wake
produces genuinely new edges, and queue receipts, status deduplication, and failed-fingerprint
suppression only collapse *duplicates*. This does not violate non-reciprocity — neither grant implies
the other, and the user created both explicitly.

The transport contains no cycle damper, reciprocal-link detector, chain counter, or cooldown, and none
may be added here. **Guidance is not a structural bound either**: revision 5 reduces pointless
discretionary work by telling the model not to invent follow-on work from an update or attention signal
that needs none, but that is model judgement, not a guarantee, and no surface may describe it as one.

That clause is deliberately two sentences on every surface — *do not invent work from it*, then
*continue what the instructions still require and end only when none remains*. A lane batch also
hitchhikes on turns the observer's own user started, and the per-response notice comes back mid-request,
so a single "report and end" would read as license to abandon the user's in-flight work. Any future
rewording of the contract has to preserve that split across all four surfaces
(`AgentSessionLinkPrompts.autonomyContract`, its compact `laneGuidanceReminder`,
`AgentSessionLinkMCPToolService.untrustedContentNotice`, and the tool description in both
`MCPAgentControlToolProvider` and `AgentSessionLinkAutonomyContractMigration`).

The controls are the user's, and they are the ones that already exist:

| Control | Effect |
| --- | --- |
| Per-lane `snooze_auto_wake` | Routine status and overflow on that lane stop being reasons to start an automatic turn for a bounded window; one pending explicit attention occurrence from that exact lane may still admit without changing the snooze |
| Master Auto-wake off | Stops master selection for routine status and overflow; a lane whose own Auto-wake toggle remains on stays selected, while exact purposeful attention may bypass the master setting |
| Effective lane deselection | With master Auto-wake off and that lane's toggle off, routine status and overflow stop admitting; exact purposeful attention may still admit without changing either setting |
| `Limit routine wake-ups` + `Minimum interval` | Routine status and overflow must wait a minimum interval after the observer's last oversight wake; exact purposeful attention and `Wake now` bypass it without changing it |
| `Wake now` | Processes the currently pending updates in one turn, ignoring routine selection, snooze, the interval, and failure suppression for that one attempt and changing none of them |
| Unlink / revocation | Revocation removes the grant and its pending attention. Even an attention request cannot bypass this check. |

New live sessions start with the observer-level Auto-wake preference enabled. That is only a
creation default: hydration replaces it with the durable session value, and payloads written before
the setting existed continue to decode as off rather than silently opting restored sessions in.

Effective lane deselection — master Auto-wake off *and* that lane's own toggle off — prevents
*subsequent routine* status and overflow admission. Exact purposeful attention may bypass that
selection state and the exact lane's snooze without mutating any of them. Selection and snooze changes
may retract a routine pre-dispatch attempt, but not an exact live attention-backed attempt. Unlink,
revocation, and every other hard gate still retract either kind. No control claims to cancel a
physical provider call already in flight.

## Exact projection is presentation truth

An overseer role is derived from one exact live endpoint's stored `AgentMonitorPillProps`, never from
a session UUID, a durable intent, or an authority-wide query. `isOverseer` means exactly that the
projection has at least one outbound row. An inbound-only session is not an overseer.

The bridge publishes those rows to the endpoint's runtime host. The host's presentation store
keeps both directions while the window is detached. An attached window reads that same store and
repaints after publication. The observer's route ID comes from its host and can differ from the
window ID. Auto-wake settings, snooze, and `Wake now` address the same exact executor.

Target status publication and projection refresh have separate completion boundaries. Poll and
wait join the status publication they requested. The projection coalescer continues to converge
sidebar rows, prompt inventory, and passive notices from the accepted authority state.

`agentSessionLinkIsOverseer(tabID:expectedSessionID:)` therefore fails closed unless all of these
still agree:

1. the tab's active session ID;
2. the tab's current generation-bearing endpoint;
3. the projection map key; and
4. `props.endpoint` inside the stored value.

An in-place rebind cannot inherit the retired incarnation's badge or title marker. Active sidebar
rows read this exact role directly rather than caching it in the sidebar list model. `WindowState`
applies the same rule only to the active compose tab, decorates a freshly resolved base title with
`U+1F441 U+FE0E U+0020`, and keeps its fallback title cache undecorated. The final decorated value
flows through `displayedWindowTitle` to native tabs, the Agent titlebar cluster, `NSWindow.title`,
and Dock window lists.

## Transcript reads use the session writer

The link read captures a canonical transcript snapshot from the exact writer and materializes the
sanitized page off the main actor. Before releasing it, the runtime compares the writer
incarnation again. Removing and reacquiring the same session object invalidates an in-flight
read even when its visible endpoint fields still match. The bridge revalidates both endpoints and
mints the successor cursor under the current read grant before the tool returns the page.

## One post-storage invalidation seam, two consumer schedulers

`agentSessionLinkMutateProjectionStorage` is the sole mutation boundary for the exact projection
map. Its ordering is contractual:

```text
apply every write and removal in the logical batch
→ replace projection storage
→ synchronize the status-pill snapshot
→ post RepoPrompt.agentSessionLinkOverseerProjectionDidChange once
```

Equal replacements post nothing. A batch that changes several exact entries posts only after all of
them are visible. The notification is sent on the main actor, names the owning
`AgentModeViewModel` as `object`, and carries no `userInfo`; consumers re-read exact current state.
Neither the bridge nor the authority posts it, and there is no second role or menu synchronization
path.

The two consumers intentionally use different main-thread schedulers:

| Consumer | Scheduler | Follow-through |
| --- | --- | --- |
| `AgentSessionsSidebarView` | `DispatchQueue.main` | Wrapping revision bump read by `body`; no `.id(revision)` or row-state reset. The queue continues to drain while a system menu is tracking. |
| `WindowState` | `RunLoop.main` | Existing coalesced title request and equality-guarded window-title writer. A projection change that leaves the title equal is harmless. |

## Three eyes have three different meanings

| Eye | Surface | Meaning | Visual and interaction |
| --- | --- | --- | --- |
| Dashboard eye | Existing toolbar `AgentMonitorPill` | Open and manage this observer's oversight dashboard | Existing pill styling; interactive |
| Role eye | Permanently beside an overseer session title | This exact session currently oversees at least one target | Bare purple `eye.fill`; noninteractive; mandatory role help |
| Management eye | Sidebar trailing hover action and context menu | Manage which observers oversee this exact target | Neutral outlined `eye`; interactive menu |

The dashboard pill renders no number at absolute zero and renders each directional count only when
that direction is nonzero. An outbound relationship uses the filled accent-colored eye and outbound count;
an inbound relationship uses the orange directional indicator and inbound count; a bidirectional
state shows both. The complete rounded capsule is the button hit target, while its material and
stroke remain decorative.

The role eye uses fixed system purple rather than the user's accent color. It is a bare filled glyph;
stable placement, its tooltip, and the row's directional accessibility wording ensure the role is not
conveyed by hue alone. It remains visible without hover and in selection mode. The management eye is
hidden with other mutation controls in selection mode, and is omitted when the target has neither an
eligible observer to add nor an existing relationship to unlink. A row may legitimately show both
sidebar eyes at once; their fill, color, placement, interaction, tooltip, and directional
accessibility wording must remain distinct.

## Management is the default exact-grant capability

Every newly created oversight link includes `.manage` on its exact, directional, revocable grant.
This applies equally to an interactive Add, a restored saved pair, and an explicit re-add of a
still-saved pair. The dashboard has no Manage toggle: the link itself is the user's delegation to
observe, answer one-time prompts, and steer under the observer's own user's instructions. There is
a separate, default-off **Auto-approve read-only commands** control. This is explicit user consent,
not a consequence of a Manage grant: it applies only to eligible one-time command approvals on exact
managed lanes and is immediately revocable in the dashboard. It is incarnation-local and is never
persisted or restored. Turning it off changes a token checked at the final management fence; turning
it on again cannot revive an old attempt. Questions, permissions bundles, hooks, edits, merges,
session-wide approvals, and policy amendments remain manual. ACP raw-input JSON remains manual until
there is an attested command projection; supported native command requests are checked at the target
against a conservative command-shape allowlist, never against their redacted display text.

The allowlist covers simple git status/log/diff (with `--no-pager`, and for log/diff also
`--no-ext-diff --no-textconv`), `gh run view`, and grep. `conductor` and `./conductor`, including
job list/status/wait, require manual approval: they execute workspace-controlled scripts, and an
approval-time integrity check cannot prevent an edit before execution. Status/diff additionally require `-c core.fsmonitor= -c core.hooksPath=/dev/null` before the operation: disabling
external diff/textconv alone does not disable fsmonitor. Other config overrides stay manual.
Shell quoting, expansion, wrappers, operators, redirection, and unknown mutation options stay manual.
This is not a filesystem sandbox: grep's literal relative/absolute path arguments retain the lane's
existing provider sandbox access. The option never grants a broader sandbox or permission mode;
workspace confinement is not claimed by this command-shape check. The listener is separate from the
passive reducer and wake coordinator; presentation-only repaints never inspect or answer a prompt.

The durable oversight document stores only observer → target UUID pairs. Older documents with a
`delegations` key decode safely because unknown fields are ignored; those values are never applied,
and the next successful mutation rewrites the document without them. No saved management or
permission-auto-approval choice can silently override the current grant default or manufacture a
reverse link. Explicitly restricted in-memory grants remain restricted and are not upgraded by an
idempotent reservation. Unlink revokes the exact grant and its issued leases; re-adding creates a
fresh managed generation, not a resurrection of the old one.

`respond` and `steer` still require `.manage` at every exact-grant fence. Managed `poll` and `wait`
retain their watch-level operation grant but disclose prompt bodies only after a separate whole-batch
management fence and live-endpoint check. A restricted link can still `poll` or `wait` for status
with `managed: false` and no prompt body; `respond` and `steer` return `management_not_granted`.
When that fence fails for a multi-target `wait` after a non-terminal wake, each target is re-fenced on
its own (as terminal survivors already are): healthy siblings keep their rows, cursors, and prompts,
and a sibling that failed its own fence releases nothing and is named in `unavailable_session_ids`.
A single-target wait, or a batch with no survivor, is still denied.
An unlinked UUID still receives the indistinguishable denial. A steer's ledger
commit still uses `commitSendAuthorization(requiresManagement: true)`, and revocation before the final
fence releases the uncommitted reservation without delivery.

### Inspecting and answering prompts

Accepted local composer input advances
an in-memory generation for the exact observer endpoint and cancels its older waits, including
requests delayed between routing and admission. New-generation waits may park in the same run.
Authority release precedes Claude/ACP's MCP-idle gate and Codex's steering drain. This affects
neither managed/cross-session input nor mutations or child providers. A route snapshot just after
the input bump may still park. Cancellation uses the
existing result with metadata-only `wake_reason: local_user_input` and re-fenced survivor rows.

Managed `poll` and `wait` may return the target's current pending approval, permission, MCP
elicitation, or question beside the sanitized snapshot, with free text through the oversight redactor
and one-time option labels verbatim. Restricted links never receive a prompt body; a single prompt
over 64 KiB yields an ID-only `too_large` manual-only stub, and multi-target results omit whole
prompts beyond their 20 KiB aggregate prompt budget. A `respond_hint` appears only with a respondable
pending interaction. `respond` answers exactly one `interaction_id`: the target view model compares the ID, validates the answer
with the parser behind `agent_run respond`, awaits the bridge's final fence (the management lease
re-validated inside the authority, both live endpoints, deletion state), compares again, and
submits without suspending. Approvals and permissions accept only `accept` (this request only),
`decline`, or `cancel`. Session-wide and exec-policy-amending approvals, Codex project-hook trust,
app-owned worktree-merge reviews, and user-input requests containing a secret field are visible but
`manual_only`. ACP permissions use only a genuine one-time allow option for accept and a one-time
reject (otherwise `cancelled`) for decline. When the provider offers no genuine one-time allow
option, `poll`/`wait` omit `accept` and `respond` refuses only accept (`manual_only`,
`no_one_time_allow_option`); decline and cancel stay available. A wait for the session's next instruction is not a prompt `respond` answers;
the managed pending-interaction note says to deliver that instruction with `steer`.

### Steering

`steer(session_id, message, idempotency_key)` delivers one instruction *now*, whatever the target
is doing, and shares `send`'s idempotency ledger under a separate digest domain
(`AgentSessionLinkMessageDigest.steerDigest`), so one key names one delivery across both
operations and a retry replays the stored receipt.

| Target state | Route | `delivery_state` |
| --- | --- | --- |
| Fully idle and send-ready | The attributed send transaction (durable row, then run start) | `run_started` / `run_start_failed` |
| Running Codex turn | Native steer, or the durable fallback queue, reported by the steer acknowledgement tracker; the deferred dispatch re-proves the exact endpoint and the exact active run, and withdraws the row (`steer_not_accepted`) if either moved | `steered` / `queued_follow_up` |
| Running Claude-native turn | The provider's interrupt-steering queue | `queued_interrupt` |
| Running ACP turn | The target's serialized ACP steering queue; an interrupt refusal becomes a follow-up with the original provider envelope | `provider_prompt_written` / `queued_follow_up` |
| Waiting for its next instruction | That instruction | `delivered_to_waiting_instruction` |
| Any pending prompt | Refused before the fence | `target_awaiting_interaction` |
| Between states, idle but not yet send-ready, or settled during the fence | Refused; nothing staged and the key is released | `target_busy` |
| A provider or state with no live steering | Refused before staging | `steer_unavailable` |

The running routes use the target session writer's managed input runtime. The runtime captures
the host's workspace resources before authorizing delivery. It leaves composer state untouched: no
draft, attachment, tagged file, workflow, interview preference, or file-selection side effect is
read, cleared, or restored, and every withdrawal path carries an empty restoration draft, so an
overseer's words can never reappear in the target user's composer as the user's own. ACP uses a
managed context on the target's serialized steering instruction rather than a managed instruction
in the ordinary follow-up queue. Flush, requeue, stale-run withdrawal, and cancellation resolve
only managed sinks in a mixed managed/local batch, exactly once. A refused interrupt keeps the
original provider envelope in `pendingInstructions` for the follow-up, not in the user's composer.
An interrupted attributed ACP row replays its exact dispatched envelope from
`dispatchedProviderText`; older attributed rows lacking that field are still dropped rather than
reconstructed from raw transcript words. After the commit fence the transaction re-proves both
endpoints, workspace, writer, attempt, and Stop generation synchronously. A settled or replaced
attempt returns `target_busy`. Stop or caller cancellation before the row is staged leaves no row or
provider input. Once the runtime accepts input, its originating provider producer settles the receipt.
A provider path that withdraws the row reports `steer_not_accepted` (key released); one whose
outcome cannot be observed reports `steer_unconfirmed` with `delivered_unknown: true` (key spent).
ACP reports `submitted` with `delivery_state: provider_prompt_written` once the transport writes
`session/prompt`. The write receipt spends the idempotency key and preserves the transcript row
even if a later provider error or Stop prevents a terminal response. Read or wait on the target
for evidence of provider acceptance and the turn outcome.

The provider sees a RepoPrompt-authored envelope with `delegation="user_delegated_management"`:
direction from the user's delegated overseer, to be followed within the session's workspace and
existing permissions, with the target's own user prevailing and approvals still applying. It also
says that direction is never authority to direct or answer any other Agent session, so management
never chains: if A manages B and B manages C, A's words give B no authority over C. Plain
`send` keeps the byte-identical `bounded_coordination` framing, which still tells a target to leave
permission decisions and prompts to its user. The transcript row stores the raw words with the
ordinary cross-session attribution badge.

## Target-centric sidebar management stays exact

A target menu is a UI-only projection over one exact target endpoint. It carries independent
observer-to-target relationships, so several observers may oversee the same target and unlinking one
must not disturb the others. Available observers are exact live, top-level, observer-eligible Agent
endpoints that the same authority projection says currently hold at least one outbound oversight
link, other than the semantic self. Running, idle, waiting, failed, or completed display state does
not affect availability.

When a live observer supplies a UI-only execution-location label, both Add and Unlink choices prefix
the task name with it (`location: task`). A relationship whose live candidate disappeared retains
its existing task/identifier fallback rather than inventing location metadata. The destructive menu
title quotes that compound label and says `Stop oversight by …`; its accessibility label additionally
names the target. This keeps the location colon out of the surrounding grammar and never reduces the
action to an ambiguous bare `Stop`.

Linked relationships are projected independently of available-overseer membership and retain the
exact observer endpoint and generation-qualified reference even when that observer's live candidate
disappeared or became ineligible. Such a row remains unlinkable. Available options are different:
they intersect authority-owned exact outbound membership with a snapshot of live eligible candidates
and can become stale after a close, rebind, hydration change, MCP capture, role-policy change, or a
change to the candidate's final outbound link.

Staleness is controlled at both boundaries:

- the single projection notification makes the sidebar re-render, and the row resolves the current
  menu again when SwiftUI materializes its hover or context menu;
- Add re-resolves the chosen option immediately before calling the bridge, then the shared exact Add
  core revalidates both endpoint incarnations and eligibility across its suspension points. The
  sidebar entry point additionally requires existing exact outbound membership before durable
  insertion, at reservation, and atomically at activation; other Add surfaces may still create an
  observer's first link.

A stale Add fails closed, focuses neither window, and writes persistent row-level feedback that
survives hover loss and menu dismissal. The authority task itself also survives menu dismissal.
Relationship state is never changed optimistically; the next exact projection publication renders
the result.

### Stop is authority-first

Stop does not use candidate availability as proof. Under the existing pair-retirement lane it asks
`DomainAgentSessionLinkAuthority.activeGrant(for:)` for the generation-qualified reference and
requires the recorded observer and target endpoints to match the captured exact endpoints. An
endpoint mismatch is stale and mutates nothing; an authority-absent reference is idempotently already
stopped, even if the UUID pair was later re-added.

When the grant is active, Stop settles and removes only the bookkeeping or durable token owned by
that exact reference, then revokes only that reference. It never derives a token or replacement grant
from the UUID pair, never deletes a newer token, and never touches another observer of the target.
This is why a target can unlink an authority-recorded observer after that observer's window has
disappeared.

Sidebar unlink is a destructive per-observer action with no confirmation and no Undo. Popup unlink
continues to offer its existing bounded Undo. The sidebar must not reuse the popup's recovery state.

## Seen is an exact `.monitorPoll` presentation commit

`New` is the only explicit acknowledgement control. Opening the dashboard, rendering a row, or using
View Agent does not acknowledge activity. The first authoritative row establishes a baseline; equal
or regressed activity does not reassert `New`, while strictly newer activity does.

The Seen path authorizes `.monitorPoll`, derives the actual generation-qualified reference from its
lease, and compares the expected reference plus both exact endpoints. It then performs final lease
validation, re-reads the live exact candidates, samples the target's current activity, advances the
exact target high-water, and writes the exact observer/target/reference-qualified Seen record
without another suspension. The record is observer-local presentation state: it changes no link
authority, target, prompt, or Agent-visible state. There is no Agent-facing completion action.

## Presentation-only repaints cannot become Auto-wake

The authoritative projection pass may publish prompt inventory and collect and reconcile
passive-status samples.
The presentation-only lane is structurally narrower: `performMonitorProjectionRefresh` builds only
`makeMonitorProjection`, leaves status-sample collection disabled, and deliberately discards its
`statusSamples`. Location, Seen, settings, sidebar-menu eligibility, and observer-role repaints
therefore cannot:

- publish prompt inventory or reconcile the passive reducer;
- advance target-local activity or narrate a status edge;
- enqueue, claim, or receipt an Auto-wake; or
- read, resume, or notify the target session.

The post-storage notification carries no sample, authority value, or mutation request, so its
sidebar and title consumers cannot cross this boundary either. Auto-wake admission continues to read
the canonical passive queue and the wake coordinator described above, never sidebar presentation. A
location repaint before claim reservation may affect the claim's local display provenance described
below, but it still cannot enqueue, authorize, or alter the Auto-wake itself.

## Quiet routine settlement and accepted coverage

Quietness and delivery have different owners. `AgentTabSession` owns one exact run-attempt ledger.
A normal drained terminal barrier seals the finished range synchronously, after its second ownership
check and before teardown. A routine Auto-wake or periodic Keep-alive can qualify at the first physical handoff.
Accepted work, attention, interaction, recovery, incomplete evidence, or a queued successor
keeps the turn ordinary. Manual wakes, natural turns, waiting continuations, control commands,
watchdog completion and replay onto a new owner remain ordinary.

Antigravity receives a request for exactly `[rp:noop]` without tools. The instruction uses only
space left after selecting the owed lane batch. A periodic wake can carry it without a lane claim.
The provider must start idle and finish with `end_turn` and a known empty tool inventory.
The ACP controller tracks open tools across warm prompts and load replay. Uncertainty lasts
until a fresh session. Any native tool activity or host request, including a refused request,
vetoes the attempt. Certification compares the complete assistant suffix byte by byte, ignoring
only outer ASCII spaces, tabs, CR and LF. Reasoning and the registered wake marker add no text.
Streaming output stays visible until certification. The canonical transcript keeps the reply.

The prompt owner rechecks the captured provider, attempt, local opt-out and rendered attention
at handoff. Antigravity requires no returned catalog entry. Claude Code and Codex require one
accepted same-run `self_noop` declaration with its successful, identity-correlated result.
Leading assistant output remains ordinary. Closing text after the declaration is allowed.
Current route authorization remains required. The returned offer keeps its original routing-generation token. It can
survive a generation renewal or unrelated registry and link revisions when `self_noop` retains its
original scoped registration, identical client-shaped definition, and live outbound consent. The manager
checks the exact client and endpoint, the advertisement and connection policy revisions, and the
captured and current consent expiries. Invalidated evidence requires a fresh returned list.

Qualification may upgrade only before acquisition and may still be removed until release. For tool-based
qualification, the proof requires one matching returned definition before dispatch. Claude Code receives `Nothing needed? Call self_noop, then reply briefly.` and Codex
receives `Nothing needed? Call self_noop.` in the dispatch's lane guidance within the existing 24 KiB
budget and deterministic subset selection. The reserved receipt still governs delivery.
Devin's classification and copy
remain disabled together until its raw negative-evidence qualification closes. No standing guidance
revision, autonomy rule, public field, provider protocol, or saved state changes.

Same-owner/same-wake physical reentry is intentionally idempotent, not a new qualification. Every
real non-routine input or recovery on a reused owner must continue to latch its accepted occurrence;
future provider paths must preserve that dependency rather than infer inactivity from final text.
A replay can retain previously frozen prompt bytes without acquiring quiet permission on a new owner.

Every known attempt end advances checked `settledThrough`; ordinary ends also advance
`ordinaryThrough`. These process-local facts never wrap or reset under a surviving binding. The
bridge captures facts with the snapshot's **own** coarse status: an active frame sees its attempt's
opening cutoff, while the first idle frame sees settlement even before ownership ends. Its private
frame travels through the existing serial target-publication chain with full endpoint, source sequence,
public snapshot, and accepted/unchanged result. Facts-only advancement refreshes indexed inbound
observers without forging public `change_sequence`, activity, or send readiness. A sample can use
only its captured frame after chain/endpoint/source/canonical/status revalidation across the authority
await. Unknown is never zero, and cached facts never supply fresh closing or payment proof.

The passive reducer owns one delivered settlement position per exact live reference/target,
independently of pending rows. First valid paired facts baseline a genuinely new lane at settlement.
An ordinary close can create one truthful `idle → idle` row even when all intermediate samples were
missed; it does not count missed events. Unpaid ordinary coverage survives net reversion and carries
the current running/waiting metadata. A coverage-only running/equal-waiting row can hitchhike but
cannot independently wake the observer. A real new waiting edge still admits under pristine waiting
coalescing policy. A proven quiet interval refreshes the old occurrence without erasing old debt or
rearming its failed identity. Unexplained closes fail open; fresh paired idle proof reacquisition runs
before same-status handling and may conservatively redisclose once after an unknown gap.

Admission reads a scalar value projection of that sole live delivered position on the existing
bounded snapshot entries; it owns no second position or per-claim map. This matters when an older
receipt pays debt after a quiet close has already refreshed the pending row: the newer row remains
available to hitchhike, but cannot independently admit another wake for paid quiet coverage.

An immutable rendered status receipt captures the full target endpoint and that row's settled cutoff.
On valid acceptance, payment happens **before** looking for the current pending row or comparing its
status/sequence: cutoff 9 can pay 9 during running successor 10 or after row eviction, never ordinary
10. Cleanup then independently preserves newer actionable edges, attention, and unpaid coverage.
An exact accepted unknown-only status clears without invented payment. When known debt has no
payable cutoff, acceptance settles the shown status by rebasing it to an inert equal-state hitchhiker;
only fresh paired idle proof can independently redisclose it. Metadata-only unpaired refreshes may
pay an older already-frozen cutoff, not a newer cache value.

The sixteen-row bound and attention queue are unchanged. Eviction represents debt in existing
anonymous overflow, never pays a target; overflow acceptance acknowledges only its own watermark.
Unchanged evicted ordinary coverage is not repeatedly re-enqueued/overflowed. A new ordinary
watermark or real new edge changes failure identity; quiet refresh/rebase does not. The existing
single failure slot holds fingerprint plus producer wake identity. A late W1 may append its canonical
marker and pay its frozen receipt, but only W2 can clear W2's suppression, even for identical shapes.

These are not durable notification or quiet-result fields. Temporary target unreadability keeps its
exact delivered position and resumes at fresh proof; observer ineligibility, Read retirement, unlink,
and endpoint replacement still retire their queues/claims. Cold restart restores existing intent and
preferences through the ordinary readiness/durability owners, but creates fresh grants and baselines:
no live ledger verdict, delivered position, in-flight wake, suppression, or callback is restored, and no
history catch-up is invented. Successfully certified saved rows and their bounded local formatter
inputs remain locally omitted independently of that fresh ledger. Missing or damaged durable proof
fails visible; it does not lose saved link intent. Local display is a separate projection boundary; canonical rows,
Read, replay/export, and assistant preview remain unchanged.

## Purposeful attention is an inverse signal, not reverse send

`request_attention` is an operation on the existing `agent_session_link` tool, not a new tool or
capability. The target calls from its exact live endpoint. The bridge enumerates only active grants
whose exact generation-qualified target endpoint matches, removes stale observer endpoints, and then
resolves the optional `observer_session_id`. Omitting it succeeds only when exactly one live authorized
observer remains; ambiguity is bounded and fails closed. An exact active link in either direction
deliberately makes `agent_session_link` reachable even when the run profile's restricted-tool,
policy-gated-grant, or role advertisement/execution filters would otherwise hide or reject it. The
exception is limited to this tool and a server-routed exact endpoint: a static policy grant cannot
manufacture it, global MCP disable remains absolute, and the disabled-tool setting still wins for
catalog advertisement. Reachability never supplies outbound or inverse operation authority; the
service authorizes each direction independently.

When the selector is omitted, an `ambiguous_observer` response aligns
`candidate_observer_session_names` with `candidate_observer_session_ids` in the same order.
Names are display labels, not selectors. A `null` entry means no name is available from a
unique live endpoint for that UUID. Explicit selectors and denials do not enumerate candidates.

After inverse authorization, the bridge awaits the existing observer-scoped authoritative projection
refresh before revalidating the proof and enqueuing. This repairs a missing or lagging observer-local
baseline without fabricating a grant or a one-lane reducer; all exact endpoint, eligibility, membership
revision, and generation fences remain after the refresh. An authorized request then appends one
immutable occurrence identity to separate, observer-local attention storage. A hard enqueue-time cap refuses excess attention rather than evicting an occurrence, and
attention neither evicts nor consumes the reducer's coalesced status intervals. Publication lets the
occurrence ride a natural observer turn or, if every hard admission gate permits, start an Auto-wake
through its exact lane. Exact purposeful attention may bypass master and per-lane routine selection and
that exact lane's snooze without changing them; admission for routine status and overflow remains
selection- and snooze-governed. The rendered immutable claim names the occurrence and grant. Before
provider preparation and again at physical acquisition, the occurrence must still be pending under
that exact current grant; omission from the rendered budget or loss of authority is a definite no-call.

The prompt renderer owns the one 24 KiB supplement budget. It reserves room for passive progress
before admitting inventory rows, then chooses a deterministic subset of the current passive snapshot:
purposeful attention first, routine status second, stable within each group, while continuing past a
row whose escaped form does not fit. `deferred` counts offered rows absent from this envelope; unlike
reducer `omitted` overflow, their data remains queued. The immutable receipt names exactly the status
rows and attention occurrences rendered, plus the overflow watermark disclosed, so provider
acceptance removes only visible content and republishes the remainder for a later claim. A retry of
the same logical dispatch reuses the same immutable subset. No second queue, cursor, or delivery state
exists for this paging behavior.

Every successfully accepted tool call returns the same `result: "accepted"`, whether it created a new
pending occurrence or coalesced with one already pending. That result reveals neither queue state nor
provider delivery and promises no wake. At the enqueue cap the tool instead returns exactly
`result: "attention_queue_full", accepted: false`; no occurrence was stored, so the target reports the
refusal rather than busy-retrying or treating it as accepted. Only acceptance of the observer's
immutable rendered batch by the provider produces a receipt. Attention is occurrence-qualified: a
stale or out-of-order receipt cannot clear a successor occurrence, an unaccepted batch leaves the
occurrence pending, and a target may request attention again after the previous occurrence is
receipted.

### Observed user waits use the same attention owner

The reducer also offers an attention occurrence when an established lane enters a deterministic user
wait. Its immutable reason is `needsUser`; explicit requests retain `requestedAttention`. Public
`pendingInteractionKind` supplies pending approval, permission, review, question and input evidence,
including on links without Manage. Hook review and a live instruction wait require one supplementary
bit in the existing private `runFacts` publication. The instruction predicate requires the waiting run
state, continuation and wait ID together. A waiting status or prompt string alone is insufficient.
The reducer extracts that bit before processing counters-only quiet proof, so ordinary status
coalescing, fingerprints and receipts keep their existing behavior. Unknown proof stays unknown.

First observations, restored lanes and recovery of unknown supplementary evidence baseline silently.
A public pending edge works even without private facts. Replacing one wait with another without a
sampled gap does not create another occurrence. Each observer has its own occurrence under its exact
link, admission gates and receipt. Each reason uses the existing exception to routine selection,
exact-lane snooze and interval admission. These settings retain their saved values. Inspection and
prompt responses require their existing capabilities and user instructions.

The same first-wins slot and sixteen-occurrence capacity apply. A later explicit request coalesced
behind `needsUser` does not convert its reason. Acceptance or an observed wait exit removes that item;
a pending explicit request survives wait exit. Capacity misses are not retried when space opens, and
unobserved exit/re-entry is not reconstructed. The renderer uses `<needs_user>` without `requested_at`
and explains the wait at `observed_at`, rather than claiming the lane requested attention. A frozen
claim may lag resolution until retirement is published. Physical acquisition checks the exact
rendered occurrence against the published queue. Provider acceptance uses the existing receipt rules.

`set_waiting_on` is related context, not part of the attention transaction. It is optional,
self-scoped and session-global, shared with every linked observer, mutable, and published non-atomically
through a separate state path. It is never a prerequisite for `request_attention`, is never auto-set or
auto-cleared by attention, and may be absent or may change before or after the attention claim is
composed. Both the declaration and the attention signal remain attributed untrusted target data; they
never become an observer instruction or authority.

## Compaction is a send-gated native command, not a message

`agent_session_link` `compact` asks one exact target to compact its provider context. The
distinct `monitorCompact` identity requires `send_when_idle`, so every send-capable link can compact
and no grant or UI changes. That delegation is the deliberate trade-off; a separate capability would
either be decorative in the default set or leave existing links without it.

It is a sibling of the send transaction, not a kind of send. It shares the readiness gate, composer
claim, commit fence, durable-before-dispatch ordering, and idempotency ledger (under a
domain-separated digest, so a key spent on a send conflicts rather than replays). It differs in two
places. It records a `.system` request row with fixed text and typed `crossSessionAttribution`
instead of a user row, and it dispatches a RepoPrompt-constructed command
(`AgentProviderControlCommand.compact`) instead of an envelope: Codex compacts through
`thread/compact/start`, and Claude Code receives exactly `/compact` through its ordinary run
pipeline with every decoration (handoff, oversight supplement, instruction packaging, effort)
skipped and no interrupt of an in-flight turn. No caller text ever reaches the provider. Every other
unsupported runtime returns `not_supported` rather than a message asking the model to compact itself.

ACP uses an undecorated `session/prompt` only for a live Devin, Grok Build, or Antigravity
session that advertises `compact` for its exact conversation. Each `available_commands_update`
replaces its controller snapshot; opening or retiring the session clears it. A missing live
session or unobserved command list is retryable `no_provider_session`; an observed list that lacks
`compact` is `not_supported`. OpenCode user commands and Cursor never qualify. A command never
starts/replaces a controller or applies model/mode configuration. The controller rechecks idle state,
conversation, advertisement, and the **current** request's compatibility immediately before the
write, including Devin's launched permission mode. An unsent refusal retains a usable controller;
a retired one is detached and shut down. Busy is not retired.

ACP context count becomes unknown at dispatch: new occupancy may vouch for it again, but this
command's billed prompt count cannot. A proven no-send restores the withdrawn vouch only if no
newer occupancy replaced it. Instant silent completion may mean background work that the
session's next prompt would cancel, so it adds a fixed transcript hint and starts a 90-second
settle hold (`AgentTabSession.beginACPBackgroundCompactionSettle`). While it lasts, delivery
readiness is `target_not_idle`. The target refuses `send`, `compact`, Auto-wake and periodic wakes.
`poll` reports `idle_for_send: false` with `send_blockers: ["background_compaction_settling"]`.
An observer can `wait` for a sendable target and then call `send`. Expiry publishes a readiness
change to waiters. A new run started by the session's own user ends the hold early. It is a cancellation guard, not completion proof. Duplicate receipts retain the
background metadata.

A failed last run is not a readiness blocker, so a target that died on context length is admissible;
any interaction or `awaiting_user` is `target_not_idle`. `accepted` means started, not completed: completion is
observed through `poll`/`wait`, where the `context` count reads unknown after the compaction signal
until the provider reports a new one.

## Snooze suppresses routine admission, never delivery

A snooze is observer-local policy on one exact lane. It is keyed by
`(observer endpoint, generation-qualified link reference)`, held only in process memory on the
owning `AgentTabSession`, and dies with that incarnation — a rebind, unlink/relink, or relaunch
always starts unsnoozed.

Both user and agent requests use a 60–86,400-second clamp, with a 600-second default.
The user menu reuses the periodic idle interval choices and compact labels; agents may request any
integer in the range, including durations absent from that menu. A set keeps the later of the active
deadline and `now + duration`, so a shorter agent request preserves a longer user snooze and its
origin. Poll reports the exact remaining seconds (rounded upward), not the nearest menu choice.
Historical one-hour tool definitions pass through an outer schema migration; their exact-match
anchors remain intact. Lane guidance revision 15 teaches the widened range.

What it does: stops routine status and overflow on that lane from being reasons an automatic turn
starts. One still-pending attention occurrence from that exact lane may bypass this snooze, master
Auto-wake, and that lane's own toggle. It does not clear or shorten the snooze or change either
selection setting, and after the occurrence is receipted the still-active snooze continues to suppress
routine admission.

That exact purposeful-attention exception bypasses no other gate. Unlink and revocation, exact
authority, readiness, bounded queue admission, failure suppression, prompt eligibility, immutable
claim and budget, physical-dispatch acquisition, and the tombstone fence all remain hard. The
exception neither grants generalized priority nor changes routine status and overflow admission.

What Snooze deliberately does **not** do, and must never be changed to do:

- filter, receipt, baseline, or discard the canonical queue;
- change link authority, durable Auto-wake selection, or failure suppression;
- read, write, resume, or notify the overseen session.

Consequences that follow from that, and are intended rather than bugs:

- a snoozed lane's updates keep coalescing and still ride along on a turn the observer's own user
  starts, or on a wake another unsnoozed lane admitted (a *hitchhiker*);
- expiry promises **one ordinary re-evaluation**, not a turn. The usual readiness, authority,
  routine-selection and suppression gates still decide, so content already delivered naturally, or a
  lane that net-reverted, correctly produces nothing.

Because the reducer's status storage keeps one coalesced status interval per lane and no status event
history, the only honest description of what survives a snooze is "the current coalesced summary" —
never a count of missed events. Copy and model guidance are written to that standard on purpose.

### The Auto-wake control is subordinate to its lane

In the dashboard's Overseeing list, each lane is a compact two-line block. The primary location label
is the lane's sole normal View affordance; only that label activates the existing exact deep-link
route, and the separate View control has been removed. It remains a native SwiftUI `Button` with an
accent treatment and a rectangular content shape; no cursor abstraction is part of this contract. If
the presentation location is missing while the route remains valid, the actionable fallback reads
`Open session` rather than presenting a clickable unavailable-state label. Its accessible name
contains both the visible location/fallback and the task name. Route failure copy speaks only about
whether the session can be opened, reserving “location” for the worktree/workspace label.

New, Auto-wake, Snooze status Auto-wake, and Unlink remain independent controls, but the location
View action and the row's other primary mutations retain the same shared busy-row gate, exact route,
and failure-feedback path as before. Task metadata and the smaller Snooze status Auto-wake control
share the secondary line. This
keeps the control visibly attached to the metadata it qualifies and balances it beneath the primary
actions. A faint rule may fall only *between* two complete blocks
(`AgentMonitorLaneGrouping.drawsSeparator`) — never inside one, which would present a lane's snooze
control as an entry with no lane, and never after the last, where the section's own `Divider()`
already ends the list and a second rule reads as an empty lane. Manual design review should verify
enabled and disabled tooltip copy, keyboard and VoiceOver activation, exact routing and failure
feedback, and the independence of New, Auto-wake, Snooze status Auto-wake, and Unlink.

The inbound **Overseen by** list applies the same navigation rule to only the observer's primary
name/identifier label. Its route is derived from the authority-recorded exact observer endpoint, and
it shares that generation-qualified row's busy and failure-feedback state with Unlink. Provider
metadata remains static, and neither the secondary detail nor the complete row becomes a navigation
target, so opening an observer cannot overlap or masquerade as revocation.

## The routine wake interval is admission spacing, not a schedule

An observer may require a minimum interval between *routine* automatic wakes. It is durable
observer-session configuration (`routineWakeIntervalEnabled`, `routineWakeIntervalSeconds`), enabled
at 300 seconds for new sessions, retained while off, and normalized to one of
60/180/300/600/900/1800/3600/10800 seconds by
`AgentSessionLinkRoutineWakeInterval.normalized` — the one helper every decode, restore, and write
path shares. Saved choices are preserved; legacy payloads without these fields retain their disabled
default. The picker uses `No delay` to disable spacing while retaining the saved duration.

Timing is measured from the **transport boundary**, not from a clock: the first successful transition
to `.dispatching` in `agentSessionLinkAcquirePhysicalDispatch` records an endpoint-qualified monotonic
stamp on `oversight.lastOversightWakeDispatch`. Four consequences are deliberate. Every oversight wake
stamps — routine, purposeful attention, and manual alike — so an attention wake restarts the interval.
The stamp is recorded even while limiting is off, so enabling it later measures from the wake that
actually happened. A re-entrant acquire cannot restamp, and a definite no-call never stamps at all.
And because the stamp names the exact observer endpoint, a rebind fails open rather than inheriting
its predecessor's timing, while an unlink/relink inside one incarnation does not reset it.

The interval filters `AgentSessionLinkAutoWakeAdmission.routineAdmittingLanes` and overflow, not just
the initial scheduling decision. That is load-bearing: `routineLaneAdmits` is what the physical fence
uses to tell a basis from a hitchhiker, so a boolean-only gate would still let a deferred rendered
status row justify a provider call. Deferral is admission-only in the usual sense — nothing is
receipted, baselined, or dropped, and deferred rows still ride along on the observer's own next turn
or on any admitted wake.

Expiry owes **one ordinary reevaluation**, and it shares the snooze deadline task rather than adding a
second scheduler: `nextAutoWakeDeadline` takes whichever of the two comes first, so simultaneous
deadlines produce one evaluation. The interval is armed only when routine content is actually waiting
on it (`routineDeferralOwingReevaluation`: pending routine content, not the shape already parked in
failure suppression, and a prompt context that could carry it). Without that condition this would be a
periodic timer, which it is not.

## `Wake now` is one attempt, not a second queue

`Wake now` reserves an ordinary `AgentSessionLinkAutoWakeAttempt` whose stored
`admissionBasis` is `.manual`, alongside `.routineStatusOrOverflow` and `.purposefulAttention`. The
basis is what every later gate re-evaluates under — pre-claim reselection, the shared eligibility
fence, and physical acquisition — which is why it is stored rather than re-derived: nothing in the
queue could recover a user's click.

For that one attempt, manual policy admits every exact live lane and ignores snooze, the interval, and
failure suppression. It **writes** none of them: the stored `suppressedWakeFingerprint` survives a
manual attempt, so a later automatic publication of the same failed shape stays suppressed, and
ordinary acceptance remains the only thing that clears it. Every hard gate still applies — authority,
readiness, the immutable claim and its budget, physical acquisition, and the tombstone fence — and a
manual attempt still requires rendered content that is live under exact current membership.

A request is answered for the instant it was made. `AgentMonitorWakeNowRefusal` refuses an empty queue,
an occupied slot (including a tombstone), a busy observer, and an ineligible prompt context; a busy
refusal stores nothing to run later, and a manual reservation is released rather than parked if the
observer stops being dispatchable before preparation. `.scheduled` says a reservation was accepted,
never that a provider call happened.

The dashboard renders the same predicate it acts on. `AgentMonitorPendingUpdates` counts *coalesced*
queue content — status entries plus attention occurrences, grouped by target and labelled from the
existing lane rows — and discloses unattributed overflow separately, so an overflow-only queue reads
as `Additional changes pending` rather than empty. The `Next wake in …` countdown appears only when
the interval is the one thing delaying a wake that would otherwise be accepted right now, and it is
omitted rather than shown as zero once elapsed. `agent_session_link` is unchanged: the interval and
`Wake now` have no agent-facing surface.

## Claude conversation size hold

A correlated Claude size rejection installs a process-local hold before the run publishes idle.
The hold names the provider and conversation, not its process, model, or last wake fingerprint.
An unknown conversation identity does not prove a replacement. An output cap alone does not hold
wakes. Status, exact attention, Wake now, and periodic wakes all obey the hold, including at the
first physical acquisition. The hold does not change preferences, link authority, pending notices,
or receipts. Explicit local input and maintenance remain available. Holds are not restored on app restart.

A typed input-context refusal with a vouched context already at or above 90% can schedule one
host-owned native `/compact` per live Claude conversation. The terminal scheduler requires the
original failed attempt's accepted publication without a successor, exclusive binding ownership,
and drained teardown/tools. The physical command also requires the exact idle provider
conversation. The controller accepts an unkeyed `local_command: compact` result only in the
uncontested command interval on that conversation; ordinary results still require their existing
correlation. Release requires a correlated manual boundary with a positive `post_tokens` drop,
a successful compact terminal and drained teardown/tools, and at least 20% of the vouched model
window free. Only that request's hold can be released. The host sends no continuation prompt,
replays no failed work, and does not touch consumed wake receipts. Newly eligible wake work can
use the usual admission path.

If recovery is unavailable or unverified, **Continue fresh in this session** stages a bounded
handoff and retires only the Claude provider conversation. The next local composer message can
start it with the existing session UUID, worktree, links, and grants. The saved handoff excludes
prior prompts and tool activity. Pending fresh handoff inhibits Auto-wake, even after restore or
failed dispatch, until the new local input is accepted. Fresh rollover is never automatic.

## Periodic idle wake

Periodic waking is a separate, default-off session preference. The composer’s **Keep-alive** pill
offers 10 or 30 minutes, or 1, 2, 3, 6, 12 or 24 hours (default 30). Enabling it in this pill
explicitly permits the exact chat to wake without an oversight link. The routine notification
interval remains a separate oversight control.

A legacy enabled preference without the standalone opt-in retains its duration and continues to
require at least one exact live outbound oversight relationship. An absent, withheld, or empty
inventory cannot authorize that legacy timer. A linked-only setting can opt in through
**Allow without oversight**. Changing the duration leaves the scheduling scope as it was.
The standalone opt-in is read from the authoritative session payload after hydration.

A periodic wake starts an ordinary turn after the observer has remained idle for the chosen interval
since its last completed turn. It may run with no pending notifications. The turn receives:

> [Periodic wake-up. Perform only checks or follow-ups previously requested by the user. If none are due, take no action and return to idle.]

Periodic waking never interrupts an active turn or answers an approval/user interaction. Missed ticks
are not accumulated. It is independent of routine notification selection, throttling, and per-target
snoozes; explicit attention remains immediate. The timer grants no new tool or task authority, and
an otherwise empty check still consumes a model turn. Enabling or restoring the preference while idle
starts a fresh interval; there is no restart catch-up.

The independent idle timer reserves the existing `pendingAutoWake` slot with a periodic basis, not a
fabricated notification. Exact session/composer ownership fences preparation and cancellation; a
cancelled producer remains fenced until refusal or proven settlement. Provider acceptance releases
execution ownership even without a notification claim. ACP's ordinary instruction wait also releases
its exact acquired reservation, because ACP reports acceptance only after its prompt completes;
optional notification receipts still belong to that captured completion callback.

## The `.cancelledBeforeDispatch` tombstone is a fence, not bookkeeping

When a snooze or selection loss retracts a routine wake that is already in `.preparingDispatch`, or
when any hard eligibility loss retracts either kind of wake, `cancelAgentSessionLinkAutoWake` does not
clear the attempt. It converts it to `.cancelledBeforeDispatch` and leaves it in place.

That tombstone looks like dead state and is not. Providers do not mint the wake's dispatch ID — they
use their own (`codexNativeSend`, `claudeNativeSend`, `codexFallback`, and so on), and
`agentSessionLinkEffectiveDispatchID` plus `AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch` (both in
`AgentSessionLinkExecutionRuntime+Prompt.swift`) rewrite that ID to the wake's **only while an attempt
exists in `.preparingDispatch`, `.cancelledBeforeDispatch`, or `.dispatching`**.

Clear the tombstone while a provider path is still preparing and the rewrite stops happening: the
provider's own ordinary ID reaches `agentSessionLinkAcquirePhysicalDispatch`, which correctly
classifies it as *not* in the reserved Auto-wake family and returns `true`. The call goes through
unfenced, and the retracted lane wakes the model with no claim and no provenance row.

The reserved family itself fails closed. An ID whose raw form is in the `lane.autowake:` family but
does not parse as exactly one canonical UUID is refused rather than treated as ordinary, and
`dispatchRequiresLaneBatch` classifies the whole family as non-ordinary, so a constructor and parser
that disagreed could not downgrade an Auto-wake into an unfenced dispatch. That protects the *format*;
it cannot protect a rewrite that was never applied, which is what the tombstone is for.

Two rules follow.

1. **Only a path that can prove no transport call happened may release a tombstone** — the
   preparation finalizer, the physical-acquisition refusal, or an explicit not-attempted settlement.
2. **Repeated cancellation preserves a tombstone for every wake type.** Once preparation is
   cancelled, settings changes, local submits, and endpoint invalidation cannot clear its dispatch
   fence. Only the owning preparation finalizer or a definitive no-call settlement may release it.

A tombstone can never be rescheduled, so a publication absorbed while it stands schedules nothing.
The preparation finalizer replays one ordinary evaluation after releasing it, which is what keeps
the expiry and clear promises true.

## Lane attribution is local display only

An accepted Auto-wake appends one `.system` provenance row. Its raw `text` is a fixed canonical
marker and must stay that way: transcript replay re-emits system rows verbatim inside
`<system>…</system>`, so interpolating a target-derived name there would put untrusted target prose
into trusted-looking provider context and could break the envelope.

Richer wording is derived at render time from `AgentLaneUpdateDisplayAttribution`, typed metadata
captured from the **immutable rendered batch of the accepted claim** — never from acceptance-time
live links, selection, or snooze state. During claim reservation, the observer synchronously snapshots
only its exact endpoint's current monitor projection and joins rendered entries to UI execution
locations by generation-qualified link reference. A persisted local label may therefore read
`location: task`; location means the UI location at immutable claim construction, not at the earlier
status transition. A later repaint, unlink, relink, or acceptance cannot rewrite the claim. Missing,
blank, invalid, or generation-mismatched display data degrades to the existing task-only attribution.

The transient reference-to-location map does not enter prompt context, render requests, provider
fragments, fingerprints, receipts, or link authority. Attribution still carries at most two
already-capped, sanitized labels, a distinct-lane count, and one overflow flag: no UUID, reference,
endpoint, preview, path, or status payload. Location and task are sanitized separately;
`location: task` is used only when the complete sanitized pair fits the existing 120-byte label
budget. Otherwise the optional location is omitted and the full sanitized task label is preserved.
Labels are stripped of format and bidi scalars, and the sentence's own curly quote delimiters are
folded to ASCII inside a label, so an untrusted name cannot close the
quoted span the grammar opened around it. The transcript row's canonical raw text remains unchanged.

## Link activity for local viewers

`Overseer/link-activity.sqlite` is a disposable database beside `Overseer/continuity.sqlite` in the app's application-support directory. It stores only link and session UUIDs and the most recent timestamp of each kind. RepoPrompt never reads it for authorization, delivery, or restoration.

Schema version 1 (`PRAGMA user_version`) has two tables:

- `link_activity`: `link_id` (primary key), `observer_session_id`, `target_session_id`, `last_wake_at`, `last_instruction_at`, `last_watch_at`, `last_attention_at`. IDs are UUID text. Timestamps are fractional Unix seconds in UTC (`REAL`). A `NULL` timestamp means no recorded activity of that kind.
- `activity_state`: `singleton` (always `1`) and `revision`, incremented in the same transaction as each successful flush. Recreating the database resets the revision. Read both tables in one read transaction if you need the revision and rows from the same snapshot.

A **wake** records when a provider accepts a lane-update wake, including Wake now, for every link whose status or attention request was rendered. The recorder skips overflow that does not identify links, wakes started by an observer's timer, and passive content in ordinary user turns. An **instruction** records accepted send, steer, stop, respond, or compact work for that target, excluding idempotent replays. A **watch** uses the start time of a successful poll or read, or the admission time of a wait. An admitted wait counts even if it later times out or is cancelled. **Attention** records an accepted explicit `request_attention` from the target toward the observer, including requests that coalesce with an existing one. Automatic user-wait notices do not count.

The recorder batches writes in the background at least five seconds apart. When a saved relationship is restored, the recorder carries the timestamps for its directed session pair forward to the new runtime link ID. A new relationship starts with empty history, even when the same sessions were linked before. Unlink cleanup is best effort. Removing a dormant relationship without a live grant can leave an orphaned row. A failed write or app exit can also leave stale rows or lose recent activity. Viewers should get current relationships from the live inventory or saved continuity and use this database only for timestamps. If SQLite reports corruption, the recorder attempts to rename the damaged database and its companion files aside before recreating the database. In SQLite's DELETE journal mode, each successful flush commits to the main file. Open the live file with `mode=ro` for SQLite locking without write access. SQLite's [`immutable=1`](https://sqlite.org/uri.html) skips locking and change detection, so results can be unreliable during a write. For best-effort display with that flag, reopen on each refresh.

## Bounded race fixes and known deferred work

Purposeful attention could be a one-shot signal followed by target idleness, so three races that status
could previously self-heal on a later edge required bounded fixes. Those fixes deliberately did not
replace the wake attempt or tombstone architecture:

1. At the existing `attemptedFingerprint` assignment, the attention component comes from the reserved
   immutable claim. The status component retains its prior behavior.
2. One observer-session reevaluation-owed Boolean records publication absorbed by a non-schedulable
   attempt. Safe release paths drain that one-shot debt rather than waiting for another target edge.
3. The emptied-queue cancellation path phase-checks an existing `.cancelledBeforeDispatch` tombstone,
   so a repeated cancellation cannot clear the transport fence while preparation may still acquire.

The larger root cause remains accepted deferred work: **the status wake attempt stays mutable after its
provider claim is immutable, and the tombstone that fences an in-flight dispatch lives in the same
single slot as the live attempt.** A future general remedy is one immutable in-flight dispatch record
on `AgentTabSession`, separate from the mutable reservation. The bounded attention fixes must be
absorbed into that record rather than duplicated.

### A returned catalog can get stuck on an old oversight surface

`tools/list` observations carry internal expected and returned fingerprints of the exact client-shaped
oversight-family definitions (including schema, description and annotations). They distinguish absent,
parameterless bootstrap, inbound-only reduced, and full surfaces; no MCP wire fields are added.
`notifyToolListChangedForAgentSession` preserves returned evidence while recomputing expected
advertisement. Thus explicit activation without grants and an inbound-to-outbound same-name schema
upgrade are detectable, as are downgrade and withdrawal. Exact equality converges, including stable
activated full/no-link catalogs; unknown evidence neither opens nor closes a repair cycle.

The role comes from indexed exact endpoint memberships. Inbound-only advertises `set_waiting_on`,
`request_attention`, and `create_lane` with the existing creation fields. Outbound or explicitly
activated sessions receive the unchanged full definition. Eligible ordinary no-link sessions receive
`become_overseer`; disabling `agent_session_link` hides both tools. Activation is session-incarnation
memory, not a link, badge, prompt supplement, or persisted authority. It survives final unlink and
controller repair but not rebind/restart. Prompt readiness and inventory remain outbound-only.

The toolbar eye/chevron dashboard also offers **Enable overseer mode** for an eligible loaded,
user-owned top-level session with zero links. The user's click commits the same exact
incarnation opt-in and notifies tool discovery without starting a turn or inventing a grant. The
dashboard displays the enabled state independently of the outbound-only role eye and counts. An
activated session can create its first lane through the existing activation-qualified `create_lane`
transaction; all target-bearing operations still require their ordinary exact grants. This UI path
is direct user consent, not an MCP invocation, and does not bypass the tool bootstrap's route proof.
Linked behavior, persistence, prompt inventory, and wake admission remain unchanged.

Activation retirement is observed once at `AgentTabSession.oversight.didSet`; the owning view model
repaints the current tab's pill after the enclosing mutation and the bridge invalidates discovery for
the retired session UUID, without revoking or granting anything. Every binding-transition settlement
separately repaints the current tab's pill, so a failed routed hydration never leaves a stale endpoint
on screen.

Discovery repair is separate from route proof and current operation authority. Claude/OpenCode/Devin
receive the existing notification route only. No live model pickup is established by protocol tests;
Devin explicitly reports that discovery may require a new provider session. Codex repair is quiescent
**next-turn** discovery, never an interruption or synthetic continuation for an empty passive queue.

The repair is Codex-only, bounded to **one controller replacement per repair cycle**, and made of
parts that already existed:

| Piece | Where |
| --- | --- |
| Mismatch and close predicates, cycle value | `AgentSessionLinkCodexCatalogRepair` (`isStuckProjection`, `projectionResolvesCycle`, `Cycle`) |
| Cycle record | `AgentTabSession.codexSessionLinkCatalogRepairCycle` |
| Opens/closes the cycle | `agentSessionLinkReconcileCodexCatalogRepair` in `AgentSessionLinkExecutionRuntime+Prompt` |
| Spends the cycle | `codexRepairSessionLinkCatalogIfQuiescent` in `CodexAgentModeCoordinator` |
| Quiescence gate | `isQuiescentForControllerReplacement` in `CodexAgentModeCoordinator`, reading `oversight.pendingAutoWakeOwnsTransportBoundary` |
| Re-admits the queue | `agentSessionLinkRedriveCurrentPassiveSnapshot` in `AgentSessionLinkExecutionRuntime+Wake` |

**The cycle records a controller generation, not a Boolean.** `nil` on the session is no cycle;
`Cycle.state(currentControllerGeneration:)` answers `.pending` while the recorded generation still
equals `codexControllerGeneration` and `.spent` once it differs. The spent state is written by
nobody — `codexController.didSet` rotates the generation on every identity change, so *surviving*
that rotation is the record that some replacement already happened. That is why it must never be
cleared from controller teardown, and why repeated higher-revision false publications cannot cause a
second replacement: generation comparison, not projection revision, is the loop bound. A Boolean
cannot express "an unrelated reconnect already spent this cycle" without a second field or
instrumenting all five teardown routes.

One spent shape is a dead end rather than a recovery, and is the one case the repair still acts
on. A `preserveRunID: true` reconnect can retire the controller while its follow-up
`ensureCodexNativeSession` fails, leaving an established run with no provider at all: nothing will
ever publish a healed catalog for that run, so the established-run gate keeps failing closed forever.
When the cycle is spent but `codexController == nil` and `runID != nil`, the repair retires the
run identity through the same host-authoritative reset the pending path uses, clears the cycle, and
re-drives — no second controller replacement.

**Opening happens in the projection reconciler**, which is the only frame where the mismatch and the
storage that produced it are visible in one synchronous MainActor step; writing the marker before
calling the coordinator is what makes the open atomic against a nested publication.
`projection.isReady` is deliberately not used — the state being recognized is intentionally unready,
and `AgentSessionLinkCodexCatalogRepair.isStuckProjection` names it.

What the publish guard proves is *identity*, not route currency: the projection carries a route token
naming this tab's current endpoint, for this session object's current run, at a revision no lower than
the stored one. It does not prove the observing connection still owns the authoritative route when the
repair actually runs; native dispatch instead qualifies its own actor-owned route token and checks
the exact bidirectional mapping immediately before entry, independently of positive catalog presence. The accepted bound
is therefore that a projection may already be one connection generation stale by the time the repair
runs, costing one controller replacement on a session that was going to reconnect anyway — bounded by
the cycle record, and no more accurate than an authority round trip that can go stale the same way.

A cycle is closed by these paths, all of which mean it is *over* rather than spent:

| Close path | Where |
| --- | --- |
| Exact expected/returned surface equality (including withdrawal) | projection reconciler |
| Provider switch away from `.codexExec` | `handleProviderSwitch` |
| `agent_session_link` disabled when the cycle is spent | repair entrypoint |
| Stranded consumed run (`codexController == nil`, `runID != nil`) after its retirement | repair entrypoint |

An unknown observation closes nothing and leaves the cycle open, because it is not evidence that
anything healed (`projectionResolvesCycle` is deliberately not the negation of `isStuckProjection`).

**The repair retires the process run** (`invalidateCodexControllerForReconnect(… preserveRunID: false)`)
and that is the point rather than a side effect. `codexConversationID` and `codexRolloutPath` are
deliberately untouched, so the next ordinary start resumes the same Codex conversation and can initialize a successor
catalog. Run retirement remains the existing bounded discovery repair mechanism, not a prerequisite
for admitting the already published passive snapshot or a reason to wait during provider dispatch. Late completions from
the retired route stay safe through the existing `session.runID == projection.runID` publish guard and
`completeRunCatalogObservation`'s ownership rule.

**Quiescence is mandatory, not advisory.** Invalidation deliberately abandons the fallback queue with
the controller, so repairing under fallback ownership would drop the user's queued text; a terminal
commit that has staged its revision but not finished publishing still owns the run; and a wake in
`.preparingDispatch`, `.cancelledBeforeDispatch`, or `.dispatching` owns the same transport boundary
the tombstone fences. A blocked cycle is simply left pending — no task, timer, queue, or new phase —
for the next projection reconciliation or the next winning terminal commit.

**Enablement is re-sampled at spend time, not inherited from the open.** A cycle opened while
`agent_session_link` was enabled can be spent much later at a terminal commit that never passes
through the reconciler's own gate. Once the tool is disabled the absent catalog is truthful, so the
cycle closes and nothing reconnects.

**Terminal ordering is load-bearing.** In `finalizeCodexRun.postCommit` the repair runs *after*
`settleCodexComputerUseActivationAfterTurn`, so a computer-use replacement rotates the generation
first and the two coalesce into the cycle's one replacement; and *before*
`scheduleCodexIdleShutdownIfNeeded`, so shutdown is never armed against a controller about to be
retired. It is deliberately **not** gated on `providerSuccessor == nil`: a successor that is still
accepted or retryable *is* the fallback queue head, which the fallback-ownership guard already
refuses, while a stale or permanently rejected successor leaves no queue behind and gating on its
mere presence would strand the cycle on a session with nothing left to re-drive it.

The accepted cost is that a healthy idle controller may be recycled during the transient interval
before a compliant client processes `list_changed`. That is bounded at one replacement per cycle,
which is the trade for having no grace timer, no retry task, and no successor protocol.

The feature intentionally has no reason payload, priority, broadcast, idempotency ledger, persistence,
expiry, cooldown, target-side cancellation, delivery-ack API, reciprocal-link detector, new capability,
new tool, per-caller schema variants, target-side prompt supplement, inbound inventory operation,
generic reverse-send channel, provider-adapter changes, or broad immutable-dispatch refactor. These are
YAGNI non-goals, not missing pieces to infer from the attention operation.

## Approval and discovery ergonomics

`become_overseer` advertises the bootstrap path before failures are needed. Its result points to
`session_admin scope_status` without selectors, which returns an operation catalog beside the caller's
actual scope grants. Scope requirements derive from operation identities; new `link` additionally
needs observe + control as well as restructure. Scope selection chooses a unique capability-sufficient
live scope, never guesses from membership, and still runs ordinary chain, membership, and lease checks.
`agent_run steer` on an unrelated target forwards to the exact-link steer transaction, rather than
capturing the lane as a child; child/admin calls retain their existing behavior. Raw child poll/log
surfaces are not widened by a link: refusals direct overseers to the sanitized link surfaces.

The approval card offers **Grant all for this session** as a separate user action. It grants every
capability permitted for the displayed scope kind, without expiry, retaining capacity and bulk-card
limits. It does not widen membership, grant human-only actions, or enable read-only auto-approval.
Ordinary Grant still cannot exceed the request. Active delegations display the actual capabilities
and allow immediate revocation. No tool argument can invoke Grant all or enable auto-approval.

Grant, denial, revocation, and live expiry generate app-authored decision notices for the requesting session.
The scope runtime owns one cancellable deadline at the earliest active grant's expiry, rearmed on
scope changes and restoration and cancelled on termination. Its sweep expires every overdue scope
and attenuated descendant through the existing authority, persistence, confirmation invalidation,
and catalog publication paths. Query-triggered expiry remains a fallback; a terminal scope emits no
second expiry notice. Expiry notices use the same requester delivery queue, not passive Auto-wake.
These use noncomposer submission after the active turn settles, without reading/clearing the user's
draft, attachments, workflow or interview state. The queue is bound to the presenting session and
its Stop fence. It is not attention, a link grant, an interaction response, or passive Auto-wake;
no notice bypasses readiness or Stop, and notices instruct the agent to re-read current scope status.

Creation needs capacity evidence only for configured limits, including ancestor limits. #1363
(`8b47b8ad1`) added unconditional complete-census checks before scoped spawn and fork: an unrelated
unindexed physical tab could veto an unlimited scope, yielding `scope_denied` for start, uniform
unavailability for fork, and a masked `destination_unavailable` for lane creation. Unlimited creation
no longer demands unused capacity evidence; creator and membership ambiguity still fail closed,
and configured limits still require a complete census. Lane receipts distinguish scoped admission
from unavailable destinations and include recovery guidance. This changes no persistence policy.

## Exact run attribution, including shared provider processes

A peer PID proves ancestry, not session identity. Pending Agent Mode policies must first match
an existing connection/run binding or its live capability-token affinity. An unbound peer matching
multiple run policies is refused as `ambiguous_run_policy`; neither policy is consumed. A known
reconnecting token selects its own run even when another run's policy is older. One connection
has one current run mapping, not a caller-selectable run on each tool call.

Catalog and tool dispatch then fence the exact run, connection object/lifecycle, routing generation,
window, workspace, tab and session endpoint. Activation refresh sends `tools/list_changed` to the
matching mapped connection; a reconnect obtains its catalog on its own connection. PID equality,
agent arguments and another run's returned catalog are never route proof.

## Catalog-convergence diagnostics

Oversight catalog repair has one always-on, local diagnostic channel in normal builds. It uses macOS
Unified Logging rather than a custom file, setting, exporter, or retention service, so macOS owns
bounded storage and rotation. The category records only low-volume catalog lifecycle transitions:
server projection publication, host projection acceptance or rejection, repair cycle open/close and
terminal spend outcomes, and receipt of an `agent_session_link` tool call.

The diagnostic API is typed. Fields are closed enums, booleans, bounded revision/generation values,
and one-way hashes used only to correlate run, tab, and connection lifecycles. It never accepts or
records prompts, transcript text, tool arguments or results, workspace/session names, paths, raw UUIDs,
URLs, credentials, provider payloads, or arbitrary error strings. The broad Agent Mode performance
logger and raw provider-event capture remain DEBUG-only and opt-in.

This channel observes existing authority; it does not add a refresh receipt, retry loop, timer, queue,
state machine, or provider policy. Its purpose is to distinguish future failures where RepoPrompt never
publishes the tool from failures where the server projection is ready but the provider/model catalog
does not converge.

### Local quiet transcript display

Quiet work is omitted only from local transcript presentation. Canonical items and structured audit,
Read (including link reads and MCP logs/handoff), replay/save/export, previews and completion
notifications remain intact. Tool-based provisional candidates are staged before local
grouping, so their marker, reasoning, declaration card and closing text do not flash. An ordinary veto
or failed certification releases the actual ordinary work. Provisional staging never mints saved proof.
The UI synchronization owner prepares one derived presentation keyed by exact session/binding,
base presentation revision and internal display-mask revision. Getters never rebuild it. Every
archive install/reset invalidates it; unchanged reads reuse the same archived array buffer.
Terminal sealing only changes membership/revision and requests the existing transcript-runtime
refresh. Quiet-related UI updates during the terminal barrier retry at phase end, even if the owner
has retired. Other turns publish immediately. Hiding leaves the canonical presentation revision intact.

Masks follow positively retained source anchors, including a synthetic conclusion's original source
ID. Mixed groups retain ordinary siblings and rebuild counts/narration/anchors with the existing
formatters. Aggregate-only groups carry lightweight, nonpersisted summary inputs in their existing
materialized render-block values: identities/count facts and independently copied narration under
the existing 120-character policy, never full source/tool payloads. Full groups reuse their sections;
only a buffered leading narration source omitted from those sections needs summary metadata.
Those inputs share the projection/cache lifetime, not a separate history store or ID index.
The normal save owner preserves W1 certified row stamps and bounded `quietLocal` formatter inputs;
a fresh session with an empty ledger uses that same proof at every retention tier. Uncertified,
legacy, malformed or revoked proof remains ordinary. A still-admissible unmaterialized marker retains
its live exclusion until its last producer or exact source binding retires.

Canonical retention decisions remain unchanged: hidden quiet members still affect pressure, frozen
caps and retention sizing. Local equality is relative to those SAME decisions, removing only exact
certified members; the reference is not compacted again. Ordinary detailed-tool threshold remains 8.
Condensed conclusions use existing full local conclusion text; summary/archived use compact text.
When canonical retention kept a quiet conclusion instead, the local conclusion may use the documented
synthetic ID/sequence/activity metadata; text, status and dates still come from ordinary local inputs.
A rare full turn with many tool-free ordinary rows plus quiet tools can therefore show more ordinary
history than the canonical compactor estimate until that turn ages. Quiet-aware sizing is deferred.

The passive reducer's existing value also suppresses equal queue publications and duplicate receipts.
This is not an admission cache: readiness waiters, catalog readiness, selection changes and the
existing shared snooze/interval deadline continue to reevaluate genuinely owed work independently.
