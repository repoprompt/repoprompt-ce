#!/usr/bin/env python3
"""Route local test filters to their app-free owning target when unambiguous."""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

from build_speed_flags import default_build_system_is_swiftbuild
from modularization_test_target import resolve

ROOT = Path(__file__).resolve().parent.parent


def default_local_test_jobs() -> int:
    if (os.environ.get('CI') or '').strip().lower() == 'true':
        return 1
    raw = (os.environ.get('REPOPROMPT_LOCAL_TEST_JOBS') or '').strip()
    if raw:
        if not raw.isdecimal() or int(raw) < 1:
            raise ValueError("REPOPROMPT_LOCAL_TEST_JOBS must be a positive integer")
        return int(raw)
    return min(4, max(2, (os.cpu_count() or 4) // 2))


def command(
    module: str | None,
    filter_value: str | None,
    test_product: str | None,
    jobs: int | None = None,
) -> list[str]:
    if module and test_product:
        raise ValueError('MODULE and TEST_PRODUCT cannot be combined')
    if not module and filter_value and not test_product:
        module = resolve(
            ROOT,
            filter_value,
            include_app_tests=default_build_system_is_swiftbuild(),
        )
    effective_jobs = default_local_test_jobs() if jobs is None else jobs
    result = [str(ROOT / 'conductor'), 'test']
    if module:
        result += ['--module', module]
    if filter_value:
        result += ['--filter', filter_value]
    if test_product:
        result += ['--test-product', test_product]
    if effective_jobs < 1:
        raise ValueError("--jobs must be >= 1")
    if jobs is not None or effective_jobs > 1:
        result += ['--jobs', str(effective_jobs)]
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--module')
    parser.add_argument('--filter')
    parser.add_argument('--test-product')
    parser.add_argument('--jobs', type=int)
    args = parser.parse_args()
    try:
        return subprocess.call(command(args.module, args.filter, args.test_product, args.jobs), cwd=ROOT)
    except ValueError as error:
        print(f'dev-test: {error}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
