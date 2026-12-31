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
    version: str = "f" * 64,
    size: int = 1024 * 1024 * 100,
) -> dict:
    return {
        "id": cache_id,
        "key": key,
        "ref": ref,
        "version": version,
        "created_at": created_at,
        "size_in_bytes": size,
    }


def _build_key(family: str, fingerprint: str, commit: str, *, scope: str = "release-v2") -> str:
    return f"{family}-v1-swiftpm-{scope}-{fingerprint * 64}-{commit * 40}"


class CICachePruneTests(unittest.TestCase):
    def test_keeps_the_newest_seed_for_each_restore_prefix_and_cache_version(self) -> None:
        root = "root-debug-build"
        sentry = "sentry-swiftbuild"
        caches = [
            _entry(1, _build_key(root, "a", "1"), "2026-12-07T00:01:00Z"),
            _entry(2, _build_key(root, "a", "2"), "2026-12-07T02:00:00Z"),
            _entry(3, _build_key(root, "b", "3"), "2026-12-07T03:00:00Z"),
            _entry(4, _build_key(sentry, "c", "2"), "2026-12-07T02:30:00Z"),
            _entry(5, _build_key(sentry, "c", "3"), "2026-12-07T03:20:00Z"),
            _entry(6, _build_key(root, "a", "2"), "2026-12-07T02:10:00Z", version="e" * 64),
            # New ci-debug-v1 scope keys are pruned independently per restore prefix.
            _entry(8, _build_key(root, "d", "1", scope="ci-debug-v1"), "2026-12-07T01:00:00Z"),
            _entry(9, _build_key(root, "d", "2", scope="ci-debug-v1"), "2026-12-07T04:00:00Z"),
            # A paginated listing can surface the same cache after page boundaries shift.
            _entry(2, _build_key(root, "a", "2"), "2026-12-07T02:00:00Z"),
            # A different ref never supersedes a main seed, regardless of cache age.
            _entry(7, _build_key(root, "a", "4"), "2026-12-07T04:00:00Z", ref="refs/pull/2017/merge"),
        ]
        kept, to_delete = prune.plan_pruning(caches)
        self.assertEqual([c["id"] for c in kept], [9, 5, 3, 6, 2])
        self.assertEqual([c["id"] for c in to_delete], [4, 8, 1])

    def test_never_deletes_dependencies_legacy_or_unrecognized_keys(self) -> None:
        caches = [
            _entry(10, "support-repositories-v1-swiftpm-release-v2-" + "a" * 64, "2026-12-07T00:01:00Z"),
            _entry(11, "macOS-ARM64-swiftpm-binaries-v2-" + "b" * 64, "2026-12-07T00:01:00Z"),
            _entry(12, "macOS-ARM64-support-repositories-v2-" + "d" * 64, "2026-12-07T01:00:00Z"),
            _entry(13, "macOS-ARM64-swiftpm-binaries-v3-" + "d" * 64, "2026-12-07T01:00:00Z"),
            _entry(14, "release-candidate-swiftpm-v2-" + "d" * 64, "2026-12-07T01:00:00Z"),
            _entry(15, "root-debug-build-v1-unrecognized", "2026-12-07T01:00:00Z"),
        ]
        self.assertEqual(prune.plan_pruning(caches), ([], []))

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
