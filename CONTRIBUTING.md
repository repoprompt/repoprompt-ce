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

Keep changes focused, trace the owning architecture before editing, and fix root causes rather than patching symptoms. AI-assisted work is welcome, but you should understand the code you submit and be able to explain its behavior.

Do not check raw generated RP outputs into the repo; prompts, reviews,
investigations, analysis, designs, and reference dumps are working artifacts
unless deliberately distilled into durable docs. Local `docs/investigations/*.md`
reports stay unignored so RepoPrompt tooling can read them; do not stage or merge
them unless intentionally requested.

Validate at the narrowest relevant boundary from [`AGENTS.md`](AGENTS.md) — you do not need to run the full local test suite for routine PRs (hosted CI runs the full sharded suite):

```bash
make guardrails                               # repository/module boundary checks
make dev-lint                                 # for Swift changes
make dev-test MODULE=<Target>Tests            # for app-free modularized targets
make dev-test FILTER=<SuiteName>              # for focused app test suites
```

Run `make xcode-validate` when changing the Xcode generator, workflow wrapper, or generated scheme contracts. Use `.agents/skills/rpce-contribution-check/scripts/preflight.sh pr-ready` only for changes to shared test infrastructure, `Package.swift` or other cross-cutting code, or when explicitly requested.

Do not change release metadata, signing identities, bundle IDs, Sparkle keys, or
release channels unless a maintainer has explicitly requested it.

### Modularization PR Review Checklist

Before requesting review on any PR that adds or modifies Swift code, verify:

- [ ] Place reusable non-UI logic in its owning app-free SPM module. Use the App target for app-specific product flow, platform integration, and composition.
- [ ] Put app-free unit tests in the owning module's `*Tests` target. Use `Tests/RepoPromptTests` for coverage that exercises App behavior.
- [ ] Check that the change adds zero new wrong-way edges and zero new compatibility bridges.
