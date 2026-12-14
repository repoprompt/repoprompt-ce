#!/usr/bin/env python3
"""Guardrails for non-UI core SwiftPM modules.

Enforces two invariants across every non-UI app-free core module (plus RepoPromptShared)
declared in Scripts/modularization/modules.json:
1. Hard zero ban on `import AppKit` and `import SwiftUI`.
2. Per-module ceiling ratchets (defaulting to 0 for any unlisted module or rule) for
   Apple-UI/platform/global-state/blocking leaks:
   - `import Combine`
   - `import CoreGraphics`
   - `import UniformTypeIdentifiers`
   - `import Security`
   - `UserDefaults.standard`
   - `Bundle.main`
   - `DispatchSemaphore`
   - `@MainActor`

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

PATTERN_RULES: Mapping[str, re.Pattern[str]] = {
    "userdefaults_standard": re.compile(r"\bUserDefaults`?\s*\.\s*`?standard\b"),
    "bundle_main": re.compile(r"\bBundle`?\s*\.\s*`?main\b"),
    "dispatch_semaphore": re.compile(r"\bDispatchSemaphore\b"),
    "main_actor": re.compile(r"@\s*`?MainActor\b"),
}

ALL_RULES: Tuple[str, ...] = tuple(IMPORT_RULES.keys()) + tuple(PATTERN_RULES.keys())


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


def collect(
    root: Path,
    modules_file: Path = DEFAULT_MODULES,
) -> Tuple[List[str], Dict[str, Dict[str, int]], Dict[str, Dict[str, List[str]]]]:
    """Scan all audited core modules.

    Returns (ui_import_violations, non_zero_counts_by_module, hit_files_by_module_rule).
    """
    ui_violations: List[str] = []
    counts: Dict[str, Dict[str, int]] = {}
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

            lines = stripped.splitlines()
            for line_no, imported in imports:
                if imported in UI_MODULES:
                    ui_violations.append(f"{module_name}: {rel}:{line_no}: {lines[line_no - 1].strip()}")
                for rule, target_module in IMPORT_RULES.items():
                    if imported == target_module:
                        module_counts[rule] += 1
                        module_details[rule].append(f"{rel}:{line_no}")

            for rule, pattern in PATTERN_RULES.items():
                matches = list(pattern.finditer(masked))
                if matches:
                    module_counts[rule] += len(matches)
                    for match in matches:
                        line_no = stripped.count("\n", 0, match.start()) + 1
                        module_details[rule].append(f"{rel}:{line_no}")

        non_zero = {rule: count for rule, count in module_counts.items() if count > 0}
        if non_zero:
            counts[module_name] = dict(sorted(non_zero.items()))
            details[module_name] = {
                rule: hits for rule, hits in sorted(module_details.items()) if hits
            }

    return ui_violations, dict(sorted(counts.items())), dict(sorted(details.items()))


def load_baseline(path: Path) -> Dict[str, Dict[str, int]]:
    document = json.loads(path.read_text(encoding="utf-8"))
    raw_ceilings = document["ceilings"]
    if not isinstance(raw_ceilings, dict):
        raise ValueError("core purity baseline 'ceilings' must be an object")
    ceilings: Dict[str, Dict[str, int]] = {}
    for module_name, rules in raw_ceilings.items():
        if not isinstance(rules, dict):
            raise ValueError(f"core purity baseline ceilings for {module_name} must be an object")
        parsed: Dict[str, int] = {}
        for rule, value in rules.items():
            if rule not in ALL_RULES:
                raise ValueError(f"unknown core purity rule '{rule}' for module '{module_name}'")
            if isinstance(value, bool) or not isinstance(value, int) or value < 0:
                raise ValueError(f"invalid ceiling for {module_name}.{rule}: {value!r}")
            if value > 0:
                parsed[rule] = value
        if parsed:
            ceilings[module_name] = dict(sorted(parsed.items()))
    return dict(sorted(ceilings.items()))


def write_baseline(path: Path, ceilings: Mapping[str, Mapping[str, int]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    normalized = {
        module_name: {rule: int(count) for rule, count in sorted(rules.items()) if int(count) > 0}
        for module_name, rules in sorted(ceilings.items())
    }
    normalized = {m: r for m, r in normalized.items() if r}
    document = {
        "description": (
            "Per-module purity ceilings for non-UI core SwiftPM targets. "
            "Unlisted modules and rules have an implicit ceiling of 0. "
            "AppKit/SwiftUI imports are unconditionally banned. "
            "Tighten after cleanup with `python3 Scripts/core_module_purity_guardrails.py update`."
        ),
        "rules": list(ALL_RULES),
        "ceilings": normalized,
    }
    path.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")


def regressions(
    current: Mapping[str, Mapping[str, int]],
    baseline: Mapping[str, Mapping[str, int]],
) -> List[str]:
    problems: List[str] = []
    for module_name in sorted(set(current) | set(baseline)):
        cur_rules = current.get(module_name, {})
        base_rules = baseline.get(module_name, {})
        for rule in ALL_RULES:
            actual = cur_rules.get(rule, 0)
            allowed = base_rules.get(rule, 0)
            if actual > allowed:
                problems.append(f"{module_name}.{rule}: {actual} > ceiling {allowed}")
    return problems


def improvements(
    current: Mapping[str, Mapping[str, int]],
    baseline: Mapping[str, Mapping[str, int]],
) -> List[str]:
    better: List[str] = []
    for module_name in sorted(set(current) | set(baseline)):
        cur_rules = current.get(module_name, {})
        base_rules = baseline.get(module_name, {})
        for rule in ALL_RULES:
            actual = cur_rules.get(rule, 0)
            allowed = base_rules.get(rule, 0)
            if actual < allowed:
                better.append(f"{module_name}.{rule}: {allowed} -> {actual}")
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
        ui_violations, current, details = collect(root, args.modules)
    except (OSError, ValueError, KeyError) as error:
        print(f"core module purity scan failed closed: {error}", file=sys.stderr)
        return 2

    if args.command == "report":
        output: Dict[str, object] = {
            "ui_import_violations": ui_violations,
            "ceilings": current,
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
        baseline = load_baseline(baseline_path)
        problems = regressions(current, baseline)
        if problems:
            print("core module purity ceilings regressed:", file=sys.stderr)
            for problem in problems:
                print(f"  - {problem}", file=sys.stderr)
            return 1
        better = improvements(current, baseline)
        suffix = f" (improved; run update: {'; '.join(better)})" if better else ""
        print(f"core module purity guardrails: ok{suffix}")
        return 0

    if baseline_path.is_file() and not args.allow_regression:
        baseline = load_baseline(baseline_path)
        problems = regressions(current, baseline)
        if problems:
            print("refusing to raise core purity ceilings (use --allow-regression with justification):", file=sys.stderr)
            for problem in problems:
                print(f"  - {problem}", file=sys.stderr)
            return 1

    write_baseline(baseline_path, current)
    print(f"wrote {baseline_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
