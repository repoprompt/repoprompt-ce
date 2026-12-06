---
name: rpce-issue-creator
description: Draft, deduplicate, review, refine, or file maintainer-friendly GitHub issues for `repoprompt/repoprompt-ce` from rough notes, investigation findings, or agent context. Use when drafting or filing a RepoPrompt CE issue. Do not use for PR creation, code review, or internal scratch notes that will not become a GitHub issue.
---

# RepoPrompt CE Issue Creator

Produce concise, reproducible, privacy-clean issues for `repoprompt/repoprompt-ce`. Ask only for missing details that materially affect reproduction, routing, or acceptance.

## Workflow

1. **Classify:** bug, regression, enhancement, task, docs, investigation follow-up, or question.
2. **Deduplicate:** Search open and closed issues in `repoprompt/repoprompt-ce`. Link likely duplicates; if distinct, state the differing symptom, version, environment, or commit.
3. **Draft:** Follow the structure and CE evidence rules below.
4. **Scrub private data:** Audit the full draft (title, body, labels, excerpts) against the redaction checklist before showing it.
5. **Confirm before filing:** Show the user the exact final title, body, and labels and obtain **immediate explicit approval** (approval to investigate or draft is not approval to file).
6. **File:** Only after approval, run `gh issue create --repo repoprompt/repoprompt-ce` and return the URL. Note that issues from unapproved contributors may be auto-closed for maintainer review under `CONTRIBUTING.md`.

## Issue structure

- **Title:** Specific affected surface + observable problem or desired behavior.
- **Impact & scope:** Open with user/maintainer impact, then expected vs. actual behavior.
- **Minimal reproduction:** Starting state, numbered steps or exact command, frequency, and result.
- **Relevant environment only:** Debug vs. release build, app version/build or commit, macOS version, architecture, and provider/runtime when material (no full environment dumps). Include known-good / first-bad version when known.
- **Evidence:** Confirmed facts separated from hypotheses; include focused validation results.
- **Acceptance criteria:** Observable outcomes (not implementation instructions), plus regression coverage when appropriate. Keep scope/non-goals/risks only when actionable.

### Surface routing (do not guess fixes)

| Area | Path |
| --- | --- |
| Product feature or app-coupled UI | `Sources/RepoPrompt/Features/<Feature>` |
| App lifecycle, launch, composition | `Sources/RepoPrompt/App` |
| App-owned infrastructure | `Sources/RepoPrompt/Infrastructure/<Area>` |
| Shared UI / Design System | `Sources/RepoPromptDesignSystem` |
| Headless workspace / context / CodeMap / runtime / settings / VCS / FS | `Sources/RepoPromptWorkspaceCore`, `RepoPromptWorkspaceContext`, `RepoPromptCodeMapCore`, `RepoPromptDomainRuntime`, `RepoPromptSettingsCore`, `RepoPromptVCS`, `RepoPromptFileSystem`, `RepoPromptFoundation` |
| MCP CLI & server / wire protocol | `Sources/RepoPromptMCP` (entry shell), `Sources/RepoPromptMCPCore`, `Sources/RepoPromptMCPServer`, `Sources/RepoPromptShared/MCP` |
| Agent providers | Root adapters (`Sources/RepoPrompt*Provider*`) or nested `Packages/RepoPromptAgentProviders` |

## CE-specific evidence rules

- Distinguish the RepoPrompt CE app and `rpce-cli-debug` from production/non-CE `rp-cli` / `rp-cli-debug`. State which build reproduced the issue.
- Cite narrow, conductor-coordinated evidence when available: `make dev-test MODULE=<Target>Tests`, `make dev-test FILTER=<Suite>`, `make dev-provider-test`, `make dev-swift-build PRODUCT=RepoPrompt`, `make dev-swift-build PRODUCT=repoprompt-mcp`, or non-disruptive `make dev-smoke` (only if a CE debug app is already running).
- Include only bounded evidence (command + outcome, short redacted excerpt, counts, timings, hashes). Never paste full daemon logs, crash dumps, or raw provider traces.
- Treat DEBUG-only MCP diagnostics (`__repoprompt_debug_diagnostics`, diagnostic `app_settings`) as sensitive; never assume built-in redaction makes raw output publishable.
- Do not enable raw provider logging or launch/relaunch/stop a visible app merely to draft an issue.

## Redaction checklist (mandatory before showing or filing)

Remove or replace with `<redacted>` and repo-relative paths:
- PII (names, emails, usernames, account IDs);
- credentials, API keys, tokens, cookies, auth headers, signing data, secret-bearing CLI args;
- private prompts, transcripts, workspace/repo contents, filenames, or screenshots;
- absolute home/workspace paths, private hostnames, env dumps, and identifying session/window/context/run IDs;
- raw provider JSONL/events, full logs, crash reports, or generated diagnostic artifacts.

Re-check the exact final payload immediately before requesting filing approval. If key evidence cannot be safely redacted, ask the user for a publishable summary instead of filing.
