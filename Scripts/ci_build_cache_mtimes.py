#!/usr/bin/env python3
"""Content-addressed source timestamp preservation for incremental CI build caches.

When a fresh GitHub Actions runner checks out a PR, every file receives a fresh
mtime (now). Restoring a main-seeded SwiftPM build cache without matching mtimes
causes swift-driver to recompile unchanged files.

This helper records (sha256, mtime_ns) for tracked and resolved build inputs when main seeds
a cache, and on PR cache hits restores the cached mtime ONLY for files whose
SHA-256 matches byte-for-byte. A changed file extracted with its original
timestamp gets a fresh one so the build system can see it changed.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

TRACKED_PREFIXES = (
    'Package.swift',
    'Package.resolved',
    'Sources/',
    'Tests/',
    'Packages/',
    'Vendor/',
    'Spikes/',
    'Resources/',
)


def tracked_input_paths(root: Path) -> list[str]:
    raw = subprocess.check_output(
        ['git', 'ls-files', '-z', '--', *TRACKED_PREFIXES],
        cwd=root,
    )
    return [os.fsdecode(p) for p in raw.split(b'\0') if p]


def extra_dir_input_paths(root: Path, extra_dirs: tuple[str, ...] | list[str]) -> list[str]:
    """Return sorted relative file paths under extra_dirs, skipping .git metadata and symlinks."""
    resolved_root = root.resolve()
    paths: list[str] = []
    for raw_dir in extra_dirs:
        rel_dir = Path(raw_dir)
        if not rel_dir.parts or rel_dir.is_absolute() or '..' in rel_dir.parts:
            raise ValueError(f'extra dir must be a relative path inside root: {raw_dir!r}')
        # followlinks=False only protects children. Skip links in the starting path too.
        base = resolved_root / rel_dir
        if '.git' in rel_dir.parts or base.resolve() != base or not base.is_dir():
            continue
        for current, dirs, files in os.walk(base, followlinks=False):
            dirs[:] = sorted(d for d in dirs if d != '.git' and not (Path(current) / d).is_symlink())
            for name in sorted(files):
                candidate = Path(current) / name
                if name == '.git' or candidate.is_symlink() or not candidate.is_file():
                    continue
                paths.append(candidate.relative_to(resolved_root).as_posix())
    return paths


def all_input_paths(root: Path, extra_dirs: tuple[str, ...] | list[str] = ()) -> list[str]:
    seen: set[str] = set()
    ordered: list[str] = []
    for rel in (*tracked_input_paths(root), *extra_dir_input_paths(root, extra_dirs)):
        if rel not in seen:
            seen.add(rel)
            ordered.append(rel)
    return ordered


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 18), b''):
            digest.update(chunk)
    return digest.hexdigest()


def record(root: Path, output: Path, *, extra_dirs: tuple[str, ...] | list[str] = ()) -> dict[str, list[object]]:
    entries: dict[str, list[object]] = {}
    for rel in all_input_paths(root, extra_dirs):
        path = root / rel
        if not path.is_file() or path.is_symlink():
            continue
        stat = path.stat()
        entries[rel] = [file_sha256(path), stat.st_mtime_ns]
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps({'schema': 1, 'files': entries}, sort_keys=True) + '\n', encoding='utf-8')
    return entries


def restore(root: Path, manifest_path: Path, *, extra_dirs: tuple[str, ...] | list[str] = ()) -> tuple[int, int, int]:
    if not manifest_path.is_file():
        print(f'Build cache mtime manifest absent at {manifest_path}; keeping fresh checkout timestamps.', flush=True)
        return 0, 0, 0
    try:
        payload = json.loads(manifest_path.read_text(encoding='utf-8'))
    except (OSError, json.JSONDecodeError) as error:
        print(f'::warning::Could not parse {manifest_path}: {error}; keeping fresh checkout timestamps.', flush=True)
        return 0, 0, 0
    if not isinstance(payload, dict) or payload.get('schema') != 1 or not isinstance(payload.get('files'), dict):
        print(f'::warning::Unsupported mtime manifest schema in {manifest_path}; keeping fresh checkout timestamps.', flush=True)
        return 0, 0, 0

    recorded: dict[str, object] = payload['files']
    restored = 0
    changed = 0
    total = 0
    for rel in all_input_paths(root, extra_dirs):
        path = root / rel
        if not path.is_file() or path.is_symlink():
            continue
        total += 1
        entry = recorded.get(rel)
        valid_entry = (
            isinstance(entry, list)
            and len(entry) == 2
            and isinstance(entry[0], str)
            and type(entry[1]) is int
            and entry[1] > 0
        )
        if not valid_entry:
            changed += 1
            continue
        current = path.stat()
        if file_sha256(path) == entry[0]:
            if current.st_mtime_ns != entry[1]:
                os.utime(path, ns=(current.st_atime_ns, entry[1]), follow_symlinks=False)
            restored += 1
        else:
            # Archives can preserve the exact timestamp even when bytes have changed.
            if current.st_mtime_ns == entry[1]:
                os.utime(path, follow_symlinks=False)
                if path.stat().st_mtime_ns == entry[1]:
                    raise RuntimeError(f'Changed build input still has the cached timestamp: {rel}')
            changed += 1
    print(
        f'Build cache mtimes: restored {restored}/{total} unchanged files; {changed} modified/new files.',
        flush=True,
    )
    return restored, total, changed


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    rec = sub.add_parser('record')
    rec.add_argument('--root', type=Path, default=Path.cwd())
    rec.add_argument('--output', type=Path, required=True)
    rec.add_argument('--extra-dir', action='append', default=[], dest='extra_dirs')
    res = sub.add_parser('restore')
    res.add_argument('--root', type=Path, default=Path.cwd())
    res.add_argument('--input', dest='manifest', type=Path, required=True)
    res.add_argument('--extra-dir', action='append', default=[], dest='extra_dirs')
    args = parser.parse_args()
    root = args.root.resolve()
    if args.command == 'record':
        entries = record(root, args.output, extra_dirs=args.extra_dirs)
        print(f'Recorded {len(entries)} build-input timestamps to {args.output}', flush=True)
    else:
        restore(root, args.manifest, extra_dirs=args.extra_dirs)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
