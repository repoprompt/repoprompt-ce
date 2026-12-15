# Workspace and Session Colors

A workspace, and each Agent session in its sidebar, can carry one color from a fixed palette, so windows and chats are easy to tell apart at a glance. The palette is Apple's system colors, in the order Apple's own apps (Finder tags, Reminders, Calendar) list them, and the app renders the live `NSColor.system*` value, so colors follow light/dark, vibrancy and Increase Contrast exactly like those apps.

A workspace color belongs to the workspace, not to a window: a saved workspace stores it in its `workspace.json`, and every window reads the same value. An ephemeral workspace keeps its color in memory until it is saved. A session color belongs to that session's tab in the same file. See [Where it shows](#where-it-shows).

## Saved contract

- File: the workspace's `workspace.json` (owner: `WorkspaceModel`, `Sources/RepoPrompt/Features/Workspaces/WorkspaceModel.swift`).
- Key: top-level `color`. The value is one of the ids in the table below.
- None: the key is absent. The app never writes an empty string or `null`.
- Ephemeral workspaces: the color is not written while the workspace is ephemeral, so other windows and external readers do not see it.
- Readers must treat an unknown id as None. The app itself keeps an unknown id on re-save, so a value written by a newer build survives.
- The app trims and lowercases the value when it reads the file.
- Builds from before this feature ignore the key and drop it the next time they save that workspace.
- The value is an id, not a hex color, so the palette can be retuned without migrating files.
- Session colors use the same ids under each compose tab's `color` key (`composeTabs[].color` or `stashedTabs[].tab.color`, owner `ComposeTabState`), with the same None, unknown-id, and normalization rules. A session color is presentation-only: it does not change the tab's `lastModified` or the workspace's execution digest.

## Palette

The order below is the menu order. The app renders the live Apple system color named in the table (`WorkspaceColor`, `Sources/RepoPromptWorkspaceCore/WorkspaceColor.swift`; rendering in `Sources/RepoPrompt/Features/Workspaces/WorkspaceColor+AppKit.swift`). The hex values are the system colors' standard light and dark values on macOS 26, for external readers that cannot ask AppKit; Apple may retune them in later releases.

| id | Display name | System color | Light hex | Dark hex |
|---|---|---|---|---|
| `red` | Red | `systemRed` | `#FF383C` | `#FF4245` |
| `orange` | Orange | `systemOrange` | `#FF8D28` | `#FF9230` |
| `yellow` | Yellow | `systemYellow` | `#FFCC00` | `#FFD600` |
| `green` | Green | `systemGreen` | `#34C759` | `#30D158` |
| `lime` | Mint | `systemMint` | `#00C8B3` | `#00DAC3` |
| `teal` | Teal | `systemTeal` | `#00C3D0` | `#00D2E0` |
| `aqua` | Cyan | `systemCyan` | `#00C0E8` | `#3CD3FE` |
| `blue` | Blue | `systemBlue` | `#0088FF` | `#0091FF` |
| `indigo` | Indigo | `systemIndigo` | `#6155F5` | `#6D7CFF` |
| `violet` | Purple | `systemPurple` | `#CB30E0` | `#DB34F2` |
| `pink` | Pink | `systemPink` | `#FF2D55` | `#FF375F` |
| `brown` | Brown | `systemBrown` | `#AC7F5E` | `#B78A66` |
| `grey` | Gray | `systemGray` | `#8E8E93` | `#98989D` |
| `magenta` | Magenta | — (fixed) | `#C23BB0` | `#E15FD0` |

For compatibility with existing files and readers, the saved ids stay the same: `lime`, `aqua`, `violet`, and `grey` are shown as Mint, Cyan, Purple, and Gray. `magenta` predates the Apple palette and has no system equivalent: it still resolves and renders its fixed values, but pickers list it only while it is the current choice.

## Where it shows

- Window (workspace) color: an 8 pt dot before the window title, shown only when a color is set. Set it from **Window Color** in the `…` menu beside the title, by right-clicking the title, or by clicking the dot. Each open menu belongs to that workspace activation. Switching workspaces invalidates an open menu even if the original workspace is restored. It also shows as a dot in the workspace picker and a sticker in Manage Workspaces.
- Chat (session) color: the chat's sidebar row keeps a soft background in its color, stronger when the chat is open or selected (the usual selection strength). There is no separate dot. Set it by right-clicking the chat and choosing **Color**.

Each color menu lists None and the palette, with a checkmark on the current choice. The System workspace and consolidated recovery copies cannot be colored.

## Not exposed over MCP

MCP tools do not report or change workspace or session colors. Adding it to `manage_workspaces` or `bind_context` results would change the MCP contract and needs its own approval.
