#!/usr/bin/env python3
"""Guardrails for non-UI core SwiftPM modules.

Enforces three invariants across every non-UI app-free core module (plus RepoPromptShared)
declared in Scripts/modularization/modules.json:
1. Hard zero ban on `import AppKit` and `import SwiftUI`.
2. Per-module AND per-file ceiling ratchets (defaulting to 0 for any unlisted module,
   unlisted/new file, or unlisted rule) for Apple-UI/platform/global-state/blocking leaks
   and fake-modularization backdoors:
   - `import Combine`
   - `import CoreGraphics`
   - `import UniformTypeIdentifiers`
   - `import Security`
   - `UserDefaults.standard`
   - `Bundle.main`
   - `DispatchSemaphore`
   - `@MainActor`
   - `type_erased_storage` (stored `AnyObject` escape-hatch properties)
   - `closure_bag_struct` (structs with > 8 direct stored function-typed properties)

Usage:
  core_module_purity_guardrails.py report [--root DIR] [--details]
  core_module_purity_guardrails.py check  [--root DIR] [--baseline FILE]
  core_module_purity_guardrails.py update [--root DIR] [--baseline FILE] [--allow-regression]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Dict, List, Mapping, Optional, Sequence, Tuple

from modularization_metrics import swift_files
from swift_imports import SwiftImportScanError, UI_MODULES, mask_non_code, scan_imports, strip_bom

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_ROOT = SCRIPT_DIR.parent
DEFAULT_MODULES = Path("Scripts/modularization/modules.json")
DEFAULT_BASELINE = Path("docs/migrations/build-modularization/core-purity-ratchets.json")

UI_ALLOWED_MODULES = frozenset({"RepoPromptDesignSystem", "RepoPromptSettingsUI"})
ALWAYS_AUDITED_MODULES = frozenset({"RepoPromptShared"})

IMPORT_RULES: Mapping[str, str] = {
    "import_combine": "Combine",
    "import_core_graphics": "CoreGraphics",
    "import_uniform_type_identifiers": "UniformTypeIdentifiers",
    "import_security": "Security",
}

CLOSURE_BAG_MAX_PROPERTIES = 8

PATTERN_RULES: Mapping[str, re.Pattern[str]] = {
    "userdefaults_standard": re.compile(r"\bUserDefaults`?\s*\.\s*`?standard\b"),
    "bundle_main": re.compile(r"\bBundle`?\s*\.\s*`?main\b"),
    "dispatch_semaphore": re.compile(r"\bDispatchSemaphore\b"),
    "main_actor": re.compile(r"@\s*`?MainActor\b"),
    "type_erased_storage": re.compile(
        r"^[ \t]*(?:@[\w.]+(?:\([^)\n]*\))?[ \t]+)*"
        r"(?:(?:public|package|internal|private|fileprivate|weak|unowned|nonisolated(?:\(unsafe\))?)[ \t]+)*"
        r"(?:var|let)[ \t]+[A-Za-z_]\w*[ \t]*:[ \t]*(?:\[)?\bAnyObject\b[?!\]]*"
        r"(?:[ \t]*(?:=|\{\s*(?:willSet|didSet)\b)|[ \t]*$)",
        re.M,
    ),
}

STRUCTURAL_RULES: Tuple[str, ...] = ("closure_bag_struct",)

ALL_RULES: Tuple[str, ...] = tuple(IMPORT_RULES.keys()) + tuple(PATTERN_RULES.keys()) + STRUCTURAL_RULES

_STRUCT_DECL = re.compile(
    r"(?:^|\n)[ \t]*(?:@[\w.]+(?:\([^)\n]*\))?[ \t]+)*"
    r"(?:(?:public|package|internal|private|fileprivate|final|indirect|nonisolated)[ \t]+)*"
    r"struct[ \t]+([A-Za-z_]\w*)[^{;\n]*\{"
)
_CLOSURE_STORED_PROP = re.compile(
    r"^[ \t]*(?:@[\w.]+(?:\([^)\n]*\))?[ \t]+)*"
    r"(?:(?:public|package|internal|private|fileprivate|nonisolated(?:\(unsafe\))?)[ \t]+)*"
    r"(?:let|var)[ \t]+[A-Za-z_]\w*[ \t]*:[^\n{=]*->",
    re.M,
)


def _strip_nested_braces(body: str) -> str:
    """Keep only direct members inside a declaration body by dropping nested `{...}` blocks."""
    out: List[str] = []
    depth = 0
    for ch in body:
        if ch == "{":
            depth += 1
            if depth == 1:
                out.append("{")
        elif ch == "}":
            if depth == 1:
                out.append("}")
            if depth > 0:
                depth -= 1
        elif depth == 0 or ch == "\n":
            out.append(ch)
    return "".join(out)


def find_closure_bag_structs(masked: str, stripped: str) -> List[Tuple[int, str, int]]:
    """Return `(line_no, struct_name, closure_prop_count)` for structs exceeding CLOSURE_BAG_MAX_PROPERTIES."""
    hits: List[Tuple[int, str, int]] = []
    length = len(masked)
    for match in _STRUCT_DECL.finditer(masked):
        name = match.group(1)
        open_brace = match.end() - 1
        depth = 0
        close_brace = -1
        for idx in range(open_brace, length):
            ch = masked[idx]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    close_brace = idx
                    break
        if close_brace == -1:
            continue
        direct_body = _strip_nested_braces(masked[open_brace + 1 : close_brace])
        prop_count = len(_CLOSURE_STORED_PROP.findall(direct_body))
        if prop_count > CLOSURE_BAG_MAX_PROPERTIES:
            line_no = stripped.count("\n", 0, match.start(1)) + 1
            hits.append((line_no, name, prop_count))
    return hits


def audited_modules(root: Path, modules_file: Path = DEFAULT_MODULES) -> Dict[str, Path]:
    catalog = json.loads((root / modules_file).read_text(encoding="utf-8"))
    modules = catalog["modules"]
    result: Dict[str, Path] = {}
    for name, entry in sorted(modules.items()):
        source_root = entry.get("source_root", "")
        if not source_root.startswith("Sources/"):
            continue
        if name in UI_ALLOWED_MODULES:
            continue
        if entry.get("app_free_tests") or name in ALWAYS_AUDITED_MODULES:
            result[name] = root / source_root
    if not result:
        raise SwiftImportScanError("no core modules selected for audit")
    return result


def collect_with_files(
    root: Path,
    modules_file: Path = DEFAULT_MODULES,
) -> Tuple[
    List[str],
    Dict[str, Dict[str, int]],
    Dict[str, Dict[str, int]],
    Dict[str, Dict[str, List[str]]],
]:
    """Scan all audited core modules.

    Returns (ui_import_violations, non_zero_counts_by_module, non_zero_counts_by_file, hit_files_by_module_rule).
    """
    ui_violations: List[str] = []
    counts: Dict[str, Dict[str, int]] = {}
    file_counts: Dict[str, Dict[str, int]] = {}
    details: Dict[str, Dict[str, List[str]]] = {}

    for module_name, module_dir in audited_modules(root, modules_file).items():
        module_counts: Dict[str, int] = {rule: 0 for rule in ALL_RULES}
        module_details: Dict[str, List[str]] = {rule: [] for rule in ALL_RULES}

        files = swift_files(module_dir)
        if not files:
            raise SwiftImportScanError(f"{module_name}: no Swift sources found in {module_dir}")
        for path in files:
            rel = path.relative_to(root).as_posix()
            raw = path.read_text(encoding="utf-8")
            stripped = strip_bom(raw)
            try:
                imports = scan_imports(stripped)
                masked = mask_non_code(stripped, preserve_interpolations=True)
            except SwiftImportScanError as error:
                raise SwiftImportScanError(f"{rel}: {error}") from error

            per_file: Dict[str, int] = {rule: 0 for rule in ALL_RULES}
            lines = stripped.splitlines()
            for line_no, imported in imports:
                if imported in UI_MODULES:
                    ui_violations.append(f"{module_name}: {rel}:{line_no}: {lines[line_no - 1].strip()}")
                for rule, target_module in IMPORT_RULES.items():
                    if imported == target_module:
                        module_counts[rule] += 1
                        per_file[rule] += 1
                        module_details[rule].append(f"{rel}:{line_no}")

            for rule, pattern in PATTERN_RULES.items():
                matches = list(pattern.finditer(masked))
                if matches:
                    module_counts[rule] += len(matches)
                    per_file[rule] += len(matches)
                    for match in matches:
                        line_no = stripped.count("\n", 0, match.start()) + 1
                        module_details[rule].append(f"{rel}:{line_no}")

            bag_hits = find_closure_bag_structs(masked, stripped)
            if bag_hits:
                module_counts["closure_bag_struct"] += len(bag_hits)
                per_file["closure_bag_struct"] += len(bag_hits)
                for line_no, struct_name, prop_count in bag_hits:
                    module_details["closure_bag_struct"].append(f"{rel}:{line_no} ({struct_name}: {prop_count})")

            non_zero_file = {rule: count for rule, count in per_file.items() if count > 0}
            if non_zero_file:
                file_counts[rel] = dict(sorted(non_zero_file.items()))

        non_zero = {rule: count for rule, count in module_counts.items() if count > 0}
        if non_zero:
            counts[module_name] = dict(sorted(non_zero.items()))
            details[module_name] = {
                rule: hits for rule, hits in sorted(module_details.items()) if hits
            }

    return (
        ui_violations,
        dict(sorted(counts.items())),
        dict(sorted(file_counts.items())),
        dict(sorted(details.items())),
    )


def collect(
    root: Path,
    modules_file: Path = DEFAULT_MODULES,
) -> Tuple[List[str], Dict[str, Dict[str, int]], Dict[str, Dict[str, List[str]]]]:
    """Scan all audited core modules.

    Returns (ui_import_violations, non_zero_counts_by_module, hit_files_by_module_rule).
    """
    ui_violations, counts, _, details = collect_with_files(root, modules_file)
    return ui_violations, counts, details


def _parse_ceiling_map(raw_map: object, label: str) -> Dict[str, Dict[str, int]]:
    if not isinstance(raw_map, dict):
        raise ValueError(f"core purity baseline '{label}' must be an object")
    parsed_map: Dict[str, Dict[str, int]] = {}
    for scope_name, rules in raw_map.items():
        if not isinstance(rules, dict):
            raise ValueError(f"core purity baseline {label} for {scope_name} must be an object")
        parsed: Dict[str, int] = {}
        for rule, value in rules.items():
            if rule not in ALL_RULES:
                raise ValueError(f"unknown core purity rule '{rule}' for {label} '{scope_name}'")
            if isinstance(value, bool) or not isinstance(value, int) or value < 0:
                raise ValueError(f"invalid ceiling for {scope_name}.{rule}: {value!r}")
            if value > 0:
                parsed[rule] = value
        if parsed:
            parsed_map[scope_name] = dict(sorted(parsed.items()))
    return dict(sorted(parsed_map.items()))


def load_baseline_document(
    path: Path,
) -> Tuple[Dict[str, Dict[str, int]], Optional[Dict[str, Dict[str, int]]]]:
    document = json.loads(path.read_text(encoding="utf-8"))
    ceilings = _parse_ceiling_map(document["ceilings"], "ceilings")
    raw_file_ceilings = document.get("file_ceilings")
    file_ceilings = (
        _parse_ceiling_map(raw_file_ceilings, "file_ceilings")
        if raw_file_ceilings is not None
        else None
    )
    return ceilings, file_ceilings


def load_baseline(path: Path) -> Dict[str, Dict[str, int]]:
    ceilings, _ = load_baseline_document(path)
    return ceilings


def _normalize_ceiling_map(raw: Mapping[str, Mapping[str, int]]) -> Dict[str, Dict[str, int]]:
    normalized = {
        scope: {rule: int(count) for rule, count in sorted(rules.items()) if int(count) > 0}
        for scope, rules in sorted(raw.items())
    }
    return {scope: rules for scope, rules in normalized.items() if rules}


def write_baseline(
    path: Path,
    ceilings: Mapping[str, Mapping[str, int]],
    file_ceilings: Optional[Mapping[str, Mapping[str, int]]] = None,
) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    document: Dict[str, object] = {
        "description": (
            "Per-module and per-file purity ceilings for non-UI core SwiftPM targets. "
            "Unlisted modules, files, and rules have an implicit ceiling of 0 so new core files "
            "cannot inherit grandfathered @MainActor/Combine/backdoor budgets. "
            "AppKit/SwiftUI imports are unconditionally banned. "
            "Tighten after cleanup with `python3 Scripts/core_module_purity_guardrails.py update`."
        ),
        "rules": list(ALL_RULES),
        "closure_bag_max_properties": CLOSURE_BAG_MAX_PROPERTIES,
        "ceilings": _normalize_ceiling_map(ceilings),
    }
    if file_ceilings is not None:
        document["file_ceilings"] = _normalize_ceiling_map(file_ceilings)
    path.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")


def regressions(
    current: Mapping[str, Mapping[str, int]],
    baseline: Mapping[str, Mapping[str, int]],
    label: str = "ceiling",
) -> List[str]:
    problems: List[str] = []
    for scope_name in sorted(set(current) | set(baseline)):
        cur_rules = current.get(scope_name, {})
        base_rules = baseline.get(scope_name, {})
        for rule in ALL_RULES:
            actual = cur_rules.get(rule, 0)
            allowed = base_rules.get(rule, 0)
            if actual > allowed:
                problems.append(f"{scope_name}.{rule}: {actual} > {label} {allowed}")
    return problems


def improvements(
    current: Mapping[str, Mapping[str, int]],
    baseline: Mapping[str, Mapping[str, int]],
) -> List[str]:
    better: List[str] = []
    for scope_name in sorted(set(current) | set(baseline)):
        cur_rules = current.get(scope_name, {})
        base_rules = baseline.get(scope_name, {})
        for rule in ALL_RULES:
            actual = cur_rules.get(rule, 0)
            allowed = base_rules.get(rule, 0)
            if actual < allowed:
                better.append(f"{scope_name}.{rule}: {allowed} -> {actual}")
    return better


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("report", "check", "update"))
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    parser.add_argument("--baseline", type=Path, default=None)
    parser.add_argument("--modules", type=Path, default=DEFAULT_MODULES)
    parser.add_argument("--details", action="store_true", help="report: include file:line hits")
    parser.add_argument("--allow-regression", action="store_true", help="update: accept higher ceilings")
    args = parser.parse_args(argv)

    root = args.root.resolve()
    baseline_path = args.baseline or (root / DEFAULT_BASELINE)

    try:
        ui_violations, current, current_files, details = collect_with_files(root, args.modules)
    except (OSError, ValueError, KeyError) as error:
        print(f"core module purity scan failed closed: {error}", file=sys.stderr)
        return 2

    if args.command == "report":
        output: Dict[str, object] = {
            "ui_import_violations": ui_violations,
            "ceilings": current,
            "file_ceilings": current_files,
        }
        if args.details:
            output["details"] = details
        print(json.dumps(output, indent=2))
        return 0

    if ui_violations:
        print("core module purity failed: forbidden UI imports in non-UI core modules:", file=sys.stderr)
        for violation in ui_violations:
            print(f"  - {violation}", file=sys.stderr)
        return 1

    if args.command == "check":
        if not baseline_path.is_file():
            print(f"core module purity: missing baseline {baseline_path}", file=sys.stderr)
            return 1
        baseline, baseline_files = load_baseline_document(baseline_path)
        problems = regressions(current, baseline)
        if baseline_files is not None:
            problems.extend(regressions(current_files, baseline_files, label="file ceiling"))
        if problems:
            print("core module purity ceilings regressed:", file=sys.stderr)
            for problem in problems:
                print(f"  - {problem}", file=sys.stderr)
            return 1
        better = improvements(current, baseline)
        if baseline_files is not None:
            file_better = improvements(current_files, baseline_files)
            if file_better and not better:
                better = file_better
        suffix = f" (improved; run update: {'; '.join(better)})" if better else ""
        print(f"core module purity guardrails: ok{suffix}")
        return 0

    if baseline_path.is_file() and not args.allow_regression:
        baseline, baseline_files = load_baseline_document(baseline_path)
        problems = regressions(current, baseline)
        if baseline_files is not None:
            problems.extend(regressions(current_files, baseline_files, label="file ceiling"))
        if problems:
            print("refusing to raise core purity ceilings (use --allow-regression with justification):", file=sys.stderr)
            for problem in problems:
                print(f"  - {problem}", file=sys.stderr)
            return 1

    write_baseline(baseline_path, current, current_files)
    print(f"wrote {baseline_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
