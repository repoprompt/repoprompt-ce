import Foundation
import MCP
import RepoPromptShared

extension MCPDomainCanonicalToolDefinitions {
    static let oracleUtilsDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.oracleUtils,
        description: """
        Oracle helper utilities.

        Use this for read-only oracle-specific helpers:
        - `op="models"`   → list model choices relevant to oracle sends
        - `op="sessions"` → list oracle/chat sessions for the current workspace. Pass context_id to filter to a specific context's sessions.

        Use `ask_oracle` for all send/continue turns.
        """,
        inputSchema: objectSchema(
            properties: [
                "context_id": stringProp("Context UUID to filter to a specific context's sessions. Use bind_context op=list to discover values."),
                "limit": intProp("Maximum sessions to return for the sessions operation"),
                "op": stringProp("Helper operation", enum: ["models", "sessions"]),
                "scope": stringProp("Filter scope: 'workspace' (default) or 'tab'. Auto-inferred when context_id is provided.")
            ],
            required: ["op"]
        ),
        annotations: .init()
    )

    static let askOracleDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.askOracle,
        description: """
        Agent-mode oracle send/continue tool.

        Use this to start or continue an oracle conversation in `chat`, `plan`, or `review` mode for the current agent tab.

        Pass `export_response: true` to write the response to a shareable file and get back shareable `oracle_export_path` / `oracle_export_instruction` values. To hand the export to a child agent, include `oracle_export_path` inside the `message` (or `messages`) you send on your next delegation call; your system prompt names the specific delegation tool available to you.

        Use `oracle_chat_log` after compaction to recover recent oracle messages. In app-backed Agent Mode, continuing a chat and legacy reading with `oracle_chat_log` work only for chats created by the current Agent run; chats from an earlier run (for example before Stop, Clear chat, or an app relaunch) are refused, so start a new chat instead. The direct headless backend does not apply this run limit. Omit chat_id or set new_chat=true to start; otherwise chat_id continues. The optional model override applies only to the primary model of a new conversation.

        \(OracleAttachmentContract.usageDescription())\(OracleAttachmentContract.headlessLimitationNote)

        \(OracleBackgroundContract.startDescription)

        \(OracleBackgroundContract.cancelDescription)
        """,
        inputSchema: OracleBackgroundContract.schema(
            tool: MCPWindowToolName.askOracle,
            extending: objectSchema(
                properties: [
                    OracleAdditionalOraclesContract.argumentName: OracleAdditionalOraclesContract.schemaProperty(),
                    OracleAttachmentContract.argumentName: OracleAttachmentContract.schemaProperty(headlessLimitation: true),
                    "chat_id": stringProp("Continue a specific chat in the current agent tab"),
                    "export_response": boolProp("When true, export the response to a file and return `oracle_export_path` plus `oracle_export_instruction`. Include `oracle_export_path` inside the `message` you send on your next delegation call; the specific delegation tool is named by your system prompt."),
                    "message": stringProp("Your message to send", minLength: 1),
                    "mode": stringProp("Operation mode", enum: ["chat", "plan", "review"], default: "chat"),
                    "model": stringProp("Optional model override for a new conversation. Changes the primary model only and is rejected on continuation.", maxLength: OracleRosterContract.maximumModelIdentifierLength),
                    "new_chat": boolProp("Start a new conversation. Omitted chat_id also selects the start route; false with chat_id continues that conversation.")
                ]
            )
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: false)
    )

    static let oracleSendDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.oracleSend,
        description: """
        Consult a second AI for planning, review, or questions.

        Use this to start or continue an oracle conversation in `chat`, `plan`, or `review` mode. When `chat_id` and `new_chat` are omitted, the resolved tab resumes its selected eligible conversation, falling back to the most recent eligible conversation. Set `new_chat=true` to force a new conversation; `model` is valid only for that explicit start. With Model Presets exposed, an exact preset UUID or name is resolved before raw-model interpretation and supplies the complete roster and mapped Chat Preset. An available raw model replaces only the configured primary and retains configured additional Oracles.
        Use `oracle_utils` for passive helpers like models and sessions.

        Pass `export_response: true` to write the response to a shareable file and get back shareable `oracle_export_path` / `oracle_export_instruction` values. To hand the export to a child agent, include `oracle_export_path` inside the `message` (or `messages`) you send on your next delegation call; your system prompt names the specific delegation tool available to you.

        Build context first with file reads, `manage_selection`, or `workspace_context`.

        \(OracleAttachmentContract.usageDescription())\(OracleAttachmentContract.headlessLimitationNote)
        """,
        inputSchema: objectSchema(
            properties: [
                OracleAdditionalOraclesContract.argumentName: OracleAdditionalOraclesContract.schemaProperty(),
                OracleAttachmentContract.argumentName: OracleAttachmentContract.schemaProperty(headlessLimitation: true),
                "chat_id": stringProp("Continue a specific chat in the current tab or context. Omit to resume the selected or most recent eligible conversation."),
                "export_response": boolProp("When true, export the response to a file and return `oracle_export_path` plus `oracle_export_instruction`. Include `oracle_export_path` inside the `message` you send on your next delegation call; the specific delegation tool is named by your system prompt."),
                "message": stringProp("Your message to send", minLength: 1),
                "mode": stringProp("Operation mode", enum: ["chat", "plan", "review"], default: "chat"),
                "model": stringProp("Optional exposed Model Preset name/UUID or available raw primary-model override for an explicit new_chat=true start. Exact preset identity wins a collision; a raw model retains configured additional Oracles. Rejected on continuation.", maxLength: OracleRosterContract.maximumModelIdentifierLength),
                "new_chat": boolProp("Set true to force a new conversation. When false or omitted without chat_id, resume the selected or most recent eligible conversation.")
            ],
            required: ["message"]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: false)
    )

    static let oracleChatLogDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.oracleChatLog,
        description: """
        Read recent Oracle conversation messages to recover context during agent mode.

        Returns the tail of an Oracle chat as lightweight `{ role, text }` objects. Available only during agent mode runs. In app-backed Agent Mode, `op="read"` (including `page:{}` discovery and `page:{id,offset,max_bytes?}` byte paging) works only for chats created by the current Agent run; chats from an earlier run (for example before Stop, Clear chat, or an app relaunch) are refused. The direct headless backend does not apply this run limit.

        **Parameters**:
        - `chat_id` (optional): Target a specific Oracle chat (short ID or UUID). Omit to read the most recent one.
        - `limit` (optional): Number of messages to return (default: 8, range: 1–50)
        - `include_user` (optional): Include your own messages in output (default: false)

        \(OracleBackgroundContract.collectDescription)
        """,
        inputSchema: OracleBackgroundContract.schema(
            tool: MCPWindowToolName.oracleChatLog,
            extending: objectSchema(
                properties: [
                    "chat_id": stringProp("Chat ID (short ID or UUID) to read"),
                    "include_user": boolProp("Include user messages in output (default: false)"),
                    "limit": intProp("Max number of messages to return (default: 8, min: 1, max: 50)")
                ]
            )
        ),
        annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    )

    static let gitDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.git,
        description: """
        Safe, read-only git operations.

        **Operations**: status | diff | log | show | blame

        **Compare specs** (for diff/show):
        | Spec | Meaning |
        |------|--------|
        | `uncommitted` | Working dir vs HEAD (default) |
        | `staged` | Staged changes vs HEAD |
        | `unstaged` | Working dir vs staged |
        | `back:N` | HEAD~N..HEAD |
        | `mergebase:X` | Working dir vs merge-base with X |
        | `main` | Working dir vs merge-base with trunk branch (auto-detected) |
        | `uncommitted:main` | Uncommitted vs merge-base with trunk branch |
        | `staged:main` | Staged vs merge-base with trunk branch |
        | `trunk` | Alias for `main` |
        | `last` | vs CURRENT snapshot |
        | `<snapshot_id>` | vs specific snapshot |
        | `<revspec>` | Any git revspec |

        **Detail levels** (for diff/show):
        - `summary` (default): Totals only
        - `files`: File list with stats
        - `patches`: Patch hunks, truncated for safety (~300 lines)
        - `full`: Patch hunks, untruncated (may be large)

        **Publishing artifacts** (`artifacts=true`):
        Writes snapshot files to disk for persistent reference. **Required for ask_oracle review mode** to include git diff context.
        - Creates MAP.txt, files.tsv, and optional patches
        - Primary review artifacts are auto-selected into context when possible
        - `mode`: "quick" | "standard" | "deep" (default: "standard")
        - `scope`: "all" | "selected" — filter to selected files only

        **Repo targeting**:
        - Default repository (app-backed): without a repository-identifying selector, use the session's sole applicable worktree binding; with no bindings, use declared PRIMARY (the first declared workspace root, with no fallback to another root). Multiple bindings require an explicit repository or identifying worktree selector. Nested Agent Context Builder runs use their frozen selected repository target instead.
        - `repo_root`: Target specific repo (path or name)
        - `repo_roots`: Array for multi-repo operations (status, diff)
        - Tree specifiers: append `@wt` (explicit worktree), `@main` (main checkout), or `@main:<branch>` to target a worktree by branch (local branch name), e.g. `<root>@main`. Bare `@main`, `@current`, and `@wt` are relative to the default repository and do not choose one; `@id:<worktree_id>` and `@branch:<branch>` identify a checkout directly.
        - Direct headless backend: an unqualified call inspects every loaded Git root; the app-backed default does not apply.

        **Safety**: --no-ext-diff, --no-textconv, --color=never, GIT_TERMINAL_PROMPT=0

        **Examples**:
        - Status: `{"op":"status"}`
        - Main checkout status: `{"op":"status","repo_root":"@main"}`
        - Worktree by branch: `{"op":"status","repo_root":"@main:main"}`
        - Diff vs trunk: `{"op":"diff","compare":"main"}`
        - Quick diff: `{"op":"diff","detail":"files"}`
        - Inline patches: `{"op":"diff","detail":"patches"}`
        - Full untruncated diff: `{"op":"diff","detail":"full"}`
        - Publish for review: `{"op":"diff","artifacts":true,"scope":"selected"}`
        - Recent commits: `{"op":"log","count":5}`

        Note: with multiple `repo_roots`, log/show/blame run on the first listed repository only.
        """,
        inputSchema: objectSchema(
            properties: [
                "artifacts": boolProp("Write snapshot artifacts (diff only); primary review artifacts are auto-selected into context when possible"),
                "compare": stringProp("Compare spec for diff/show (supports main/trunk aliases)"),
                "context_lines": intProp("Diff context lines"),
                "count": intProp("Number of commits for log"),
                "detail": stringProp("Detail level for diff/show", enum: ["summary", "files", "patches", "full"]),
                "detect_renames": boolProp("Enable rename detection"),
                "inline": objectSchema(
                    properties: [
                        "map": boolProp("Include MAP excerpt"),
                        "max_lines": intProp("Max MAP lines"),
                        "mode": stringProp("Inline mode", enum: ["brief", "full"])
                    ]
                ),
                "lines": stringProp("Line range for blame (e.g., \"45-60\")"),
                "mode": stringProp("Artifact mode for diff", enum: ["quick", "standard", "deep"]),
                "op": stringProp("Operation", enum: ["status", "diff", "log", "show", "blame"]),
                "path": stringProp("Single pathspec"),
                "paths": arrayProp("Multiple pathspecs", items: stringProp()),
                "ref": stringProp("Ref for show operation"),
                "repo_key": stringProp("Repository key (optional alternative to repo_root)"),
                "repo_root": stringProp("Repository root path inside a loaded root, or loaded root name. When omitted, app-backed calls use the session's sole worktree binding, or declared PRIMARY with no bindings; multiple bindings require an identifying selector. Nested Agent Context Builder runs use the frozen selected repository target. Supports @wt, @main, or @main:<branch> (relative to that default unless prefixed by a root, e.g. <root>@main), @id:<worktree_id>, and @branch:<branch>."),
                "repo_roots": arrayProp("Multiple repository root paths inside loaded roots, or root names (for multi-root operations). Supports @wt, @main, or @main:<branch> suffixes.", items: stringProp()),
                "scope": stringProp("Diff scope", enum: ["all", "selected"])
            ],
            required: ["op"]
        ),
        annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    )

    static let temporaryWorktreeLocationPolicy = "Never choose `/tmp`, `/private/tmp`, `/var/tmp`, `$TMPDIR`, macOS `/var/folders` temporary directories, or symlink aliases of temporary locations unless the user explicitly requests that location. Sandbox access, a dirty checkout, and historical examples are not location consent. A refused mutation must not be retried through shell, scripts, native tools, or escalation."

    static let manageWorktreeDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.manageWorktree,
        description: """
        Manage Git worktrees, per-agent-session worktree bindings, and session-bound worktree merges. App-backed creation: omit `path` for the persistent `.repoprompt-worktrees` default.

        **Creation defaults (app backend)**
        For normal creation use `{"op":"create"}` (add `repo_root` when the session has multiple bindings, and `branch` and `base_ref` as needed) and omit `path` and `allow_external_path`. RepoPrompt chooses its `.repoprompt-worktrees` container beside the main repository. Do not invent a path, look for a writable scratch directory, or ask the user to choose a location for ordinary creation.
        Supply an explicit path only for a user-requested location. Selecting a location does not grant creation authority or bypass existing path checks.
        \(temporaryWorktreeLocationPolicy)
        Direct headless creation requires a user-provided explicit `path`; it does not provide the app-managed default. If no location was supplied, request one rather than inventing a temporary destination.

        **Management ops**: list | show | create | bind | select | unbind
        **Merge ops**: preview | apply | status | continue | abort

        **Selectors**:
        - `repo_root`: Optional loaded root path/name, git-style specifier such as `@main`, or merge source-binding disambiguator.
        - `worktree`: Worktree selector (`@current`, `@main`, `@branch:<name>`, name, branch, path, or `@id:<worktree_id>`).
        - `worktree_id`: Durable worktree ID alternative to `worktree`.
        - `target`: Merge preview target selector; defaults to `@main`.
        - `target_worktree_id`: Durable merge target ID alternative to `target`.

        **Default repository** (app-backed `list`, `show`, `create`, `bind`, `select`, `unbind`):
        - Without a repository-identifying selector, use the session's sole applicable worktree binding; with no bindings, use declared PRIMARY (the first declared workspace root, with no fallback to another root). Multiple bindings require an explicit repository or identifying worktree selector. The routed caller's session supplies this default, not a `session_id` target.
        - `repo_root`/`repo_key` and identifying worktree selectors (`worktree_id`, `@id:<worktree_id>`, `@branch:<name>`, or a worktree name, branch, or path) choose their repository directly. Bare `@main`, `@current`, and `@wt` are relative to the default repository and do not choose one.
        - Merge ops use the session's bound source worktree rather than this default, and `unbind` with `all=true` removes bindings by identity without choosing one.
        - Direct headless backend: uses its first Git root; the app-backed default does not apply.

        **Session binding and merge source**:
        - `bind` and `select` persist a binding for one Agent session.
        - Merge ops use the Agent session's bound source worktree; `repo_root` disambiguates when multiple bindings exist.
        - `session_id` is optional only when MCP routing resolves an active Agent session; otherwise provide it explicitly.
        - `create` can also bind with `bind=true`; `unbind` removes the selected root binding, or all bindings with `all=true`.

        **Merge safety**:
        - `preview` is non-mutating and publishes bounded artifacts by default.
        - `apply` requires `operation_id`; plain MCP callers must pass `confirm_preview=true`.
        - Routed Agent Mode apply calls without confirmation request user approval before mutation.
        - `continue` and `abort` require `confirm=true` outside routed UI flows.

        **Visual identity**:
        - `label`, `color`, `icon_name`, and `marker_style` are serialized with worktree identity on create/bind.
        - `color` must be `#RRGGBB`; `marker_style` is `dot`, `ring`, or `capsule`.

        **Output**:
        - Management op JSON includes repository/worktree IDs, visual identity, bindings, previous_binding on replacement, and graph placeholders.
        \(MCPWorktreeListPagination.outputDescriptionLine)
        - Merge op JSON keeps merge details under the nested `merge` block.
        - Formatted output is compact and stable for humans.
        """,
        inputSchema: objectSchema(
            properties: [
                "all": boolProp("Unbind: remove all worktree bindings for the session."),
                "allow_external_path": boolProp("Create: allow an explicit path outside the app-managed container. Omit for normal app-backed creation. This flag does not establish user consent for the location or bypass path checks."),
                "base_ref": stringProp("Create: optional base ref/commit for the new worktree."),
                "bind": boolProp("Create: bind the created worktree to a target Agent session."),
                "branch": stringProp("Create: branch name to create/check out."),
                "color": stringProp("Create/bind: visual color as #RRGGBB."),
                "commit_message": stringProp("Merge apply/continue: optional merge commit message."),
                "confirm": boolProp("Merge continue/abort: plain MCP confirmation. Required true outside routed UI flows."),
                "confirm_preview": boolProp("Merge apply: plain MCP confirmation. Required true outside routed Agent Mode approval flows."),
                "context_lines": intProp("Merge preview: diff artifact context lines. Default 3; clamped to 0...20."),
                "detach": boolProp("Create: create a detached worktree."),
                "detect_renames": boolProp("Merge preview: detect renames in preview artifacts. Default false."),
                "force": boolProp("Create: pass --force to git worktree add."),
                "graph_limit": intProp("Graph/visualization line cap. Default 24; clamped to 1...200."),
                "icon_name": stringProp("Create/bind: SF Symbol name for future UI display."),
                "include_graph": boolProp("Include bounded graph/visualization metadata. Merge ops default true; list/show default false."),
                "include_status": boolProp("Include a compact dirty summary for each returned worktree. Default false."),
                "label": stringProp("Create/bind: visual label to persist for this worktree."),
                "limit": intProp(MCPWorktreeListPagination.limitPropertyDescription),
                "marker_style": stringProp("Create/bind: visual marker style", enum: ["dot", "ring", "capsule"]),
                "offset": intProp(MCPWorktreeListPagination.offsetPropertyDescription),
                "op": stringProp("Operation", enum: ["list", "show", "create", "bind", "select", "unbind", "preview", "apply", "status", "continue", "abort"]),
                "operation_id": stringProp("Merge apply/status/continue/abort: operation ID returned by preview."),
                "path": stringProp("Create: optional explicit user-requested absolute path. App backend: omit this field to use the persistent `.repoprompt-worktrees` default; do not guess a directory. Temporary locations require an explicit user request. External paths also require allow_external_path=true. Direct headless creation requires path."),
                "persist_visuals": boolProp("For list/show, persist fallback visual identities instead of returning deterministic fallbacks only."),
                "publish_artifacts": boolProp("Merge preview: publish preview artifacts. Default true."),
                "repo_key": stringProp("Optional repository key alternative to repo_root."),
                "repo_root": stringProp("Optional loaded root path/name or repo/worktree specifier. When omitted, app-backed calls use the session's sole worktree binding, or declared PRIMARY with no bindings; multiple bindings require an identifying selector."),
                "session_id": stringProp("Target Agent session for bind/select/unbind, or create with bind=true."),
                "target": stringProp("Merge preview: target worktree selector. Defaults to @main."),
                "target_worktree_id": stringProp("Merge preview: target worktree ID alternative to target."),
                "worktree": stringProp("Worktree selector: @current, @main, @branch:<name>, branch/name/path, or @id:<worktree_id>."),
                "worktree_id": stringProp("Durable worktree ID alternative to worktree. Mutually exclusive with worktree.")
            ],
            required: ["op"]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)
    )

    static let contextBuilderDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.contextBuilder,
        description: """
        Intelligently explore the codebase and build optimal file context for a task.

        A Context Builder agent analyzes your codebase, selects relevant files within a token budget, and rewrites your instructions into a clarified prompt. Describe **what** you need, not **where** to look — the agent discovers the right files autonomously. Mention what you know and what you're unsure about; being too prescriptive narrows discovery.

        **response_type** (what happens after context building):
        | Type | Behavior |
        |------|----------|
        | (omit) or `clarify` | Context only — returns selection and prompt for you to use |
        | `question` | Answers a question about the codebase using built context |
        | `plan` | Generates implementation plan for the task |
        | `review` | Generates code review with git diff context |

        **Structuring instructions** (XML tags):
        - `<task>`: Main goal
        - `<context>`: Background, constraints, known file references
        - `<discovery_agent-guidelines>`: Optional starting hints for the agent (not passed to follow-up model). The agent explores beyond these freely — omit if you don't have specific leads.

        **Example**:
        ```
        <task>Add user authentication using JWT</task>
        <context>The app has an existing session system. See docs/auth-spec.md for requirements.</context>
        <discovery_agent-guidelines>There may be auth-related code in src/auth/ already</discovery_agent-guidelines>
        ```

        **Exporting**: Pass `export_response: true` (requires a `response_type` that generates a response) to write the result to a file and get back `oracle_export_path` plus `oracle_export_instruction`. To hand the export to a child agent, include `oracle_export_path` inside the `message` (or `messages`) you send on your next delegation call; your system prompt names the specific delegation tool available to you.

        **Workflow**: Continue with `ask_oracle(chat_id: "<returned_id>", new_chat: false)`. Refine with `manage_selection`.

        **Agent mode behavior**: If this tool is invoked during an Agent Mode run, it reuses the current agent tab instead of creating a new tab.

        **Timing**: 30s-5min depending on codebase size and task complexity. For app-backed plan, question, or review responses, oracle_preset selects an exposed Model Preset's complete Oracle roster and prompt independently of the discovery model. Direct-headless execution rejects oracle_preset. Direct grouped execution accepts only a canonical resolvable context_pack_ref; raw multi-Oracle instructions still require a frozen package.
        """,
        inputSchema: objectSchema(
            properties: [
                "context_pack_ref": stringProp("Direct-headless only: canonical reference to a resolvable persisted frozen Context Builder package. Raw multi-Oracle instructions remain rejected with context_pack_required.", pattern: "^oracle-pack:sha256:[0-9a-f]{64}$"),
                "export_response": boolProp("When true, export the generated response to a file and return `oracle_export_path` plus `oracle_export_instruction`. Requires a response_type that generates a response. Include `oracle_export_path` inside the `message` you send on your next delegation call; the specific delegation tool is named by your system prompt."),
                "instructions": stringProp("Your request, ideally structured with XML tags: <task> for the main goal, <context> for background/constraints/file references, <discovery_agent-guidelines> for optional starting hints. Describe what you need — the agent finds the right files."),
                "oracle_preset": stringProp("App-backed only: exposed Model Preset name or UUID for a plan, question, or review response. This selects the Oracle roster and prompt independently of the discovery model.", minLength: 1, maxLength: OracleRosterContract.maximumModelIdentifierLength),
                "response_type": stringProp("Optional: 'plan' to generate implementation plan, 'question' to ask a question, or 'review' to generate a code review. Omit or 'clarify' to just return context.", enum: ["plan", "question", "review", "clarify"])
            ]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: false)
    )

    static let askUserDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.askUser,
        description: """
        Ask the user a clarifying question and wait for their response.

        Use this tool to gather additional context or clarification from the user.
        The tool will block until the user responds.

        **When to use:**
        - Task requirements are ambiguous
        - Multiple valid approaches exist and you need user preference
        - Critical context is missing
        - Confirming before making significant changes

        **Best practices:**
        - Ask early, not at the end
        - Be specific - explain what you're trying to determine
        - Provide options when the choices are clear
        - Limit questions to avoid disrupting the user

        **Input:**
        - `questions`: Required array of structured questions. Each question requires stable `id` and `question` fields. Use `allows_multiple` and `allows_custom` for selection/custom-answer behavior.
        - `title`: Optional title for the wizard card.
        - `context`: Optional overall context shown above the questions.
        - `timeout_seconds`: Optional timeout in seconds for the whole interaction. Defaults to the global Question Timeout preference.

        **Response:**
        - `answers`: Object keyed by question ID. Each value contains `answers`, `selected_options`, `custom_response`, and `skipped`.
        - `timed_out`: True if the interaction timed out.
        - `skipped`: True if user explicitly skipped the interaction.
        - `elapsed_seconds`: How long the user took to respond.
        """,
        inputSchema: objectSchema(
            properties: [
                "context": stringProp("Optional overall context shown above the wizard."),
                "questions": arrayProp("One or more structured questions to ask as a single wizard.", items: objectSchema(
                    properties: [
                        "allows_custom": boolProp("When true, the user can type one custom response. Default is true."),
                        "allows_multiple": boolProp("When true, the user can select multiple options. Default is false."),
                        "context": stringProp("Optional per-question context."),
                        "header": stringProp("Optional short heading for this question."),
                        "id": stringProp("Stable unique question ID used as the response key."),
                        "options": arrayProp("Optional suggested answers. Each entry may be a string label or an object with label/description.", items: .object([
                            "anyOf": .array([
                                stringProp("Option label returned when selected."),
                                objectSchema(
                                    properties: [
                                        "description": stringProp("Optional option description shown to the user."),
                                        "label": stringProp("Option label returned when selected.")
                                    ],
                                    required: ["label"]
                                )
                            ])
                        ])),
                        "question": stringProp("Question text to show the user.")
                    ],
                    required: ["id", "question"]
                )),
                "timeout_seconds": intProp("Timeout in seconds for the whole interaction. Defaults to the global Question Timeout preference."),
                "title": stringProp("Optional title shown above the question wizard.")
            ],
            required: ["questions"]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: false)
    )
}
