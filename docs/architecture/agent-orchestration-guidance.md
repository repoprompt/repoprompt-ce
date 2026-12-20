# Agent orchestration: choose the authority and reconcile the receipt

This is an operator/model-guidance runbook, not a new transport policy. The shipped oversight inventory teaches the short direction rule; `rp-orchestrate` teaches the recovery procedure. Neither grants permission, changes a runtime gate, promises successful recovery, or replaces the user's explicit scope.

## Confirmed source boundaries

| Boundary | Owner / evidence | Consequence |
| --- | --- | --- |
| Message provenance | [AgentSessionLinkSendTransaction.swift](../../Sources/RepoPromptAgentRuntime/SessionLinks/AgentSessionLinkSendTransaction.swift), `AgentSessionLinkMessageEnvelope` | The bridge selects `user_delegated_management` when exact current Manage authority is present, including idle `send` and a lane's first message; otherwise `send` uses `bounded_coordination`. Words in the body cannot select that framing. |
| Managed delivery | [AgentSessionLinkRuntimeBridge+AuthorizationAndSend.swift](../../Sources/RepoPrompt/Features/AgentMode/Runtime/SessionLinks/AgentSessionLinkRuntimeBridge+AuthorizationAndSend.swift), `AgentSessionLinkCommandDelivery`, `deliver`, `steer` | The commit fence re-proves management for `steer` and for sends admitted with management framing, including idle delivery. Only an active grant authorizes delivery. |
| Lane first message | Same bridge, `createLane` | The optional message authorizes `.monitorSend` and uses `send`/`queueSend`; `performSend` selects management framing from the exact Manage grant and re-proves it at commit, rather than from the operation name alone. |
| Worktree binding | [MCPWorktreeToolProvider.swift](../../Sources/RepoPrompt/Infrastructure/MCP/WindowTools/MCPWorktreeToolProvider.swift), session-binding contract; [AgentSessionTargetOperationGuard.swift](../../Sources/RepoPrompt/Infrastructure/MCP/Agent/AgentSessionTargetOperationGuard.swift), `requireWorktreeBindingAuthority` | A live exact Manage grant admits an overseer's target binding; destination change still requires an idle provider with no queued work or pending interaction. Worktree creation can succeed while binding fails. |
| Child creation | [AgentRunMCPToolService.swift](../../Sources/RepoPrompt/Infrastructure/MCP/Agent/AgentRunMCPToolService.swift), `executeStart` preparation/discard scope | Explicit/inherited binding is prepared before provider dispatch; preparation failure attempts allocated-target discard. Do not infer complete cleanup or worktree removal from the thrown error. |
| Exact prompt responses | [agent-session-oversight-auto-wake.md](agent-session-oversight-auto-wake.md#inspecting-and-answering-prompts) | Managed `poll`/`wait` inspect the current interaction; `respond` applies only to that exact ID. Manual-only prompts cannot be answered by routing around the fence. |

Prefer `steer` for managed assignments and resumes. Idle `send` and a lane's first message can also carry management framing under an exact current Manage grant. A restricted link remains coordination-only; retrying or changing message prose cannot upgrade its authority.

## Managed top-level lane versus spawned child

- Spawned `agent_run` children are the default path when oversight is unavailable. Target-bearing oversight operations require an Agent caller with the advertised tool, a current exact direct grant and the relevant capability. Eligible overseer callers may bootstrap `create_lane` without a link under the advertised activation/full-access policy; this gives no authority over unrelated targets. A managed instruction is session-local: it does not authorize the recipient to manage its own targets. No grant is reciprocal or transitive.
- For a managed assignment, prefer `steer` even while idle. An idle `send` uses management framing only when the exact Manage grant is present and re-proved at dispatch. A restricted link cannot be upgraded by choosing a different operation.
- For a fresh top-level lane, `create_lane` may assign its first job through `message`; it inherits no unrelated authority or approval. If execution-location setup is needed first, create **without** a message, inspect the returned session, grant, and execution location, bind while idle if needed, then `steer`. `created_by_you` is provenance, not permission; no created lane inherits the creator's authority.
- `agent_run` controls the caller's own spawned children; it is not a general control path for linked top-level targets. The child alternative is `agent_run op=start` with `worktree`/`worktree_id`, or `worktree_create=true` and explicit `worktree_repo_root`, `worktree_base_ref`, and `worktree_branch`. Start-only worktree arguments do not belong on later `steer` calls. Do not bypass a denied oversight mutation by spawning a child.

## Stop, bind, verify, resume

External rebinding requires the target to be idle. A self-targeted binding request can instead schedule relocation after successful turn completion; the live turn is never rerouted, and Stop cancels that pending relocation. For external rebinding, only when the user's scope authorizes stopping that exact managed target:

1. Inspect current state and any pending interaction. Do not use Stop to dismiss or bypass a user decision or explicit approval gate.
2. Use managed `stop` with a fresh key. Confirm settlement and binding readiness: idle provider, no queued work, no pending interaction. A stop receipt is not permission to assume every idle gate is satisfied.
3. Create/bind through `manage_worktree` using the exact `session_id` and explicit repository/worktree selectors. Preserve a dirty primary. Do not fall back to implicit `@wt`, first-root routing, or the primary after authority/binding failure.
4. Read back the durable binding and re-attest physical path/worktree ID, branch, HEAD, full porcelain, and RepoPrompt source routing. A created directory is not proof of a binding.
5. Deliver the authorized resume with managed `steer`. Stop never means Unlink, session deletion, or app lifecycle control.

This is a supported sequence, not a guarantee that any busy/loading/denied target can be forced into it. If idle settlement or authority cannot be established, report the exact unresolved state.

## Interrupted creation and bounded retries

A failed, interrupted, or indeterminate reply is not proof of no mutation. Inspect the returned operation/session/worktree identities and current durable state before retrying. A worktree can remain after creation or child-start preparation failure.

For child-start preparation failure, reconcile three separate facts: provider not started, allocated-child cleanup/no orphan, and retained worktree/binding state. Reuse a surviving intended worktree rather than creating duplicates. If any state is unknown, keep it unknown and reconcile before restarting. Retry only a reconciled, retryable state after a relevant change, with a bounded attempt. Repeated identical failure without state change is a blocker to report, not a retry loop.

Binding failure need not block separately permitted explicit-path immutable source/GitHub reads: pin the checkout/HEAD and scope and label source mapping. This is never a bypass of denied mutation or permission to use task-aware tools under untrusted routing.

## Decisions and validation receipts

Read the actual current `pending_interaction`, not a stale preview. Respond only with the exact current `interaction_id` and a respondable option under the user's instruction. Refresh if it changes; never replay approval. Handle authorized routine scoped prompts promptly. Manual-only, ambiguous, scope-expanding, destructive, or genuine user decisions go to the user/root coordinator through an authorized reporting path—not an assumed reverse link.

Status previews, queued jobs, interrupted jobs, and no-match test runs are not passes. Inspect current child/ticket receipts and logs; report the exit code, test match/count, and exact HEAD. For validation-only preflights capture HEAD before and after and require it unchanged. Piping a preflight to `tail` can hide the producer's failure; capture its exit code or use `pipefail`, not the final pipeline command's success.

Explicit conflict/approval gates remain binding even when source review or a rerun looks good. If told not to approve on conflict, post no approval while conflict remains; report it and seek authorized resolution. Use only operations actually advertised for this caller. Do not invent pin tools or use a tool's visibility as authority.

## Child run responses: report, not transcript

`agent_run` `start`/`poll`/`wait`/`steer` return a snapshot of the child, never its raw tool output. The contract is owned by `DomainAgentRunSnapshot.asObject()` in [DomainAgentSessionModels.swift](../../Sources/RepoPromptDomainRuntime/DomainAgentSessionModels.swift):

- `status`, `status_text`, `failure_reason`, `interaction`/`interaction_id`, `session`, `agent`, `run_id`, `transcript_item_count`, `updated_at`.
- `assistant_text`: the child's last assistant reply only (active runs: the current turn; terminal runs: the trailing response). A truncated reply keeps up to `assistantTextCharacterLimit` (16,000) content characters plus a truncation marker, within `assistantTextUTF8ByteLimit` (64 KiB of UTF-8 covering content and marker). It is cut before the first character that would cross either limit (a single oversized character leaves an empty prefix) and flagged with `assistant_text_truncated: true` plus `assistant_text_characters`, the original length in extended grapheme clusters. That count can be smaller than the published text: an oversized single grapheme reports `1`. Raw transcript and tool detail stay reachable only through explicit operations (`agent_manage get_log`, `extract_handoff`).
  The flag and original length are truncation state, not derived from the preview length: hosts that decode and republish a snapshot carry them through (`latestAssistantPreviewTotalCharacters`), and republishing never re-truncates or stacks markers. Decorations that suppress `assistant_text` drop the flag and length with it. Any code that rebuilds a snapshot from another one (for example a start-expiry snapshot) must copy `latestAssistantPreviewTotalCharacters` with the preview; otherwise every already-bounded preview, ASCII included, republishes without both `assistant_text_truncated` and `assistant_text_characters`, leaving only the marker in the text.
- `status_text` is a short label. A truncated one keeps up to `statusTextCharacterLimit` (2,000) content characters plus a trailing ` … [status_text truncated]` marker, within `statusTextUTF8ByteLimit` (8 KiB covering content and marker). Producers classify failures from their untruncated text and publish the result in `failure_reason`. Every snapshot producer, including any new headless or start-expiry snapshot, publishes a short `status_text` and carries the reply only in `assistant_text`; headless terminal runs publish `Completed`, `Cancelled`, or `Failed: <first diagnostic line>`.
- These limits bound the decoded text values only, not their JSON encoding (escaping can expand them) or the whole response.
- `worktree_binding_state`: `bound` or `unbound` whenever the producer knows the binding. A bound child also carries `worktree` (first binding) and `worktree_bindings`; an unbound child publishes `worktree: null` and `worktree_bindings: []` explicitly rather than omitting the keys. Projections that intentionally do not publish bindings (resident snapshots, expired handles) omit the state and binding keys entirely — that absence means *unknown* and is never read as `unbound`.
- `parent_worktree_bound` and `worktree_binding_warning`: when a child was started from a worktree-bound parent but is itself unbound (for example `inherit_worktree=false` without explicit `worktree` arguments), the snapshot says so. Such a child reads the logical root checkout, not the parent's task worktree, so task-aware inspection can observe base/stale state.

A structured outcome/findings/changed-files report schema is not part of this contract; a supervisor that needs more than the final reply must read the transcript explicitly.

## Validation and limits

Regression checks cover emitted oversight guidance and its re-owed inventory revision, all three orchestrate variants, unchanged restricted capability rows, catalog migration convergence/budget, and the existing distinct escaped send/steer envelopes. They prove emitted wording and preserved source fences—not model compliance or live recovery success.
