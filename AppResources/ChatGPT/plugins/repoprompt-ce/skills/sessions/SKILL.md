---
name: sessions
description: Find, inspect, continue, delegate, or monitor RepoPrompt CE Agent Mode work and native history when the user requests it.
---

# Work with native sessions

[Verify the project](../workspace/SKILL.md) and inspect the live schemas first. If the user wants to browse visually, open `open_repoprompt_workspace` once. To answer in chat, use `agent_manage` with `op: list_sessions`. Where the desktop library is advertised, choose `library: recent`, `pinned` or `active`, and use `query` to search before paging. Start with a small limit and use `matching_count` and `offset` to reach more. Prefer session titles and models to tab numbers. Do not load each conversation to label results.

For the chosen session, use a bounded `get_log` with `tail: true` where supported for the newest turns. Supply an explicit offset only when paging without tail. Check the actual session ID, agent, turn range and omissions. Do not resume a run to inspect it.

For persisted sessions, `history` defaults to all workspaces. Pass the requested workspace UUID as `workspace` even on a bound connection. For a specific exchange, search first and use the returned session ID and turn number for a bounded `get_session`. Report incomplete matches. Verify current source separately.

For an explicit request to ask another model, use the [model handoff procedure](../ask-model/SKILL.md). For requested execution, inspect `agent_manage` with `list_agents` or `list_workflows` as needed. Use the returned role, workflow or exact model identifier. Confirm the intended task, working tree and scope. These operations can incur charges, edit files or contact providers.

- `agent_run` with `op: "start"` creates a new session. Continue an existing session only by its exact returned identifier and supported operation. Retain the actual session ID, run ID and any worktree identity.
- Use the native wait or poll operation to follow a run. Check the returned terminal state and evidence of completion. Route a response or steering message only to the specified session. Respect approval prompts, stops and cancellation.
- If a request ends ambiguously, check native state before starting or sending again. Report the unconfirmed effect when there is no reliable way to reconcile it. Do not infer grants to other sessions from a tool's presence.
- Only perform oversight, cleanup or session administration on explicit request and with native authorization. Never expand the target set to resolve a denial.

Summarize the verified result, outstanding decisions and paths. Include a session identifier when useful for resuming work.
