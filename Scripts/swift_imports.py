#!/usr/bin/env python3
"""Scan first-party Swift imports, including attributed and scoped imports."""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# Mask non-code text before matching; whitespace from comments is legal between
# an import attribute/access modifier and `import` (including across lines).
_IMPORT_ATTRIBUTE = re.compile(r'@([A-Za-z_]\w*)(?:\([^)]*\))?')
IMPORT = re.compile(
    rf'(?:^|;)[ \t]*(?P<modifiers>(?:(?:{_IMPORT_ATTRIBUTE.pattern}|'
    r'(?:public|internal|private|fileprivate|package))\s+)*)'
    r'import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?'
    r'(?:`(?P<quoted_module>[A-Za-z_]\w*)`|(?P<module>[A-Za-z_]\w*)\b)',
    re.M,
)
UI_MODULES = frozenset({'AppKit', 'SwiftUI'})
SPECIAL = re.compile(r'[/#"]')
INTERPOLATION_SPECIAL = re.compile(r'[/#"()]')


class SwiftImportScanError(ValueError):
    """A lexical construct could not be safely classified."""


def mask_non_code(source: str, *, preserve_interpolations: bool = False) -> str:
    """Replace Swift comments, strings, and raw regex literals with whitespace.

    Preserve newlines and all code offsets so import locations remain accurate.
    Optionally retain executable expressions inside string interpolations.
    Unterminated constructs fail closed instead of returning a partial scan.
    """
    masked = list(source)
    length = len(source)

    def blank(start: int, end: int) -> None:
        for position in range(start, end):
            if source[position] != '\n':
                masked[position] = ' '

    def quoted_end(start: int, quote_at: int, hashes: int, opener: str) -> int:
        terminator = opener + '#' * hashes
        escape = '\\' + '#' * hashes
        segment = start
        position = quote_at + len(opener)
        while position < length:
            if source.startswith(escape, position):
                position += len(escape)
                if opener != '/' and source.startswith('(', position):
                    if preserve_interpolations:
                        blank(segment, position)
                    position = interpolation_end(position)
                    if preserve_interpolations:
                        segment = position
                elif position < length:
                    position += 1
                continue
            if source.startswith(terminator, position):
                blank(segment, position + len(terminator))
                return position + len(terminator)
            position += 1
        raise SwiftImportScanError(f'unterminated string or raw regex at offset {start}')

    def interpolation_end(start: int) -> int:
        depth = 1
        position = start + 1
        while match := INTERPOLATION_SPECIAL.search(source, position):
            position = match.start()
            end = non_code_end(position)
            if end is not None:
                position = end
                continue
            if source[position] == '(':
                depth += 1
            elif source[position] == ')':
                depth -= 1
                if depth == 0:
                    return position + 1
            position += 1
        raise SwiftImportScanError(f'unterminated string interpolation at offset {start}')

    def non_code_end(start: int) -> int | None:
        if source.startswith('//', start):
            end = source.find('\n', start)
            if end < 0:
                end = length
            blank(start, end)
            return end
        if source.startswith('/*', start):
            depth = 1
            position = start + 2
            while position < length and depth:
                if source.startswith('/*', position):
                    depth += 1
                    position += 2
                elif source.startswith('*/', position):
                    depth -= 1
                    position += 2
                else:
                    position += 1
            if depth:
                raise SwiftImportScanError(f'unterminated block comment at offset {start}')
            blank(start, position)
            return position
        hashes = 0
        while start + hashes < length and source[start + hashes] == '#':
            hashes += 1
        quote_at = start + hashes
        if quote_at < length and source[quote_at] == '"':
            opener = '"""' if source.startswith('"""', quote_at) else '"'
            return quoted_end(start, quote_at, hashes, opener)
        if hashes and quote_at < length and source[quote_at] == '/':
            return quoted_end(start, quote_at, hashes, '/')
        return None

    position = 0
    while match := SPECIAL.search(source, position):
        start = match.start()
        end = non_code_end(start)
        if end is None:
            position = start + 1
        else:
            position = end
    return ''.join(masked)


def strip_bom(source: str) -> str:
    """swiftc accepts a leading UTF-8 BOM; strip it so imports after it stay visible."""
    return source[1:] if source.startswith('\ufeff') else source


def scan_imports(source: str, *, attribute: str | None = None) -> list[tuple[int, str]]:
    source = strip_bom(source)
    masked = mask_non_code(source)
    imports = []
    for match in IMPORT.finditer(masked):
        if attribute is not None and attribute not in _IMPORT_ATTRIBUTE.findall(match['modifiers']):
            continue
        module_group = 'quoted_module' if match['quoted_module'] else 'module'
        line = source.count('\n', 0, match.start(module_group)) + 1
        imports.append((line, match[module_group]))
    return imports


def imported_modules(source: str, *, attribute: str | None = None) -> list[str]:
    return [module for _, module in scan_imports(source, attribute=attribute)]


def sources_import_module(root: Path, module: str) -> bool:
    """Fail closed when a test source cannot be read or classified."""
    for path in root.rglob('*.swift'):
        try:
            if module in imported_modules(path.read_text(encoding='utf-8')):
                return True
        except (OSError, UnicodeError, SwiftImportScanError):
            return True
    return False


def forbidden_ui_imports(roots: list[Path]) -> list[str]:
    violations = []
    for root in roots:
        if not root.is_dir():
            continue
        for path in sorted(root.rglob('*.swift')):
            source = path.read_text(encoding='utf-8', errors='replace')
            try:
                imports = scan_imports(source)
            except SwiftImportScanError as error:
                raise SwiftImportScanError(f'{path}: {error}') from error
            lines = source.splitlines()
            for number, module in imports:
                if module in UI_MODULES:
                    violations.append(f'{path}:{number}: {lines[number - 1].strip()}')
    return violations


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--forbid-ui', action='store_true', required=True)
    parser.add_argument('roots', nargs='+', type=Path)
    args = parser.parse_args()
    try:
        violations = forbidden_ui_imports(args.roots)
    except SwiftImportScanError as error:
        print(f'import scan failed closed: {error}', file=sys.stderr)
        return 2
    for violation in violations:
        print(violation)
    return 1 if violations else 0


if __name__ == '__main__':
    raise SystemExit(main())
