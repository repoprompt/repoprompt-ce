---
name: oracle
description: Use RepoPrompt CE Context Builder or Oracle for explicitly requested discovery, planning, questions, review, model selection or follow-up in an existing chat.
---

# Ask a configured provider

Verify the [project and selected context](../workspace/SKILL.md) first. These operations can send source to the configured provider and incur charges. Even Context Builder's clarify mode can invoke a provider and replace the native draft or selection. Stay within the user's authorization.

- For discovery, pass a self-contained task, scope and constraints to `context_builder` in `instructions`. Choose the advertised `response_type` that matches the request. Treat the final budget as a separate check in `workspace_context`. Do not invent a per-call token budget.
- Use `oracle_utils` with `op: "models"` to discover models or `op: "sessions"` and the explicit context ID for chats. A request to list models or chats ends there.
- For a new consultation, use `oracle_send` with `new_chat: true`, the requested mode and message. Specify a model only on an explicit new chat. Omitting both `new_chat` and `chat_id` may resume a previous conversation. For follow-ups, use the exact returned `chat_id`.
- Use `oracle_chat_log` only when this connection offers it for the requested conversation. A session listing alone does not grant transcript access. Do not start or resume a chat to read its history.
- Preserve returned chat, run and job identifiers. For a background request, check its documented status and collect the result. Reconcile lost replies against the native conversation or operation before resending. Do not silently launch a substitute provider or rewrite model settings.
- Only export or send material to a different destination on request. Report the actual answer, relevant source references, context changes and any incomplete operation.
