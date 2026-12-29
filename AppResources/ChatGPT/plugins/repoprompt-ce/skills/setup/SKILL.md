---
name: setup
description: Check or troubleshoot the local RepoPrompt CE connection in ChatGPT. Use for setup, a missing project or missing tools.
---

# Check the connection

Use this plugin's local MCP tools. Do not run a shell probe, edit config, fetch credentials, change approval settings, or switch to a different server.

1. If `bind_context` is unavailable, check that this conversation runs locally on the Mac with RepoPrompt CE open. Open the project in CE, enable **Settings → MCP Server** for its window and respond to any connection request there. After installing or updating the plugin, start a new local chat. A second plugin or direct MCP registration may expose similar tool names.
2. Call `bind_context` with `{"op":"list"}`. Report the matching project and tab names. If no project is open, say so. If the user just wants to check connectivity, stop here.
3. For a requested project, follow the [workspace routing steps](../workspace/SKILL.md). Verify the binding with a small `workspace_context` request for `selection` and `tokens`. Do not read bodies, change the selection or invoke providers for a setup check.
4. Explain any restriction returned by CE. Disabled tools and missing provider configuration need attention in CE. Do not treat a denied call as an invitation to use an alternate route.

The sidebar and conversation panel require a CE build with the workspace resource and a host that supports MCP Apps. The same CE tools can be used through chat when the panel is unavailable.
