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


if __name__ == '__main__':
    unittest.main()
