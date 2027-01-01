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

with tempfile.TemporaryDirectory(prefix="rpce-guardrails-") as tmp:
    dump_path = Path(tmp) / "dump-package.json"

    def run_cmd(cmd: list[str], extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[bytes]:
        env = os.environ.copy()
        if extra_env:
            env.update(extra_env)
        return subprocess.run(cmd, cwd=root, env=env, capture_output=True)

    def produce_dump() -> subprocess.CompletedProcess[bytes]:
        proc = subprocess.run(["swift", "package", "dump-package"], cwd=root, capture_output=True)
        if proc.returncode == 0:
            dump_path.write_bytes(proc.stdout)
        return proc

    results: dict[str, subprocess.CompletedProcess[bytes]] = {}
    with ThreadPoolExecutor(max_workers=workers) as pool:
        dump_future = pool.submit(produce_dump)
        independent_futures = {
            name: pool.submit(run_cmd, cmd)
            for name, cmd, needs_dump in CHECKS
            if not needs_dump
        }
        dump_result = dump_future.result()
        dump_env = (
            {"RPCE_DUMP_PACKAGE_JSON": str(dump_path), "RPCE_DUMP_PACKAGE_ROOT": str(root)}
            if dump_result.returncode == 0 and dump_path.is_file()
            else None
        )
        dependent_futures = {
            name: pool.submit(run_cmd, cmd, dump_env)
            for name, cmd, needs_dump in CHECKS
            if needs_dump
        }
        for name, future in independent_futures.items():
            results[name] = future.result()
        for name, future in dependent_futures.items():
            results[name] = future.result()

    first_failure = 0
    for name, _cmd, _needs_dump in CHECKS:
        res = results[name]
        if res.stdout:
            sys.stdout.buffer.write(res.stdout)
            sys.stdout.buffer.flush()
        if res.stderr:
            sys.stderr.buffer.write(res.stderr)
            sys.stderr.buffer.flush()
        if res.returncode != 0 and first_failure == 0:
            first_failure = res.returncode

    sys.exit(first_failure)
PY
