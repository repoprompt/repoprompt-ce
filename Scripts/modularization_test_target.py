#!/usr/bin/env python3
"""Resolve an exact test suite filter to its owning app-free test target."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SUITE_DECLARATION = r'\b(?:class|struct|actor|enum)\s+{name}\b'
EXACT_SELECTOR = re.compile(
    r'^(?:(?P<target>[A-Za-z_][A-Za-z_0-9]*Tests)\.)?(?P<suite>[A-Za-z_][A-Za-z_0-9]*)(?:/[A-Za-z_][A-Za-z_0-9]*)?$'
)


def _is_routable_target(catalog: dict, owner: str, *, include_app_tests: bool) -> bool:
    modules = catalog['modules']
    entry = modules.get(owner)
    if not entry or not entry['source_root'].startswith('Tests/') or owner == 'RepoPromptTestSupport':
        return False
    if include_app_tests:
        return True
    production = next(
        (item for item in modules.values() if item.get('test_target') == owner), None
    )
    return bool(production and production.get('app_free_tests'))


def _resolve_single_selector(root: Path, catalog: dict, selector: str, *, include_app_tests: bool) -> str | None:
    match = EXACT_SELECTOR.fullmatch(selector)
    if not match:
        return None
    explicit_target = match.group('target')
    suite = match.group('suite')
    if explicit_target and not _is_routable_target(catalog, explicit_target, include_app_tests=include_app_tests):
        return None
    owners = set()
    possible = set()
    for name, entry in catalog['modules'].items():
        if not entry['source_root'].startswith('Tests/') or name == 'RepoPromptTestSupport':
            continue
        # SwiftPM searches the entire test name. An exact suite declaration in
        # one target does not rule out a longer suite or method in another.
        if suite in name:
            possible.add(name)
        directory = root / entry['source_root']
        for path in directory.rglob('*.swift') if directory.is_dir() else ():
            text = path.read_text(encoding='utf-8', errors='replace')
            if suite not in text:
                continue
            possible.add(name)
            if re.search(SUITE_DECLARATION.format(name=re.escape(suite)), text):
                owners.add(name)
                break
    if len(owners) > 1 and not include_app_tests and not explicit_target:
        raise ValueError(f'{suite} is declared in multiple test targets: {sorted(owners)}; specify MODULE=')
    if len(owners) != 1 or owners != possible:
        return None
    owner = next(iter(owners))
    if explicit_target and owner != explicit_target:
        return None
    return owner if _is_routable_target(catalog, owner, include_app_tests=include_app_tests) else None


def resolve(root: Path, filter_value: str, *, include_app_tests: bool = False) -> str | None:
    """Resolve an exact suite or alternation filter to a single owning test target.

    When `include_app_tests` is False (legacy native-engine default), only
    app-free owning test targets are returned. When True (Swift Build engine
    unified in `.build`), any single owning test target — including
    `RepoPromptTests` — is returned so focused runs build only that `.xctest`
    product instead of all test bundles in the package.
    """
    catalog = json.loads((root / 'Scripts/modularization/modules.json').read_text(encoding='utf-8'))
    if '|' in filter_value and include_app_tests:
        branches = filter_value.split('|')
        if not branches or any(not b for b in branches):
            return None
        resolved = set()
        for branch in branches:
            owner = _resolve_single_selector(root, catalog, branch, include_app_tests=True)
            if owner is None:
                return None
            resolved.add(owner)
        return next(iter(resolved)) if len(resolved) == 1 else None
    return _resolve_single_selector(root, catalog, filter_value, include_app_tests=include_app_tests)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('filter')
    parser.add_argument('--root', type=Path, default=ROOT)
    args = parser.parse_args()
    try:
        print(resolve(args.root.resolve(), args.filter) or '')
    except ValueError as error:
        print(f'test target resolution: {error}', file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
