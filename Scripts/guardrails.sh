#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# Run independent read-only guardrail checks in parallel while sharing one
# `swift package dump-package` snapshot between the two manifest-consuming checks,
# then replay every check's output in deterministic order and fail on any error.
python3 - "$ROOT_DIR" <<'PY'
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1]).resolve()

# Preserve exact original check order for deterministic output and exit status.
CHECKS: list[tuple[str, list[str], bool]] = [
    ("source_layout", ["./Scripts/source_layout_guardrails.sh"], True),
    ("contributor_allowlist", ["./Scripts/contributor_allowlist_guardrails.sh"], False),
    ("swiftpm_notice", ["./Scripts/swiftpm_notice_guardrails.sh"], False),
    ("codex_vendor", ["./Scripts/codex_vendor_guardrails.sh"], False),
    ("headless_runtime", ["./Scripts/headless_runtime_guardrails.sh"], False),
    ("overseer_authorization", ["python3", "Scripts/overseer_authorization_guardrails.py"], False),
    ("xcframework_paths", ["./Scripts/xcframework_declared_paths_guardrails.sh"], False),
    ("modularization_metrics", ["python3", "Scripts/modularization_metrics.py", "check"], False),
    ("test_modularization_metrics", ["python3", "Scripts/test_modularization_metrics.py"], False),
    ("core_module_purity", ["python3", "Scripts/core_module_purity_guardrails.py", "check"], False),
    ("test_core_module_purity", ["python3", "Scripts/test_core_module_purity_guardrails.py"], False),
    ("app_shell_reactivity", ["python3", "Scripts/app_shell_reactivity_guardrails.py", "check"], False),
    ("test_app_shell_reactivity", ["python3", "Scripts/test_app_shell_reactivity_guardrails.py"], False),
    ("modularization_modules", ["python3", "Scripts/modularization_modules.py"], True),
]

workers = max(2, min(6, os.cpu_count() or 4))

def run(cmd: list[str]) -> subprocess.CompletedProcess[bytes]:
    try:
        return subprocess.run(cmd, cwd=root, stdin=subprocess.DEVNULL, capture_output=True)
    except OSError as error:
        return subprocess.CompletedProcess(cmd, 127, b'', f'{cmd[0]}: {error}\n'.encode())


with tempfile.TemporaryDirectory(prefix="rpce-guardrails-") as tmp:
    dump_path = Path(tmp) / "dump-package.json"

    def produce_dump() -> subprocess.CompletedProcess[bytes]:
        proc = run(["swift", "package", "dump-package"])
        if proc.returncode:
            return proc
        try:
            package = json.loads(proc.stdout)
            if not isinstance(package, dict) or not isinstance(package.get("targets"), list):
                raise ValueError("missing package targets")
            dump_path.write_bytes(proc.stdout)
        except (ValueError, OSError) as error:
            return subprocess.CompletedProcess(proc.args, 1, b'', proc.stderr + f'dump-package: {error}\n'.encode())
        return proc

    def check(item):
        _, cmd, needs_dump = item
        if needs_dump:
            if snapshot.result().returncode:
                return None
            cmd = [*cmd, "--package-dump", str(dump_path)]
        return run(cmd)

    with ThreadPoolExecutor(max_workers=workers) as pool:
        # Submit the producer first. Only the two consumers wait for its result.
        snapshot = pool.submit(produce_dump)
        results = list(pool.map(check, CHECKS))

    dump = snapshot.result()
    sys.stderr.buffer.write(dump.stderr)
    first_failure = dump.returncode
    if first_failure:
        print(f"swift package dump-package failed ({first_failure})", file=sys.stderr)
    for (name, _, _), result in zip(CHECKS, results):
        if result is None:
            print(f"{name} blocked by dump-package failure", file=sys.stderr)
            continue
        sys.stdout.buffer.write(result.stdout)
        sys.stdout.buffer.flush()
        sys.stderr.buffer.write(result.stderr)
        sys.stderr.buffer.flush()
        if result.returncode:
            print(f"{name} failed ({result.returncode})", file=sys.stderr)
            first_failure = first_failure or result.returncode

    sys.exit(first_failure)
PY
