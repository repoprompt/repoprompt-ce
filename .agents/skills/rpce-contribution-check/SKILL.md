---
name: rpce-contribution-check
description: Validate RepoPrompt CE contributions before committing, pushing, or running destructive GitHub actions. Enforces staged-index and outgoing-range secret scanning, repository guardrails, clean push boundaries, and narrowest-first validation.
---

# RepoPrompt CE Contribution Check

Run the repository-local preflight before every commit and push. Follow `AGENTS.md` and prefer conductor (`make dev-*`) over direct `swift`/`xcodebuild` commands so concurrent agents do not collide.

## Before committing

1. Check `git status --short` and review the intended diff.
2. Stage only intended files (`git diff --cached --stat` and `git diff --cached`). Do not stage unignored local `docs/investigations/*.md` reports unless explicitly requested.
3. Run:

```bash
.agents/skills/rpce-contribution-check/scripts/preflight.sh commit
```

4. Rerun `commit` preflight after any staging change (including partial-staging edits). It scans materialized staged index blobs, not working-tree files, and runs `make guardrails`.
5. Keep secret values redacted in terminal output and summaries.

## Before pushing

1. Ensure the working tree is clean.
2. Run the mandatory push safety gate:

```bash
.agents/skills/rpce-contribution-check/scripts/preflight.sh push
```

3. Inspect the printed outgoing commit range. Default `push` checks whitespace, staged/outgoing secrets, guardrails, and clean worktree state—it does **not** run lint, tests, or builds.
4. Check [references/validation-matrix.md](references/validation-matrix.md) to verify required focused, `pr-ready`, release, or smoke evidence is recorded for the changed boundary.
5. Push only the intended current branch (`push` mode validates only the current branch against its upstream, or `origin/main` for a new topic branch—not tags, `--all`, `--mirror`, or arbitrary refspecs), then monitor the GitHub Actions run.

## Optional heavyweight PR-ready lane

Do **not** run `pr-ready` for routine changes — focused module/suite tests plus `make dev-lint` and hosted CI are sufficient. Use `pr-ready` only when explicitly requested or when changing shared test infrastructure, `Package.swift`, or cross-cutting boundaries:

```bash
.agents/skills/rpce-contribution-check/scripts/preflight.sh pr-ready
```

`pr-ready` reruns the push safety gate, then runs path-selected heavyweight lanes for the outgoing range (conductor/CI selftests, Swift lint, root/provider tests, product builds, generated Xcode workspace validation). If conductor reports `global-wait`, wait on the ticket instead of bypassing it with parallel direct builds.

## Confirmation gates

Obtain explicit user confirmation immediately before each of these actions.
- Force-push, rewrite history, delete a branch or fork, rotate credentials, publish a release, change tags or make another destructive GitHub change.
- Stop or replace a production app at any path. Confirm separately before launch or relaunch.

Launching or relaunching the local **debug** app (`make dev-run`, `make dev-smoke-launch`, `./conductor app relaunch`) does not require a separate approval gate when live testing calls for it; prefer non-disruptive `make dev-smoke` when an up-to-date debug app is already running.
