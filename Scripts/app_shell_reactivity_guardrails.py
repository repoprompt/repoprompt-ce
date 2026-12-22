#!/usr/bin/env python3
"""Guardrails for App-shell and SwiftUI hot-path reactivity in RepoPromptApp.

Enforces two classes of invariants across Sources/RepoPrompt/:
1. Hard zero bans (cannot be grandfathered):
   - `.onReceive(... UserDefaults.didChangeNotification ...)` in SwiftUI views
   - `.onReceive(... NSApplication.didBecomeActiveNotification / NSWindow.didBecomeKeyNotification ...)`
   - `Timer.publish(... in: .common ...)` (prevents polling timers from firing mid-scroll/menu-tracking)
2. Per-file ceiling ratchets (defaulting to 0 for any unlisted/new file):
   - `did_become_active_observer`: direct `didBecomeActiveNotification` references in Sources/RepoPrompt/
     (new foreground housekeeping must register with `AppActivationCoordinator`)
   - `app_observable_object`: `ObservableObject` class declarations in Sources/RepoPrompt/App/
     (new App-shell coordinators must use `@Observable`)

The syntax scan covers direct calls and simple local notification publisher bindings.
It does not resolve imported types, computed properties or arbitrary publisher data flow.

Usage:
  app_shell_reactivity_guardrails.py report [--root DIR] [--details]
  app_shell_reactivity_guardrails.py check  [--root DIR] [--baseline FILE]
  app_shell_reactivity_guardrails.py update [--root DIR] [--baseline FILE] [--allow-regression]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Dict, List, Mapping, Optional, Sequence, Tuple

from modularization_metrics import declaration_blocks, swift_files
from swift_imports import SwiftImportScanError, mask_non_code, strip_bom

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_ROOT = SCRIPT_DIR.parent
DEFAULT_BASELINE = Path("docs/migrations/build-modularization/app-shell-reactivity-ratchets.json")

APP_SOURCE_ROOT = Path("Sources/RepoPrompt")
APP_SHELL_ROOT = Path("Sources/RepoPrompt/App")

HARD_BAN_RULES: Tuple[str, ...] = (
    "view_on_receive_userdefaults_did_change",
    "view_on_receive_activation_notification",
    "timer_publish_common_mode",
)

RATCHET_RULES: Tuple[str, ...] = (
    "did_become_active_observer",
    "app_observable_object",
)

_ON_RECEIVE_CALL = re.compile(r"\bonReceive\s*\(")
_TIMER_PUBLISH_CALL = re.compile(r"\bTimer\s*\.\s*publish\s*\(")
_USERDEFAULTS_DID_CHANGE = re.compile(r"\bUserDefaults\s*\.\s*didChangeNotification\b")
_ACTIVATION_NOTIFICATION = re.compile(r"\b(?:didBecomeActiveNotification|didBecomeKeyNotification)\b")
_COMMON_RUNLOOP_MODE = re.compile(
    r"\s*in\s*:\s*(?:\(\s*)*(?:(?:Foundation\s*\.\s*)?RunLoop\s*\.\s*Mode\s*)?\.\s*common\b"
)
_DID_BECOME_ACTIVE = re.compile(r"\bdidBecomeActiveNotification\b")
_CALL_DELIMITERS = re.compile(r"[][(){},]")
_CONFORMANCE_TOKENS = re.compile(
    r"->|[<>]|\bwhere\b|[:,]\s*(?:@(?:preconcurrency|MainActor)\s+)*(?:Combine\s*\.\s*)?ObservableObject\b"
)


def _call_arguments(masked: str, start: int) -> List[str]:
    """Split after the opening parenthesis, preserving nested calls, collections and closures."""
    depth = 0
    result = []
    for match in _CALL_DELIMITERS.finditer(masked, start):
        token = match[0]
        if token == "," and depth == 0:
            result.append(masked[start:match.start()])
            start = match.end()
        elif token in "([{":
            depth += 1
        elif token in ")]}":
            if depth == 0:
                return result + [masked[start:match.start()]]
            depth -= 1
    return result + [masked[start:]]


def _publisher_input(masked: str, call: re.Match) -> str:
    # In the two-argument form, notification names in perform: aren't subscriptions.
    parts = _call_arguments(masked, call.end())
    # A specialized publisher type can itself contain a top-level comma.
    if len(parts) > 1 and not parts[-1].strip():
        parts.pop()
    if len(parts) > 1 and re.match(r"\s*perform\s*:", parts[-1]):
        parts.pop()
    publisher = ",".join(parts)
    alias = re.match(r"\s*(\w+)\s*(?:\.|$)", publisher)
    if alias:
        # Follow simple immutable bindings in the same block. Never infer that a
        # similarly named value in another scope carries the same notification.
        tokens = re.compile(rf"[{{}}]|\blet\s+{alias[1]}\s*=\s*(?:\w+\s*\.\s*)+publisher\s*\(")
        depth = 0
        # Skip completed ViewBuilder scopes, e.g. VStack { ... }.onReceive(events).
        for token in reversed(list(tokens.finditer(masked, 0, call.start()))):
            if token[0] == "}":
                depth += 1
            elif token[0] == "{":
                if depth == 0:
                    break
                depth -= 1
            elif depth == 0:
                # Keep the call site too, since it may merge another publisher.
                return _call_arguments(masked, token.end())[0] + " " + publisher
    return publisher


def _conforms_to_observable_object(header: str) -> bool:
    """Only count an inheritance entry, not a type argument or a where constraint."""
    depth = 0
    for match in _CONFORMANCE_TOKENS.finditer(header):
        token = match[0]
        if token == "<":
            depth += 1
        elif token == ">":
            depth = max(0, depth - 1)
        elif depth == 0 and token == "where":
            break
        elif depth == 0 and token[0] in ":,":
            return True
    return False


def scan_file(rel: str, raw: str, *, is_app_shell: bool) -> Tuple[List[str], Dict[str, int], Dict[str, List[str]]]:
    """Scan one Swift source file and return (hard_ban_violations, ratchet_counts, ratchet_details)."""
    stripped = strip_bom(raw)
    try:
        masked = mask_non_code(stripped, preserve_interpolations=True)
        # Escaped identifiers name the same declarations. Preserve source line numbers.
        masked = re.sub(r"`(\w+)`", r"\1", masked)
    except SwiftImportScanError as error:
        raise SwiftImportScanError(f"{rel}: {error}") from error

    violations: List[str] = []
    counts: Dict[str, int] = {rule: 0 for rule in RATCHET_RULES}
    details: Dict[str, List[str]] = {rule: [] for rule in RATCHET_RULES}

    for match in _ON_RECEIVE_CALL.finditer(masked):
        args_text = _publisher_input(masked, match)
        line_no = masked.count("\n", 0, match.start()) + 1
        if _USERDEFAULTS_DID_CHANGE.search(args_text):
            violations.append(
                f"view_on_receive_userdefaults_did_change: {rel}:{line_no}: "
                "do not observe UserDefaults.didChangeNotification via SwiftUI .onReceive"
            )
        if _ACTIVATION_NOTIFICATION.search(args_text):
            violations.append(
                f"view_on_receive_activation_notification: {rel}:{line_no}: "
                "do not observe app/window activation notifications via SwiftUI .onReceive"
            )

    for match in _TIMER_PUBLISH_CALL.finditer(masked):
        args = _call_arguments(masked, match.end())
        if any(_COMMON_RUNLOOP_MODE.match(arg) for arg in args):
            line_no = masked.count("\n", 0, match.start()) + 1
            violations.append(
                f"timer_publish_common_mode: {rel}:{line_no}: "
                "use .default run-loop mode (with tolerance) instead of .common for Timer.publish"
            )

    for match in _DID_BECOME_ACTIVE.finditer(masked):
        line_no = masked.count("\n", 0, match.start()) + 1
        counts["did_become_active_observer"] += 1
        details["did_become_active_observer"].append(f"{rel}:{line_no}")

    if is_app_shell and "ObservableObject" in masked:
        for block in declaration_blocks(masked):
            if block.kind not in ("class", "extension"):
                continue
            if _conforms_to_observable_object(masked[block.start:block.opening]):
                line_no = masked.count("\n", 0, block.start) + 1
                counts["app_observable_object"] += 1
                details["app_observable_object"].append(f"{rel}:{line_no}")

    non_zero_counts = {rule: count for rule, count in sorted(counts.items()) if count > 0}
    non_zero_details = {rule: hits for rule, hits in sorted(details.items()) if hits}
    return violations, non_zero_counts, non_zero_details


def collect(
    root: Path,
) -> Tuple[List[str], Dict[str, Dict[str, int]], Dict[str, List[str]]]:
    """Scan Sources/RepoPrompt/ and return (hard_ban_violations, file_counts, rule_details)."""
    app_dir = root / APP_SOURCE_ROOT
    shell_dir = root / APP_SHELL_ROOT
    if not app_dir.is_dir():
        raise SwiftImportScanError(f"missing app source directory: {app_dir}")
    if not shell_dir.is_dir():
        raise SwiftImportScanError(f"missing app shell directory: {shell_dir}")

    files = swift_files(app_dir)
    if not files:
        raise SwiftImportScanError(f"no Swift sources found in {app_dir}")
    shell_files = swift_files(shell_dir)
    if not shell_files:
        raise SwiftImportScanError(f"no Swift sources found in {shell_dir}")

    shell_prefix = APP_SHELL_ROOT.as_posix() + "/"
    violations: List[str] = []
    file_counts: Dict[str, Dict[str, int]] = {}
    rule_details: Dict[str, List[str]] = {rule: [] for rule in RATCHET_RULES}

    for path in files:
        rel = path.relative_to(root).as_posix()
        raw = path.read_text(encoding="utf-8")
        file_violations, counts, details = scan_file(rel, raw, is_app_shell=rel.startswith(shell_prefix))
        violations.extend(file_violations)
        if counts:
            file_counts[rel] = counts
        for rule, hits in details.items():
            rule_details[rule].extend(hits)

    non_zero_details = {rule: hits for rule, hits in sorted(rule_details.items()) if hits}
    return violations, dict(sorted(file_counts.items())), non_zero_details


def load_baseline(path: Path) -> Dict[str, Dict[str, int]]:
    document = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(document, dict):
        raise ValueError("app shell reactivity baseline must be an object")
    raw_map = document.get("file_ceilings")
    if not isinstance(raw_map, dict):
        raise ValueError("app shell reactivity baseline 'file_ceilings' must be an object")
    parsed_map: Dict[str, Dict[str, int]] = {}
    for file_path, rules in raw_map.items():
        if not isinstance(rules, dict):
            raise ValueError(f"app shell reactivity baseline for {file_path} must be an object")
        parsed: Dict[str, int] = {}
        for rule, value in rules.items():
            if rule not in RATCHET_RULES:
                raise ValueError(f"unknown app shell reactivity rule '{rule}' for '{file_path}'")
            if isinstance(value, bool) or not isinstance(value, int) or value < 0:
                raise ValueError(f"invalid ceiling for {file_path}.{rule}: {value!r}")
            if value > 0:
                parsed[rule] = value
        if parsed:
            parsed_map[file_path] = dict(sorted(parsed.items()))
    return dict(sorted(parsed_map.items()))


def _normalize_file_map(raw: Mapping[str, Mapping[str, int]]) -> Dict[str, Dict[str, int]]:
    normalized = {
        file_path: {rule: int(count) for rule, count in sorted(rules.items()) if int(count) > 0}
        for file_path, rules in sorted(raw.items())
    }
    return {file_path: rules for file_path, rules in normalized.items() if rules}


def write_baseline(path: Path, file_ceilings: Mapping[str, Mapping[str, int]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    document: Dict[str, object] = {
        "description": (
            "Per-file App-shell reactivity ceilings for Sources/RepoPrompt/. "
            "Unlisted and new files have an implicit ceiling of 0 so new foreground hooks must "
            "register with AppActivationCoordinator and new App-shell coordinators must use @Observable. "
            "SwiftUI .onReceive(UserDefaults.didChangeNotification), .onReceive(activation), and "
            ".common-mode Timer.publish are unconditionally banned. "
            "Tighten after cleanup with `python3 Scripts/app_shell_reactivity_guardrails.py update`."
        ),
        "hard_bans": list(HARD_BAN_RULES),
        "ratchet_rules": list(RATCHET_RULES),
        "file_ceilings": _normalize_file_map(file_ceilings),
    }
    path.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")


def regressions(
    current: Mapping[str, Mapping[str, int]],
    baseline: Mapping[str, Mapping[str, int]],
) -> List[str]:
    problems: List[str] = []
    for file_path in sorted(set(current) | set(baseline)):
        cur_rules = current.get(file_path, {})
        base_rules = baseline.get(file_path, {})
        for rule in RATCHET_RULES:
            actual = cur_rules.get(rule, 0)
            allowed = base_rules.get(rule, 0)
            if actual > allowed:
                problems.append(f"{file_path}.{rule}: {actual} > file ceiling {allowed}")
    return problems


def improvements(
    current: Mapping[str, Mapping[str, int]],
    baseline: Mapping[str, Mapping[str, int]],
) -> List[str]:
    better: List[str] = []
    for file_path in sorted(set(current) | set(baseline)):
        cur_rules = current.get(file_path, {})
        base_rules = baseline.get(file_path, {})
        for rule in RATCHET_RULES:
            actual = cur_rules.get(rule, 0)
            allowed = base_rules.get(rule, 0)
            if actual < allowed:
                better.append(f"{file_path}.{rule}: {allowed} -> {actual}")
    return better


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("report", "check", "update"))
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    parser.add_argument("--baseline", type=Path, default=None)
    parser.add_argument("--details", action="store_true", help="report: include file:line hits")
    parser.add_argument("--allow-regression", action="store_true", help="update: accept higher ceilings")
    args = parser.parse_args(argv)

    root = args.root.resolve()
    baseline_path = args.baseline or (root / DEFAULT_BASELINE)

    try:
        violations, current_files, details = collect(root)
    except (OSError, ValueError, KeyError, SwiftImportScanError) as error:
        print(f"app shell reactivity scan failed closed: {error}", file=sys.stderr)
        return 2

    if args.command == "report":
        output: Dict[str, object] = {
            "hard_ban_violations": violations,
            "file_ceilings": current_files,
        }
        if args.details:
            output["details"] = details
        print(json.dumps(output, indent=2))
        return 0

    if violations:
        print("app shell reactivity guardrails failed (forbidden hot-path patterns):", file=sys.stderr)
        for violation in violations:
            print(f"  - {violation}", file=sys.stderr)
        return 1

    if args.command == "check" and not baseline_path.is_file():
        print(f"app shell reactivity guardrails: missing baseline {baseline_path}", file=sys.stderr)
        return 1
    if args.command == "check" or (baseline_path.is_file() and not args.allow_regression):
        try:
            baseline_files = load_baseline(baseline_path)
        except (OSError, ValueError) as error:
            print(f"app shell reactivity guardrails: {error}", file=sys.stderr)
            return 1
        problems = regressions(current_files, baseline_files)
        if problems:
            if args.command == "check":
                print("app shell reactivity ceilings regressed:", file=sys.stderr)
            else:
                print(
                    "refusing to raise app shell reactivity ceilings (use --allow-regression with justification):",
                    file=sys.stderr,
                )
            for problem in problems:
                print(f"  - {problem}", file=sys.stderr)
            return 1
        if args.command == "check":
            better = improvements(current_files, baseline_files)
            suffix = f" (improved; run update: {'; '.join(better)})" if better else ""
            print(f"app shell reactivity guardrails: ok{suffix}")
            return 0

    write_baseline(baseline_path, current_files)
    print(f"wrote {baseline_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
