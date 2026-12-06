# Contributing to RepoPrompt CE

RepoPrompt CE is a community repository. The contribution gate keeps incoming
work manageable and gives maintainers room to review changes carefully.

## Contribution Gate

The issue gate automatically closes new issues from accounts without issue
approval. Maintainers may reopen worthwhile issues after review. Maintainers
triage pull requests using the contributor allowlist.

The issue gate reads [`.github/APPROVED_CONTRIBUTORS`](.github/APPROVED_CONTRIBUTORS).
The listed people opted in to publishing their GitHub handles.

- An `issue` entry keeps new issues open.
- A `pr` entry keeps new issues open and records pull request approval.

The allowlist does not grant repository access. Invitations and organization
membership are managed separately.

Maintainers may reply `lgtmi` on an issue to approve its author for future
issues, or `lgtm` to approve its author for future issues and pull requests.
Contributors may also propose ordinary reviewed changes to the tracked list.

## Before Submitting A Pull Request

Keep changes focused and explain what they do. AI-assisted work is welcome, but
you should understand the code you submit and be able to explain its behavior.

Do not check raw generated RP outputs into the repo; prompts, reviews,
investigations, analysis, designs, and reference dumps are working artifacts
unless deliberately distilled into durable docs. Local `docs/investigations/*.md`
reports stay unignored so RepoPrompt tooling can read them; do not stage or merge
them unless intentionally requested.

Run the smallest relevant coordinated validation commands from [`AGENTS.md`](AGENTS.md).
For every change, run the repository guardrails:

```bash
make guardrails
```

For Swift or style-sensitive changes, also run:

```bash
make dev-lint
```

Add focused `make dev-test FILTER=<SuiteName>` coverage for behavior changes. Use `.agents/skills/rpce-contribution-check/scripts/preflight.sh pr-ready` when you need computed-outgoing-range path-selected local PR-ready evidence.
When changing the Xcode generator, workflow wrapper, or generated scheme
contracts, also run:

```bash
make xcode-validate
```

Do not change release metadata, signing identities, bundle IDs, Sparkle keys, or
release channels unless a maintainer has explicitly requested it.

### Modularization PR Review Checklist

Before requesting review on any PR that adds or modifies Swift code, verify:

- [ ] **App-free module placement:** Does new non-UI logic live in an app-free SPM module (`RepoPromptAgentRuntime`, `RepoPromptWorkspaceContext`, `RepoPromptDomainRuntime`, `RepoPromptCodeMapCore`, `RepoPromptMCPServer`, etc.) instead of `Sources/RepoPrompt/`?
- [ ] **Owning module tests:** Do its unit tests live in the owning module's `*Tests` target instead of `Tests/RepoPromptTests` with `@testable import RepoPromptApp`?
- [ ] **Clean boundaries:** Does it add zero new wrong-way edges and zero new compatibility bridges?
