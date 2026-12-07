#!/usr/bin/env python3
"""Unit and workflow contract tests for main-branch CI build cache pruning."""

from __future__ import annotations

from pathlib import Path
import unittest

import ci_cache_prune as prune


def _entry(
    cache_id: int,
    key: str,
    created_at: str,
    *,
    ref: str = "refs/heads/main",
    size: int = 1024 * 1024 * 100,
) -> dict:
    return {
        "id": cache_id,
        "key": key,
        "ref": ref,
        "created_at": created_at,
        "size_in_bytes": size,
    }


class CICachePruneTests(unittest.TestCase):
    def test_keeps_newest_seed_per_family_and_prunes_older_main_duplicates(self) -> None:
        caches = [
            _entry(1, "root-debug-build-v1-k-sha1", "2026-12-07T00:01:00Z"),
            _entry(2, "root-debug-build-v1-k-sha2", "2026-12-07T02:00:00Z"),
            _entry(3, "root-debug-build-v1-k-sha3", "2026-12-07T03:00:00Z"),
            _entry(4, "sentry-swiftbuild-v1-k-sha2", "2026-12-07T02:30:00Z"),
            _entry(5, "sentry-swiftbuild-v1-k-sha3", "2026-12-07T03:20:00Z"),
            # Non-main ref and unknown/release caches must never be deleted.
            _entry(6, "root-debug-build-v1-k-pr", "2026-12-07T01:00:00Z", ref="refs/pull/2017/merge"),
            _entry(7, "release-candidate-swiftpm-v2-abc", "2026-12-06T00:00:00Z"),
        ]
        kept, to_delete = prune.plan_pruning(caches)
        self.assertEqual([c["id"] for c in kept], [3, 5])
        self.assertEqual([c["id"] for c in to_delete], [2, 1, 4])

    def test_legacy_caches_only_pruned_once_replacement_version_exists(self) -> None:
        before_migration = [
            _entry(10, "support-repositories-v1-swiftpm-release-v2-aaa", "2026-12-07T00:00:00Z"),
            _entry(11, "macOS-ARM64-swiftpm-binaries-v2-bbb", "2026-12-07T00:00:00Z"),
        ]
        kept, to_delete = prune.plan_pruning(before_migration)
        self.assertEqual([c["id"] for c in kept], [10, 11])
        self.assertEqual(to_delete, [])

        after_migration = before_migration + [
            _entry(12, "macOS-ARM64-support-repositories-v2-ccc", "2026-12-07T04:00:00Z"),
            _entry(13, "macOS-ARM64-swiftpm-binaries-v3-ddd", "2026-12-07T04:00:00Z"),
        ]
        kept, to_delete = prune.plan_pruning(after_migration)
        self.assertEqual([c["id"] for c in kept], [12, 13])
        self.assertEqual([c["id"] for c in to_delete], [10, 11])

    def test_delete_treats_404_as_already_evicted(self) -> None:
        calls: list[tuple[str, str]] = []

        def fake_requester(method: str, url: str, _token: str):
            calls.append((method, url))
            return (404, None) if url.endswith("/99") else (204, None)

        self.assertTrue(prune.delete_cache("owner/repo", 42, "tok", requester=fake_requester))
        self.assertFalse(prune.delete_cache("owner/repo", 99, "tok", requester=fake_requester))
        self.assertEqual(len(calls), 2)

    def test_ci_recovery_workflow_scopes_pruning_to_successful_main_pushes(self) -> None:
        workflow = (Path(__file__).resolve().parent.parent / ".github/workflows/ci-recovery.yml").read_text()
        self.assertIn("\n  prune-build-caches:\n", workflow)
        prune_job = workflow.split("\n  prune-build-caches:\n", 1)[1]
        self.assertIn("github.event.workflow_run.event == 'push'", prune_job)
        self.assertIn("github.event.workflow_run.head_branch == 'main'", prune_job)
        self.assertIn("github.event.workflow_run.conclusion == 'success'", prune_job)
        self.assertIn("ref: ${{ github.sha }}", prune_job)
        self.assertIn("sparse-checkout: Scripts/ci_cache_prune.py", prune_job)
        self.assertIn("python3 Scripts/ci_cache_prune.py", prune_job)


if __name__ == "__main__":
    unittest.main()
