#!/usr/bin/env python3
"""Resolve an exact test suite filter to its owning app-free test target."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

from ci_app_test_runner import is_portable_filter

ROOT = Path(__file__).resolve().parent.parent
SUITE_DECLARATION = r'\b(?:class|struct|actor|enum)\s+{name}\b'
METHOD_DECLARATION = r'\bfunc\s+{name}\b'
DECL_NAME_PATTERN = re.compile(r'\b(?:class|struct|actor|enum|func)\s+([A-Za-z_][A-Za-z_0-9]*)')
EXACT_SELECTOR = re.compile(
    r'^(?:(?P<target>[A-Za-z_][A-Za-z_0-9]*Tests)\.)?(?P<suite>[A-Za-z_][A-Za-z_0-9]*)(?:/[A-Za-z_][A-Za-z_0-9]*)?$'
)
TARGET_PREFIX_SELECTOR = re.compile(
    r'^(?P<anchor>\^)?(?P<target>[A-Za-z_][A-Za-z_0-9]*Tests)(?P<sep>\\\.|\.)(?![?*{])(?P<rest>.+)$'
)
SUITE_METHOD_REGEX_SELECTOR = re.compile(
    r'^(?:\^)?(?:(?P<target>[A-Za-z_][A-Za-z_0-9]*Tests)(?:\\\.|\.))?'
    r'(?P<suite>[A-Za-z_][A-Za-z_0-9]*)(?:(?P<slash>/)(?![?*{])(?P<method>.+))?\$?$'
)
METHOD_ONLY_SELECTOR = re.compile(r'^(?:\^)?/?(?P<method>test[A-Za-z_0-9]+)\$?$')
METHOD_GROUP_SELECTOR = re.compile(r'^(?:\^)?/\((?P<group>test[A-Za-z_0-9]+(?:\|test[A-Za-z_0-9]+)*)\)\$?$')


def split_top_level_alternation(pattern: str) -> list[str] | None:
    """Split a regex on top-level `|` outside `(...)`, `[...]`, and escapes."""
    branches: list[str] = []
    start = 0
    depth = 0
    in_class = False
    index = 0
    while index < len(pattern):
        ch = pattern[index]
        if ch == '\\':
            if index + 1 >= len(pattern):
                return None
            index += 2
            continue
        if in_class:
            if ch == ']':
                in_class = False
        elif ch == '[':
            in_class = True
        elif ch == '(':
            depth += 1
        elif ch == ')':
            if depth == 0:
                return None
            depth -= 1
        elif ch == '|' and depth == 0:
            branches.append(pattern[start:index])
            start = index + 1
        index += 1
    if depth != 0 or in_class:
        return None
    branches.append(pattern[start:])
    return branches


def _unwrap_outer_group(pattern: str) -> str:
    """Unwrap redundant outer `(...)` when the opening `(` matches the final `)`."""
    while len(pattern) >= 2 and pattern[0] == '(' and pattern[-1] == ')':
        depth = 0
        in_class = False
        index = 0
        matches_end = False
        while index < len(pattern):
            ch = pattern[index]
            if ch == '\\':
                index += 2
                continue
            if in_class:
                if ch == ']':
                    in_class = False
            elif ch == '[':
                in_class = True
            elif ch == '(':
                depth += 1
            elif ch == ')':
                depth -= 1
                if depth == 0:
                    matches_end = index == len(pattern) - 1
                    break
            index += 1
        if not matches_end:
            break
        pattern = pattern[1:-1]
    return pattern


def _expand_leaf_branches(pattern: str) -> list[str] | None:
    """Recursively expand top-level alternations and wrapping groups into leaf branches."""
    pending = [pattern]
    leaves: list[str] = []
    while pending:
        current = _unwrap_outer_group(pending.pop())
        if not current:
            return None
        parts = split_top_level_alternation(current)
        if parts is None:
            return None
        if len(parts) > 1:
            if any(not part for part in parts):
                return None
            pending.extend(reversed(parts))
        else:
            leaves.append(current)
    return leaves


class _TestTargetIndex:
    """Lazy, per-call cache of test target sources so multi-branch filters read disk once."""

    def __init__(self, root: Path, catalog: dict) -> None:
        self.root = root
        self.catalog = catalog
        self._target_names = [
            name
            for name, entry in catalog['modules'].items()
            if entry['source_root'].startswith('Tests/') and name != 'RepoPromptTestSupport'
        ]
        self._texts: dict[str, list[str]] | None = None
        self._decl_names: dict[str, list[str]] | None = None

    @property
    def target_names(self) -> list[str]:
        return self._target_names

    def _ensure_loaded(self) -> None:
        if self._texts is not None:
            return
        texts: dict[str, list[str]] = {}
        for name in self._target_names:
            directory = self.root / self.catalog['modules'][name]['source_root']
            target_texts: list[str] = []
            for path in directory.rglob('*.swift') if directory.is_dir() else ():
                target_texts.append(path.read_text(encoding='utf-8', errors='replace'))
            texts[name] = target_texts
        self._texts = texts

    def texts_by_target(self) -> dict[str, list[str]]:
        self._ensure_loaded()
        assert self._texts is not None
        return self._texts

    def decl_names_by_target(self) -> dict[str, list[str]]:
        if self._decl_names is not None:
            return self._decl_names
        decls: dict[str, list[str]] = {}
        for name, target_texts in self.texts_by_target().items():
            names: list[str] = []
            for text in target_texts:
                names.extend(DECL_NAME_PATTERN.findall(text))
            decls[name] = names
        self._decl_names = decls
        return decls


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


def _target_prefix_is_exclusive(index: _TestTargetIndex, target: str, *, anchored: bool, escaped_dot: bool) -> bool:
    other_targets = [name for name in index.target_names if name != target]
    if anchored:
        if escaped_dot:
            return True
        return not any(other.startswith(target) for other in other_targets)
    if any(target in other for other in other_targets):
        return False
    for other, target_texts in index.texts_by_target().items():
        if other == target:
            continue
        for text in target_texts:
            if target not in text:
                continue
            if any(target in decl for decl in DECL_NAME_PATTERN.findall(text)):
                return False
    return True


def _resolve_suite_owner(
    index: _TestTargetIndex,
    suite: str,
    explicit_target: str | None,
    *,
    include_app_tests: bool,
) -> str | None:
    if explicit_target and not _is_routable_target(index.catalog, explicit_target, include_app_tests=include_app_tests):
        return None
    owners = set()
    possible = set()
    decl_regex = re.compile(SUITE_DECLARATION.format(name=re.escape(suite)))
    for name, target_texts in index.texts_by_target().items():
        # SwiftPM searches the entire test name. An exact suite declaration in
        # one target does not rule out a longer suite or method in another.
        if suite in name:
            possible.add(name)
        for text in target_texts:
            if suite not in text:
                continue
            possible.add(name)
            if decl_regex.search(text):
                owners.add(name)
                break
    if len(owners) > 1 and not include_app_tests and not explicit_target:
        raise ValueError(f'{suite} is declared in multiple test targets: {sorted(owners)}; specify MODULE=')
    if len(owners) != 1 or owners != possible:
        return None
    owner = next(iter(owners))
    if explicit_target and owner != explicit_target:
        return None
    return owner if _is_routable_target(index.catalog, owner, include_app_tests=include_app_tests) else None


def _resolve_method_owner(index: _TestTargetIndex, method: str, *, include_app_tests: bool) -> str | None:
    owners = set()
    possible = set()
    decl_regex = re.compile(METHOD_DECLARATION.format(name=re.escape(method)))
    for name, target_texts in index.texts_by_target().items():
        if method in name:
            possible.add(name)
        for text in target_texts:
            if method not in text:
                continue
            possible.add(name)
            if decl_regex.search(text):
                owners.add(name)
                break
    if len(owners) != 1 or owners != possible:
        return None
    owner = next(iter(owners))
    return owner if _is_routable_target(index.catalog, owner, include_app_tests=include_app_tests) else None


def _resolve_single_selector(
    index: _TestTargetIndex,
    selector: str,
    *,
    include_app_tests: bool,
) -> str | None:
    if not include_app_tests:
        match = EXACT_SELECTOR.fullmatch(selector)
        if not match:
            return None
        return _resolve_suite_owner(
            index,
            match.group('suite'),
            match.group('target'),
            include_app_tests=False,
        )

    # 1. Explicit target qualifier (e.g. `RepoPromptTests.(SuiteA|SuiteB)` or
    #    `^RepoPromptTests\.Suite/test(Foo|Bar)`): proves no other target matches.
    target_match = TARGET_PREFIX_SELECTOR.fullmatch(selector)
    if target_match:
        explicit_target = target_match.group('target')
        if _is_routable_target(index.catalog, explicit_target, include_app_tests=True) and _target_prefix_is_exclusive(
            index,
            explicit_target,
            anchored=bool(target_match.group('anchor')),
            escaped_dot=target_match.group('sep') == r'\.',
        ):
            return explicit_target

    # 2. Exact suite name with optional `/method` (exact or portable regex).
    suite_match = SUITE_METHOD_REGEX_SELECTOR.fullmatch(selector)
    if suite_match:
        owner = _resolve_suite_owner(
            index,
            suite_match.group('suite'),
            suite_match.group('target'),
            include_app_tests=True,
        )
        if owner is not None:
            return owner

    # 3. Bare test method name(s) (`testFoo` or `/(testFoo|testBar)`).
    method_match = METHOD_ONLY_SELECTOR.fullmatch(selector)
    if method_match:
        return _resolve_method_owner(index, method_match.group('method'), include_app_tests=True)

    group_match = METHOD_GROUP_SELECTOR.fullmatch(selector)
    if group_match:
        owners = set()
        for method in group_match.group('group').split('|'):
            owner = _resolve_method_owner(index, method, include_app_tests=True)
            if owner is None:
                return None
            owners.add(owner)
        return next(iter(owners)) if len(owners) == 1 else None

    return None


def resolve(root: Path, filter_value: str, *, include_app_tests: bool = False) -> str | None:
    """Resolve an exact suite, target-qualified, or single-target regex filter to its owning test target.

    When `include_app_tests` is False (legacy native-engine default), only
    app-free owning test targets are returned for exact `Suite[/test]` selectors.
    When True (Swift Build engine unified in `.build`), any single owning test
    target — including `RepoPromptTests`, target-prefixed groups like
    `RepoPromptTests.(SuiteA|SuiteB)`, `Suite/test(A|B)` method regexes, and
    single-target alternations — is returned so focused runs build only that
    `.xctest` product instead of all test bundles in the package.
    """
    catalog = json.loads((root / 'Scripts/modularization/modules.json').read_text(encoding='utf-8'))
    index = _TestTargetIndex(root, catalog)
    if not include_app_tests:
        return _resolve_single_selector(index, filter_value, include_app_tests=False)
    if not filter_value or not is_portable_filter(filter_value):
        return None
    branches = _expand_leaf_branches(filter_value)
    if not branches:
        return None
    resolved = set()
    for branch in branches:
        owner = _resolve_single_selector(index, branch, include_app_tests=True)
        if owner is None:
            return None
        resolved.add(owner)
    return next(iter(resolved)) if len(resolved) == 1 else None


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
