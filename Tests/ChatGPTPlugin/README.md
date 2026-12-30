# ChatGPT desktop integration checks

The panel test loads the shipped HTML in a sandboxed iframe. The parent acts as
an MCP Apps host. It records actual calls and replies with fixture data. A test
fails on network requests, unscoped calls, calls to disabled tools or uncaught
browser errors. No CE workspace, ChatGPT account or provider key is needed.

From the repository root, use Node with Playwright and Chromium. For an
isolated installation, run the following commands.

```sh
deps="$(mktemp -d)"
npm install --prefix "$deps" --no-audit --no-fund playwright
"$deps/node_modules/.bin/playwright" install chromium
NODE_PATH="$deps/node_modules" node --test Tests/ChatGPTPlugin/workspace.test.cjs
```

Set `PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH` to use an existing browser binary. Set
`RPCE_PANEL_SCREENSHOTS` to an existing directory for light, dark and review
screenshots. These use sample projects.

To exercise the same sandbox in WebKit, use the same dependency directory.

```sh
"$deps/node_modules/.bin/playwright" install webkit
NODE_PATH="$deps/node_modules" RPCE_PANEL_BROWSER=webkit node --test Tests/ChatGPTPlugin/workspace.test.cjs
```

### Regression cases

- Deliver a complete private directory before or just after initialization.
  Both orders should avoid an extra discovery. An incomplete or absent
  directory needs one read. A cancellation or permission change stops
  automatic reads. A late result cannot supply missing permissions.
- Restore the sidebar from the resource without an opening tool result.
  Forward only the tool name and arguments on refresh. The server should
  return its current catalog on the exact raw discovery call. A missing
  response catalog should show recovery and prevent source access.
- With 1,676 tabs in a single project, Home must show just that project.
  Check that the tab picker pages and searches inactive tabs independently.
  Keep each page to ten rows. Enter should act on a unique match across
  all pages. After switching tabs or projects, use Back on Home and verify
  that it restores the draft, skips closed tabs and asks before rebinding.
- With the desktop session library, verify Home loads one page of metadata
  and lists available saved workspaces. Verify a connection with no open
  workspaces can pick a saved one. Older servers require explicit discovery.
  Check that bound connections and hidden workspaces stay isolated. Filter
  by name or folder, cancel and return to the filter. Open a project in a new window. A changed root, a lost reply,
  a different window ID or a permission change must prevent a stale read.
  Verify that neither Back nor refresh opens another window.
- Let the inline host resize the panel around a long diff. At the last file,
  Back and Home should still be visible. Verify that the host’s maximum
  height is respected when it changes and that text fields keep word navigation.
- Go from search to a file to a chat preview and back to the same results.
  Leave while a read or refresh is pending. A late reply must not redirect
  the panel. Exit a connection switch before the discovery check resolves,
  then again after submitting a bind. Only the latter should issue a bind.
- If the graph index stops, keep CodeMap diagnostics out of code previews.
  A missing map or an abandoned availability check must preserve the file.
  Verify recovery when only pending paths remain in the selection.
  Check the recovery guidance and verify that Read lines still works. Stop
  the index after opening a preview and ensure it cannot be shared.
- Search a project with over 2,000 sessions. Change between Recent, Active
  and Pinned while requests are outstanding. Test out-of-order replies,
  duplicate requests, cache pressure and expiry with a controlled clock.
  Returning should recheck stale lists and leave an open transcript alone.
- Compare the conversation reader with the source. Check code, tables, long
  prompts, adjacent tool calls, partial history and attempts to embed HTML
  or remote images. Search folded events, preview just one answer, and check
  saved history never silently opens a different project.
- Use simulated providers for task creation, status and replies. Confirm a
  review cannot send automatically, an unavailable model cannot be replaced
  silently and a session that changes provider requires a new review. Lose
  the acknowledgment of a start and verify no automatic duplicate happens.
- Open an agent session with twelve turns. Expect turns 8–12, 3–7 and 1–2
  as you page back. Recheck the displayed range before delivery. A new turn
  should replace a pending latest-page preview and block sending the old one.
  Return to the filtered session list. Reject a chat log from another tab.
- Change a file, patch or session after reviewing it. Confirm no message is
  delivered until the new preview is reviewed. Keep disabled tool checks,
  route verification and the separate confirmation for a binding change.

## Native tests

```sh
make dev-test MODULE=RepoPromptMCPServerTests FILTER=MCPWorkspaceAppTests
make dev-test MODULE=RepoPromptDomainRuntimeTests FILTER=ChatGPTPluginPackageTests
make dev-test MODULE=RepoPromptDomainRuntimeTests FILTER=ChatGPTPluginInstallationTests
make dev-test MODULE=RepoPromptMCPCoreTests FILTER=ChatGPTPluginExportTests
make codex-acquire CODEX_ARCH=host
make dev-test FILTER=ChatGPTPluginInstallerTests
```

The final suite uses the pinned plugin manager against a temporary home. Its
integration case skips when that verified runtime is absent. Check the executed
count and skip status. It does not start a provider or modify your plugin profile.

## Packaged smoke check

Exercise a first install while ChatGPT is already open. Confirm that CE
recommends restarting ChatGPT after installation and that **Check** preserves
the recommendation. Quit ChatGPT with **⌘Q** when any active work can be
interrupted. Reopen it and return to CE. The recommendation should clear.
Check both the sidebar and a new local chat. The sidebar can hold an older
MCP session even after a plugin appears in the catalog. A successful
`mcpServerStatus/list` alone does not prove it can open the workspace.

Use a packaged Debug app and a disposable project with a known source line.
Follow the [install guide](../../docs/chatgpt-plugin.md) with the Debug selector.
Verify discovery before loading a file. Confirm that an empty open call
advertises the same UI resource returned by the resource reader. Check that
Home shows the right project. Choose the tab in the panel, search for the known
line, inspect it and select a range. Compare the native selection, token count
and review text. Use a second tab to check
isolation. Disable selection editing in CE, refresh and verify that the edit
controls become unavailable. Stop at the preview unless testing delivery in a
disposable chat with non-sensitive data.
