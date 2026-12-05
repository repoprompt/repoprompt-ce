import Foundation

extension Changelog {
    static let earlyHistory: [Version] = [
        Version(
            id: "1.4.24",
            buildNumber: 159,
            date: ISO8601DateFormatter().date(from: "2025-09-28T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.24] - 2025-09-28

            ### Hotfix
            - Revert file system change that may lead to files not being found

            ### Improvements
            - Reject edit tool calls that stem from codex incorrectly including its chain of thought in the replacement field
            - Improve error messaging for claude code provider
            """
        ),
        Version(
            id: "1.4.23",
            buildNumber: 158,
            date: ISO8601DateFormatter().date(from: "2025-09-27T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.23] - 2025-09-27

            ### Hotfix
            - Fixed high cpu usage during idle. This was a bug in the file tree view doing too many calcs every frame

            ### Improvements
            - Improved Claude code sdk detection and added optional log dump on failed connections
            - MCP Connection approval dialogue is now marked as always allow by default to avoid repeated connection popups
            """
        ),
        Version(
            id: "1.4.22",
            buildNumber: 157,
            date: ISO8601DateFormatter().date(from: "2025-09-25T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.22] - 2025-09-25

            ### Improvements
            - Can now reset built in prompts with simple ui button
            - Saving a file preset when none are selected now creates a new preset

            ### Fixes
            - Further imporved performance of the mcp server settings view
            - Improved path detection for claude code
            - Fixed chat preset ui mismatch
            - Fixed broken folder collapse all button
            """
        ),
        Version(
            id: "1.4.21",
            buildNumber: 156,
            date: ISO8601DateFormatter().date(from: "2025-09-24T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.21] - 2025-09-24

            ### Improvements
            - Auto configure codex toml file so that repo prompt server tool calls have a longer timeout than the default 60s
            - Improved MCP prompts to be more efficient on tool usage
            - Optimized initial folder loading and reduced memory usage
            - MCP file creation now requires absolute path in multi root scenarios to avoid incorrect folder creation

            ### Fixes
            - Fixed hang when scrolling mcp server settings menu
            - Fixed hang when recursively expanding very large directories
            - Fixed issue where manual config with file tree and codemaps was getting reset on every boot
            - Fixed issue where chat would sometimes cancel the stream prematurely
            - Optimized file edit finalization in chat to prevent hangs
            """
        ),
        Version(
            id: "1.4.20",
            buildNumber: 155,
            date: ISO8601DateFormatter().date(from: "2025-09-22T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.20] - 2025-09-22

            ### Improvements
            - MCP presets now include a guide for the model to select the correct window before making any tool calls when multi window mode is active
            - Claude Code detection now should auto detect setup aliases without manually checking known locations. Should be resilient to any config as long as your terminal properly has claude code setup

            ### Fixes
            - Resolved crash that may occur during chat preset selection
            - Resolved issue where chat sometimes never finalizes
            - Misc stability fixes
            """
        ),
        Version(
            id: "1.4.19",
            buildNumber: 154,
            date: ISO8601DateFormatter().date(from: "2025-09-19T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.19] - 2025-09-19

            ### Improvements
            - Added z.AI provider
            - Made claude code detection more robust, and resilient to the new global install migration

            ### Fixes
            - Fixed 2 potential crash sources
            - Prevent OS from throttling network connections in app while server is active

            ### News
            - Weekend sale of the app: 26% lifetime or yearly (Sept 19-22) to celebrate macOS26! If you're an existing customer and would like to upgrade, please reach out to contact@repoprompt.com to get a special pro-rata discount
            """
        ),
        Version(
            id: "1.4.18",
            buildNumber: 153,
            date: ISO8601DateFormatter().date(from: "2025-09-18T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.18] - 2025-09-18

            ### Fixes
            - Resolved numerous UI glitches that resulted from the switch to macOS Tahoe's SwiftUI layout behavior changes
            - Improved memory usage when processing thousands of paths for selection / lookup operations
            """
        ),
        Version(
            id: "1.4.17",
            buildNumber: 152,
            date: ISO8601DateFormatter().date(from: "2025-09-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.17] - 2025-09-26

            ### macOS 26 - Tahoe update!

            - Revamped visual design to use more native components

            ### Improvements
            - File loading optimization to better handle large binary files
            - Misc ui fixes
            - Temporarily disabled markdown support in chat while native rewrite is underway
            - Minor perf improvements
            """
        ),
        Version(
            id: "1.4.16",
            buildNumber: 151,
            date: ISO8601DateFormatter().date(from: "2025-09-16T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.16] - 2025-09-16

            ### Improvements
            - File tree now defaults down to 6k tokens instead of 10k in auto mode and has better degredation that preserves selected files in folder only rendering
            - Apply_edits MCP tool now handles malformed calls and should be more robust with the newest versions of Claude Code and Claude Desktop

            ### Fixes
            - Fixed crash in file higherchy rendering
            - Fixed crash due to preset mismatching
            - Fixed issue causing slow bootup in certain cases
            - Fixed typo in discovery prompt
            """
        ),
        Version(
            id: "1.4.15",
            buildNumber: 150,
            date: ISO8601DateFormatter().date(from: "2025-09-13T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.15] - 2025-09-13

            ### Improvements
            - Reworked parallel context builder behavior to evenely partition the codebase into a set number of parallel tasks (4 by default)
            - Simplified controls at the bottom of the builder

            ### Fixes
            - Fixed issue with files all suggested files getting clear when one is removed
            """
        ),
        Version(
            id: "1.4.14",
            buildNumber: 149,
            date: ISO8601DateFormatter().date(from: "2025-09-12T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.14] - 2025-09-12

            ### Improvements
            - Optimizations to workspace saving and chat session changing

            ### Fixes
            - Addressed issues with files having underscores or hyphens not getting found
            """
        ),
        Version(
            id: "1.4.13",
            buildNumber: 148,
            date: ISO8601DateFormatter().date(from: "2025-09-11T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.13] - 2025-09-11

            ### Improvements
            - Tightened MCP Discover prompt to help ensure claude sets the hand off prompt and refrains from handling the implementation without approval

            ### Hotfix
            - Fix for regression that caused certain files not to load with many highly similar paths
            """
        ),
        Version(
            id: "1.4.12",
            buildNumber: 147,
            date: ISO8601DateFormatter().date(from: "2025-09-09T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.12] - 2025-09-09

            ### Improvements
            - Optimized logic around file path processing during heavy use of ASCII chars in deeply nested directories

            ### Fixes
            - Fixes to IME keyboard support in chat view
            - Misc performance & stability improvements
            """
        ),
        Version(
            id: "1.4.11",
            buildNumber: 146,
            date: ISO8601DateFormatter().date(from: "2025-09-08T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.11] - 2025-09-08

            ### Performance Improvements
            - Faster code scanning - Added smart caching that remembers previously scanned files, making code navigation much quicker
            - Improved text processing - Optimized how the app handles and parses text content for better responsiveness
            - Memory optimization - Introduced batching to reduce memory usage during heavy operations

            ### Enhanced Reliability
            - Better file handling - Improved how the app finds and matches files across your projects
            - Smarter path resolution - Enhanced ability to locate files even when using shortcuts or symbolic links
            - Stricter file checks - Added validation to ensure files exist before attempting operations

            ### Improved Accuracy
            - Better XML parsing - Refined how the handles XML based file edits and splits changes with Delegated Edit Mode
            - Enhanced workspace management - Improved synchronization between project folders and workspaces
            - More precise file matching - Better detection of the correct files when multiple similar paths exist

            ### Quality Assurance
            - Comprehensive testing - Added extensive test coverage to ensure reliability
            - Stress testing - Implemented fuzzing tests to handle edge cases and unusual inputs
            - Test consolidation - Reorganized and improved the test suite for better maintainability

            ### User Experience
            - Cleaner text formatting - Improved whitespace handling for better readability
            - Consistent folder ordering - Workspace folders now maintain their order properly
            - Better model selection - Improved logic for choosing the right AI model for your tasks
            """
        ),
        Version(
            id: "1.4.10",
            buildNumber: 145,
            date: ISO8601DateFormatter().date(from: "2025-09-04T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.10] - 2025-09-04

            ### Improvements
            - Optimized text entry in instructions view
            - Optimized UI rendering in chat

            ### Fixes
            - Resolved 2 potential crash sources
            - Fixed issue with Requesty.ai API calls
            - Fixed issue with deeply nested files sometimes not loading correctly
            """
        ),
        Version(
            id: "1.4.9",
            buildNumber: 144,
            date: ISO8601DateFormatter().date(from: "2025-09-03T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.9] - 2025-09-03

            ### Improvements
            - Improved clarity of workspace management menu
            - Added ability to search/filter down workspaces in menu
            - Added easier workspace creation logic

            ### Fixes
            - Fixed regression in text input latency on Intel Macs
            - Fixed some sharp edges introduced around MCP chat send operations with model overrides
            - Added missing Codex CLI install button in settings
            - Fixed Together.AI log prob decoding error
            """
        ),
        Version(
            id: "1.4.8",
            buildNumber: 143,
            date: ISO8601DateFormatter().date(from: "2025-09-15T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.8] - 2025-09

            ### Improvements
            - Better display of modes and models used by MCP chat tool
            - Added 1-click install for Codex CLI
            - Added button to copy file tree

            ### Fixes
            - Fixed some info not getting included with certain MCP tools
            - Fixed file tree preview not updating when switching modes
            """
        ),
        Version(
            id: "1.4.7",
            buildNumber: 142,
            date: ISO8601DateFormatter().date(from: "2025-09-01T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.7] - 2025-09-01

            ### Fixes
            - Fixed git inclusion in manual mode
            - Fixed path processing via the chat_send tool
            - Fixed regression causing the clear button not to work in instructions view
            """
        ),
        Version(
            id: "1.4.6",
            buildNumber: 141,
            date: ISO8601DateFormatter().date(from: "2025-08-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.6] - 2025-08-29

            ### Improvements
            - Reworked all MCP tool rendering to be much clearer about the outcome of the tool call
            - Streamlined tool definitions, removing redundant definitions
            - Removed request_plan tool, in favor of chat_send mode: plan
            - Optimized MCP prompts to be more effective at driving the desired outcomes
            - Optimized text input, adding better handling for IME keyboards
            """
        ),
        Version(
            id: "1.4.5",
            buildNumber: 140,
            date: ISO8601DateFormatter().date(from: "2025-08-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.5] - 2025-08-29

            ### Improvements
            - Better tool response meta data for model to contextually orient itself

            ### Fixes
            - Fix for crash regression with multiple identically named root folders
            """
        ),
        Version(
            id: "1.4.4",
            buildNumber: 139,
            date: ISO8601DateFormatter().date(from: "2025-08-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.4] - 2025-08-29

            ### Fixes
            - Inconsistent formatting for read file tool
            """
        ),
        Version(
            id: "1.4.3",
            buildNumber: 138,
            date: ISO8601DateFormatter().date(from: "2025-08-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.3] - 2025-08-29

            ### Improvements
            - MCP tool calls now return plain text instead of json, avoiding issues with character escaping that lead to inaccurate changes by models
            - Better error messaging for some tools
            - Better handling of malformed paths that have too many prefix components
            - read_file tool can now read from the bottom of a file
            """
        ),
        Version(
            id: "1.4.2",
            buildNumber: 137,
            date: ISO8601DateFormatter().date(from: "2025-08-27T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.2] - 2025-08-27

            ### Hotfixes
            - Fix for git tool crash when more than 4k files are edited
            - Fixed crash caused by duplicate prompt entries
            - Fixed for mismatched preset - chat mode when reloading existing option
            """
        ),
        Version(
            id: "1.4.1",
            buildNumber: 136,
            date: ISO8601DateFormatter().date(from: "2025-08-27T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.1] - 2025-08-27

            ### Improvements
            - File tree auto mode is majorly improved, with better a better laid out tree and much more efficient token use for large repos
            - Misc UI improvements
            - File creation root disambiguation with multiple loaded folders is much improved

            ### Fixes
            - Fixes to selection tool failures
            - More descriptive error messages for MCP tools
            """
        ),
        Version(
            id: "1.4.0",
            buildNumber: 135,
            date: ISO8601DateFormatter().date(from: "2025-08-25T00:00:00Z") ?? Date(),
            changes: """
            ## [1.4.0] - 2025-08-25 - "Presets"

            ### Improvements
            - Massively streamlined core copy and chat UX with the introductions of presets
            - Presets allow you to quickly jump to optimized app configurations to get the most out of Repo Prompt's toolset
            - Chat view is streamlined as well, with simpler presentation and easier use

            ### Misc Changes
            - More stable file selection handling
            - More stable MCP connections
            - Fixes to license check failures
            """
        ),
        Version(
            id: "1.3.50",
            buildNumber: 134,
            date: ISO8601DateFormatter().date(from: "2025-08-19T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.50] - 2025-08-19

            ### Improvements
            - Improvements to path glob pattern matching to make them more ergonomic for MCP search tool

            ### Fixes
            - Optimized file selection logic further
            - Improvements and optimizations to prevent hangs with git tool
            - Codemap packaging over MCP now matches normal codemap packaging
            - Fixed preset saving
            """
        ),
        Version(
            id: "1.3.49",
            buildNumber: 133,
            date: ISO8601DateFormatter().date(from: "2025-08-18T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.49] - 2025-08-18

            ### Fixes
            - Fixed regression in file selection behavior causing hangs in large folders
            """
        ),
        Version(
            id: "1.3.48",
            buildNumber: 132,
            date: ISO8601DateFormatter().date(from: "2025-08-18T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.48] - 2025-08-18

            ### Improvements
            - MCP Server can now list and change workspaces in multi-window mode, allowing claude to auto open the right workspace. This is disabled if multi-window mode is disabled to help avoid unintended workspace operations.
            - Error messaging is better now to help inform Claude on why certain actions fail when workspaces aren't loaded correctly

            ### Fixes
            - Fixes to memory leaks with mcp server, further enhancing tool reliability
            - Fix regression to stale file system state when window unfocused
            """
        ),
        Version(
            id: "1.3.47",
            buildNumber: 131,
            date: ISO8601DateFormatter().date(from: "2025-08-17T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.47] - 2025-08-17

            ### Improvements
            - Changed MCP search tool to default to regex matching
            - Changed MCP chat tool to require new chat as a param

            ### Fixes
            - Misc minor performance optimizations
            """
        ),
        Version(
            id: "1.3.46",
            buildNumber: 130,
            date: ISO8601DateFormatter().date(from: "2025-08-17T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.46] - 2025-08-17

            ### Fixes
            - Fixes to potential memory leaks
            - Fixed 2 potential crash sources
            """
        ),
        Version(
            id: "1.3.45",
            buildNumber: 129,
            date: ISO8601DateFormatter().date(from: "2025-08-16T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.45] - 2025-08-16

            ### Fixes
            - Fixed issue where sometimes file edits fail because of file not loaded errors
            """
        ),
        Version(
            id: "1.3.44",
            buildNumber: 128,
            date: ISO8601DateFormatter().date(from: "2025-08-12T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.44] - 2025-08-12

            ### Improvements
            - MCP server is now much more resilient and can restore connections that otherwise failed
            - apply_edits tool now recovers from incorrect indentation escaping, and can now handle edits within single lines, making it more useful for non-code scenarios
            - get_code_structure tool can now recursively fetch codemaps for entire directories
            - manage_selection tool can now add/remove directories recursively
            - Optimized file selection in large repos
            - Ability to re-order root folders with the context menu
            - Optimized CPU usage when typing in text box
            """
        ),
        Version(
            id: "1.3.43",
            buildNumber: 127,
            date: ISO8601DateFormatter().date(from: "2025-08-12T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.43] - 2025-08-12

            ### Improvements
            - Optimized folder UI operations
            """
        ),
        Version(
            id: "1.3.42",
            buildNumber: 126,
            date: ISO8601DateFormatter().date(from: "2025-08-12T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.42] - 2025-08-12

            ### Improvements
            - Updated Claude Opus to 4.1 over API
            - Can now adjust font scale with cmd + -
            - Improved font scale coverage and efficiency
            - Improved toolbar layout
            - Improved MCP search pattern repair
            """
        ),
        Version(
            id: "1.3.41",
            buildNumber: 125,
            date: ISO8601DateFormatter().date(from: "2025-08-11T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.41] - 2025-08-11

            ### Improvements
            - Ability to select code snippets and copy them in the review screen
            - Improved MCP Search tool to better handle escaping regex sequences
            - Improved error messaging when using too many tokens with OpenAI models
            - Improved UX of hovering and selecting files

            ### Fixes
            - Fixed crash when opening certain directories
            - Fixed toolbar layouting issue that caused slowdown with very small windows
            - Fixed crash from stale file tree data
            - Fixes to cross window workspace persistence
            """
        ),
        Version(
            id: "1.3.39",
            buildNumber: 123,
            date: ISO8601DateFormatter().date(from: "2025-08-06T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.39] - 2025-08-06

            ### Improvements
            - **Git Diffs in Prompts:** Prompts now support including Git diffs from either all files or your exact file selection—perfect for focused reviews or sharing the context of your changes.
            - **Customizable Prompt Sections:** The prompt editor now lets you reorder, enable, or disable the new Git Diff section right alongside file trees and code maps. Existing prompt setups are seamlessly upgraded to add this flexibility.
            - **Reliable Diff Copying:** Copying Git diffs (selected or all files) is now instant and robust—even for complex or large changes.
            - **Transparent Token Breakdown:** Prompt builder now reports estimated token usage per section (including Git, tree, and maps) so you can fine-tune content and stay within model limits.
            - **Workspace Stability:** Saving workspaces and presets is now fully asynchronous, fixing rare issues with settings lost or conflicted between app windows.
            - **UI Polish:** Compact prompt and settings controls for a cleaner interface.

            ### Fixes
            - **Seamless Prompt Migration:** Prompt section order is upgraded automatically—new options like Git appear without disrupting your setup.
            - **Diff Operations:** Git diff copying works as expected for every selection, with accurate feedback in all scenarios.
            - Fixed an issue in the apply_edits tool to revert a string escaping change that caused some edits to fail.
            """
        ),
        Version(
            id: "1.3.38",
            buildNumber: 122,
            date: ISO8601DateFormatter().date(from: "2025-08-04T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.38] - 2025-08-04

            ### Improvements
            - MCP apply_edits tool now handles replace_all param like claude code does natively
            - Search tool now handles erroneous parameters more gracefully
            - Search tool now has much more sophisticated regex support
            - Improved the git tool to be more robust and support setting branches to use for comparisons
            - Optimized initial directory load and file delta handling
            - Optimized initial folder open

            ### Fixes
            - Fixed issues with file changes not respecting nested git ignore rules
            """
        ),
        Version(
            id: "1.3.37",
            buildNumber: 121,
            date: ISO8601DateFormatter().date(from: "2025-08-01T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.37] - 2025-08-01

            ### Fixes
            - Fix for rare issue where paths can't be loaded from stale snapshot of file hierarchy
            """
        ),
        Version(
            id: "1.3.36",
            buildNumber: 120,
            date: ISO8601DateFormatter().date(from: "2025-08-01T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.36] - 2025-08-01

            ### Fixes
            - Improved path lookup consistency to address issues with files not being found
            - Fixed slow typing in chat input box
            """
        ),
        Version(
            id: "1.3.35",
            buildNumber: 119,
            date: ISO8601DateFormatter().date(from: "2025-08-01T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.35] - 2025-08-01

            ### Fixes
            - Fixed wipe model presets
            """
        ),
        Version(
            id: "1.3.34",
            buildNumber: 118,
            date: ISO8601DateFormatter().date(from: "2025-08-01T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.34] - 2025-08-01

            ### Improvements
            - Can now specify whether or not you want delegated edit enabled with model presets
            - Can now disable model presets

            ### Fixes
            - Further stabilized app by removing animations on mcp server button as it was invoking crashes on certain configs
            - Fixed path resolution issues with file editing workflows in rare cases
            """
        ),
        Version(
            id: "1.3.33",
            buildNumber: 117,
            date: ISO8601DateFormatter().date(from: "2025-07-31T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.33] - 2025-07-31

            ### Improvements
            - Polished tooltips
            - Fix to updater not closing app to restart
            - More subtle notification color
            - Update available notification
            """
        ),
        Version(
            id: "1.3.32",
            buildNumber: 116,
            date: ISO8601DateFormatter().date(from: "2025-07-31T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.32] - 2025-07-31

            ### Fixes
            - Fix for misaligned tooltips
            - Workaround for Swift bug that causes app to crash during toolbar layout changes. Should make app significantly more stable
            """
        ),
        Version(
            id: "1.3.31",
            buildNumber: 115,
            date: ISO8601DateFormatter().date(from: "2025-07-31T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.31] - 2025-07-31

            ### Fix
            - Fix relayout from mcp server state change that potentially caused crash during tool calls
            """
        ),
        Version(
            id: "1.3.30",
            buildNumber: 114,
            date: ISO8601DateFormatter().date(from: "2025-07-31T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.30] - 2025-07-31

            ### Fixes
            - Concurrency stability fixes accross the board
            """
        ),
        Version(
            id: "1.3.29",
            buildNumber: 113,
            date: ISO8601DateFormatter().date(from: "2025-07-31T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.29] - 2025-07-31

            ### Fixes
            - Reworked expensive sort based search logic that regressed search perf
            - Fixed json schema adherance for mcp tools
            - Fixed thread issue that potentially caused a crash during mcp tool calls
            - Fixed preset menus no longer working
            - Fixed git diff copy not working
            """
        ),
        Version(
            id: "1.3.28",
            buildNumber: 112,
            date: ISO8601DateFormatter().date(from: "2025-07-31T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.28] - 2025-07-31

            ### New Features
            - Early git integration, select unstaged files and copy diffs to the clipboard for code reviews

            ### Improvements
            - Improvements to MCP search tool, to reduces cases of failed searches
            - Optimized and improved ui search to sort results and run faster (ported to C)
            - Reworked Workspace and preset dropdown ui, reorganized side bar to be clearer

            ### Fixes
            - Fixed file tree set to none not working
            """
        ),
        Version(
            id: "1.3.27",
            buildNumber: 111,
            date: ISO8601DateFormatter().date(from: "2025-07-30T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.27] - 2025-07-30

            ### Improvements
            - Added support for hierarchical ignore files files
            - Added support for .cursor ignore
            - Rebuilt git ignore compiler in C for much faster pattern matching
            - Ported many utilities to C for faster perf
            - Improved Search MCP tool to support | patterns which claude loves to do
            - Improved general search in app ui to support more ergonomic fuzzy lookup

            ### Fixes
            - Reworked MCP tool discovery concurrency to hopefully resolve app crashes during use
            - Fixed concurrency related issues with app licensing checks
            """
        ),
        Version(
            id: "1.3.26",
            buildNumber: 110,
            date: ISO8601DateFormatter().date(from: "2025-07-29T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.26] - 2025-07-29

            ### Fixes
            - Improved stability on chat send tool if no presets are present
            - Fixed issue with tool availability not being updated when server is toggled, and multi window is toggled
            - Chat streaming stability improvement
            """
        ),
        Version(
            id: "1.3.25",
            buildNumber: 109,
            date: ISO8601DateFormatter().date(from: "2025-07-28T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.25] - 2025-07-28

            ### Hot Fix
            - Fix for claude code file edits not being registered correctly due to edit method
            """
        ),
        Version(
            id: "1.3.24",
            buildNumber: 108,
            date: ISO8601DateFormatter().date(from: "2024-07-28T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.24] - 2024-07-28

            ### New Features
            - **MCP Chat Model Presets** – Prepare a list of models available to the chat MCP tools, with descriptions on when the agent should use each model.

            ### Improvements
            - Unified diffs generated by edit and chat tools are now slimmed down to optimize token usage.
            - Chat list tool can now return a subsection of the chat to avoid overwhelming token use.

            ### Fixes
            - Fixes for multi-window settings behavior.
            - Workspaces and presets added or removed in one window are now propagated to others.
            - Fixed issue where selected stored prompts in chat were not respected.
            """
        ),
        Version(
            id: "1.3.23",
            buildNumber: 107,
            date: ISO8601DateFormatter().date(from: "2024-07-24T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.23] - 2024-07-24

            ### New Features
            - **Multi-window MCP mode** – Allows clients to access different workspaces in parallel and switch between them.

            ### Improvements
            - When making file edits, prioritize roots with selected files to disambiguate matching file paths.
            - Improved file tree rendering and sorting.
            - Removed resize handle on the instructions view to resolve laggy text input and general UI lag.
            - Improved chat session loading performance.
            - Resolved quirks with chat session ordering when switching chats.
            - Improved initial workspace open performance.

            ### Fixes
            - Fixed state saving quirks when working with two windows on the same workspace.
            - Fixed issue with `create -> rewrite` conversion for detected files when generating edits.
            - Resolved slowdown/hangs caused by invoking the chat over MCP.
            - Fixed issue with file tree preview not updating when switching modes.
            """
        ),
        Version(
            id: "1.3.21",
            buildNumber: 105,
            date: ISO8601DateFormatter().date(from: "2024-07-22T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.21] - 2024-07-22

            ### Fixes
            - Fix for app hang regression in chat when applying edits.
            """
        ),
        Version(
            id: "1.3.20",
            buildNumber: 104,
            date: ISO8601DateFormatter().date(from: "2024-07-21T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.20] - 2024-07-21

            ### MCP
            - Completely revoke connections made to the MCP when using multiple instances of RepoPrompt on the same local Wi-Fi network.

            ### File Edits & Creation
            - Reworked path resolution logic to be significantly more robust and resilient.

            ### Optimizations & Stability Fixes
            - Improved workspace opening latency.
            - Improved chat switching performance and general stability.
            - Miscellaneous stability improvements.
            """
        ),
        Version(
            id: "1.3.19",
            buildNumber: 103,
            date: ISO8601DateFormatter().date(from: "2024-07-17T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.19] - 2024-07-17

            ### Claude Code Integration
            - Improved Claude Code stability, especially for large prompts.
            - Added ability to specify model parameter (`opus` vs `sonnet`).
            - Improved installation detection, favoring the most recently detected version.
            - Added more installation locations and support for directly specifying the install location.

            ### MCP Tools
            - Improved tool descriptions.
            - Added 2 new built-in prompts: **[MCP: Pair Program]** and **[MCP: Claude Code]** – prime a Claude Code chat with these prompts for much better utilization of RepoPrompt MCP.

            ### Chat View
            - Added ability to see selected files for a given chat message and restore selection state.
            - Added a "Refresh Chat View" button to resolve disappearing messages or glitched scrollbars (larger refactor coming).

            ### Code Maps
            - Added button to reset CodeMap cache, as some users reported broken maps.

            ### Prompts
            - Enhanced prompts to better reference input structure
            - Added examples for whole file rewrite file editors, to improve performance with smaller models like gemini flash 2.0
            """
        ),
        Version(
            id: "1.3.18",
            buildNumber: 102,
            date: ISO8601DateFormatter().date(from: "2025-07-16T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.18] - 2025-07-16

            - Improved Claude Code installation detection, catching more locations.
            - Fixed stale cache for codemaps, which was causing stale maps to be returned despite algorithm improvements.
            """
        ),
        Version(
            id: "1.3.17",
            buildNumber: 101,
            date: ISO8601DateFormatter().date(from: "2025-07-16T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.17] - 2025-07-16

            ### Model Providers
            - **Claude Code as a provider** – Uses your existing Claude Code installation as an API provider, leveraging your existing MAX subscription.
            - **Groq provider** – Supports the new Kimi K2 model.

            ### MCP Server
            - Added a new and improved search tool that allows Claude to navigate codebases far more efficiently.
            - The "apply edits" tool now validates ambiguous search blocks and returns an error instead of applying incorrect edits.
            - The chat tool no longer occasionally operates on stale files.
            - The chat tool now validates file paths before starting a chat, resolving the issue where empty chats would occur.
            - Fixed an issue where the MCP server instance would sometimes connect to a repo prompt client on another machine on a local network.

            ### Chat - Delegate Edits
            - Refined delegate edit approach and prompts, resulting in much more reliable edits.
            """
        ),
        Version(
            id: "1.3.16",
            buildNumber: 100,
            date: ISO8601DateFormatter().date(from: "2025-07-14T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.16] - 2025-07-14

            ### File Edits
            - Editing prompts now include language-specific code examples, defaulting to JavaScript instead of Swift.
            - Improved delegate edits for better scoping and format adherence, enhancing edit accuracy.

            ### UI Improvements
            - Added Shift Select in file tree for faster bulk file selection.
            - Significantly optimized Settings view for better performance.

            ### MCP
            - Concurrent calls to chat send will now return errors indicating chat is busy.
            """
        ),
        Version(
            id: "1.3.15",
            buildNumber: 99,
            date: ISO8601DateFormatter().date(from: "2025-07-11T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.15] - 2025-07-11

            ### Codemaps
            - Added support for PHP.
            - Revamped JavaScript and TypeScript support for improved accuracy.

            ### General Improvements
            - Added support for Grok 4.
            - Improved file selection performance in large repositories.
            - Enhanced handling of large file system deltas when app is backgrounded for extended periods.
            - Added option to include content header in custom provider.
            - Added option to adjust the number of retained chats.
            """
        ),
        Version(
            id: "1.3.14",
            buildNumber: 98,
            date: ISO8601DateFormatter().date(from: "2025-07-07T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.14] - 2025-07-07

            ### MCP Server
            - Improved chat tools clarity and usability for agents
            - Added more 1-click install options

            ### UX
            - Cleaned up top bar clutter by moving items into the options menu
            """
        ),
        Version(
            id: "1.3.13",
            buildNumber: 97,
            date: ISO8601DateFormatter().date(from: "2024-07-04T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.13] - 2024-07-04

            ### MCP Server Wave 3

            - **Chat tools:** Claude gets a pair programmer!
            \tExternal agents can now invoke the powerful Repo Prompt built in chat to discuss, debug, plan, and engineer changes.
            - Improved search and read file consistency around 1-based line numbering.
            - Chat and apply edit tools can now return unified diffs to track changes made in each operation.
            """
        ),
        Version(
            id: "1.3.12",
            buildNumber: 96,
            date: ISO8601DateFormatter().date(from: "2024-07-02T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.12] - 2024-07-02

            ### 🚀 New Features
            - **MCP Server Wave 2 → File operations!**
            \t- Ability to create, delete, move, and edit files.
            \t- File editing now supports applying multiple search and replace operations in a single tool call.
            \t- Enhanced search tool with path-limiting capability.
            \t- Consolidated tools from 15 down to 13, despite adding new functionality.
            \t- Improved tool descriptions to enhance agent usability.
            \t- Added ability to cancel long-running tool calls.

            ### 🐛 Bug Fixes
            - Fixed issue where chat names were not being saved during chat operations.
            """
        ),
        Version(
            id: "1.3.11",
            buildNumber: 95,
            date: ISO8601DateFormatter().date(from: "2024-07-01T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.11] - 2024-07-01

            ### Fixes
            - Addressed memory leaks related to repeated tool calls.
            - Fixed minor diff generation regression for certain matches.
            """
        ),
        Version(
            id: "1.3.10",
            buildNumber: 94,
            date: ISO8601DateFormatter().date(from: "2024-06-30T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.10] - 2024-06-30

            ### Improvements

            #### Chat / XML Diff
            - Reworked Diff generation logic to provide generally better matches, especially with slightly imperfect search blocks.
            - Improved chat selected files logic when switching between chats.

            #### Compose UX
            - Fixed handling of identical relative paths for files in multiple root folders.

            #### MCP Server
            - Added icon animation when tools are running.
            - Report errors when paths are incorrect.
            - Request plan tool can now update selection in a single tool call — helps avoid incorrect calls for this tool.
            """
        ),
        Version(
            id: "1.3.9",
            buildNumber: 93,
            date: ISO8601DateFormatter().date(from: "2024-06-27T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.9] - 2024-06-27

            ### Improvements
            - Added always allow connection from clients for new connections
            - Optimized initial directory load
            - Optimized file loading overhead
            - Fixed UI issue for token counts not updating on files
            """
        ),
        Version(
            id: "1.3.8",
            buildNumber: 92,
            date: ISO8601DateFormatter().date(from: "2024-06-27T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.8] - 2024-06-27

            ### Fixes
            - Fixed issue where MCP server would flush file system deltas without applying them.
            - Optimized file content loading.
            - Fixed regression where certain files are considered binary when they should not be.
            """
        ),
        Version(
            id: "1.3.7",
            buildNumber: 91,
            date: ISO8601DateFormatter().date(from: "2024-06-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.7] - 2024-06-26

            ### Hotfix
            - Rollback some state dirtying changes that prevent some tools from updating when needed
            - Added timeouts for search overruns.
            - Implemented better binary file detection to avoid loading in junk files.
            """
        ),
        Version(
            id: "1.3.6",
            buildNumber: 90,
            date: ISO8601DateFormatter().date(from: "2024-06-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.6] - 2024-06-26

            ### Fixes
            - Rolled back text changes causing issues.
            - Better MCP server cleanup.
            - Fixed some state change issues when switching workspaces.
            """
        ),
        Version(
            id: "1.3.5",
            buildNumber: 89,
            date: ISO8601DateFormatter().date(from: "2024-06-26T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.5] - 2024-06-26

            ### Improvements
            - Optimized UI performance.
            - Reworked compose text view to be asynchronous and significantly more responsive.
            - Improved MCP server setup to prevent UI stalling under heavy load.
            - Duplicate and disabled tools are no longer advertised to clients.
            """
        ),
        Version(
            id: "1.3.4",
            buildNumber: 88,
            date: ISO8601DateFormatter().date(from: "2024-06-25T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.4] - 2024-06-25

            ### Hotfix
            - Resolve Model selection getting reset periodically
            - Reduced logging overhead that caused some app slowdown
            - Added visual feedback indicators on 'Accept all' and 'Restore' buttons in chat
            """
        ),
        Version(
            id: "1.3.3",
            buildNumber: 87,
            date: ISO8601DateFormatter().date(from: "2024-06-24T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.3] - 2024-06-24

            ### Improvements
            - Fixed cursor compatibility with MCP using new symlink server path.
            """
        ),
        Version(
            id: "1.3.1",
            buildNumber: 85,
            date: ISO8601DateFormatter().date(from: "2024-06-24T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3.1] - 2024-06-24

            ### MCP Server Improvements
            - **Fixed** issue where backgrounding Repo Prompt too long caused stale file state during tool calls.
            - **Revamped** search tool: now combines `grep` and file search.
            - **Enhanced** codemap tools: added listing capability for available codemaps and multi-codemap retrieval.
            - **Added** file tree tool with configurable options to assist LLM in navigating the codebase.
            - **Improved** file selection tool, now supporting additive or replacement paths.
            - **Changed** app path to avoid spaces issue with certain MCP clients (please update your configuration!)
            """
        ),
        Version(
            id: "1.3",
            buildNumber: 84,
            date: ISO8601DateFormatter().date(from: "2024-06-23T00:00:00Z") ?? Date(),
            changes: """
            ## [1.3] - Major Release

            ### MCP Server
            - Repo Prompt now includes an MCP server that allows external tools to interact with Repo Prompt.
            - Utilize search, codemaps, and planning models for enhanced interaction and improved results with Claude Code or Cursor (Tutorials coming soon).
            - Control the UI: update file selection and instructions.

            ### General Improvements
            - Enhanced prompts for Delegated Edits / Architect XML.
            - Improved layout of Apply XML for better compatibility with small screens.

            ### Fixes
            - Resolved issues causing frequent file edit failures.
            - Fixed Context Builder filter application issues.
            """
        )
    ]
}
