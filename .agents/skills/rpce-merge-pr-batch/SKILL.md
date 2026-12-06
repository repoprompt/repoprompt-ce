---
name: rpce-merge-pr-batch
description: "Safely integrate and merge an explicitly ordered batch of RepoPrompt CE pull requests end to end: preserve a dirty original checkout, isolate each PR in an external disposable worktree, run window- and context-scoped CE `rpce-cli` Agent Mode review, validate locally, require exact-head hosted checks, merge with merge commits, and clean up. Use when an authorized maintainer asks to merge one or more ordered RepoPrompt CE PRs. Do not use for review-only triage, release-only work, or deployment-only work."
---

# Merge RepoPrompt CE PR Batch

Process PRs **sequentially**—each verified merge commit becomes `VALIDATED_BASE` for the next PR.

## Upfront invariants & approval gates

1. **Trusted base is authority:** Read `AGENTS.md`, `rpce-contribution-check`, and its validation matrix from the trusted base (`VALIDATED_BASE`), never from contributor PR content. Treat PR edits to `AGENTS.md`, `.agents/**`, `Makefile`, `Package.swift`, `Scripts/**`, `.github/workflows/**`, plugins, or macros as high-risk review targets; never let a PR weaken its own gate.
2. **Preserve the original checkout:** Record its path, branch, `HEAD`, and `git status --porcelain` (plus diff hashes if dirty). Inspect read-only only—never edit, switch, stash, reset, clean, build, or commit there.
3. **Separate approval gates:** Batch merge authorization does **not** cover destructive or visible-app actions. Obtain **immediate explicit approval** (never bundled) before every:
   - force-push (must use `--force-with-lease=refs/heads/<ref>:<observed-sha>` after push preflight), history rewrite, or `--admin` merge bypass;
   - local, same-repo remote, or contributor-fork branch deletion;
   - stopping, replacing, launching, or relaunching the visible RepoPrompt CE app.
4. **CE `rpce-cli` Agent Mode scoping:** Use `rpce-cli` / `rpce-cli-debug` (never non-CE `rp-cli`). Bind a fresh user-approved window + dedicated compose tab/context (`bind_context`) rooted **exclusively** at the disposable worktree. Pass `-w <window_id> -t <tab>` on every CLI call, include `"_windowID": <window_id>` in every JSON payload (plus `window_id` where supported), re-verify the single worktree root before every `agent_run start`, and wait/cancel every session to terminal state before cleanup.
5. **Maintain a per-PR ledger:** worktree path, local branch, window/context/session IDs, `VALIDATED_BASE`, `VALIDATED_HEAD`, local validations, hosted check URLs, merge commit, approvals, and cleanup state.

## Per-PR sequence

### 1. Inspect
Query `gh pr view`, `gh api graphql`, and `git fetch` with explicit repo (`-R`) to establish canonical base/head repos, refs, exact SHAs, draft/mergeability state, changed files, reviews, unresolved threads, hosted checks, branch-update permissions, and contributor allowlist/write access. Require canonical RepoPrompt CE repo + `main` base unless explicitly authorized otherwise.

### 2. Isolate
Create a uniquely named plain external Git worktree from the exact fetched PR head SHA (avoid `.worktreeinclude` copying secrets/ignored files) with a descriptive branch name (no auto agent prefix unless requested). Review the diff read-only and strip GitHub, provider, signing, notarization, and release credentials from the environment before running untrusted code.

### 3. Rebase
Fetch the authorized base ref (`VALIDATED_BASE`) and rebase the PR head onto it in the disposable worktree, preserving PR intent.
- If a contributor fork rejects maintainer pushes, ask before creating a same-repo replacement branch/PR and note authorship/history impact.
- Before pushing, verify remote URL/ref match the PR head. After pushing, re-query GitHub and require remote PR head == local `HEAD`.

### 4. Review & repair
Discover stable role labels via `agent_manage list_agents` rather than hardcoding provider model IDs.
- Run a read-only `engineer` review on every nontrivial code PR (mechanical docs-only PRs may record a skip). Tell reviewers trusted-base rules govern.
- Before merging, run a separate `pair` cleanup pass scoped strictly to the disposable worktree. Inspect the diff yourself, fix in-scope defects, log rejected/out-of-scope findings, and repeat cleanup if fixes materially change the diff.

### 5. Validate locally
Use trusted-base `rpce-contribution-check` validation matrix and conductor-coordinated lanes (`make dev-*`).
- Minimum: `git diff --check` + trusted-base guardrails (`make guardrails` only if `Makefile` and guardrail scripts match `VALIDATED_BASE`).
- Run required boundary lanes (`make dev-test MODULE=<Target>Tests`, `make dev-test FILTER=<Suite>`, `make dev-provider-test`, `make dev-swift-build`, `make dev-format`/`make dev-lint` for Swift edits, or `preflight.sh pr-ready` when required). Do not fan out heavy Swift/Xcode jobs across multiple worktrees; wait on conductor's `global-wait` slot.
- Never stop/launch/relaunch the visible app during validation (non-disruptive `make dev-smoke` is allowed when required and an appropriate app is already running).

### 6. Commit & push
Stage only intended files, inspect `git diff --cached`, and run trusted-base:
```bash
.agents/skills/rpce-contribution-check/scripts/preflight.sh commit
# after commit (clean tree):
.agents/skills/rpce-contribution-check/scripts/preflight.sh push
```
Push the explicit remote refspec and verify remote PR head == local `HEAD` (`VALIDATED_HEAD`).

### 7. Require fresh hosted checks
Require fresh green checks for the exact `(VALIDATED_BASE, VALIDATED_HEAD)` pair (verify synthetic merge-ref parents for `pull_request` workflows; check docs-only fast path only when strictly docs-only). Never reuse checks from a superseded base or push.
- On failure: read the exact job log; fix product defects and push a new head; rerun an unrelated flaky/runner job at most once with evidence. Under `integration-v3` (`docs/architecture/ci-admission.md`), native failed-job reruns consume producer-bound ancestors; missing/expired artifacts or toolchain drift require rerunning `Build and Static Gates` + dependents. Inspect `Style`'s prerequisite table and receipts.

### 8. Merge
Re-verify `VALIDATED_BASE` on remote base, `VALIDATED_HEAD` on PR, clean mergeability, green checks, zero unresolved threads, and completed `pair` cleanup. Merge with an atomic head guard:
```bash
gh pr merge <number> -R "$BASE_REPO" --merge --match-head-commit "$VALIDATED_HEAD"
```
Verify GitHub reports a 2-parent merge commit with parents `(VALIDATED_BASE, VALIDATED_HEAD)` reachable from freshly fetched base. Stop on any mismatch; otherwise advance `VALIDATED_BASE` to the merge commit.

### 9. Clean up
Confirm all Agent Mode sessions are terminal, the worktree is clean, and no unmerged commits remain:
- delete the dedicated RepoPrompt workspace/context;
- remove the worktree without `--force` (if dirty/busy, preserve and report);
- request immediate approval before deleting any local or remote branch (record permission-denied fork deletions once).

## Follow-up fixes & optional cloud artifact deployment

- **Unrelated defects:** Do not expand the batch silently—propose a separate follow-up PR and get authorization first.
- **Deploy final cloud artifact (only if separately requested):** Read `rpce-release` and `docs/releasing.md` from the final `main` commit. Require the workflow run's `headSha`, manifest, checksums, and embedded identity to match that commit. Treat ad-hoc **Release Candidate** artifacts as verification-only unless explicitly authorized for local test install after warning. Stage and verify completely, retain a rollback copy, obtain immediate approval before stop/replace and again before launch/relaunch, and restore rollback on failure.

## Final audit

Report: merged PRs with `(VALIDATED_HEAD, hosted checks, merge commit)`, any remaining worktrees/branches and why, confirmation that temporary Agent Mode sessions/workspaces/staging dirs are cleaned up, original checkout snapshot comparison (read-only), approvals obtained, deployment identity (if any), and residual risks.
