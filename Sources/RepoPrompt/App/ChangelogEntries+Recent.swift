import Foundation

extension Changelog {
    static let recentHistory: [Version] = [
        current,
        Version(
            id: "2.1.23",
            buildNumber: 325,
            date: ISO8601DateFormatter().date(from: "2026-05-08T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.23] - 2026-05-08

            ### New Features
            - Added Deep Plan, a new Agent Mode workflow for more thorough planning sessions
            - Added Codex /goal support so you can set or update a Codex thread goal directly from Agent Mode
            - Added Agent Workflows settings for managing built-in workflow visibility, featured workflows, custom workflow markdown, and cleanup guidance
            - Added Codex and Claude permission/runtime controls directly in CLI Providers settings

            ### Improvements
            - Reduced memory retained by codemap scanning in large workspaces
            - Faster rendering for long Agent Mode assistant transcripts
            - More compact file_search results with less noisy nested path output
            - Gemini headless agents now use the shared ACP path for more consistent permission handling
            - Updated agent defaults and recommendations to prefer GPT-5.5 Low for lighter-weight Explore and Engineer work
            - Clearer, more user-focused Agent Mode workflow descriptions
            """
        ),
        Version(
            id: "2.1.22",
            buildNumber: 324,
            date: ISO8601DateFormatter().date(from: "2026-05-07T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.22] - 2026-05-07

            ### Improvements
            - Faster Agent Mode sidebar in large workspaces
            - Codex agent thread names now stay in sync with Agent Mode session names
            - Cleaner, more focused chat mode responses
            - Gemini agents now launch in untrusted workspaces when MCP is configured
            - Clearer error messages when agents fail to delete files
            - Improved coordination when agents delegate work to other agents

            ### Fixes
            - Fixed startup crashes related to socket setup
            - Fixed crashes when launching Codex, Claude, or Gemini agents
            - Fixed wrong file tree root labels in multi-root Agent Mode sessions
            - Gemini agent errors now show useful detail instead of "Internal error"
            """
        ),
        Version(
            id: "2.1.21",
            buildNumber: 323,
            date: ISO8601DateFormatter().date(from: "2026-05-06T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.21] - 2026-05-06

            ### New Features
            - Codex auto review permission mode — automatically grants safe approvals during code review runs
            - Codex now supports a wider range of permission prompts in Agent Mode

            ### Improvements
            - Much faster workspace switching, especially when restoring chat sessions
            - Much faster chat token previews in large workspaces
            - Font scaling fixes — large and normal presets now update live across Agent Mode, Chat, file trees, Settings, workspace pickers, and Oracle without clipped or bloated layouts
            - Sub-agent permission settings now apply consistently to agents started over MCP
            - Oracle review status stays scoped to the originating Agent Mode thread instead of leaking into other tabs
            - Hardened Cursor / OpenCode lifecycle — addresses the crash reported in 2.1.20
            - Stronger MCP routing isolation — restricted agents are no longer asked to call hidden routing tools, and stale clients can no longer claim run policies
            - Safer steering — Claude interrupts now wait for in-flight child agent waits to drain
            - Cleaner sidebar status plate — MCP-controlled rows align consistently with regular rows; running spinner no longer shows a disc behind the arc

            ### Fixes
            - Fixed Codex file-change approval stalls — agents now resume immediately after you approve
            - Tolerate Codex versions that don't yet support the optional memory mode
            - Fixed the agent image attachment picker — now opens for new compose tabs and anchors to the right window
            - Protected Codex model selections from being downgraded by older settings
            - Fixed MCP sub-agent permission activation
            """
        ),
        Version(
            id: "2.1.20",
            buildNumber: 322,
            date: ISO8601DateFormatter().date(from: "2026-04-24T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.20] - 2026-04-24

            ### Improvements
            - Agent Mode sidebar shows persistent attention badges when background tabs complete, fail, or start waiting — so status changes in collapsed or off-screen sessions aren't missed
            - Faster session switching in Agent Mode — eliminated duplicate transcript and runtime refreshes when flipping between running sessions
            - Agent logs (`get_log`) now preserve assistant narration in correct chronological order around tool calls
            - Tightened agent sidebar row density, with collapsed threads propagating unseen status counts
            - Added debug-only Agent Mode diagnostics (Claude raw event logging, performance metrics)

            ### Fixes
            - Fixed multi-session agent waits waking prematurely on transient instruction-delivered or steering events
            - Fixed Claude tool cards staying stuck when provider completion IDs didn't align with MCP tracker IDs
            - Full agent session UUIDs are now preserved in multi-session tool output (previously truncated to 8 characters, breaking follow-up wait/poll calls)
            - Fixed stale workspace bindings left behind after MCP cleanup of child agent sessions
            - Stabilized runtime sidebar when collapsing/expanding session details
            """
        ),
        Version(
            id: "2.1.19",
            buildNumber: 321,
            date: ISO8601DateFormatter().date(from: "2026-04-24T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.19] - 2026-04-24

            ### New Features
            - New rp-optimize skill — iterative performance optimization workflow with a measure-first loop and scoreboard tracking
            - Collapse/expand-all-threads button in the Agent Mode sidebar — tuck away nested sub-agent chats in one click

            ### Improvements
            - UX cleanup of the Agent Mode sidebar and composer
            - Reduced CPU usage from the cancel affordance animation and sidebar refresh

            ### Fixes
            - Quick Apply All recommendations now recomputes state so still-unsatisfied items remain visible
            - Chat session model selection no longer rewrites the global compose default
            - Codex apply-patch disable now uses the canonical override
            - Fixed Agent Mode compose button icon optical centering
            - Fixed rp-orchestrate/rp-refactor Codex-family role check
            """
        ),
        Version(
            id: "2.1.18",
            buildNumber: 320,
            date: ISO8601DateFormatter().date(from: "2026-04-23T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.18] - 2026-04-23

            ### New Features
            - GPT-5.5 Codex models — new High/Medium variants, now preferred over GPT-5.4 across defaults and recommendations
            - Oracle support for Claude-compatible providers — Kimi and Custom backends are now selectable Oracle models
            - Collapsible sub-agent threads in the Agent Mode sidebar
            - Auto-archive of stale agent sessions, with Today/Yesterday/Previous date separators
            - MCP file deletes now go to Trash instead of being permanently removed
            - Optional MCP onboarding — Pro setup now leads with CLI Providers; Skip All drops you straight into Agent Mode

            ### Improvements
            - New "Agent Models" setting to prevent models from picking random models via MCP agent tools
            - Faster session list restore

            ### Fixes
            - Fixed Oracle recommendation upgrade detection — users on Gemini now correctly prompted to upgrade to Codex GPT-5.5 High after connecting Codex CLI
            - Fixed OpenCode ACP empty responses with Kimi K2.6
            - Fixed Claude MCP steering queue race that could report accepted steers as failed
            - Fixed Claude Code model ordering
            """
        ),
        Version(
            id: "2.1.17",
            buildNumber: 319,
            date: ISO8601DateFormatter().date(from: "2026-04-22T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.17] - 2026-04-22

            ### New Features
            - New Claude Code-compatible backends: CC Moonshot (Kimi), CC Custom, and CC Zai
            - New "Agent cleanup guidance" setting

            ### Improvements
            - Performance improvements to UI responsiveness and workspace opening
            - Improved investigate workflow with better sub-agent management
            - Improved sub-agent guidance to better coordinate with the orchestrator when help is required
            - Cleaner Agent Mode Overview settings page
            - Command execution now captures complete terminal output before finalizing

            ### Fixes
            - Fixed Claude steering queue race
            - Fixed session reuse issues when switching Claude backend variants
            """
        ),
        Version(
            id: "2.1.16",
            buildNumber: 318,
            date: ISO8601DateFormatter().date(from: "2026-04-21T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.16] - 2026-04-21

            ### New Features
            - Design-role agents now produce a structured markdown report (Context, Findings, Recommendations) for review, architecture-critique, and analysis tasks. The report path is surfaced in the final summary so you can open it directly.

            ### Improvements
            - Expanded explore-agent dispatch guidance so agents make better judgment calls about when to spawn a sub-agent versus reading files inline
            - Progress updates now stream across all agent providers (previously Codex-only), so you see interleaved status messages regardless of model
            - Tightened role guidance in rp-orchestrate — smaller models stay within the assigned role (pair/engineer/design/explore) instead of fabricating model-based downgrades
            - Cleaner, grouped summaries in the agent control row
            - Quieter, coalesced status messages when running Context Builder with OpenCode

            ### Fixes
            - Fixed a crash when an agent message mentioned the same file more than once
            - Fixed sub-agent lineage mapping in the sidebar
            """
        ),
        Version(
            id: "2.1.15",
            buildNumber: 317,
            date: ISO8601DateFormatter().date(from: "2026-04-21T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.15] - 2026-04-21

            ### Fixes
            - Fixed a deadlock that could hang the app when running multiple parallel agents (e.g. concurrent orchestration or investigation workflows). Force Quit was sometimes required to recover.
            - Agent handoff/fork from historical messages now uses the authoritative transcript, so forks no longer incorrectly include the latest conversation state
            - Invalid handoff cutoff IDs are rejected up front
            - OpenCode Context Builder Agent logs no longer flooded by context builder noise
            - Z.ai GLM activation and settings discoverability restored in CLI Providers

            ### Improvements
            - Agent Mode sidebar consolidated into two popovers: **Models** (Oracle/Plan model, Context Builder, sub-agent role defaults) and **Permissions** (sub-agent policy picker with deep links)
            - Agent Permissions Overview groups Direct and Sub-Agent scopes under one card, with the active sub-agent policy shown inline
            - Per-provider sub-agent permission levels — choose each provider's native permission levels instead of abstract policies
            - Agent Models settings surfaces related cross-links (Oracle Model Presets, Delegated Edits, Benchmark Model) in a Related Settings section
            """
        ),
        Version(
            id: "2.1.14",
            buildNumber: 316,
            date: ISO8601DateFormatter().date(from: "2026-04-20T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.14] - 2026-04-20

            ### New Features
            - Redesigned Settings with a dedicated window, modernized sidebar, and agent-first organization that progressively reveals advanced options
            - Agent Models settings — a new home for configuring recommendations and model selection per agent role
            - Agent Permissions settings with separate scopes for direct and sub-agent permissions, and a tri-state sub-agent policy
            - Toolbar update pill — surfaces available Sparkle updates directly in the toolbar
            - App Settings MCP tool — query and update app preferences from MCP clients and the CLI, with an `options` op for discovering allowed values
            - Agent Explore tool — a lightweight, read-only exploration tool for sub-agent contexts

            ### Improvements
            - Secure storage for agent and provider permission preferences
            - Global settings now backed by JSON in Application Support; presets moved alongside
            - Refined Settings typography, spacing, and section layouts throughout
            - Claude reasoning now shown in live agent status
            - Claude Code auto permission mode supported for Opus 1M
            - Cleaner update notifications with separate passive vs. user-initiated flows
            - Copy button on agent error bubbles
            - Reorganized orchestration skills (rp-orchestrate, rp-investigate) for clearer delegation
            - Updated Gemini recommendation defaults

            ### Fixes
            - Hardened MCP transport lifecycle and compatibility edge cases
            - Agent file mention display and caret placement
            - Claude auto permission fallback behavior
            - `file_actions` now requires absolute paths to prevent ambiguity
            - `app_settings` accepts string-encoded booleans and numbers from MCP clients
            """
        ),
        Version(
            id: "2.1.13",
            buildNumber: 315,
            date: ISO8601DateFormatter().date(from: "2026-04-17T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.13] - 2026-04-17

            ### New Features
            - Option to disable Code Maps in Advanced Settings — turn off code map generation across all workspaces
            - Codex "fast" model variants for GPT-5.3+ — pick fast variants directly in the model picker; replaces the separate fast mode toggle
            - Granular Claude Code CLI model options — more model choices in the Claude Code picker
            - Live Claude flag updates — permission and flag changes apply mid-session without restarting

            ### Improvements
            - Reduced VCS status command storms — fewer redundant git/jj status refreshes on large repos
            - Investigation, refactor, and orchestrate workflows now remind the caller agent to periodically poll sub-agents so pending permission approvals don't stall progress
            - Reordered agent composer capsules for clearer grouping — Pair/Interview/Workflow on the left, Oracle next to Fast/context on the right

            ### Fixes
            - Fixed crash when MCP file reads received paths containing NUL characters
            - Fixed Claude Code Auto (Preview) permissions not always initializing correctly on new sessions
            - Now warns when an MCP steer call's timeout is silently ignored
            """
        ),
        Version(
            id: "2.1.11",
            buildNumber: 313,
            date: ISO8601DateFormatter().date(from: "2026-04-16T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.11] - 2026-04-16

            ### New Features
            - Claude Code Auto (Preview) permissions mode — auto-approves tool calls that pass background safety checks (research preview; behavior may change)
            - Compose tab capacity policy — background agent tabs can exceed the normal soft tab limit with auto-stashing that protects active or pinned agent sessions from eviction
            - Orchestration-style refactor workflow — redesigned around analyze → plan → dispatch → verify, with parallel agents for independent modules
            - Parallel exploration in the investigate workflow — dispatch explore agents alongside your own research to test hypotheses faster
            - Explore agents can now be used proactively without explicit invocation (engineer, pair, and design still require opt-in)

            ### Improvements
            - Faster sidebar loading via a new agent session metadata index
            - Long agent chats are better optimized — transcript handling stays responsive as conversations grow
            - Folder list in workspace roots now scrolls gracefully when many folders are present
            - Claude model picker ordering refinements and effort-level filtering aligned to supported models

            ### Fixes
            - Fixed MCP composer chrome tab switching
            - Fixed context builder cancel controls
            - Fixed Codex watchdog falsely triggering during agent_run waits
            """
        ),
        Version(
            id: "2.1.10",
            buildNumber: 312,
            date: ISO8601DateFormatter().date(from: "2026-04-15T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.10] - 2026-04-15

            ### New Features
            - Global keyboard shortcuts — rebindable hotkeys for Agent new chat and sidebar toggle
            - Dedicated Keyboard Shortcuts settings tab with a full rebindable catalog
            - Cursor ACP full access permissions
            - Claude Code XHigh effort tier
            - Claude Code model picker lists pinned Sonnet/Opus/Haiku 4.5, 4.6, and 4.7 full model IDs alongside the generic "Latest" aliases

            ### Improvements
            - Claude model pickers now let you choose model and effort together, matching Codex picker grouping
            - Claude Code defaults to Opus Latest instead of the vague "Default" placeholder, and the generic aliases read as "Sonnet Latest", "Opus Latest", "Haiku Latest", and "Opus Latest (1M)"
            - Live steering for ACP agents — safely interrupt and re-prompt active sessions; multiple steering prompts are queued and delivered in order
            - Scoped deep-link routing — clicking an agent notification opens the correct window, workspace, tab, and session
            - Agent handoff picker now reconciles with available agents and models, disabling unavailable options with clear UI feedback
            - Unified provider preferences — consistent permission handling across all agent providers
            - Cleaner transcripts — empty or whitespace-only assistant messages no longer appear in transcripts or summaries
            - Cleaner Cursor ACP tool cards — placeholder tool events are filtered out
            - Gemini session safety — model selection is locked during Gemini runs to prevent accidental overrides on resumed chats
            """
        ),
        Version(
            id: "2.1.9",
            buildNumber: 311,
            date: ISO8601DateFormatter().date(from: "2026-04-14T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.9] - 2026-04-14

            ### Fixes
            - Fixed Cursor MCP configuration — removed transient project config writes during Cursor ACP launch to avoid unnecessary filesystem side effects
            """
        ),
        Version(
            id: "2.1.8",
            buildNumber: 310,
            date: ISO8601DateFormatter().date(from: "2026-04-14T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.8] - 2026-04-14

            ### New Features
            - Cursor CLI agent support — full Agent Mode integration with dynamic model discovery, auto model fallback, and ACP session management
            - Workspace hiding — hide and restore workspaces from the manager
            - Agent handoff export — new MCP surfaces for exporting agent transcripts between windows and agents

            ### Improvements
            - Bounded memory usage in codemap and ignore caches for large repos
            - Generalized ACP tool lifecycle handling for more consistent tool cards across providers
            - Cleaner RepoPrompt tool name parsing from ACP session titles
            - OpenCode running tool updates render more smoothly
            - Suppressed noisy session resume replay events when reopening ACP agents
            - Selection CLI output respects full paths when requested

            ### Fixes
            - Fixed Tree-sitter scan crash
            - Fixed ACP auto-approval for RepoPrompt tools
            - Fixed stale codemap cache reuse across worktrees
            - Fixed OpenCode "none" variant grouping in model picker
            - Fixed agent input capsule vertical offset
            - Fixed markdown code block spacing
            - Restored persisted tool result subtitles after transcript reload
            - Fixed path regex anchor search in file finder

            ### Removed
            - Removed diff capability allowlists — model diff support is now universal
            """
        ),
        Version(
            id: "2.1.7",
            buildNumber: 309,
            date: ISO8601DateFormatter().date(from: "2026-04-13T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.7] - 2026-04-13

            ### New Features
            - MCP permission override — new setting to turn off the enforced safe permission defaults for MCP sub-agents
            - Workspace cleanup UI — collapse duplicate workspace records and clean up stale entries
            - ACP image attachments — send images through ACP-connected agents

            ### Improvements
            - Much faster codemap generation
            - Faster search across large repos
            - Faster transcript refresh in long chats
            - Faster gitignore matching
            - Faster file edits
            - OpenCode models grouped by provider in model pickers for easier selection
            - Faster OpenCode/ACP model picker — model cache now warms in the background
            - Agent mode polish — stable attachment composer, refined window tint and titles
            - Better MCP regex errors — clearer compile error messages and more reliable auto-detection

            ### Fixes
            - Fixed OpenCode permission controls
            - Fixed agent sidebar rename
            - Fixed expanded user bubble height
            - Fixed Codex empty base instructions
            - Fixed Claude skill discovery roots
            - Fixed provider ID fallback from display name in model catalog
            - Sanitized persisted transcript tool payloads
            - Improved gitignore unignore handling
            - Blocked MCP agent runs without a workspace open
            """
        ),
        Version(
            id: "2.1.6",
            buildNumber: 308,
            date: ISO8601DateFormatter().date(from: "2026-04-10T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.6] - 2026-04-10

            ### New Features
            - OpenCode Agent Provider — full support for OpenCode as an Agent Mode provider, including ACP integration, dynamic model polling, settings, and discovery

            ### Improvements
            - Agent providers gated by connected CLIs — Agent Mode only shows providers whose CLIs are actually available
            - Codex CLI path preflight — validates the Codex executable before launching, with clearer error messages when the CLI isn't found
            - Improved Codex connection flow — clearer setup and authentication UI for Codex
            - Improved CLI process launching — better detection of your PATH variables ensures CLI providers launch more reliably

            ### Fixes
            - Fixed agent transcript scrolling — restored transcripts now scroll correctly
            - Fixed prompt export — exports now correctly use the workspace root
            - Fixed Codex error reporting — errors are now shown instead of failing silently

            ### Removed
            - Sidebar terminal — removed the integrated terminal from the sidebar
            """
        ),
        Version(
            id: "2.1.5",
            buildNumber: 307,
            date: ISO8601DateFormatter().date(from: "2026-04-08T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.5] - 2026-04-08

            ### New Features
            - context_builder and oracle can now export their responses directly
            - Orchestrate workflow available as an MCP prompt and installable managed skill
            - GPT-5.4 Mini API model variants with low, high, and xhigh reasoning tiers

            ### Improvements
            - Agent mode elapsed timer stays accurate when steering active sessions
            - Improved scroll behavior in agent transcripts — better detection of manual scroll intent
            - Smarter workspace binding — bind_context falls back to repo_paths superset matching when no exact match exists
            - Orchestrate workflow uses phased verify-then-steer loop for more reliable agent delegation

            ### Fixes
            - Fixed Codex not being able to perform edits in Delegated Edit mode
            - Fixed several issues related to ACP
            - Fixed stale agent sessions after app restart — orphaned active states are now properly cancelled
            """
        ),
        Version(
            id: "2.1.4",
            buildNumber: 306,
            date: ISO8601DateFormatter().date(from: "2026-04-08T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.4] - 2026-04-08

            ### New Features
            - Gemini CLI now uses ACP — text streaming, permission support, bash tool access, automatic model detection, and significantly better performance
            - Orchestrate workflow — new agent workflow for planning tasks and delegating to sub-agents
            - Interview mode — agents can ask clarifying questions before starting a workflow to ensure clarity on the task
            - Reasoning levels for OpenAI custom models — choose reasoning effort when using custom OpenAI Responses API models
            - Claude CLI system prompt options — control how the RepoPrompt system prompt is delivered, including passing it as a user message
            - Provider filtering in recommendations — temporarily filter out providers hitting rate limits so the recommendation system steers you elsewhere
            - Await multiple agents — `agent_manage` tool can now wait on multiple running agent sessions simultaneously

            ### Improvements
            - Elapsed runtime display on active agent runs
            - Run-scoped cancel button for active MCP tool cards
            - Per-provider model registry with persistence and dynamic picker
            - Improved sidebar session ordering and session state filtering
            - Agent views performance improvements

            ### Fixes
            - Fixed schema definition for a tool that caused intermittent issues with some agents
            - Fixed workspace restore session binding during tab switches
            - Fixed MCP agent sub-agent spawning permissions and approval handling
            - Added a fix button to unstick the agent scrollview when it gets stuck
            """
        ),
        Version(
            id: "2.1.3",
            buildNumber: 305,
            date: ISO8601DateFormatter().date(from: "2026-04-04T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.3] - 2026-04-04

            ### Improvements
            - Smarter workspace binding — `bind_context` now resolves workspaces by matching repo paths against open folders
            - Auto-switches workspace in the target window when the matched workspace isn't already active
            - Clearer `bind_context` responses showing match method, candidate counts, and actionable error messages

            ### Fixes
            - Fixed branch comparison diffs showing wrong files — review mode and MCP diff tools now use merge-base semantics, preventing base branch changes from being misattributed as your work
            - Fixed bash tool cards auto-expanding when the agent stream returned to idle
            - Filtered noisy diagnostic output from Context Builder agent logs
            """
        ),
        Version(
            id: "2.1.2",
            buildNumber: 304,
            date: ISO8601DateFormatter().date(from: "2026-04-03T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.2] - 2026-04-03

            ### Improvements
            - Restored backwards compatibility for `list_tabs` and `select_tab` actions, easing migration from 2.0.x
            - Unified MCP client ID matching for more reliable tool connections across different client variants
            - RepoPrompt MCP tool permissions are now auto-approved, reducing manual approval prompts during agent runs
            - Clearer error messages when MCP tools can't find a valid context

            ### Fixes
            - Fixed permissions not being properly handled for sub-agents in some cases
            - Fixed steering sub-agents not working correctly in some cases
            - Fixed only being able to start one sub-agent at a time via MCP
            - Fixed stale terminal snapshots from previous agent runs interfering with new runs
            """
        ),
        Version(
            id: "2.1.1",
            buildNumber: 303,
            date: ISO8601DateFormatter().date(from: "2026-04-02T00:00:00Z") ?? Date(),
            changes: """
            ## [2.1.1] - 2026-04-02

            ### Fixes
            - Fixed Claude Code support over MCP
            """
        ),
        _210,
        Version(
            id: "2.0.31",
            buildNumber: 301,
            date: ISO8601DateFormatter().date(from: "2026-03-30T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.31] - 2026-03-30

            ### Improvements
            - Restored GLM 5.0 as an API provider model for Oracle and Chat alongside 5.1
            - Prompt export now strips meta-framing and defaults ambiguous requests to Plan mode

            ### Fixes
            - Fixed legacy chat markdown rendering at incorrect widths
            """
        ),
        Version(
            id: "2.0.30",
            buildNumber: 300,
            date: ISO8601DateFormatter().date(from: "2026-03-30T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.30] - 2026-03-30

            ### Improvements
            - Smoother, more responsive chat scrolling with less jitter during streaming
            - Session handoff now preserves richer context when forking conversations
            - Collapsed history summaries render faster with precomputed details

            ### Fixes
            - Fixed chat scroll views getting stuck or not following new content
            - Fixed inconsistent transcript rendering when switching sessions
            """
        ),
        Version(
            id: "2.0.29",
            buildNumber: 299,
            date: ISO8601DateFormatter().date(from: "2026-03-27T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.29] - 2026-03-27

            ### New Features
            - Codex agent mode now supports user input requests for clarification and approval

            ### Improvements
            - Improved transcript auto-scroll reliability with better layout settling and viewport detection

            ### Fixes
            - Fixed apply_patch tool cards reverting from completed to running state when late output arrives
            - Fixed bash tool cards not auto-expanding inside grouped transcript blocks
            - Fixed Codex reconnection interrupting active threads
            """
        ),
        Version(
            id: "2.0.28",
            buildNumber: 298,
            date: ISO8601DateFormatter().date(from: "2026-03-27T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.28] - 2026-03-27

            ### New Features
            - Added GPT-5.4 Fast service tier support for Codex CLI provider
            - Added GLM 5.1 model support for Z.AI
            - Tool search is now a separate preference in Claude Code agent mode, independent from MCP strict mode

            ### Improvements
            - Better tool result preservation during session handoff and migration
            - Improved transcript scrolling performance

            ### Fixes
            - Fixed Codex rejecting MCP tool calls when running context builder by adding proper operation annotations
            - Fixed crash when viewing archived sessions with duplicate sidebar tabs
            - Fixed Claude context usage displaying inflated values
            - Fixed crash in text editor when handling mention inputs
            - Fixed potential race condition in token calculations
            - Improved file system event handling stability and reduced memory allocations
            """
        ),
        Version(
            id: "2.0.27",
            buildNumber: 297,
            date: ISO8601DateFormatter().date(from: "2026-03-27T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.27] - 2026-03-27

            ### Fixes
            - Fixed a regression from 2.0.26 that could strip detail from transcript turns during compaction
            - Disabled Codex app server elicitation support to prevent connection issues
            """
        ),
        Version(
            id: "2.0.26",
            buildNumber: 296,
            date: ISO8601DateFormatter().date(from: "2026-03-26T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.26] - 2026-03-26

            ### New Features
            - Effort level picker — Choose between Low, Medium, High, and Max effort levels for Claude directly from the input bar
            - MCP strict mode toggle — Control whether Claude Code runs in strict MCP mode; disabling allows additional MCP servers

            ### Improvements
            - Smarter session sidebar — Better prioritization of active and archived sessions
            - Reduced memory usage — Older transcript content is now compacted more aggressively to keep sessions lightweight
            - Smoother scrolling — Fixed several scroll state bugs and improved scroll reliability

            ### Fixes
            - Fixed workflow and attachments lost on first message — Selected workflow and pending attachments now carry over correctly when starting a new session
            - Fixed MCP server registration — Corrected an issue where --env flags weren't parsed correctly when adding Claude MCP servers
            """
        ),
        Version(
            id: "2.0.25",
            buildNumber: 295,
            date: ISO8601DateFormatter().date(from: "2026-03-23T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.25] - 2026-03-23

            ### Improvements
            - Improved chat auto-scroll reliability — auto-follow now recovers correctly after content settles
            - Streaming assistant responses render more smoothly with less layout thrashing
            - Improved performance and reliability of file tree updates, especially in large repos

            ### Fixes
            - Fixed auto-scroll getting stuck after streaming activity settles
            - Fixed unwanted scroll-to-bottom while actively scrolling
            """
        ),
        Version(
            id: "2.0.24",
            buildNumber: 294,
            date: ISO8601DateFormatter().date(from: "2026-03-20T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.24] - 2026-03-20

            ### Improvements
            - Editor tabs preserved on close — tabs are now stashed by default when closing, so your workspace is restored next time
            - Agent Oracle pill — Updated to use a brain icon for better clarity
            - Improved Claude Code integration — Better MCP environment defaults for more reliable connections
            - Agent mode performance — Improved scroll stability and reduced unnecessary re-renders during long sessions
            - Refined tool cards — Improved summaries and status indicators for agent tool results

            ### Fixes
            - Fixed transcript scroll getting stuck during long agent conversations
            - Fixed window session state not saving correctly on app quit
            - Fixed skill/command names failing with strict validators
            """
        ),
        Version(
            id: "2.0.23",
            buildNumber: 293,
            date: ISO8601DateFormatter().date(from: "2026-03-19T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.23] - 2026-03-19

            ### New Features
            - GLM 5 Turbo support — New model option available for Claude Code integrations, with updated defaults (GLM 5 Turbo for Sonnet tier, GLM 4.7 for Haiku tier)
            - Codex automatic auth recovery — RepoPrompt now detects ChatGPT authentication failures and surfaces a login prompt to recover the session without manually reconnecting

            ### Improvements
            - Richer agent tool cards — Tool results show more status detail and better visual indicators during and after execution
            - Bash result cards auto-expand — Recent and in-progress bash commands automatically expand in the tool panel for easier monitoring
            - Smarter session creation — New tabs no longer create blank agent sessions when opened outside of agent mode
            """
        ),
        Version(
            id: "2.0.22",
            buildNumber: 292,
            date: ISO8601DateFormatter().date(from: "2026-03-18T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.22] - 2026-03-18

            ### Improvements
            - Further improved auto-follow scroll behavior in agent chat when reaching the end of a run
            - Improved scroll behavior in unified diff views

            ### Fixes
            - Fixed missing session metadata causing incorrect sidebar titles and sort order for older sessions
            """
        ),
        Version(
            id: "2.0.21",
            buildNumber: 291,
            date: ISO8601DateFormatter().date(from: "2026-03-17T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.21] - 2026-03-17

            ### New Features
            - Pin compose tabs to keep important sessions at the top of the sidebar
            - Confirmation prompt before closing windows with active MCP connections (Cmd+W)
            - Confirmation prompt before deleting a workspace to prevent accidental deletions

            ### Improvements
            - Improved unified diff rendering with accurate hunk positioning and line change stats
            - Better session continuity when interrupting and resuming Claude runs
            - Optimized agent mode chat view and improved scrolling behavior

            ### Fixes
            - Fixed skills being auto-invoked by Codex when they should require explicit invocation
            - Fixed active tab state not restoring correctly after switching sessions
            - Fixed auto-selected files losing their full selection when reading slices
            - Improved reliability and performance of git diff review workflows
            """
        ),
        Version(
            id: "2.0.20",
            buildNumber: 290,
            date: ISO8601DateFormatter().date(from: "2026-03-12T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.20] - 2026-03-12

            ### Fixes
            - Fixed architect prompt being too language-specific
            """
        ),
        Version(
            id: "2.0.19",
            buildNumber: 289,
            date: ISO8601DateFormatter().date(from: "2026-03-12T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.19] - 2026-03-12

            ### Improvements
            - Much improved scroll stability during agent runs

            ### Fixes
            - Fixed token count inflation in Manual preset when codemap was disabled
            - Fixed agent file tag context selection

            ### Agent Workflows
            - Refreshed agent workflow tooltips and descriptions for clarity

            ### MCP
            - New MCP commands for creating and closing compose tabs
            - MCP agents can now access chats scoped to the current compose tab
            """
        ),
        Version(
            id: "2.0.18",
            buildNumber: 288,
            date: ISO8601DateFormatter().date(from: "2026-03-10T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.18] - 2026-03-10

            ### Fixes
            - Fixed several performance and stability issues introduced in the previous update
            - Fixed agent transcript rendering accuracy and tool execution state consistency
            - Fixed copy-to-clipboard button for generated plans in the Context Builder agent
            """
        ),
        Version(
            id: "2.0.17",
            buildNumber: 287,
            date: ISO8601DateFormatter().date(from: "2026-03-10T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.17] - 2026-03-10

            ### New Features
            - Agent transcript now uses a structured turn-based model with smart compaction, keeping your most important context while managing long sessions efficiently
            - ChatGPT export now supports planning and code review workflows, designed for use with GPT-4.5 Pro

            ### Improvements
            - Transcript export now includes grouped history summaries with condensed tool previews
            - Tool previews in export now exclude failed or cancelled executions for cleaner output
            - Improved architect system prompt
            - Workflow selection UI improvements

            ### Fixes
            - Fixed git tool not using the system PATH, which could prevent tools like git LFS from being found
            - Fixed a breaking change with the Codex app server
            """
        ),
        Version(
            id: "2.0.16",
            buildNumber: 286,
            date: ISO8601DateFormatter().date(from: "2026-03-05T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.16] - 2026-03-05

            ### Fixes
            - Fixed session scroll in Codex agent mode
            - Fixed tool boundary isolation for Codex
            """
        ),
        Version(
            id: "2.0.15",
            buildNumber: 285,
            date: ISO8601DateFormatter().date(from: "2026-03-05T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.15] - 2026-03-05

            ### New Features
            - Added GPT-5.4 model support
            - Added Codex fast mode toggle and compact command

            ### Improvements
            - Improved search with smarter pattern matching and warnings when a search is auto-corrected
            - Codex reasoning messages are no longer shown in the feed
            - Agent instruction files are excluded from auto-selection
            - Performance improvements across file browsing, selection, and git diff operations

            ### Fixes
            - Fixed context builder token budget drift when called via MCP
            - Fixed crash when opening the workflows popover
            - Fixed Codex approval failures due to wire format mismatch
            - Fixed bash liveness detection causing hangs
            - Fixed agent mode model picker appearing too narrow
            """
        ),
        Version(
            id: "2.0.14",
            buildNumber: 284,
            date: ISO8601DateFormatter().date(from: "2026-03-04T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.14] - 2026-03-04

            ### Improvements
            - **Agent Mode (Codex)**: Revamped system prompt encourages natural preamble output; reasoning messages now update the status bar instead of flooding the chat; improved tool card rendering
            - **Architect/Plan prompt** modernized for agentic workflows with better guidance for multi-step planning
            - **Plan & Build / rp-build** workflow is now more efficient
            - **MCP tool improvements**: Fixed incorrect search failures; improved path semantics across all tools in multi-root workspaces for more consistent behavior
            - Oracle Export is now clearly labeled as **ChatGPT Prompt Export**, making its purpose more obvious for ChatGPT Pro users
            - ChatGPT Prompt Export tool card now includes a **Copy Prompt button** for easily passing prompts from Agent Mode into external tools
            - Cleaner UX around model selection in Agent Mode
            - Codex provider stability improvements

            ### Fixes
            - Removed deprecated Gemini 3.0 Pro (being shut down)
            """
        ),
        Version(
            id: "2.0.13",
            buildNumber: 283,
            date: ISO8601DateFormatter().date(from: "2026-03-02T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.13] - 2026-03-02

            ### New Features
            - Added Claude GLM as a Claude Code option using your confirmed Z.ai API key with native Claude environment support

            ### Improvements
            - Codex agent timeouts are now logged as warnings in the agent log instead of failing the run

            ### Fixes
            - Fixed delegate edit so file changes are reported more reliably
            - OpenRouter settings now update more reliably when configuration changes

            ### Note
            - If recent Codex CLI changes are causing connectivity issues, we currently recommend rolling back to Codex CLI 104
            """
        ),
        Version(
            id: "2.0.12",
            buildNumber: 282,
            date: ISO8601DateFormatter().date(from: "2026-03-01T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.12] - 2026-03-01

            ### Improvements
            - Codex agent sessions now detect stalls and automatically recover
            - Codex resume timeouts now fall back to a fresh session instead of getting stuck
            - Codex model list now syncs more reliably without unnecessary reloads

            ### Fixes
            - Fixed agent sessions showing errors when switching tabs or restarting; sessions now recover automatically
            - Fixed background processes not cleaning up properly on exit
            - Fixed occasional hangs when closing windows or quitting the app
            - Fixed occasional UI glitches in the toolbar and MCP server panel
            """
        ),
        Version(
            id: "2.0.11",
            buildNumber: 281,
            date: ISO8601DateFormatter().date(from: "2026-02-27T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.11] - 2026-02-27

            ### New Features
            - **Agent session handoff** — Transfer an agent chat transcript and context to a new tab or a different agent, preserving full conversation continuity
            - **Fork sessions from the transcript** — Create a new agent session branching from any message bubble in a transcript
            - **Agent-scoped slash command discovery** — Slash commands and skills are now discovered based on the active agent (Claude Code uses `.claude/commands/`, Codex/Gemini use `.agents/slash/`)
            - **Remember last-used agent** — New agent tabs now open with your previously selected agent (Claude/Codex/Gemini) instead of always defaulting to Claude Code

            ### Improvements
            - Significantly reduced token usage in Codex agent sessions
            - Greatly improved Codex session stability and recovery, including better cancellation handling and recovery from unresponsive states

            ### Fixes
            - Fixed Oracle UI and workflow selections leaking between multiple chat tabs
            - Fixed autocomplete suggestion overlay rendering at the wrong size when the first result set is empty
            - Fixed a race condition where Claude could miss tool results when steering interrupts were sent quickly
            - Transient stream connection errors are now handled gracefully instead of failing the request
            """
        ),
        Version(
            id: "2.0.10",
            buildNumber: 280,
            date: ISO8601DateFormatter().date(from: "2026-02-25T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.10] - 2026-02-25

            ### New Features
            - **File tagging in agent chat** — Type `@filename` in agent messages to attach file contents directly as context. Includes a smart suggestion overlay with fuzzy matching and disambiguation for duplicate filenames
            - **Support for skills via `/` commands** — Skill files are now detected from all loaded workspace directories and the global skills folder, and can be invoked with `/skillname` in agent input with autocomplete suggestions
            - **GLM5 support in ZAI provider** — GLM5 is now available for chat and oracle

            ### Improvements
            - Steering messages to Claude now wait for active tool calls to finish before sending, preventing crashes and ensuring correct message ordering
            - Cancelled or failed steering drafts are restored to the input bar instead of being lost
            - Improved Codex stability and addressed hanging output

            ### Fixes
            - Fixed Claude tool call requests including wrong tools, causing prolonged and failing discovery and delegate edit runs
            - Fixed Context Builder agent not receiving the correct timeout setting
            """
        ),
        Version(
            id: "2.0.9",
            buildNumber: 279,
            date: ISO8601DateFormatter().date(from: "2026-02-23T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.9] - 2026-02-23

            ### New Features
            - **Claude Agent Out of Beta** — Full support for native reasoning traces, steering, bash tool calls, and approval flows, powered by the headless CLI you already have installed
            - Added Gemini 3.1 Pro Preview model support

            ### Improvements
            - **Revamped Bash Tool Call Cards** — New cards for both Codex and Claude with auto-expansion for the latest completed command, better output rendering, and improved status tracking
            - Revamped Review prompt and tightened rp-review prompt
            - Reasoning effort preference is now saved across sessions
            - Tool configuration panels replaced with integrated menus for a cleaner, faster workflow

            ### Fixes
            - Fixed Codex agent failing to reconnect properly after disconnects
            - Fixed history panel auto-revealing during active agent runs or streaming
            """
        ),
        Version(
            id: "2.0.8",
            buildNumber: 278,
            date: ISO8601DateFormatter().date(from: "2026-02-18T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.8] - 2026-02-18

            ### Improvements
            - Improved Codex agent connection routing reliability in multi-window environments
            - Enhanced connection recovery and session continuity during reconnects
            """
        ),
        Version(
            id: "2.0.6",
            buildNumber: 276,
            date: ISO8601DateFormatter().date(from: "2026-02-18T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.6] - 2026-02-18

            ### Fixes
            - Reverted some Codex changes that caused instability
            """
        ),
        Version(
            id: "2.0.5",
            buildNumber: 275,
            date: ISO8601DateFormatter().date(from: "2026-02-18T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.5] - 2026-02-18

            ### New Features
            - **Custom Agent Workflows** — Create, clone, and configure custom agent workflows with a new workflow manager UI
            - **Oracle Chat Log Tool** — New oracle_chat_log tool gives agents read-only access to recent chat history for better context recovery
            - **Context Builder Plan Streaming** — Context builder plans now stream in real-time with cancellation support

            ### Improvements
            - **Codex Streaming** — When using Codex CLI for oracle/chat models, responses now stream in real time instead of completing all at once
            - **Image Paste** — Reworked agent mode image pasting to resolve many cases of failed pastes
            - **Session Resume** — Improved agent session resume stability
            - **Skills Rework** — Skills for MCP/CLI have been reworked to use the correct structure

            ### Fixes
            - Fixed a rare crash with Codex
            - Fixed app hangs when scrolling back up through old sessions
            - Fixed an issue with Codex where third-party MCP tools were getting filtered out
            """
        ),
        Version(
            id: "2.0.4",
            buildNumber: 274,
            date: ISO8601DateFormatter().date(from: "2026-02-14T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.4] - 2026-02-14

            ### Fixes
            - Fixed context builder calls failing to resolve the correct tab during agent mode chats
            """
        ),
        Version(
            id: "2.0.3",
            buildNumber: 273,
            date: ISO8601DateFormatter().date(from: "2026-02-14T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.3] - 2026-02-14

            ### Fixes
            - Fixed dropped messages in Codex agent mode chats
            - Fixed memory leaks in agent mode during extended sessions with heavy tool usage
            - Improved event stream stability to prevent concurrency issues during agent runs
            """
        ),
        Version(
            id: "2.0.2",
            buildNumber: 272,
            date: ISO8601DateFormatter().date(from: "2026-02-13T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.2] - 2026-02-13

            ### New Features
            - **Image pasting support** - Paste images directly into conversations
            - **Improved image support for Claude and Gemini**

            ### Improvements
            - **Significantly improved command execution reliability in Codex Agent Mode** - More accurate tracking of running processes, cleaner output display, and better session stability with retry logic
            - **Toggle to always expand tool cards in Agent Mode** - Available in the new agent settings menu
            - **Improved diff rendering** - More context lines and cleaner hunk separation
            - **Smoother UI performance** - Reduced unnecessary UI refreshes, optimized loading indicator, and improved autoscrolling behavior
            - **Improved model selection sorting** - Models sorted by version families with better default collapsing

            ### Fixes
            - Fixed auto model retrieval for Codex
            """
        ),
        Version(
            id: "2.0.1",
            buildNumber: 271,
            date: ISO8601DateFormatter().date(from: "2026-02-11T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0.1] - 2026-02-11

            \(initialAgentReleaseNotes)
            """
        ),
        Version(
            id: "2.0",
            buildNumber: 270,
            date: ISO8601DateFormatter().date(from: "2026-02-11T00:00:00Z") ?? Date(),
            changes: """
            ## [2.0] - 2026-02-11

            \(initialAgentReleaseNotes)
            """
        ),
        Version(
            id: "1.6.14",
            buildNumber: 269,
            date: ISO8601DateFormatter().date(from: "2026-02-06T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.14] - 2026-02-06

            ### New Features (CLI)
            - **Machine-readable tool schemas** - New `--tools-schema` flag and `tools --schema` command for structured JSON output of tool definitions, enabling integration with external systems
            - **JSON file/stdin support** - Pass JSON arguments via `@file` or `@-` (stdin) for easier handling of complex payloads

            ### Improvements
            - **Improved git tool diff detail levels** - New "patches" detail level for truncated diffs; "full" now provides complete untruncated output
            - **Better Context Builder agent guidance** - Context builder now explores more broadly and effectively when analyzing codebases
            - **Smarter CLI JSON parsing** - Auto-detects JSON files and auto-repairs common formatting issues from LLM outputs

            ### Fixes
            - **Fixed silent failures in apply_edits replace-all** - Now shows a clear error when no matches are found instead of silently succeeding
            """
        ),
        Version(
            id: "1.6.13",
            buildNumber: 268,
            date: ISO8601DateFormatter().date(from: "2026-02-05T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.13] - 2026-02-05

            ### Improvements
            - **Updated to GPT-5.3 Codex and Claude Opus 4.6** - Upgraded to the latest models for improved coding performance and context building

            ### Fixes
            - **Fixed MCP server approval flow** - Resolved issues with stale auto-denials and duplicate approval requests
            - **Improved MCP connection management** - Better handling of connection slots when at capacity
            - **Fixed folder management for system workspaces** - Prevented folders from being incorrectly added to or loaded in system workspaces
            - **Fixed proxy mode startup** - Resolved false exits caused by MCP host delays
            """
        ),
        Version(
            id: "1.6.12",
            buildNumber: 266,
            date: ISO8601DateFormatter().date(from: "2026-02-04T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.12] - 2026-02-04

            ### New Features
            - **Select as Codemap** - New context menu option to mark files or folders as codemap-only directly from the file tree
            - **Tab management** - Added "Close All Tabs" and "Clear All Stashed Tabs" actions for better tab control
            - **Skills installer** - Renamed "Commands" to "Skills" with support for both project-local and global (`~/.agents/skills/`) installation for cross-agent compatibility

            ### Improvements
            - **Workspace switching confirmation** - Prompts before switching workspaces if active chat sessions or context builders could be disrupted
            - **Faster workspace exit** - Improved performance when closing workspaces with many folders
            - **Better context menu organization** - Reordered and grouped context menu items with separators for clarity
            - **MCP connection reliability** - Added health checks, auto-restart, and retry logic for more robust MCP connections
            - **Large table rendering** - Tables with many rows now render more efficiently with a simpler fallback
            - **Improved rp workflows** - Updated prompts for better code generation guidance
            - **Window tools always available** - List and select window tools now always exposed, with list windows showing all opened roots for easier binding

            ### Fixes
            - **Sidebar resize fix** - Fixed UI indicator that was preventing sidebar from being resized
            - **Thread safety improvements** - Fixed various async/concurrency issues throughout the app
            """
        ),
        Version(
            id: "1.6.11",
            buildNumber: 265,
            date: ISO8601DateFormatter().date(from: "2026-02-02T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.11] - 2026-02-02

            ### Improvements
            - **MCP server self-healing** - Automatically recovers MCP server connections when they drop unexpectedly
            - **Smarter file search** - Auto-detects regex patterns vs literal text, making searches more intuitive
            - **Whole-word matching** - New option for precise searches that match complete words only
            - **Improved edit reliability** - Automatically handles escaped characters (like \\n) in edit operations without manual intervention
            - **Better search guidance** - Suggests exploring file tree when search returns empty due to path filters

            ### Fixes
            - **Fixed potential edit failures** - Edit operations now work correctly when search text contains escape sequences
            """
        ),
        Version(
            id: "1.6.10",
            buildNumber: 264,
            date: ISO8601DateFormatter().date(from: "2026-02-01T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.10] - 2026-02-01

            ### Improvements
            - **Better TypeScript/TSX code maps** - Improved parsing and signature extraction for TypeScript and TSX files, with better handling of multi-line function signatures, type annotations, and React components
            - **Improved MCP connection stability** - Fixed issues where long-lived idle connections could cause session blocking or connection capacity exhaustion, now with keepalive pings and automatic cleanup of stale connections
            - **Auto-approved MCP clients** - Built-in clients like Claude Code are now automatically approved without manual addition to the allow-list

            ### Fixes
            - **Fixed UI freezing during startup**
            - **Fixed MCP reconnection issues** - Improved handling of reconnects and transient denials to prevent unnecessary session blocking
            - **Fixed type detection regression for auto codemaps**
            """
        ),
        Version(
            id: "1.6.9",
            buildNumber: 263,
            date: ISO8601DateFormatter().date(from: "2026-01-31T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.9] - 2026-01-31

            ### New Features
            - **Ruby language support** - Code structure analysis now supports Ruby files with Tree-sitter integration
            - **OpenAI service tier variants** - Choose service tier (auto, default, flex) per-model in the model picker, with a new global default tier setting

            ### Improvements
            - **Code structure enhancements**
              - Line numbers now included for function/method definitions, helping AI models locate and read code more efficiently
              - Improved parsing accuracy for Swift, TypeScript, JavaScript, C/C++, Dart, and other languages
              - Better handling of complex signatures, nested types, and class/interface boundaries
              - Performance improvements with regex caching and optimized line handling
            - **Model picker refinements** - Cleaner UI with legacy models hidden, unified planning model handling, and improved model selection consistency
            - **Path resolution improvements** - Root folder names now work as aliases in search filters and file resolution
            - **API fixes** - Temperature parameter no longer sent to reasoning models (which don't support it)
            """
        ),
        Version(
            id: "1.6.8",
            buildNumber: 262,
            date: ISO8601DateFormatter().date(from: "2026-01-28T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.8] - 2026-01-28

            ### Fixes
            - Fixed inconsistent handling of file creation and moving in multi-root workspaces
            """
        ),
        Version(
            id: "1.6.7",
            buildNumber: 261,
            date: ISO8601DateFormatter().date(from: "2026-01-27T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.7] - 2026-01-27

            ### Fixes
            - Fixed MCP compatibility with Codex by adding resource handling support
            """
        ),
        Version(
            id: "1.6.6",
            buildNumber: 260,
            date: ISO8601DateFormatter().date(from: "2026-01-27T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.6] - 2026-01-27

            ### Fixes
            - Fixed token reporting for context builder
            - Fixed potential hangs in Context Builder agent when errors occurred during streaming
            - Improved agent lifecycle management to prevent stale routing state
            """
        ),
        Version(
            id: "1.6.5",
            buildNumber: 259,
            date: ISO8601DateFormatter().date(from: "2026-01-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.5] - 2026-01-26

            ### Improvements
            - Folder sorting operations are now much faster
            - File system operations are more efficient
            - Symlink traversal can now be enabled for folders (note: folders outside the repo may not have their updates tracked correctly)
            - Optimized apply_edits diff logic

            ### Fixes
            - Stability fixes for MCP connectivity
            - Miscellaneous performance and stability improvements
            """
        ),
        Version(
            id: "1.6.4",
            buildNumber: 258,
            date: ISO8601DateFormatter().date(from: "2026-01-23T00:00:00Z") ?? Date(),
            changes: """
            ## [1.6.4] - 2026-01-23

            ### New Features
            - **Git Worktree Support** - Compare diffs across worktrees and linked checkouts, with worktree info displayed in git operations (branch names, main checkout references). Use "main" or "trunk" aliases in compare specs for intuitive diff comparisons.

            ### Improvements
            - Better file creation handling in multi-root workspaces - paths with folder aliases now resolve correctly
            - Git diff caching is more accurate, detecting file changes better and avoiding stale results
            - Codex CLI is now prioritized as the recommended chat backend for better cost efficiency
            - MCP tool connections are now more reliable - tools only become available once fully initialized
            - Improved tool documentation for better clarity and usability

            ### Fixes
            - Fixed Codex CLI not being able to use the git tool in some cases
            - Fixed apply_edits line count reporting - changed line counts now accurately reported
            - Fixed lingering tools in Context Builder (Claude Code) - tools properly cleaned up after Context Builder runs
            - Fixed race condition where MCP clients could receive incomplete tool lists on fast connections
            """
        )
    ]
}
