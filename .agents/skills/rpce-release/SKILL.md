---
name: rpce-release
description: Build local RepoPrompt CE release candidates or guide a maintainer through tagged production release publication and promotion. Use for `make dev-release-*`, local-production installs, `version.env` bumps, or GitHub Publish/Promote Release workflows. Do not use for ordinary debug builds (`make dev-build`) or PR merge orchestration (`rpce-merge-pr-batch`).
---

# RepoPrompt CE Release

Read [docs/releasing.md](../../../docs/releasing.md) before any production release action. Before every tag, commit, or push, run `rpce-contribution-check` and obtain explicit confirmation immediately before each destructive action or publication. Confirm before stopping or replacing a production app at any path and again before launching or relaunching it.

## 1. Contributor / verification candidate (secret-free)

Build and verify the universal (`arm64+x86_64`), ad-hoc-signed packaging candidate:

```bash
make dev-release-preflight
make dev-release-artifact
```

Report the ZIP, `SHA256SUMS`, and external artifact manifest written under `dist/`. State clearly that this artifact is ad-hoc signed, intended for packaging verification only, and **not distributable**.

## 2. Local-only self-signed production install

For host-native release-mode local testing signed by the user's own self-signed identity (not notarized, never uploaded or distributed):
- Double-click [Install RepoPrompt CE Local Production.command](../../../Install%20RepoPrompt%20CE%20Local%20Production.command) in Finder (requires Python 3), or
- Confirm the production install destination (`LOCAL_PRODUCTION_INSTALL_DIR` defaults to `/Applications`) and get approval before replacing the app with the following command.

```bash
CONFIRM_LOCAL_PRODUCTION_INSTALL=1 make dev-install-local-production
```

## 3. Maintainer production publish & promote

1. **Bump version & sync CLI:** Update `version.env` (increment `BUILD_NUMBER` monotonically from its current value), run `make release-sync-cli-version`, run the mandatory commit preflight, and commit the synced MCP CLI version before creating the release tag.
2. **Computer Use check:** Record the separately authorized [Computer Use release validation](../../../docs/releasing.md#computer-use-release-validation) result or explicitly mark it **not run** (debug success does not validate release companion compatibility).
3. **Verify repo gates:** Dispatch only from protected `main` with an existing pushed `v*` tag after confirming the `release` environment reviewer gate, `main` deployment restriction, immutable `v*` tag ruleset, and GitHub Release immutability on both source and updater repos.
4. **Publish draft:** Dispatch the **Publish Release** workflow (`release` environment secrets). Review the generated ZIP, DMG, `SHA256SUMS`, appcast, and artifact manifest, and require the secret-free exact-helper packaged roundtrip to pass.
5. **Promote:** Dispatch **Promote Release** for the same tag, supplying the SHA-256 digest of the reviewed source-draft `SHA256SUMS`. Promotion verifies and mirrors reviewed assets without rebuilding, enforces monotonic stable build numbers, and runs anonymous post-publish checks.
6. **Public updater smoke test:** Use the maintainer-only `Scripts/publish_public_update_test.sh` helper only when a maintainer explicitly requests public test publication. It publishes to the public artifact-only update repository and accepts only verified Developer ID signed, notarized ZIPs. See [docs/releasing.md](../../../docs/releasing.md).

Never paste private keys, provisioning profiles, certificate exports, tokens, or passwords into logs, issues, or chat.
