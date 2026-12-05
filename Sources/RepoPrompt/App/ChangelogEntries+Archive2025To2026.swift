import Foundation

extension Changelog {
    static let archive16To15History: [Version] = [
        Version(
            id: "1.6.3",
            buildNumber: 257,
            date: ISO8601DateFormatter().date(from: "2026-01-23T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.3] - 2026-01-23

            ### New Features
            - **Selectable follow-up types in Context Builder** - Choose between Plan, Review, or Question modes when auto-generating from discovery results

            ### Improvements
            - **Optimized Context Builder streaming** - Improved performance of the Context Builder view during streaming responses
            - **Better markdown table display** - Tables now render in a horizontally scrollable view, preserving column alignment without wrapping

            ### Fixes
            - Fixed Review mode not working when started from the Context Builder interface
            - Fixed delegate edit tools not appearing in Delegated Edit mode in some cases
            - Fixed git tool not being available to external agents (Codex)
            """
        ),
        Version(
            id: "1.6.1",
            buildNumber: 255,
            date: ISO8601DateFormatter().date(from: "2026-01-22T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.1] - 2026-01-22

            ### New Features
            - **Jujutsu (jj) VCS Support** - RepoPrompt now supports Jujutsu version control alongside Git, with automatic detection and seamless switching between backends

            ### Improvements
            - **file_search is now 80% more token efficient** - Optimized search result formatting significantly reduces token usage
            - Upgraded MCP backend to better support coding agents that do MCP tool search
            - Improved search result formatting with hierarchical file tree view for easier navigation
            - Better handling of workspaces with multiple git repositories
            - Performance improvements for file sorting operations

            ### Fixes
            - Fixed git tool support when used in a worktree
            - Fixed context builder settings getting reset after app restart
            """
        ),
        Version(
            id: "1.6.0",
            buildNumber: 254,
            date: ISO8601DateFormatter().date(from: "2026-01-20T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.0] - 2026-01-20

            ### Deep Code Reviews
            This release introduces powerful code review capabilities powered by a new unified git tool:
            - **Context Builder Review Mode** - New response type for deep code reviews that analyzes your code with full codebase context
            - **New Slash Commands** - `rp-review` for comprehensive code reviews and `rp-refactor` for finding refactoring opportunities
            - **Unified Git Tool** - New MCP tool for git operations (status, diff, log, show, blame) with token-efficient output and built-in safety features
            - **Git Diff Artifact Publishing** - Generate and publish git diff snapshots directly from the UI for sharing with AI agents

            ### Improvements
            - Streamlined Context Builder UI
            - Improved CLI tab awareness and streamlined help documentation
            - CLI now requires JSON format for `apply_edits` and `file_actions` for better escape handling with multiline content
            - Performance optimizations for file sorting operations
            """
        ),
        Version(
            id: "1.5.68",
            buildNumber: 253,
            date: ISO8601DateFormatter().date(from: "2026-01-16T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.68] - 2026-01-16

            ### New Features
            - **OpenCode CLI installer** - Install MCP server configuration for OpenCode CLI from settings
            - **claude-rp CLI wrapper** - An alias for running Claude Code with RepoPrompt's MCP tools, disabling clashing built-in tools
            - **MCP Tools settings** - New settings tab to toggle individual MCP tools per-window with search (Pro)
            - **Window management for MCP/CLI** - MCP and CLI can now automatically open and close windows when creating, switching, or deleting workspaces

            ### Improvements
            - Cleaned up MCP settings UI
            - Smarter CLI command management - respects user-removed commands and won't re-add them on updates
            - MCP question UI - questions asked during MCP operations now appear and work consistently

            ### Fixes
            - Fixed terminal crash during long terminal sessions
            """
        ),
        Version(
            id: "1.5.67",
            buildNumber: 251,
            date: ISO8601DateFormatter().date(from: "2026-01-13T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.67] - 2026-01-13

            ### Fixes
            - Fixed issue with Gemini CLI's stream getting cutoff mid-response
            - Fixed issue with OpenAI API where heartbeats were causing decode errors
            """
        ),
        Version(
            id: "1.5.66",
            buildNumber: 250,
            date: ISO8601DateFormatter().date(from: "2026-01-12T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.66] - 2026-01-12

            ### New Features
            - **Built-in Interview Prompt** - New interview prompt for Context Builder to guide implementation planning
            - **Pinnable Context Builder Prompts** - Pin your favorite prompts for quick access (shown first in the list)
            - **Collapsible Instructions Panel** - Collapse the instructions panel for a cleaner prompt view

            ### Improvements
            - Improved MCP and CLI tool schemas
            - Improved CLI documentation and help output
            - More flexible CLI invocation with support for various argument formats
            - Enhanced Context Builder Agent tool descriptions for better structure in agent/planner workflows
            - Improved Context Builder Agent prompt for smarter file selection
            - Better terminal stability with smoother resizing and scroll restoration

            ### Fixes
            - Fixed long-running MCP tool calls disconnecting prematurely
            - Fixed terminal keyUp recursion crash
            - Fixed chat sessions overwriting compose tab prompt IDs
            - Fixed workspace refresh issues with stale indices
            """
        ),
        Version(
            id: "1.5.65",
            buildNumber: 249,
            date: ISO8601DateFormatter().date(from: "2026-01-08T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.65] - 2026-01-08

            ### Fixes
            - Fixed tabs getting wiped on update
            """
        ),
        Version(
            id: "1.5.64",
            buildNumber: 248,
            date: ISO8601DateFormatter().date(from: "2026-01-08T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.64] - 2026-01-08

            ### New Features
            - **Customizable Context Builder Prompts** - Create and save custom prompts for the context builder to tailor how context is discovered for different tasks
            - **Remote Git Branches** - View and select remote branches alongside local ones; remote refs are now auto-fetched to stay current

            ### Improvements
            - **CLI Enhancements** - New --json flag for scripting, better flag parsing, and cleaner command syntax for the builder command
            - New compose tabs now preserve your current file tree expansion instead of collapsing everything

            ### Fixes
            - Fixed issue with context builder state getting wiped on tab switches
            - Fixed git diff not being included when it was supposed to
            - Fixed issue with model presets getting wiped
            """
        ),
        Version(
            id: "1.5.63",
            buildNumber: 247,
            date: ISO8601DateFormatter().date(from: "2026-01-07T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.63] - 2026-01-07

            ### Improvements
            - Code review mode now available via MCP tools
            - Changed default chat_send mode to "chat" for safer initial MCP interactions

            ### Fixes
            - Fixed tools timing out after 15 minutes, preventing long context builder runs
            - Fixed workspace tooling not working reliably from the CLI
            - Fixed folder picker sometimes blocking the app
            - Improved performance when expanding large workspaces
            """
        ),
        Version(
            id: "1.5.62",
            buildNumber: 246,
            date: ISO8601DateFormatter().date(from: "2026-01-05T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.62] - 2026-01-05

            ### CLI Improvements
            - **Tab targeting** - Target specific compose tabs via CLI flags for precise multi-window control
            - **Copy preset management** - List and select copy presets directly from CLI and MCP
            - **Progress notifications** - Shows progress updates during lengthy tasks to prevent timeouts
            - **Better multi-window guidance** - Help output includes contextual routing tips when multiple windows are detected

            ### App Improvements
            - **Shift+Command+W shortcut** - Close the active window quickly
            - **Improved tab cleanup** - Running tasks are properly stopped when tabs are closed, preventing resource leaks
            """
        ),
        Version(
            id: "1.5.61",
            buildNumber: 243,
            date: ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.61] - 2026-01-01

            ### New Features
            - **Background Mode** - App stays active when you close windows, with a menu bar icon for quick restore or quit
            - **Chat UX Revamp** - Chats are now bound to tabs for easier session management, with support for multiple concurrent streaming conversations
            - **Prompt Export Tool** - New MCP tool to export complete clipboard content to a file (`prompt export <path>`)
            - **Oracle Export Command** - New `rp-oracle-export` prompt to run context builder and export for use with external oracle tooling
            - **File Actions** - Open files in default apps, copy absolute paths, and reveal in Finder from file tree and selected files

            ### Fixes
            - Improved cache cleanup to remove stale code maps for deleted folders
            """
        ),
        Version(
            id: "1.5.60",
            buildNumber: 242,
            date: ISO8601DateFormatter().date(from: "2025-12-22T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.60] - 2025-12-22

            ### New Features
            - **CLI command installation** - Added rp-investigate and rp-build CLI commands for easier use in Codex and Claude Code environments
            - **Per-tab auto-plan setting** - Auto-generate plan now works per-tab with workspace fallback for finer control

            ### CLI Improvements
            - **Raw JSON output mode** - New --raw-json flag returns pure JSON responses for easier scripting and automation
            - **Output redirection** - Commands now support shell-like > (overwrite) and >> (append) redirection to files
            - **Enhanced command parsing** - Extended flags and options across search, selection, file operations, and chat commands
            - **Smarter path resolution** - Improved handling of folder paths, workspace-relative paths, and root aliases across commands

            ### Improvements
            - **Better codemap management** - Files without codemap support are now properly filtered and reported instead of causing errors
            - **Improved custom text input UI** - Styled as a selectable option with visual feedback for better consistency

            ### Fixes
            - Fixed codemap demotion incorrectly removing files that don't support codemaps
            - Fixed path resolution edge cases in multi-root workspaces
            """
        ),
        Version(
            id: "1.5.59",
            buildNumber: 241,
            date: ISO8601DateFormatter().date(from: "2025-12-19T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.59] - 2025-12-19

            ### Fixes
            - **Fixed truncation of tool descriptions and workspace names** - Some content was incorrectly being cut off in command output and UI prompts
            - **Improved app quit stability** - Fixed potential crashes when quitting the app by preventing duplicate termination attempts
            - Cleaner CLI error messages
            """
        ),
        Version(
            id: "1.5.58",
            buildNumber: 240,
            date: ISO8601DateFormatter().date(from: "2025-12-19T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.58] - 2025-12-19

            ### Improvements
            - **Improved chat bubble performance** - Optimized text layout to reduce unnecessary UI updates and improve scrolling smoothness
            - **Updated MCP Builder workflow** - Consolidated and improved guidance for context building and implementation workflows

            ### Fixes
            - Fixed inconsistent CLI naming in help menu
            """
        ),
        Version(
            id: "1.5.57",
            buildNumber: 239,
            date: ISO8601DateFormatter().date(from: "2025-12-18T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.57] - 2025-12-18

            ### Major New Feature
            - **Interactive CLI** - New command-line interface for exploring and executing MCP tools directly from terminal. Includes shell-like aliases (ls, cd, cat), command history, output redirection, timing info, typo suggestions, tool group filtering, and exec mode for scripting. Easy one-click PATH installation from Settings.

            ### New Features
            - **MCP Slash Commands** - Key prompts (rp-build, rp-investigate) now automatically exposed to any connected MCP client as slash commands
            - **Path Paste Menu** - Quickly select files from a blob of text containing paths, available in More Actions
            - **OpenAI Service Tier** - New setting for OpenAI Responses API service tier

            ### Improvements
            - Improved tooltip positioning on hover and scroll
            - Enhanced window/tab routing for workspace tools
            - Auto-apply recommendations for new workspaces

            ### Fixes
            - Fixed infinite layout loop crashes in search file tree
            - Fixed recommendation invalidation issues
            - Improved MCP socket connection stability and handling
            - Misc UI fixes
            """
        ),
        Version(
            id: "1.5.56",
            buildNumber: 238,
            date: ISO8601DateFormatter().date(from: "2025-12-11T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.56] - 2025-12-11

            ### Improvements
            - Improved GPT-5.2 Pro support - Added background job support for Azure OpenAI and OpenAI providers, enabling stable use of GPT-5.2 Pro and other models that require asynchronous processing
            - Improved text editor stability - Fixed TextKit issues that could cause crashes or visual glitches during editing
            - Improved app stability - Various fixes to prevent crashes and improve reliability

            ### Fixes
            - Fixed high CPU usage - Resolved performance issue where the Context Builder Agent view could cause high CPU usage during extended runs
            """
        ),
        Version(
            id: "1.5.55",
            buildNumber: 237,
            date: ISO8601DateFormatter().date(from: "2025-12-11T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.55] - 2025-12-11

            ### New Features
            - Added GPT-5.2 support with XHigh reasoning variants

            ### Improvements
            - Context builder now shows your actual codemap preset settings alongside its normalized view
            - Background plan generation now runs independently per tab, enabling concurrent plans
            - Improved socket connection stability with better race condition handling

            ### Fixes
            - Fixed context builder and manage_selection tools not properly providing feedback when using codemap modes other than "auto"
            """
        ),
        Version(
            id: "1.5.54",
            buildNumber: 236,
            date: ISO8601DateFormatter().date(from: "2025-12-10T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.54] - 2025-12-10

            ### New Features
            - Added Claude Code slash commands with one-click installation from settings
            - New "MCP Builder" preset with four-phase workflow: quick scan, context building, chat refinement, and implementation
            - Context Builder agent can now ask clarifying questions during context building (optional setting)

            ### Improvements
            - Gemini CLI integration now uses persistent settings file for better reliability
            - Auto-focus window and switch to compose tab when clarifying questions are pending
            - Improved UI layout for Context Builder agent toggles

            ### Fixes
            - Fixed context bleed between tabs during discovery runs
            - Fixed text field scrolling issues on Intel Macs
            - Fixed potential MCP socket connection errors on systems with restrictive firewalls
            """
        ),
        Version(
            id: "1.5.53",
            buildNumber: 235,
            date: ISO8601DateFormatter().date(from: "2025-12-08T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.53] - 2025-12-08

            ### Improvements
            - Overhauled MCP transport architecture - replaced all local network communication with high-performance UNIX sockets, significantly reducing CPU overhead and improving connection stability
            - Removed network permission requirements - the app no longer needs Local Network access, eliminating authorization popups when connecting to MCP servers
            - Improved CLI provider initialization - changed where CLI providers are initialized to avoid unnecessary access popups for Apple Music and Documents folders
            - More reliable MCP connections - added robust reconnect logic with client identity caching, ensuring consistent connections during session recovery
            """
        ),
        Version(
            id: "1.5.52",
            buildNumber: 234,
            date: ISO8601DateFormatter().date(from: "2025-12-07T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.52] - 2025-12-07

            ### Fixes
            - Temporarily disabled filesystem transport due to CPU overhead - reworking the solution
            - Fixed tab related race conditions causing issues with MCP powered context building
            - Fixed context builder text state issues
            - Better handling of discovery runs where the agent doesn't leave a handoff prompt

            ### Improvements
            - Minor UI improvements
            """
        ),
        Version(
            id: "1.5.51",
            buildNumber: 233,
            date: ISO8601DateFormatter().date(from: "2025-12-06T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.51] - 2025-12-06

            ### Fixes
            - Fixed tab state not working correctly for context builder view
            """
        ),
        Version(
            id: "1.5.50",
            buildNumber: 232,
            date: ISO8601DateFormatter().date(from: "2025-12-06T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.50] - 2025-12-06

            \(planStreamingReleaseNotes)
            - Fixed file deletion detection
            """
        ),
        Version(
            id: "1.5.49",
            buildNumber: 231,
            date: ISO8601DateFormatter().date(from: "2025-12-06T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.49] - 2025-12-06 (unreleased)

            \(planStreamingReleaseNotes)
            """
        ),
        Version(
            id: "1.5.48",
            buildNumber: 211,
            date: ISO8601DateFormatter().date(from: "2025-12-05T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.48] - 2025-12-05

            ### Improvements
            - Further improved CPU utilization - found high churn areas that appeared after many hours of uptime
            - Improved UI for active discovery tabs

            ### Fixes
            - Fixed regressions in MCP connection stability
            """
        ),
        Version(
            id: "1.5.47",
            buildNumber: 210,
            date: ISO8601DateFormatter().date(from: "2025-12-05T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.47] - 2025-12-05

            ### Improvements
            - Reworked some file tree logic to optimize UI churn for extremely large repos
            - Reworked MCP lifecycle management to better handle closing connections and CPU usage
            - More fixes to parallel MCP-based plan/discovery queries
            """
        ),
        Version(
            id: "1.5.46",
            buildNumber: 209,
            date: ISO8601DateFormatter().date(from: "2025-12-03T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.46] - 2025-12-03

            ### New Models
            - Replaced Codex models from OpenAI with Codex-max

            ### Improvements
            - Optimized file-watcher logic so that it's a lot less CPU hungry

            ### Fixes
            - Polished recommendation wizard + small UI fixes
            - Fixed issues with parallel context builder plan generation
            - Fixed non-working GPT-5 mini models
            """
        ),
        Version(
            id: "1.5.45",
            buildNumber: 208,
            date: ISO8601DateFormatter().date(from: "2025-12-03T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.45] - 2025-12-03

            ### New Features
            - Context builder can now automatically generate a plan after completing its exploration
            - Improved MCP context builder tool to add followup chaining for questions or plans
            - Added Recommendation engine for auto model selection based on current configuration

            ### Improvements
            - file_search uses improved regex engine for better performance in large repos
            - Many CPU usage optimizations across the app
            - Git polling is disabled if set to none
            - Raised codex CLI chat response verbosity

            ### Fixes
            - Fixed MCP tool routing by using direct window_id and tab_id params to tools
            - Improved performance of Context Builder agent
            """
        ),
        Version(
            id: "1.5.44",
            buildNumber: 207,
            date: ISO8601DateFormatter().date(from: "2025-11-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.44] - 2025-11-29

            ### Fixes
            - Resolved issues with prompts getting reset on tab switches
            - Fixed UI issue for delegated edit settings
            - Discovery mcp tool now shows cancellation info
            """
        ),
        Version(
            id: "1.5.43",
            buildNumber: 206,
            date: ISO8601DateFormatter().date(from: "2025-11-28T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.43] - 2025-11-28

            ### Fixes
            - Resolved issue where context builder got stuck on the same tab for each run with the mcp
            - Added ability to add mcp meta data to any copy prompt
            """
        ),
        Version(
            id: "1.5.42",
            buildNumber: 205,
            date: ISO8601DateFormatter().date(from: "2025-11-28T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.42] - 2025-11-28

            ### Improvements
            - Context builder as an MCP tool!
            - Tab management now possible with MCP tooling
            - workspace tool can now create and edit workspaces with proper permission management

            ### Fixes
            - Numerous performance & stability fixes
            """
        ),
        Version(
            id: "1.5.41",
            buildNumber: 204,
            date: ISO8601DateFormatter().date(from: "2025-11-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.41] - 2025-11-26

            ### Improvements
            - Overhauled MCP connection management to better handle connection rebinding in multi window scenarios on app restart
            - Added new MCP connection status and management UI
            - Added ability to stash tabs, and raised tab limit to 25
            - Claude code as Context Builder agent now prints reasoning as it works

            ### Fixes
            - Optimized some performance issues with the new file system based mcp transport
            """
        ),
        Version(
            id: "1.5.40",
            buildNumber: 203,
            date: ISO8601DateFormatter().date(from: "2025-11-24T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.40] - 2025-11-24

            ### Improvements
            - Added support for Opus 4.5 across the app and different providers
            - Introduced zero-network MCP mode, that uses a filesystem based transport layer to work better in corporate networks & under strict firewalls. Will automatically be used if network mode is unavailable as a fallback. Can be enforced in the MCP server settings
            - Improved error messaging for MCP issues

            ### Fixes
            - Fixed issue where Sonnet 4.5 would be set as the chat model in cases where it shouldn't
            """
        ),
        Version(
            id: "1.5.39",
            buildNumber: 202,
            date: ISO8601DateFormatter().date(from: "2025-11-19T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.39] - 2025-11-19

            ### Improvements
            - Improved Codex CLI support to add max models + auto MCP truncation config
            - Improved Gemini CLI error handling
            - Workspaces now auto re-open on app reboot
            - Improved latency of tab switching
            - Re-added XML Edit Whole support via the Prompts button

            ### Fixes
            - Small fix related to manual preset restoring
            """
        ),
        Version(
            id: "1.5.38",
            buildNumber: 201,
            date: ISO8601DateFormatter().date(from: "2025-11-18T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.38] - 2025-11-18

            ### Fixes
            - Fixes to gemini cli tool handling and 404 errors
            - Fixes to file_search hangs with intense regex patterns
            - Improved tool cancellation handling
            - Fixed bug where presets manager would open in all windows
            """
        ),
        Version(
            id: "1.5.37",
            buildNumber: 200,
            date: ISO8601DateFormatter().date(from: "2025-11-17T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.37] - 2025-11-17

            ### Improvements
            - Added support for Gemini CLI for chat, discovery & delegate edits
            - Improved agentic delegate edit behavior
            - Misc stability improvements
            """
        ),
        Version(
            id: "1.5.36",
            buildNumber: 199,
            date: ISO8601DateFormatter().date(from: "2025-11-14T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.36] - 2025-11-14

            ### Improvements
            - Improved codex auto config and self-healing
            """
        ),
        Version(
            id: "1.5.35",
            buildNumber: 198,
            date: ISO8601DateFormatter().date(from: "2025-11-14T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.35] - 2025-11-14

            ### Fixes
            - Fixed support for newer codex versions that changed how streams are encoded for CLI provider
            - Fixed Claude Code test connection failure, and properly disable MCP servers when using it as a provider
            - Fixed bug causing folder expansion to improperly persist on workspace reloads in large folders
            - Misc perf improvements
            """
        ),
        Version(
            id: "1.5.34",
            buildNumber: 197,
            date: ISO8601DateFormatter().date(from: "2025-11-13T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.34] - 2025-11-13

            ### Improvements
            - Chat can now edit user messages to fork chats
            - All GPT-5 Models are now 5.1
            - Improved apply_edits MCP tool to account for GPT-5 malformed scenarios
            - Improved file search behavior in multi-root scenarios
            - Improved error messaging with delegated edits when no changes are made
            - Improved MCP Pair prompt
            - Default tab for pro users is Context Builder
            - Raised Codex CLI timeouts
            """
        ),
        Version(
            id: "1.5.33",
            buildNumber: 196,
            date: ISO8601DateFormatter().date(from: "2025-11-12T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.33] - 2025-11-12

            ### Codex CLI improvements
            - Improved codex MCP server management logic leading to errors in using the CLI
            - Improved codex connection error reporting

            ### Fixes
            - Improved tab context management for normal MCP use. Resolved 'zombie' state that left tools unresponsive in some cases
            - Improved file system watching management, addressing issues for users making massive file system churn and improving performance
            - Fix for Repo Bench CSV exporting incorrect temp
            """
        ),
        Version(
            id: "1.5.32",
            buildNumber: 195,
            date: ISO8601DateFormatter().date(from: "2025-11-11T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.32] - 2025-11-11

            ### Improvements
            - Improved file system loading to optimize memory use
            - Significantly improves memory use when processing file system deltas by the watcher
            - Improved negation ignore pattern support
            """
        ),
        Version(
            id: "1.5.31",
            buildNumber: 194,
            date: ISO8601DateFormatter().date(from: "2025-11-10T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.31] - 2025-11-10

            ### Fixes
            - Fixes to codeblock padding
            - Fixes to claude code parsing issue from dictionary decoding errors
            """
        ),
        Version(
            id: "1.5.30",
            buildNumber: 193,
            date: ISO8601DateFormatter().date(from: "2025-11-10T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.30] - 2025-11-10

            ### Hotfix
            - Resolved issue with clashing between Codex CLI models and Openai Models in the model picker
            """
        ),
        Version(
            id: "1.5.29",
            buildNumber: 192,
            date: ISO8601DateFormatter().date(from: "2025-11-10T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.29] - 2025-11-10

            ### Fixes
            - Fixed some issues with parsing codex toml which led to issues using codex as an api provider
            """
        ),
        Version(
            id: "1.5.28",
            buildNumber: 191,
            date: ISO8601DateFormatter().date(from: "2025-11-10T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.28] - 2025-11-10

            ### New Features
            - Codex CLI as an API provider: Use OpenAI models through your Plus or Pro plan via Codex CLI to make use of chat features, including the pair programming flow

            ### Improvements
            - Improved CLI path parsing to better handle fallback for users with complex aliasing options configured

            ### Fixes
            - Numerous perf and stability improvements
            """
        ),
        Version(
            id: "1.5.27",
            buildNumber: 190,
            date: ISO8601DateFormatter().date(from: "2025-11-09T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.27] - 2025-11-09

            ### Fixes
            - Stabilized potential instability related to popovers losing state and causing a full app crash (related macOS 26 swiftui changes)
            """
        ),
        Version(
            id: "1.5.26",
            buildNumber: 189,
            date: ISO8601DateFormatter().date(from: "2025-11-09T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.26] - 2025-11-09

            ### Improvements
            - Overhauled shell path discovery for claude and codex to more reliably find installations
            """
        ),
        Version(
            id: "1.5.25",
            buildNumber: 188,
            date: ISO8601DateFormatter().date(from: "2025-11-08T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.25] - 2025-11-08

            ### Fixes
            - Fixed some issues where path resolution was more strict than older versions for claude code and codex
            - Fixed some issues around error reporting for claude code and codex agent runners
            """
        ),
        Version(
            id: "1.5.24",
            buildNumber: 187,
            date: ISO8601DateFormatter().date(from: "2025-11-08T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.24] - 2025-11-08

            ### Fixes
            - Fixed several inefficiences causing potential hangs
            - Fixed layout thrashing of git pannel causing it to be unusable until a re-open
            - Fixed light theme inconsistencies in chat view
            """
        ),
        Version(
            id: "1.5.23",
            buildNumber: 186,
            date: ISO8601DateFormatter().date(from: "2025-11-08T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.23] - 2025-11-08

            ### Improvements
            - Added support for codex-mini to the Context Builder agent & delegated edit agents workflows

            ### Fixes
            - Hotfix for inconsistency introduced in discovery prompt
            """
        ),
        Version(
            id: "1.5.22",
            buildNumber: 185,
            date: ISO8601DateFormatter().date(from: "2025-11-07T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.22] - 2025-11-07

            ### Improvements
            - Optimized IPC allocation for headless agents to reduce overall memory usage during discovery and delegate edit agent runs
            - Streamlined multi window mode for MCP
            - Reworked chat ui to provide native markdown rendering
            - Improved fonts throughout the app
            - Improved behavior and stability of mention menu ui
            """
        ),
        Version(
            id: "1.5.21",
            buildNumber: 184,
            date: ISO8601DateFormatter().date(from: "2025-11-04T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.21] - 2025-11-04

            ### Context builder improvements
            - Files slices are no longer stored in your repo, and will auto migrate to Application Support
            - File previews with slices now render better

            ### UI Improvements
            - Fixed tab reflow math that caused some buttons to be hidden at times
            - Tabs now show full name on hover
            - Selected files list has been optimized to prevent a hang when doing mass selections/deselections
            - Files list in chat view now renders more clearly to better track what files are in your prompts

            ### Provider Improvements
            - Fireworks provider cleanup, refreshed models list
            - Anthropic & claude code now support haiku 4.5 -> removed deprecated Sonnet 3.5
            - Custom provider now supports endpoints with V4 or other numerical versions that previously caused errors
            """
        ),
        Version(
            id: "1.5.20",
            buildNumber: 183,
            date: ISO8601DateFormatter().date(from: "2025-11-02T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.20] - 2025-11-02

            ### Improvements
            - Improved manage_selection tool to better handle file slicing
            - Optimized discovery prompt to better fill token budget
            """
        ),
        Version(
            id: "1.5.19",
            buildNumber: 182,
            date: ISO8601DateFormatter().date(from: "2025-10-31T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.19] - 2025-10-31

            ### Fixes
            - Fixed some token counting issues with certain prompt modes
            - Fixed issue with over refreshing search/ file tree
            - Misc stability improvements
            """
        ),
        Version(
            id: "1.5.18",
            buildNumber: 181,
            date: ISO8601DateFormatter().date(from: "2025-10-30T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.18] - 2025-10-30

            ### Hotfix
            - Resolved issue where delegate edit agents would not run in parallel
            """
        ),
        Version(
            id: "1.5.17",
            buildNumber: 180,
            date: ISO8601DateFormatter().date(from: "2025-10-30T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.17] - 2025-10-30

            ### Fixes
            - Fixed some bugs related to manual preset state preservation
            - Fixed some issues with codemap settings not reflecting correctly in the ui
            - Fixed some connectivity issues around delegated edit agent mode
            - Fixed some state sync issues around file selection after using the chat_send mcp tool
            """
        ),
        Version(
            id: "1.5.16",
            buildNumber: 179,
            date: ISO8601DateFormatter().date(from: "2025-10-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.16] - 2025-10-29

            ### Fixes
            - Fixed path splitting issue with path resolution for codex and claude code
            - Improved delegate edit prompt
            """
        ),
        Version(
            id: "1.5.15",
            buildNumber: 178,
            date: ISO8601DateFormatter().date(from: "2025-10-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.15] - 2025-10-29

            ### New Features
            - Delegated Edit Agent mode: Use Claude Code or Codex with MCP tools to generate edits in paralllel with higher accuarcy, within a sandbox

            ### Improvements
            - Improved token accounting metrics context builder to more precisely hit targets

            ### Fixes
            - Fixed some regressions in CLI path resolution
            """
        ),
        Version(
            id: "1.5.14",
            buildNumber: 177,
            date: ISO8601DateFormatter().date(from: "2025-10-28T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.14] - 2025-10-28

            ### Improvements
            - Refined claude and codex path resolution to better handle aliases with custom args added
            - Codex now uses a streamlined discovery prompt to make it more efficient vs Claude Code

            ### Fixes
            - Resolved some inaccurate token presentation issues when using context builder
            - Fixes to delegated edits sometimes firing multiple identical queries
            - Improved mcp stability with chat_send tool
            """
        ),
        Version(
            id: "1.5.13",
            buildNumber: 176,
            date: ISO8601DateFormatter().date(from: "2025-10-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.13] - 2025-10-26

            ### Fixes
            - Fixed regressions in connection stability from the tabs update, leading to issues with general mcp use in multi window workflows
            - Fixed token counting regression, where settings changes dont update the counts
            - Fixed issue causing some shell path resolutions to fail
            """
        ),
        Version(
            id: "1.5.12",
            buildNumber: 175,
            date: ISO8601DateFormatter().date(from: "2025-10-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.12] - 2025-10-26

            ### Fixes
            - Resolved issue with multi-window routing with Context Builder agent
            - Reinforced tab connection stability for long running claude code agents
            """
        ),
        Version(
            id: "1.5.11",
            buildNumber: 174,
            date: ISO8601DateFormatter().date(from: "2025-10-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.11] - 2025-10-26

            ### Improvements
            - Reworked connection management for Codex with Context builder to make tool calls track much more reliably

            ### Fixes
            - Fixed issues with MCP server / multi window controls
            """
        ),
        Version(
            id: "1.5.10",
            buildNumber: 173,
            date: ISO8601DateFormatter().date(from: "2025-10-25T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.10] - 2025-10-25

            ### Fixes
            - Reworked connection book-keeping logic so that tabs and multi window workflows work a lot more reliably when running parallel discover operations
            """
        ),
        Version(
            id: "1.5.9",
            buildNumber: 172,
            date: ISO8601DateFormatter().date(from: "2025-10-25T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.9] - 2025-10-25

            ### Fixes
            - Further improvements to window and tab isolation to ensure no cross discovery contamination
            """
        ),
        Version(
            id: "1.5.8",
            buildNumber: 171,
            date: ISO8601DateFormatter().date(from: "2025-10-25T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.8] - 2025-10-25

            ### Fixes
            - Fixed issue with running discovery on multiple windows
            - Fixed ui issue where the view would reset on agent operations
            """
        ),
        Version(
            id: "1.5.7",
            buildNumber: 170,
            date: ISO8601DateFormatter().date(from: "2025-10-25T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.7] - 2025-10-25

            ### Fixes
            - Fixed incorrect token reporting and operations with context builder in parallel tabs
            - Fixed issue where keyboard shortcuts incorrectly consume inputs when the app is not focused
            - Fixed issue where tabs cannot have independent settings for context builder
            """
        ),
        Version(
            id: "1.5.6",
            buildNumber: 169,
            date: ISO8601DateFormatter().date(from: "2025-10-24T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.6] - 2025-10-24

            ### Fixes
            - Improved prompt around token budgetting for context builder
            - Raised claude code execution timeout
            """
        ),
        Version(
            id: "1.5.5",
            buildNumber: 168,
            date: ISO8601DateFormatter().date(from: "2025-10-21T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.5] - 2025-10-21

            ### Major Update: Compose Tabs!
            - Working multiple tasks in parallel, and setup multiple prompts and file selections at the same time
            - Spin up multiple discover tasks in parallel

            ### Context Builder Improvements
            - Enhanced prompts to be less opinionated
            - Added ability to change how prompt enhancement works, choosing between Replace, Augment, or Preserve
            - Desktop notification when context builder completes

            ### Performance Improvements
            - Enhanced performance of file selection view to better handle large selection sets

            ### Bug Fixes
            - Many improvements around file selection handling, with codemaps in particular
            """
        ),
        Version(
            id: "1.5.4",
            buildNumber: 167,
            date: ISO8601DateFormatter().date(from: "2025-10-20T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.4] - 2025-10-20

            ### Hotfix
            - Resolved issue where MCP is failing to properly manage auto codemaps
            """
        ),
        Version(
            id: "1.5.3",
            buildNumber: 166,
            date: ISO8601DateFormatter().date(from: "2025-10-20T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.3] - 2025-10-20

            ### Context Builder 2.0
            - Much better path resolution for codex + claude code
            - Better tool limiting for Context Builder agent, to ensure they cannot create files and do other things they shouldn't
            - Improved Codex handling when you have multiple mcp servers installed

            ### General Improvements
            - Better handling of paths with characters like parentheses
            - Manual mode now has sticky state so your state doesn't reset when switching to other presets and back
            - UI improvements and fixes around codemaps and selected files
            - Light mode fixes
            """
        ),
        Version(
            id: "1.5.2",
            buildNumber: 165,
            date: ISO8601DateFormatter().date(from: "2025-10-17T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.2] - 2025-10-17

            ### Context builder improvements
            - Context Builder agent can no longer call apply_edits or chat_send, and it's window is auto assigned
            - Reworked process spawning and destruction, addressing multi-run issues

            ### Azure Provider
            - Overhauled azure provider, with auto model detection and responses api support

            ### Fixes
            - CLI agent path resolution improved
            """
        ),
        Version(
            id: "1.5.1",
            buildNumber: 164,
            date: ISO8601DateFormatter().date(from: "2025-10-17T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5.1] - 2025-10-17

            ### Fixes
            - Fixed issue where stored prompts may get erased
            - Fixed timing validation for MCP tool setup with Codex
            - Raised timeout time for Context Builder agent
            """
        ),
        Version(
            id: "1.5",
            buildNumber: 163,
            date: ISO8601DateFormatter().date(from: "2025-10-16T00:00:00Z") ?? Date(),
            changes: """
            ## [1.5] - 2025-10-16

            ### Context Builder 2.0
            - Brand new agentic context builder that leverages either Claude Code or Codex, using your existing installation and subscription, to automate connecting Repo Prompt's MCP tools to a headless agent to act as a context scout, to select the right files, codemaps, and file slices, as well as write an optimized prompt, all fitting within a prescribed token budget
            - You can now granularly control files and codemaps, to tune in your prompt to the right size, which is especially useful for GPT-5 Pro's limited 60k token window

            ### Preset changes
            - Presets now have much more visibility, and it is now much easier to start from a preset and change just one thing to tune in your prompt to the right settings

            ### MCP Improvements
            - Overhauled file search tool to be much more token efficient and provide far better visibility to models trying to grasp surrounding context
            - Overhauled manage_selection tool to provide greater visibility into the overall prompt, and much finer grained control over how files are represented in the prompt

            ### Fixes
            - Stability improvements
            - Reduced memory allocations with MCP use
            """
        ),
        Version(
            id: "1.4.27",
            buildNumber: 162,
            date: ISO8601DateFormatter().date(from: "2025-10-07T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.27] - 2025-10-07

            ### Updates
            - Added support for GPT-5 Pro

            ### Fixes
            - Fixed hang with benchmark view
            - Misc perf improvements
            """
        ),
        Version(
            id: "1.4.26",
            buildNumber: 161,
            date: ISO8601DateFormatter().date(from: "2025-09-30T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.26] - 2025-09-30

            ### Benchmark Improvement

            ### Model Updates
            - Added GLM 4.6 alongside 4.5 from zAI
            """
        ),
        Version(
            id: "1.4.25",
            buildNumber: 160,
            date: ISO8601DateFormatter().date(from: "2025-09-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.25] - 2025-09-29

            ### New Features
            - Benchmark! Head to the settings to run the Repo Prompt benchmark on any model to see how it handles some of the most complex large context and file editing constraints that Repo Prompt can throw at a model.

            ### Improvements
            - Apply edit tool can now more precisely handle edits that involve correcting indentation

            ### Fixes
            - Fixed crash that occured during certain interactions
            """
        )
    ]
}
