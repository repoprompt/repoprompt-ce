#!/usr/bin/env python3
"""Tests for SHA-256-verified build cache source timestamp preservation."""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import ci_build_cache_mtimes as mtimes


def git(root: Path, *args: str) -> None:
    subprocess.run(['git', *args], cwd=root, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


class BuildCacheMtimesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        git(self.root, 'init', '-q')
        git(self.root, 'config', 'user.email', 'test@example.invalid')
        git(self.root, 'config', 'user.name', 'Test')
        (self.root / 'Sources').mkdir()
        (self.root / 'Sources/A.swift').write_text('let a = 1\n', encoding='utf-8')
        (self.root / 'Sources/B.swift').write_text('let b = 2\n', encoding='utf-8')
        (self.root / 'Package.swift').write_text('// pkg\n', encoding='utf-8')
        git(self.root, 'add', '.')
        git(self.root, 'commit', '-qm', 'seed')

    def test_restore_applies_cached_mtime_only_when_sha256_matches(self) -> None:
        manifest = self.root / '.build/arm64-apple-macosx/debug/.ci-seed-mtimes.json'
        old_ns = 1_700_000_000_000_000_000
        for rel in ('Sources/A.swift', 'Sources/B.swift', 'Package.swift'):
            os.utime(self.root / rel, ns=(old_ns, old_ns))
        recorded = mtimes.record(self.root, manifest)
        self.assertEqual(set(recorded), {'Sources/A.swift', 'Sources/B.swift', 'Package.swift'})

        # Simulate a fresh PR checkout where every file receives a newer mtime,
        # B.swift is modified, and C.swift is newly added.
        fresh_ns = 1_750_000_000_000_000_000
        (self.root / 'Sources/B.swift').write_text('let b = 3\n', encoding='utf-8')
        (self.root / 'Sources/C.swift').write_text('let c = 4\n', encoding='utf-8')
        git(self.root, 'add', 'Sources/C.swift')
        for rel in ('Sources/A.swift', 'Sources/B.swift', 'Sources/C.swift', 'Package.swift'):
            os.utime(self.root / rel, ns=(fresh_ns, fresh_ns))

        restored, total, changed = mtimes.restore(self.root, manifest)
        self.assertEqual((restored, total, changed), (2, 4, 2))
        self.assertEqual((self.root / 'Sources/A.swift').stat().st_mtime_ns, old_ns)
        self.assertEqual((self.root / 'Package.swift').stat().st_mtime_ns, old_ns)
        self.assertEqual((self.root / 'Sources/B.swift').stat().st_mtime_ns, fresh_ns)
        self.assertEqual((self.root / 'Sources/C.swift').stat().st_mtime_ns, fresh_ns)

    def test_missing_or_corrupt_manifest_keeps_fresh_timestamps(self) -> None:
        fresh_ns = 1_750_000_000_000_000_000
        os.utime(self.root / 'Sources/A.swift', ns=(fresh_ns, fresh_ns))
        missing = self.root / 'nope.json'
        self.assertEqual(mtimes.restore(self.root, missing), (0, 0, 0))
        corrupt = self.root / 'corrupt.json'
        corrupt.write_text('{not json', encoding='utf-8')
        self.assertEqual(mtimes.restore(self.root, corrupt), (0, 0, 0))
        self.assertEqual((self.root / 'Sources/A.swift').stat().st_mtime_ns, fresh_ns)

    def test_extra_dirs_record_and_restore_checkouts_and_artifacts_without_git_metadata(self) -> None:
        manifest = self.root / '.build/swiftbuild/out/.ci-seed-mtimes.json'
        checkout_file = self.root / '.build/swiftbuild/checkouts/dep/Sources/Dep.swift'
        checkout_changed = self.root / '.build/swiftbuild/checkouts/dep/Sources/Changed.swift'
        checkout_git = self.root / '.build/swiftbuild/checkouts/dep/.git/HEAD'
        artifact_file = self.root / '.build/swiftbuild/artifacts/pkg/Lib.xcframework/Info.plist'
        for p, text in (
            (checkout_file, 'public let dep = 1\n'),
            (checkout_changed, 'public let changed = 1\n'),
            (checkout_git, 'ref: refs/heads/main\n'),
            (artifact_file, '<plist/>\n'),
        ):
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(text, encoding='utf-8')

        old_ns = 1_700_000_000_000_000_000
        for rel in (
            'Sources/A.swift',
            'Sources/B.swift',
            'Package.swift',
            '.build/swiftbuild/checkouts/dep/Sources/Dep.swift',
            '.build/swiftbuild/checkouts/dep/Sources/Changed.swift',
            '.build/swiftbuild/artifacts/pkg/Lib.xcframework/Info.plist',
        ):
            os.utime(self.root / rel, ns=(old_ns, old_ns))

        extra = ('.build/swiftbuild/checkouts', '.build/swiftbuild/artifacts')
        recorded = mtimes.record(self.root, manifest, extra_dirs=extra)
        self.assertIn('.build/swiftbuild/checkouts/dep/Sources/Dep.swift', recorded)
        self.assertIn('.build/swiftbuild/artifacts/pkg/Lib.xcframework/Info.plist', recorded)
        self.assertNotIn('.build/swiftbuild/checkouts/dep/.git/HEAD', recorded)

        fresh_ns = 1_760_000_000_000_000_000
        checkout_changed.write_text('public let changed = 2\n', encoding='utf-8')
        for p in (checkout_file, checkout_changed, checkout_git, artifact_file):
            os.utime(p, ns=(fresh_ns, fresh_ns))
        for rel in ('Sources/A.swift', 'Sources/B.swift', 'Package.swift'):
            os.utime(self.root / rel, ns=(fresh_ns, fresh_ns))

        restored, total, changed = mtimes.restore(self.root, manifest, extra_dirs=extra)
        self.assertEqual((restored, total, changed), (5, 6, 1))
        self.assertEqual(checkout_file.stat().st_mtime_ns, old_ns)
        self.assertEqual(artifact_file.stat().st_mtime_ns, old_ns)
        self.assertEqual(checkout_changed.stat().st_mtime_ns, fresh_ns)
        self.assertEqual(checkout_git.stat().st_mtime_ns, fresh_ns)

    def test_extra_dirs_rejects_parent_or_absolute_paths(self) -> None:
        manifest = self.root / 'manifest.json'
        for bad in ('../outside', '/tmp'):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                mtimes.record(self.root, manifest, extra_dirs=(bad,))


if __name__ == '__main__':
    unittest.main()
