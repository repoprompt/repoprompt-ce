#!/usr/bin/env python3
"""Shared local build-speed policy for SwiftPM builds, tests, and debug packaging.

Keeps `make dev-build`, `make dev-swift-build`, and `make dev-test` on one
consistent debug compiler/linker flag set so alternating between app builds and
tests reuses `.build` intermediates instead of invalidating them.

These shortcuts only apply to ordinary local debug builds. Preserve compiler
and linker settings for releases, Sentry, hosted CI and measurements.
"""

from __future__ import annotations

import argparse
import functools
import os
import platform
import subprocess
import sys
from pathlib import Path
from typing import Mapping, Optional

MODULE_LEGACY_SCRATCH_PATH = Path(".build/swiftbuild")

FAST_DEV_ENV_KEYS = (
    "REPOPROMPT_FAST_DEV_BUILD",
    "REPOPROMPT_ENABLE_INDEX_STORE",
    "REPOPROMPT_DEBUG_INFO_MODE",
    "REPOPROMPT_FULL_DEBUG_INFO",
    "REPOPROMPT_SWIFT_BUILD_JOBS",
    "REPOPROMPT_DEFAULT_BUILD_SYSTEM",
    "REPOPROMPT_MODULE_SCRATCH_PATH",
    "REPOPROMPT_LOCAL_TEST_JOBS",
    "REPOPROMPT_DEV_BUILD_CACHE_SYNC_PUBLISH",
    "REPOPROMPT_CI_NO_DEBUG_INFO",
)


def _truthy(value: Optional[str]) -> bool:
    return (value or "").strip().lower() in {"1", "true", "yes", "on"}


def _falsy(value: Optional[str]) -> bool:
    return (value or "").strip().lower() in {"0", "false", "no", "off"}


@functools.lru_cache(maxsize=8)
def _probe_swiftbuild_default(swift_binary: str, developer_dir: str) -> bool:
    env = dict(os.environ)
    if developer_dir:
        env["DEVELOPER_DIR"] = developer_dir
    try:
        result = subprocess.run(
            [swift_binary, "build", "--help"],
            capture_output=True,
            text=True,
            timeout=5.0,
            env=env,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    if result.returncode != 0:
        return False
    output = result.stdout or ""
    return "(default: swiftbuild)" in output


def default_build_system_is_swiftbuild(
    swift_binary: str = "swift",
    env: Optional[Mapping[str, str]] = None,
) -> bool:
    """Whether `swift build` defaults to the Swift Build engine (Swift 6.4+)."""
    effective = env if env is not None else os.environ
    override = (effective.get("REPOPROMPT_DEFAULT_BUILD_SYSTEM") or "").strip().lower()
    if override == "swiftbuild":
        return True
    if override in {"native", "xcode"}:
        return False
    return _probe_swiftbuild_default(swift_binary, effective.get("DEVELOPER_DIR", ""))


def module_scratch_path(
    swift_binary: str = "swift",
    env: Optional[Mapping[str, str]] = None,
) -> Optional[Path]:
    """Scratch path for `--module` test builds.

    On Swift 6.4+ where `.build` already uses the Swift Build engine, returns
    None so module tests reuse the primary `.build` (saving ~5–7 GB of
    duplicated checkouts/artifacts and avoiding double compilation).
    On older toolchains where `.build` uses the native engine (e.g. CI Xcode
    26.6), keeps `.build/swiftbuild` isolated so engines do not collide.
    """
    effective = env if env is not None else os.environ
    if "REPOPROMPT_MODULE_SCRATCH_PATH" in effective:
        raw = effective["REPOPROMPT_MODULE_SCRATCH_PATH"].strip()
        if not raw or raw == ".build":
            return None
        return Path(raw)
    if default_build_system_is_swiftbuild(swift_binary, effective):
        return None
    return MODULE_LEGACY_SCRATCH_PATH


def _sysctl_int(name: str) -> Optional[int]:
    if sys.platform != "darwin":
        return None
    try:
        raw = subprocess.check_output(
            ["/usr/sbin/sysctl", "-n", name],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
        ).strip()
        value = int(raw)
        return value if value > 0 else None
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


@functools.lru_cache(maxsize=1)
def host_hardware_profile() -> tuple[int, Optional[int], Optional[int]]:
    """Return (logical_cpus, performance_cpus, physical_ram_bytes)."""
    ncpu = os.cpu_count() or 4
    pcores = _sysctl_int("hw.perflevel0.physicalcpu")
    mem_bytes = _sysctl_int("hw.memsize")
    return ncpu, pcores, mem_bytes


def recommended_swift_build_jobs(
    env: Optional[Mapping[str, str]] = None,
    *,
    concurrent_heavy_slots: Optional[int] = None,
    hardware: Optional[tuple[int, Optional[int], Optional[int]]] = None,
) -> int:
    """Memory- and P-core-aware `-j` limit to prevent swap thrashing."""
    effective = env if env is not None else os.environ
    raw = (effective.get("REPOPROMPT_SWIFT_BUILD_JOBS") or "").strip()
    if raw:
        try:
            parsed = int(raw)
            if parsed >= 1:
                return parsed
        except ValueError:
            pass
    ncpu, pcores, mem_bytes = hardware if hardware is not None else host_hardware_profile()
    # Leave headroom for macOS UI / SWBBuildService / linker without over-spawning
    # swift-frontend instances into swap on 16–24 GB machines.
    if mem_bytes is not None:
        mem_gib = mem_bytes / float(1024**3)
        # ~3.5 GiB per concurrent swift-frontend batch peak budget, minimum 2.
        mem_cap = max(2, int(mem_gib // 3.5))
    else:
        mem_cap = ncpu
    cpu_cap = max(2, ncpu - 2) if ncpu >= 6 else max(1, ncpu)
    if pcores is not None and ncpu <= 10:
        # On 8-core (4P+4E) Apple Silicon Macs, 6 workers saturates all P-cores
        # plus light E-core overlap without triggering kernel swap thrashing.
        cpu_cap = min(cpu_cap, max(pcores, min(ncpu - 2, pcores + 2)))
    total_budget = max(1, min(ncpu, cpu_cap, mem_cap))
    slots = max(1, concurrent_heavy_slots or 1)
    if slots > 1:
        return max(1, total_budget // slots)
    return total_budget


def fast_dev_build_enabled(
    *,
    config: str = "debug",
    env: Optional[Mapping[str, str]] = None,
    measurement_build: bool = False,
) -> bool:
    if measurement_build or config != "debug":
        return False
    effective = env if env is not None else os.environ
    if any(_truthy(effective.get(key)) for key in ("CI", "GITHUB_ACTIONS", "REPOPROMPT_ENABLE_SENTRY")):
        return False
    return not _falsy(effective.get("REPOPROMPT_FAST_DEV_BUILD"))


def fast_debug_build_args(
    *,
    config: str = "debug",
    sentry_enabled: bool = False,
    env: Optional[Mapping[str, str]] = None,
    include_jobs: bool = True,
    concurrent_heavy_slots: Optional[int] = None,
    measurement_build: bool = False,
) -> list[str]:
    """Return consistent fast local debug SwiftPM build flags."""
    effective = env if env is not None else os.environ
    if sentry_enabled or not fast_dev_build_enabled(config=config, env=effective, measurement_build=measurement_build):
        return []
    args: list[str] = []
    if not _truthy(effective.get("REPOPROMPT_ENABLE_INDEX_STORE")):
        args.append("--disable-index-store")

    debug_mode = (effective.get("REPOPROMPT_DEBUG_INFO_MODE") or "").strip().lower()
    full_debug = (
        _truthy(effective.get("REPOPROMPT_FULL_DEBUG_INFO"))
        or debug_mode in {"full", "dwarf"}
    )
    if not full_debug:
        if debug_mode in {"line-tables", "line_tables", "lines"}:
            # Opt-in line tables keep file:line DWARF info while stripping
            # variable/type DIEs (note: Swift Build still runs dsymutil).
            args.extend(["-Xswiftc", "-gline-tables-only"])
        else:
            # Default for local fast debug builds: skip DWARF and dsymutil
            # (~70% smaller .xctest bundles, zero .dSYM bloat, lower link RSS).
            # XCTest assertions still report exact #filePath/#line, and crash
            # traces still carry full Swift symbol names from Mach-O symtabs.
            args.extend(["-debug-info-format", "none"])

    # Keep the toolchain's deduplication policy (see the build modularization ledger).
    args.append("--disable-dead-strip")

    if include_jobs:
        jobs = recommended_swift_build_jobs(effective, concurrent_heavy_slots=concurrent_heavy_slots)
        args.extend(["-j", str(jobs)])
    return args


def _has_products(directory: Path) -> bool:
    if not directory.is_dir():
        return False
    try:
        for entry in directory.iterdir():
            name = entry.name
            if name.endswith((".xctest", ".o", ".swiftmodule", ".dylib")) or name in {
                "RepoPrompt",
                "repoprompt-mcp",
            }:
                return True
    except OSError:
        return False
    return False


def fast_bin_path(
    cwd: Optional[Path],
    *,
    scratch_path: Optional[Path] = None,
    config: str = "debug",
    swiftbuild: Optional[bool] = None,
) -> Optional[Path]:
    """Locate SwiftPM's product output directory without spawning `swift build --show-bin-path`.

    Returns None when the expected directory does not exist or has no built
    products, so callers can safely fall back to `swift build --show-bin-path`.
    """
    root = (cwd or Path.cwd()).resolve()
    scratch = scratch_path if scratch_path is not None else Path(".build")
    if not scratch.is_absolute():
        scratch = root / scratch
    config_title = "Release" if config.lower() == "release" else "Debug"
    config_lower = config.lower()

    swiftbuild_dir = scratch / "out" / "Products" / config_title
    arch = platform.machine() or "arm64"
    native_dir = scratch / f"{arch}-apple-macosx" / config_lower

    if swiftbuild is True:
        return swiftbuild_dir if _has_products(swiftbuild_dir) else None
    if swiftbuild is False:
        return native_dir if _has_products(native_dir) else None

    sb_ok = _has_products(swiftbuild_dir)
    nat_ok = _has_products(native_dir)
    if sb_ok and not nat_ok:
        return swiftbuild_dir
    if nat_ok and not sb_ok:
        return native_dir
    # Timestamps cannot identify the active build engine. Ask SwiftPM if both exist.
    return None


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    debug_args = sub.add_parser("debug-args")
    debug_args.add_argument("--config", default="debug")
    debug_args.add_argument("--sentry", action="store_true")
    debug_args.add_argument("--no-jobs", action="store_true")

    bin_cmd = sub.add_parser("bin-path")
    bin_cmd.add_argument("--cwd", type=Path, default=None)
    bin_cmd.add_argument("--scratch-path", type=Path, default=None)
    bin_cmd.add_argument("--config", default="debug")

    sub.add_parser("jobs")
    sub.add_parser("is-swiftbuild")

    args = parser.parse_args(argv)
    if args.command == "debug-args":
        for token in fast_debug_build_args(
            config=args.config,
            sentry_enabled=args.sentry,
            include_jobs=not args.no_jobs,
        ):
            print(token)
        return 0
    if args.command == "bin-path":
        found = fast_bin_path(args.cwd, scratch_path=args.scratch_path, config=args.config)
        if found is None:
            return 1
        print(found)
        return 0
    if args.command == "jobs":
        print(recommended_swift_build_jobs())
        return 0
    if args.command == "is-swiftbuild":
        print("1" if default_build_system_is_swiftbuild() else "0")
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
