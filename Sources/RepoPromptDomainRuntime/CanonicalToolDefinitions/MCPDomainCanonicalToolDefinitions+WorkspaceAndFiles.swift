import Foundation
import MCP
import RepoPromptShared

extension MCPDomainCanonicalToolDefinitions {
    static let appSettingsDefinition = MCPDomainToolDefinition(
        name: MCPGlobalToolName.appSettings,
        description: """
        Read/update allowlisted RepoPrompt app-wide preferences. Settings outside the allowlist are not exposed.

        **Operations**: `list` (catalog), `get` (read), `set` (write one key), `options` (candidate values for keys with `options_available: true`).

        **Selectors**: `get` accepts exactly one of `key`, `keys`, or `group`. `set` and `options` take one `key`. `models.additional_oracle_models` is an ordered string array with at most four entries.

        **Groups**: \(appSettingsGroupNames.map { "`\($0)`" }.joined(separator: " · "))

        **Examples**:
        - `{"op":"list","group":"ui"}`
        - `{"op":"get","keys":["ui.appearance_mode","ui.show_tooltips"]}`
        - `{"op":"get","group":"file_system"}`
        - `{"op":"set","key":"models.planning_model","value":null}`
        - `{"op":"set","key":"models.additional_oracle_models","value":["openai/gpt-5.2","anthropic/claude-opus-4-6"]}`
        - `{"op":"set","key":"file_system.global_ignore_defaults","value":"**/node_modules/\\n"}`
        - `{"op":"options","key":"models.planning_model","agent":"codexExec"}`

        Invalid or out-of-range values are rejected with no partial apply. Model-raw settings accept custom identifiers beyond what `options` returns.
        """,
        inputSchema: objectSchema(
            properties: [
                "agent": stringProp("Filter options by CLI backend."),
                "detailed": boolProp("Include descriptions and model metadata."),
                "group": stringProp("Settings group.", enum: appSettingsGroupNames),
                "key": stringProp("Allowlisted setting key (required for set/options)."),
                "keys": arrayProp("Multiple keys (get only).", items: stringProp()),
                "limit": intProp("Maximum options returned (1–200)."),
                "op": stringProp("Operation.", enum: ["list", "get", "set", "options"]),
                "value": .object([
                    "anyOf": .array([
                        boolProp(),
                        intProp(),
                        numberProp(),
                        stringProp(),
                        arrayProp("Ordered Oracle roster additions (maximum four model identifiers).", items: stringProp(maxLength: OracleRosterContract.maximumModelIdentifierLength), maxItems: OracleRosterContract.maximumAdditionalCount),
                        .object([
                            "type": .string("null")
                        ])
                    ])
                ])
            ],
            required: ["op"]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false)
    )

    static let bindContextDefinition = MCPDomainToolDefinition(
        name: MCPGlobalToolName.bindContext,
        description: "List, inspect, and bind this MCP connection's workspace context. `op` is `list`, `status`, or `bind`. App-backed `list` returns open windows and their compose tabs; `window_id` filters that list. App-backed `bind` accepts `working_dirs` (preferred), `context_id`, or `window_id`; a window bind captures and explicitly binds that window's current compose-tab context. Later visible-tab changes do not redirect the binding. Direct headless `list` returns the saved workspace/context inventory and current binding, without windows; `status` returns the current binding. Headless `bind` accepts `context_id` or `working_dirs` and rejects any supplied `window_id`. `working_dirs` matches workspace roots, exact set first, then superset fallback; descendant paths are not root selectors. App-backed calls can use window_id to disambiguate matching workspaces. Headless requires a unique eligible match. Prefer an array of absolute root paths. A string remains accepted and is split on commas; use an array when a root contains a comma. App-backed `create_if_missing=true` may create a workspace after approval when no match exists. Headless never creates a workspace implicitly: an existing match still binds when `create_if_missing` or `tab_name` is supplied, and no match is an error.",
        inputSchema: objectSchema(
            properties: [
                "context_id": stringProp("For bind: canonical compose-tab context UUID"),
                "create_if_missing": boolProp("App-backed bind with working_dirs: create a workspace after approval when no exact or superset match exists. Headless ignores this flag: existing matches still bind; no match is an error and nothing is created."),
                "op": stringProp("Operation: 'list', 'status', or 'bind'", enum: ["list", "status", "bind"]),
                "tab_name": stringProp("App-backed only: optional workspace name hint when creating through working_dirs + create_if_missing. Ignored by headless; it does not name or rename an existing match."),
                "window_id": intProp("App-backed only. For list: filter to one window. For bind: capture and explicitly bind that window's current compose-tab context. Direct headless rejects this parameter when supplied."),
                "working_dirs": .object([
                    "anyOf": .array([
                        arrayProp("Preferred for bind: absolute workspace root paths. Exact root-set match first, then superset fallback; the match must resolve unambiguously. Each string is one root, including a path containing a comma.", items: stringProp()),
                        stringProp("Compatibility form for bind: comma-separated absolute workspace root paths. The string is split on commas; use an array for a root containing a comma.")
                    ])
                ])
            ],
            required: ["op"]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: false)
    )

    static let manageWorkspacesDefinition = MCPDomainToolDefinition(
        name: MCPGlobalToolName.manageWorkspaces,
        description: """
        Manage workspaces and compose-tab lifecycle. App-backed calls operate through RepoPrompt windows; direct headless calls operate on canonical workspace contexts without windows.

        **This is the workspace inventory view.** `bind_context` remains the canonical API for context binding and context_id discovery. Legacy-compatible `list_tabs` and `select_tab` actions are restored for older clients, but new integrations should prefer `bind_context`.

        Actions:
        • list         – Return known visible workspaces by default (app-backed: id, name, repo_paths, showing window IDs, is_hidden; headless: workspace_id, name, repo_paths, hidden, contexts, without window IDs)
        • switch       – App-backed: switch the target window to a workspace. Headless: bind its active context, or first stored context when none is active
        • create       – Create a new workspace (optional folder_path)
        • hide         – Hide a workspace from default workspace lists without deleting it
        • unhide       – Restore a hidden workspace to default workspace lists
        • delete       – Delete a workspace permanently (optionally close window)
        • add_folder   – Add a folder to a workspace (defaults to active workspace)
        • remove_folder – Remove a folder from a workspace (defaults to active workspace)
        • list_tabs    – List app-backed tabs in one window or headless workspace/context inventory (Legacy compatibility — prefer bind_context op=list)
        • select_tab   – Bind this connection to a compose tab: UUID or name on the app backend; canonical UUID only on headless (Legacy compatibility — prefer bind_context op=bind context_id=<id>)
        • create_tab   – Create a compose tab; app-backed creation can stay in the background. Headless has no UI
        • close_tab    – Close a compose tab safely

        Parameters:
        - action: "list" | "switch" | "create" | "hide" | "unhide" | "delete" | "add_folder" | "remove_folder" | "list_tabs" | "select_tab" | "create_tab" | "close_tab" (required)
        - workspace: string                             (required for 'switch', 'hide', 'unhide', 'delete'; optional for 'add_folder', 'remove_folder' - defaults to active workspace; UUID or name)
        - name: string                                  (required for 'create'; optional for 'create_tab')
        - folder_path: string                           (required for 'add_folder', 'remove_folder'; optional for 'create' to initialize with a root folder; absolute path)
        - tab: string — Required for select_tab and close_tab. App-backed: compose-tab UUID or name. Headless: canonical UUID for select_tab; UUID exactly as listed or unambiguous name for close_tab. Other actions do not require tab.
        - mode: "blank" | "fork"                      (optional for 'create_tab'; default "blank")
        - source_tab: string                            (optional for 'create_tab' when mode="fork"; UUID or name)
        - bind: boolean                                 (optional for 'create_tab'; default true)
        - focus: boolean — App-backed select_tab/create_tab: true also switches the visible tab; use only when the user requests a UI switch. Headless accepts and ignores this compatibility flag; it has no UI effect.
        - allow_active: boolean                         (optional for 'close_tab'; default false)
        - window_id: integer — App-backed target window; defaults to the selected or only window. Headless rejects this parameter when supplied.
        - open_in_new_window: boolean — App-backed switch/create: when true, open a new window and bind to it. Headless rejects true; false or omission requests no new-window effect.
        - switch_to_created: boolean — For create: when true, switch to the new workspace in the app target window, or bind its context on headless.
        - close_window: boolean — App-backed delete: true requests window closure after deletion. Headless accepts and ignores this compatibility flag; it does not prevent the delete action.
        - include_hidden: boolean                       (optional; default false. For 'list', includes hidden workspaces. For name-based 'switch'/'delete', allows hidden matches. UUID lookup remains explicit and can resolve hidden workspaces.)

        Hidden workspaces remain persisted/recoverable. Default 'list' and name-based 'switch'/'delete' exclude hidden workspaces unless include_hidden=true; 'hide'/'unhide' are non-destructive and ignore include_hidden. Name-based 'hide' uses the unique visible match and falls back to a unique hidden match only when no visible workspace matches, so an ambiguous visible name stays ambiguous. Name-based 'unhide' needs a unique match among visible and hidden workspaces. Use a workspace UUID to disambiguate. Explicit UUID switch/delete can target hidden workspaces without unhiding them.

        **Relationship with bind_context:**
        - `manage_workspaces.list` returns workspace inventory; app-backed results also identify showing windows
        - App-backed `bind_context.list` returns per-window routing state: windows, active tabs, context_ids, and current binding. Headless lists canonical workspace/context identities and the connection binding; there is no window routing
        - App-backed: when the same workspace is open in multiple windows, compose tabs are shared — use `bind_context` to discover per-window context_ids

        create_tab defaults to bind=true and focus=false. On the app backend this allows a background tab without UI focus. Headless has no UI; bind=true selects the new context and records it as the workspace's active compose tab.

        IMPORTANT: App-backed 'focus' switches the visible tab in the UI, which can be disruptive to the user's workflow. Headless ignores this flag. Only set focus=true when the user explicitly requests to see or switch to a specific tab. For background operations, omit focus or set it to false. The 'close_tab' action refuses to close the last remaining tab, the active visible tab unless allow_active=true, or any tab with a live bound run.
        """,
        inputSchema: objectSchema(
            properties: [
                "action": stringProp("Action to perform. Legacy compatibility: prefer bind_context for list_tabs/select_tab when building new integrations.", enum: ["list", "switch", "create", "hide", "unhide", "delete", "add_folder", "remove_folder", "list_tabs", "select_tab", "create_tab", "close_tab"]),
                "allow_active": boolProp("For 'close_tab': allow closing the currently active visible tab"),
                "bind": boolProp("For 'create_tab': if true, bind this MCP connection to the new tab (default true)"),
                "close_window": boolProp("App-backed delete: true requests window closure after deletion. Headless accepts and ignores this compatibility flag; it does not prevent the delete action."),
                "focus": boolProp("App-backed select_tab/create_tab: true also switches the visible tab; use only when the user requests a UI switch. Headless accepts and ignores this compatibility flag; it has no UI effect."),
                "folder_path": stringProp("Absolute folder path (required for 'add_folder', 'remove_folder'; optional for 'create' to initialize with a root folder)"),
                "include_hidden": boolProp("Default false. For list, includes hidden workspaces. For name-based switch/delete, allows hidden matches; UUID lookup remains explicit."),
                "mode": stringProp("For 'create_tab': creation mode ('blank' or 'fork')"),
                "name": stringProp("Name for new workspace (required for 'create'; optional for 'create_tab')"),
                "open_in_new_window": boolProp("App-backed switch/create: when true, open a new window and bind to it. Headless rejects true; false or omission requests no new-window effect."),
                "source_tab": stringProp("For 'create_tab' with mode='fork': source compose tab UUID or name"),
                "switch_to_created": boolProp("For create: when true, switch to the new workspace in the app target window, or bind its context on headless."),
                "tab": stringProp("Required for select_tab and close_tab. App-backed: compose-tab UUID or name. Headless: canonical UUID for select_tab; UUID exactly as listed or unambiguous name for close_tab. Other actions do not require tab."),
                "window_id": intProp("App-backed target window; defaults to the selected or only window. Headless rejects this parameter when supplied."),
                "workspace": stringProp("Workspace UUID or name (required for 'switch', 'hide', 'unhide', 'delete'; optional for 'add_folder', 'remove_folder' - defaults to active workspace)")
            ],
            required: ["action"]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)
    )

    static let manageSelectionDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.manageSelection,
        description: """
        Manage the file selection used by all tools.

        **Operations**: get | add | remove | set | clear | preview | promote | demote

        **Modes** (how files appear in context):
        - `full` (default): Complete file content
        - `slices`: Specific line ranges only
        - `codemap_only`: API signatures only (function/type definitions)

        **Key behaviors**:
        - Incremental context changes use `op=add` / `op=remove`
        - `op=set` with `mode=full`: Complete selection replacement
        - `op=set` with `mode=codemap_only`: Complete codemap-only replacement
        - `op=set` with `mode=slices`: File-scoped slice replacement (requires `#L` ranges or `slices` entries; preserves unrelated full files and slices)
        - Mixed full-file + slice additions use `op=add` with both `paths` and `slices`
        - Auto-codemap: When adding files with `mode=full/slices`, related files get auto-added as codemaps
        - Manual mode: Using `mode=codemap_only`, `promote`, or `demote` disables auto-management

        **Path handling**:
        - Accepts files or directories (directories expand recursively)
        - Relative or absolute paths accepted
        - Multi-root: prefix with root name (e.g., "ProjectA/src/main.swift")
        - Single-root: prefix optional
        - Fuzzy matching enabled by default
        - Exact `_git_data/...` aliases advertised by the Git tool may be added, removed, set, or previewed as full files
        - Git artifact aliases do not support fuzzy matching, folder expansion, codemaps, or slices

        **Options**:
        - `view`: "summary" | "files" | "content" | "codemaps" (default: "summary")
        - `path_display`: "relative" | "full" (default: "relative")
        - `strict`: When true, errors if no paths resolve (default: false)

        **Examples**:
        - Get selection: `{"op":"get","view":"files"}`
        - Add files: `{"op":"add","paths":["src/main.swift"]}`
        - Add slices: `{"op":"add","slices":[{"path":"file.swift","ranges":[{"start_line":45,"end_line":120}]}]}`
        - Set codemap-only: `{"op":"set","paths":["utils/"],"mode":"codemap_only"}`
        - Promote codemap→full: `{"op":"promote","paths":["helper.swift"]}`

        Related: get_file_tree, file_search, workspace_context, prompt, apply_edits
        """,
        inputSchema: objectSchema(
            properties: [
                "mode": stringProp("How to represent files in selection: 'full' (complete content), 'slices' (line ranges), or 'codemap_only' (signatures only). With op=set, mode changes semantics (see 'op=set semantics' above).", enum: ["full", "slices", "codemap_only"]),
                "op": stringProp("Operation", enum: ["get", "add", "remove", "set", "clear", "preview", "promote", "demote"]),
                "path_display": stringProp("Path display for blocks", enum: ["full", "relative"]),
                "paths": arrayProp("File or folder paths (required for add/remove/set)", items: stringProp("Relative or absolute file or folder path")),
                "slices": arrayProp("Selection slices to apply (path + line ranges)", items: objectSchema(
                    properties: [
                        "lines": stringProp("Comma-separated shorthand like '10-20,40'"),
                        "path": stringProp("Relative or absolute file path"),
                        "ranges": arrayProp("Explicit line ranges (inclusive)", items: objectSchema(
                            properties: [
                                "description": stringProp("Optional slice description (aliases: desc, label)"),
                                "end_line": intProp("1-based end line"),
                                "start_line": intProp("1-based start line")
                            ],
                            required: ["start_line"]
                        ))
                    ],
                    required: ["path"]
                )),
                "strict": boolProp("Throw when no paths resolve (mutations)"),
                "view": stringProp("Amount of detail to return", enum: ["summary", "files", "content", "codemaps"])
            ]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: false)
    )

    static let fileActionsDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.fileActions,
        description: """
        Create, delete, or move files.

        **Always use absolute paths** for every `path` / `new_path` argument.

        **Actions**:
        - `create`: Create file with `content`. New files are auto-selected.
          - `if_exists`: "error" (default) | "overwrite"
        - `delete`: Move file or folder to the macOS Trash. Recoverable from Finder Trash until emptied.
        - `move`: Rename/move to `new_path`. Fails if destination exists. Selection state transfers with file.

        **Path handling**:
        - Absolute paths only for `path` and `new_path`.
        - Missing parent directories are created automatically.

        **Examples**:
        - Create: `{"action":"create","path":"/Users/me/project/src/new.swift","content":"// code"}`
        - Overwrite: `{"action":"create","path":"/Users/me/project/src/file.swift","content":"// new","if_exists":"overwrite"}`
        - Delete: `{"action":"delete","path":"/Users/me/project/old.swift"}` moves the item to Trash.
        - Move: `{"action":"move","path":"/Users/me/project/old.swift","new_path":"/Users/me/project/renamed.swift"}`
        """,
        inputSchema: objectSchema(
            properties: [
                "action": stringProp("Operation to perform", enum: ["create", "delete", "move"]),
                "content": stringProp("File content (for create)"),
                "if_exists": stringProp("Behavior if the file already exists (for create)", enum: ["error", "overwrite"]),
                "new_path": stringProp("New path (for move)"),
                "operation_id": stringProp("Optional caller-stable correlation ID echoed in the mutation acknowledgement; not a deduplication or status lookup key"),
                "path": stringProp("File path")
            ],
            required: ["action", "path"]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)
    )

    static let getCodeStructureDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.getCodeStructure,
        description: """
        Return root-local committed code structure for explicit paths or the current selection.

        - `paths`: Optional file/directory seeds; omit to use the authoritative current selection.
        - `expand`: Optional `uses`, `used_by`, or `both`; omit for seeds only.
        - `depth`: Relationship depth 1...4 (default 1; meaningful only with `expand`).
        - `signatures`: Include codemap signature text (default true). False performs no artifact demands.
        - `size`: Output size `small`, `medium` (default), or `large`.
        - `retry_indexing`: Restart indexing for requested roots that report it stopped or left files out, at most once a minute each; the reply gives each root's outcome. Send only when a reply says so.

        Inspect per-root results in mixed workspaces. `updates_pending` graph data is usable.
        When `truncated` is present, rerun the same call with the next larger `size`.
        Seeds render before related files, so small outputs preserve the graph and degrade signature text gracefully.

        Examples:
        - Signatures for a folder: {"paths":["Sources/Auth/"]}
        - Who uses a file with large output: {"paths":["Sources/Auth/SessionStore.swift"],"expand":"used_by","size":"large"}
        - Cheap graph-only sweep: {"expand":"both","depth":2,"signatures":false,"size":"small"}
        """,
        inputSchema: objectSchema(
            properties: [
                "depth": intProp("Relationship depth 1...4 (default 1)"),
                "expand": stringProp("Relationships from each seed's perspective", enum: ["uses", "used_by", "both"]),
                "paths": arrayProp("Optional one to 256 file or directory paths; omit for current selection", items: stringProp("File or directory path")),
                "retry_indexing": boolProp("Restart stopped indexing for the requested roots (default false)"),
                "signatures": boolProp("Include codemap signature text (default true)"),
                "size": stringProp("Output size (default medium)", enum: ["small", "medium", "large"])
            ],
            additionalProperties: false
        ),
        annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    )

    static let getFileTreeDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.getFileTree,
        description: """
        Generate ASCII directory tree of the project.

        **Types**:
        - `files` (default): Directory tree with files
        - `roots`: List loaded root folders only

        **Modes** (for type="files"):
        - `auto` (default): Full tree, auto-trims depth if too large (~10k token target)
        - `full`: Complete tree (can be very large)
        - `folders`: Directories only, no files
        - `selected`: Only selected files and their parent directories

        **Options**:
        - `path`: Start from specific folder (modes/max_depth apply from there)
        - `max_depth`: Limit depth (root=0, immediate children=1, etc.)

        **Markers**: `*` = selected file, `+` = has codemap

        **Worktree scope**: When an agent session is bound to a Git worktree, displayed paths may remain logical/canonical while filesystem reads use the bound worktree. Responses include `worktree_scope` when this remapping is active.

        **Examples**:
        - Auto tree: `{}`
        - Folders only: `{"mode":"folders"}`
        - Subtree: `{"path":"src/components","max_depth":2}`
        - Selected files: `{"mode":"selected"}`
        """,
        inputSchema: objectSchema(
            properties: [
                "max_depth": intProp("Maximum depth (root = 0)"),
                "mode": stringProp("Filter mode (for 'files' type only, default: 'auto')", enum: ["auto", "full", "folders", "selected"]),
                "path": stringProp("Optional starting folder (absolute or relative) when type='files'. When provided, the tree is generated from this folder and 'mode' and 'max_depth' apply from that subtree."),
                "type": stringProp("Tree type to generate (default: 'files')", enum: ["files", "roots"])
            ]
        ),
        annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    )

    static let readFileDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.readFile,
        description: """
        Read file contents with optional line range.

        **Parameters**:
        - `path`: File path (required)
        - `start_line`: 1-based line number, or negative for tail behavior
        - `limit`: Number of lines (only with positive start_line)

        **Behaviors**:
        - No params: Entire file
        - `start_line=10`: From line 10 to end
        - `start_line=10, limit=20`: Lines 10-29
        - `start_line=-10`: Last 10 lines (like `tail -10`)

        **Worktree scope**: When an agent session is bound to a Git worktree, displayed paths may remain logical/canonical while filesystem reads use the bound worktree. Responses include `worktree_scope` when this remapping is active.

        **Examples**:
        - Full file: `{"path":"src/main.swift"}`
        - Lines 50-100: `{"path":"file.swift","start_line":50,"limit":51}`
        - Last 20 lines: `{"path":"file.swift","start_line":-20}`

        **Exact workspace paths**: Existing workspace files use literal-first exact resolution. Reuse a returned path unchanged with `read_file` or `apply_edits`; use `<root-alias>//<relative-path>` when explicit root qualification is needed. Basename, suffix, and head-trim matching are not supported. Approved external read paths remain read-only.
        """,
        inputSchema: objectSchema(
            properties: [
                "limit": intProp("Number of lines to read"),
                "path": stringProp("File path"),
                "start_line": intProp("Line to start from (1-based) or negative for tail behavior (-N reads last N lines)")
            ],
            required: ["path"]
        ),
        annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    )

    static let fileSearchDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.search,
        description: """
        Search files by path pattern and/or content.

        **Modes**:
        - `auto` (default): Detects path vs content search from pattern
        - `path`: Match file paths only (glob-style with regex=false, full regex otherwise)
        - `content`: Search inside file contents
        - `both`: Search paths and contents

        **Matching** (regex auto-detected by default):
        - Regex mode: Full regex support (groups, lookarounds, anchors)
        - Literal mode (regex=false): Special chars matched literally, `*`/`?` wildcards for paths
        - Tip: Set `regex=false` to force literal substring matching

        **Key options**:
        - `pattern`: Search term (required)
        - `max_results`: Result limit (default: 50)
        - `context_lines`: Lines before/after matches (alias: `-C`)
        - `whole_word`: Match whole words only
        - `count_only`: Return counts only, no content
        - `filter.extensions`: Limit to extensions (e.g., [".swift"])
        - `filter.paths`: Limit to paths/folders (can also be a loaded root name like 'RepoPrompt')
        - `filter.exclude`: Skip matching patterns

        **Worktree scope**: When an agent session is bound to a Git worktree, displayed paths may remain logical/canonical while filesystem searches use the bound worktree. Responses include `worktree_scope` when this remapping is active.

        **Examples**:
        - Literal: `{"pattern":"frame(minWidth:","regex":false}`
        - Regex OR: `{"pattern":"performSearch|searchUsers"}`
        - Find files: `{"pattern":"*.swift","mode":"path","regex":false}`
        - With context: `{"pattern":"TODO","context_lines":2}`
        - Scoped: `{"pattern":"auth","filter":{"paths":["src/auth/"]}}`

        Response capped at ~50k chars; excess results omitted (count reported).
        """,
        inputSchema: objectSchema(
            properties: [
                "context_lines": intProp("Lines of context before/after matches (alias: -C)"),
                "count_only": boolProp("Return only match count"),
                "filter": objectSchema(
                    description: "File filtering options (alias: use 'path' string parameter for single-file search)",
                    properties: [
                        "exclude": arrayProp("Skip files/paths matching these patterns", items: stringProp("Pattern like 'node_modules' or '*.log'")),
                        "extensions": arrayProp("Only search files with these extensions", items: stringProp("File extension like '.js' or '.swift'")),
                        "paths": arrayProp("Limit search to specific file or folder paths, or a loaded root name", items: stringProp("Absolute path, relative path, or loaded root name (e.g., 'RepoPrompt')"))
                    ]
                ),
                "max_results": intProp("Maximum total results (default: 50)"),
                "mode": stringProp("Search scope: auto-detects if not specified", enum: ["auto", "path", "content", "both"]),
                "path": stringProp("Alias for filter.paths with a single file or folder path"),
                "pattern": stringProp("Search pattern"),
                "regex": boolProp("Use regex matching (default: auto based on pattern)"),
                "whole_word": boolProp("Match whole words only")
            ],
            required: ["pattern"]
        ),
        annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    )

    static let workspaceContextDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.workspaceContext,
        description: """
        Canonical workspace context render/export tool.

        Default behavior returns a snapshot of prompt, selection, code structure, and tokens.
        Use `op` for render/export helpers, or omit it for the default snapshot.

        **Default includes**: `["prompt","selection","code","tokens"]`

        **Available includes**:
        - `prompt`: Current prompt text
        - `selection`: Selected files summary
        - `code`: Code structure (codemaps) for selection
        - `files`: Full file contents
        - `tree`: File tree of selected files
        - `tokens`: Token breakdown by component

        **Operations**:
        - `snapshot` (default) — build/render the current workspace context snapshot
        - `export` — write the rendered export to disk
        - `list_presets` — list copy presets
        - `select_preset` — select the active copy preset for the bound tab

        **Options**:
        - `include`: Array of sections to include for snapshot rendering
        - `path_display`: "relative" | "full"
        - `copy_preset`: Override copy preset for token calculation / export rendering

        **Worktree scope**: When an agent session is bound to a Git worktree, displayed paths may remain logical/canonical while filesystem reads/searches use the bound worktree. Responses include `worktree_scope` when this remapping is active.

        **Examples**:
        - Default snapshot: `{}`
        - With file contents: `{"include":["prompt","selection","files"]}`
        - Export: `{"op":"export","path":"context.txt"}`
        - Preset override: `{"copy_preset":"Plan"}`

        Related: manage_selection, get_file_tree, ask_oracle
        """,
        inputSchema: objectSchema(
            properties: [
                "copy_preset": stringProp("Preset UUID, kind, or name"),
                "include": arrayProp("What to include (defaults to prompt, selection, code, tokens)", items: stringProp(enum: ["prompt", "selection", "code", "files", "tree", "tokens"])),
                "op": stringProp("Operation (default: 'snapshot')", enum: ["snapshot", "export", "list_presets", "select_preset"]),
                "path": stringProp("File path for export operation"),
                "path_display": stringProp("Path display for blocks", enum: ["full", "relative"]),
                "preset": stringProp("Preset UUID, kind, or name")
            ]
        ),
        annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    )

    static let promptDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.prompt,
        description: """
        Get or modify the shared prompt (instructions/notes).

        **Operations**: get | set | append | clear | export | list_presets | select_preset

        **Parameters by op**:
        - `set`/`append`: `text` (required)
        - `export`: `path` (required), `copy_preset` (optional override)
        - `select_preset`: `preset` (required) - UUID, kind, or name

        **Notes**:
        - `select_preset` requires an explicitly bound tab context (not available during discovery runs)
        - `export` writes clipboard content to file so it can be copy/pasted into ChatGPT (or another AI) for a second opinion; use `copy_preset` to override format
        - `list_presets` returns all available copy presets with configurations

        **Examples**:
        - Get: `{"op":"get"}`
        - Set: `{"op":"set","text":"Focus on error handling"}`
        - Export: `{"op":"export","path":"context.txt"}`
        - List presets: `{"op":"list_presets"}`
        - Select preset: `{"op":"select_preset","preset":"Plan"}`

        Related: workspace_context, manage_selection, ask_oracle
        """,
        inputSchema: objectSchema(
            properties: [
                "copy_preset": stringProp("Preset UUID, kind, or name"),
                "op": stringProp("Operation (default: 'get')", enum: ["get", "set", "append", "clear", "export", "list_presets", "select_preset"]),
                "path": stringProp("File path (required for export)"),
                "preset": stringProp("Preset UUID, kind, or name"),
                "text": stringProp("Text for set/append")
            ]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: false)
    )

    static let applyEditsDefinition = MCPDomainToolDefinition(
        name: MCPWindowToolName.applyEdits,
        description: """
        Apply direct file edits. Provide exactly ONE of these three modes:

        **Mode 1: Rewrite** - Replace entire file content
        `{"path": "file.swift", "rewrite": "new content...", "on_missing": "create"}`

        **Mode 2: Single replacement** - Find and replace text
        `{"path": "file.swift", "search": "oldCode", "replace": "newCode", "all": true}`

        **Mode 3: Multiple edits** - Apply several replacements
        `{"path": "file.swift", "edits": [{"search": "old1", "replace": "new1"}, {"search": "old2", "replace": "new2"}]}`

        Note: Modes are mutually exclusive. Providing more than one will result in an error.

        Options: `verbose` (show diff), `on_missing` (for rewrite only: "error" | "create", default: "error")
        Edits are literal. Use real JSON newlines for multi-line search/replace (not `\\n`). If a match fails, the tool may retry internally with escape decoding.
        """,
        inputSchema: objectSchema(
            properties: [
                "all": boolProp("Replace all occurrences (default: false)"),
                "edits": arrayProp("Multiple edits", items: objectSchema(
                    properties: [
                        "all": boolProp("Replace all occurrences (default: false)"),
                        "replace": stringProp("Replacement text"),
                        "search": stringProp("Text to find")
                    ],
                    required: ["search", "replace"]
                )),
                "on_missing": stringProp("Behavior when the file is missing (only for `rewrite`)", enum: ["error", "create"]),
                "operation_id": stringProp("Optional caller-stable correlation ID echoed in applied mutation replies; this does not provide deduplication or replay safety"),
                "path": stringProp("File path"),
                "replace": stringProp("Replacement text"),
                "rewrite": stringProp("Replace the entire file content with this string"),
                "search": stringProp("Text to find"),
                "verbose": boolProp("Include diff preview")
            ],
            required: ["path"]
        ),
        annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)
    )
}
