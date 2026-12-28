# RepoPrompt CE for ChatGPT desktop

Use ChatGPT on this Mac to work with projects open in RepoPrompt CE. The plugin
starts CE’s bundled `repoprompt-mcp --backend app` over local stdio. No hosted
server, API key in the plugin or incoming network port is required.

## Connect

1. Open your repository in CE. In **Settings → MCP Server**, enable MCP for
   that window. **Tools** controls which operations are available.
2. Under **ChatGPT desktop**, choose **Install Plugin…**. Review the prompt
   before enabling the plugin in your shared ChatGPT and Codex profile.
3. If ChatGPT was running, finish active work, quit ChatGPT with **⌘Q** and
   reopen it. Leave CE running. In a **new local chat**, choose **RepoPrompt
   CE** from Plugins, or **RepoPrompt CE Debug** for a development build.
   Approve the connection in CE if prompted.
4. Run **Setup** if offered, then open the plugin in the sidebar or ask
   “Open the RepoPrompt workspace.” Check the project name, path and CE tab
   before working with any files.

The install button runs the plugin manager bundled with CE. It registers a
dedicated local marketplace, verifies the installed files and checks that the
plugin is enabled. **Check** verifies the files and enabled setting without
reinstalling or enabling anything. If ChatGPT has been open since before the
installed copy was created, CE recommends a restart. The first request above
checks the live connection separately.

## Start from a project

Home shows one project. The panel uses the confirmed CE connection or CE’s
unambiguous active tab. If there is no clear choice, pick a project first.
Home only requests project and tool information. The opener puts the project
index in the panel’s metadata so chat gets a short status instead of a list of
session names. It does not read source, open a log or change the selection.

- Select the **project name** to search projects and roots. Use the **tab name**
  to search that project's tabs by name or ID. The lists show ten results per
  page. Use **Next** and **Previous**, or type to filter the entire list. Switching
  an explicit binding requires a separate confirmation because it changes
  future requests on that connection. The panel verifies the result before
  loading data for the new tab.
- If CE starts at its workspace chooser, select **Saved projects**. From Home,
  choose the project name to reach the same button. Search by name or folder,
  check the path, then choose **Open in new window**. CE keeps the other
  windows open. The panel checks the new window and tab before reading from
  the project. **Back** or **Cancel** leaves the project closed until you
  confirm. The list excludes hidden and already open workspaces.
- If a connection is bound to a tab or CE has disabled workspace management,
  open a folder in CE and refresh. Use a new local conversation for a
  separate connection.
- **Back** returns to the previous view. **Home** goes straight to the project.
  After you choose another tab or project, **Back** on Home returns to the
  previous one. A connection change still asks for confirmation. If the tab
  has closed, choose an open project. Back never reopens a closed window.
  **Esc** clears a search or goes back. **⌘[** goes back when forwarded by the host.
  **Option–Left** also works outside text fields. Use **/** to focus the current
  search. In the project or tab picker, press **Enter** to choose a single match.
  Selection drafts and budgets stay separate by tab while this panel is open.
  Closing the panel clears them.
- **Find a file or search code** looks up paths or literal text. Choose a
  repository first for a multi-root workspace. **Browse files** opens indexed
  paths. **Show tree** gives a directory overview. Use **Inspect** to read
  up to 200 lines, page through the file, or inspect signatures and references.
  **Ask about this code** prepares just the displayed excerpt or structure.
  If CE reports that CodeMap indexing stopped, right-click the repository in
  CE’s sidebar and choose **Retry Code Map Indexing**. You can still use
  **Read lines** and prepare a question about the displayed source.
- **Review changes** opens a Git comparison. Choose all uncommitted, staged,
  unstaged or changes against main. Check the files to review, then choose
  **Preview diff**. Large diffs start unchecked and show up to twelve files
  per page. Filter by path or check the visible page. Checks carry across
  pages and the count shows when some are out of view. The preview loads
  the selected patches and stops if CE cannot provide complete text. This
  workflow does not stage files or edit the CE selection.
- **Build context** uses the actual CE selection. Inspect files, add or remove
  entries, switch between full files and CodeMaps or use a line range.
  The panel previews a CodeMap before switching. When CE is still
  preparing a map, **Check pending CodeMaps** lists the affected paths.
  In a single repository you can restore the full file or remove the
  pending entry there. In a multi-root tab, resolve it in CE.
  **Use range** replaces only that file’s selected lines. Sort large selections
  by token cost or filter by name. Filtering changes the view only. The preview
  still includes every selected file.
- **Continue a session** lists recent agent sessions, Oracle chats and available
  workflows. Filter the loaded list by name, model or state. **Load older
  sessions** brings in more agent sessions. **Read recent log** opens the
  latest five agent turns or up to ten Oracle messages. Use **Earlier**,
  **Later** or **Jump to latest** in an agent log. **Continue in chat** prepares
  just the displayed excerpt. The original CE session keeps its current state.

CE can auto-select files when you read source or search file contents. Refresh
after changing a selection or the loaded repositories in CE. The connection
indicator shows tool access details. Each scoped call uses a specific context
ID and checks the route CE actually resolved.

### Preview and share

For a CE selection, enter a question or choose **Explain**, **Plan a fix** or
**Find test gaps**. Adjust the source budget and choose **Preview for chat**.
The default is 20,000 estimated source tokens. Question text and formatting
add overhead. CE may cache the count shown while browsing. The preview checks
the returned file blocks and CodeMaps with CE’s own estimator. **Current CE
prompt** shows the native draft. Only **Include the CE prompt** adds it to
the review.

For diffs, excerpts or session history, edit the suggested question directly
in the preview. Check the exact text for secrets and unrelated material. Paths,
code and transcripts can contain private data.

Depending on the host, use **Send to this chat**, **Attach to next turn** or
**Copy text**. Attaching replaces this panel’s previous attachment. Before a
send or attachment, the panel fetches the material again. If it changed,
review the updated text before sending. Missing source, an unverified source
estimate or an encoded message over 256 KiB stops delivery. Nothing is
silently truncated.

Tool results can contain private paths, code, prompts and transcripts.
ChatGPT processes data used in a conversation. The local connection does not
make model processing local. Direct requests in chat can retrieve source
without using this panel. CE’s approval settings and the host’s tool permissions
still apply. Editing tools can change files. Context Builder, Oracle and
agents can contact configured providers and may incur charges.

## Use the rest of CE in chat

The plugin exposes the live set of tools CE offers to this connection. The
panel covers common tasks. Use natural language for other enabled operations.

| Try asking | Native capabilities |
| --- | --- |
| “Find where retries are scheduled. Include callers and tests.” | Search, tree, source and code structure |
| “Fit the implementation and tests in 12,000 selected tokens.” | Selection, slices, CodeMaps and prompt context |
| “Review the staged changes against the worktree. Leave files untouched.” | Git and worktrees |
| “Fix this typo in the chosen file and show the resulting diff.” | Scoped edits and file actions |
| “List the available Oracle models before sending anything.” | Oracle discovery, history and follow-up |
| “Show the last five turns of the build agent without resuming it.” | Agent sessions, logs and history |

CE generates nine workflow skills from its built-in catalog at install or
export time. These are `rp-build`, `rp-investigate`, `rp-deep-plan`,
`rp-review`, `rp-refactor`, `rp-optimize`, `rp-orchestrate`,
`rp-oracle-export` and `rp-reminder`. Four additional skills cover connection
setup, workspace routing, Oracle and sessions. A workflow does not grant a
tool that CE has disabled.

## Manual installation

Use this route when you want to inspect or manage the package yourself.
Choose **one** marketplace source for each build flavor. Keep the source
folder in a stable location for updates.

From an updated packaged app, export a complete local marketplace to a new
directory. This step needs no running workspace or ChatGPT account.

```sh
"/Applications/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp" \
  --export-chatgpt-plugin "$HOME/RepoPrompt-ChatGPT"
```

A developer can use `rpce-cli-debug --export-chatgpt-plugin <new-directory>`
to target that Debug app. Append `--release` to create a portable package
pointing to the standard release in `/Applications`. A release ZIP contains
the same marketplace. Extract it before registering the folder that contains
`.agents/plugins/marketplace.json`.

With a plugin-capable Codex CLI, run the commands below for the release.
Use the actual extracted folder in the first command.

```sh
codex plugin marketplace add "$HOME/RepoPrompt-ChatGPT"
codex plugin add repoprompt-ce@repoprompt-ce-desktop
codex plugin list --marketplace repoprompt-ce-desktop --json
```

For a source checkout, [AppResources/ChatGPT](../AppResources/ChatGPT) is
also a standalone starter marketplace. It includes the four plugin-specific
skills and the release helper registration. It relies on the connected CE
build for tools, MCP prompts and the optional panel. The in-app installer
and full export also include the generated workflow skills.

| Build | Plugin selector | MCP server |
| --- | --- | --- |
| Release | `repoprompt-ce@repoprompt-ce-desktop` | `rpce_chatgpt` |
| Debug | `repoprompt-ce-debug@repoprompt-ce-desktop-debug` | `rpce_chatgpt_debug` |

## Updates and removal

Run the install action again after updating or moving CE. Generated packages
live under `~/Library/Application Support/RepoPrompt CE/ChatGPT/`. Revisions
are content-addressed. CE refuses an unexpected catalog or a modified copy of
the target revision. It does not overwrite your personal marketplace or remove
a direct MCP registration.

Use ChatGPT’s plugin settings to disable the plugin. To uninstall the release
and unregister its dedicated source with the CLI, run the following commands.

```sh
codex plugin remove repoprompt-ce@repoprompt-ce-desktop
codex plugin marketplace remove repoprompt-ce-desktop
```

Use the Debug selector and marketplace for a Debug install. Removing a plugin
does not undo earlier file edits or stop a running agent in CE.

## Troubleshooting

- **Reconnect or missing tool permissions** — Keep the matching CE app open.
  Check that MCP and context discovery are enabled in CE, then use **Reconnect**.
  When updating from a panel that reported zero tools on refresh, open the
  updated CE build and reopen the plugin to load the new resource.

- **“Couldn’t display RepoPrompt CE” or `unknown MCP server`** — The sidebar
  can discover the new plugin while its existing session still has the old
  tool list. In CE, choose **Check**. If the installation passes, leave CE
  open and quit ChatGPT with **⌘Q** when it’s safe to interrupt active work.
  Reopen ChatGPT and open the plugin again. Closing a window and choosing
  **Try again** can reuse that session. You can also test the plugin in a
  new local chat while other work finishes. A verified copy needs no
  reinstall for this error.
- **Connection refused or MCP socket unavailable** — Keep the matching CE
  app open with MCP enabled for a project window. **RepoPrompt CE Debug**
  connects only to the Debug app. The regular release uses its own socket.
  If you moved the app, update the plugin from the copy you use.
- **Missing plugin** — Check that the conversation runs locally on the Mac.
  Restart ChatGPT after changing a local plugin. Check the marketplace name,
  install status and enabled flag. Workspace policies can restrict plugins.
- **No setup button** — Ask “Use RepoPrompt CE’s setup skill to check my
  connection.” The skill also works from a conversation.
- **Tools missing or duplicated** — Check the active CE window, tool switches
  and connection approval. Look for a separate manual server entry with the
  same name as the plugin’s MCP server. Use the desired registration and
  avoid editing unrelated settings.
- **No workspace panel** — Check for `open_repoprompt_workspace`. It needs
  an updated CE build, a client with MCP Apps support and `bind_context`.
  Older builds can still use their advertised tools in chat.
- **Selection or connection changed** — Check the tab in CE and refresh.
  If a send was interrupted, check the chat before sending again. Do the
  same in CE for a change whose outcome is unknown.
- **Marketplace conflict** — Inspect `codex plugin marketplace list --json`.
  If you previously registered a manual source under the same name, remove
  that registration before switching to CE-managed setup.

See OpenAI’s [local plugin guide](https://developers.openai.com/plugins/build/plugins)
and the [MCP Apps specification](https://github.com/modelcontextprotocol/ext-apps/blob/main/specification/2026-01-26/apps.mdx).
This is a local desktop integration. Publishing to a shared or public directory
is a separate process.
