#!/usr/bin/env python3
"""Deterministic hosted CI runner for RepoPrompt CE XCTest suites."""

from __future__ import annotations

import argparse
import codecs
from concurrent.futures import ThreadPoolExecutor, as_completed
import contextlib
import hashlib
import json
import math
import os
import re
import selectors
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterable, Mapping, Optional, Sequence, TextIO

from modularization_ci_artifact import validate as validate_ci_artifact
from swift_imports import sources_import_module
from ci_test_coverage import listed_tests, listing_digest, verify_execution
from ci_admission import build_identity
import ci_process_session as process_session
from build_speed_flags import (
    fast_bin_path,
    fast_debug_build_args,
    fast_dev_build_enabled,
    module_scratch_path,
)

XCTEST_BUNDLE_GLOB = "*.xctest"
SANDBOX_MARKER_NAME = ".issue944-test-sandbox"
CommandExecutor = Callable[[Sequence[str], Optional[Path], Mapping[str, str]], int]


@dataclass(frozen=True)
class ShardSelection:
    suites: tuple[str, ...]
    method_loads: tuple[int, ...]


@dataclass(frozen=True)
class BundleSelection:
    package_bundle: Path | None
    target_bundles: Mapping[str, Path]
    xctest_binary: tuple[str, ...] | None


def parse_suite_methods(list_output: str) -> dict[str, tuple[str, ...]]:
    methods_by_suite: dict[str, set[str]] = {}
    for raw_line in list_output.splitlines():
        line = raw_line.strip()
        if "/" not in line:
            continue
        suite, method = line.split("/", 1)
        if not suite or not method:
            continue
        methods_by_suite.setdefault(suite, set()).add(line)
    return {
        suite: tuple(sorted(methods_by_suite[suite]))
        for suite in sorted(methods_by_suite)
    }


def list_suite_methods(
    swift_binary: str,
    cwd: Path | None,
    *,
    skip_build: bool = False,
) -> dict[str, tuple[str, ...]]:
    if not skip_build:
        subprocess.run([swift_binary, "build", "--build-tests"], check=True, cwd=cwd)
    # Listing can initialize the test bundle just like running it. Only compilation
    # may use the developer environment; do not retry discovery outside this home.
    with tempfile.TemporaryDirectory(prefix="rpce-discovery-") as directory:
        result = subprocess.run(
            [swift_binary, "test", "list", "--skip-build"],
            check=True,
            capture_output=True,
            cwd=cwd,
            text=True,
            env=isolated_suite_environment(Path(directory), "discovery"),
        )
    return parse_suite_methods(result.stdout)


def validate_shard_args(shard_count: int, shard_index: int) -> None:
    if shard_count <= 0:
        raise ValueError("--shard-count must be greater than zero")
    if shard_index < 1 or shard_index > shard_count:
        raise ValueError("--shard-index must be between 1 and --shard-count")


# Advisory selected-suite wall times, rounded UP to integer milliseconds, paired
# with the method count from that same complete observation. Maxima >=25s from
# verified root receipts in run 53182704770 (5677516e1), macos-26 / Xcode_26.6
# developer directory. Artifacts: shard-execution-{1,2}-53182704770-2 and
# shard-execution-{3,4}-53182704770-1. Use each named suite's wall time.
# Exclude interrupted suites and suites with skips from timing samples.
# These 32 owners cover 68.4% of the sampled wall time. Refresh only from
# reviewed complete receipts.
# Unknown/renamed owners use 250ms/method; stale or same-count changed suites can
# still be underestimated. The conservative fallback may exceed a measured row.
# Estimates NEVER select/skip tests or relax deadlines
# or coverage. No clock, environment, cache, or network input may change the plan.
SLOW_SUITE_ESTIMATES = (
    ('RepoPromptCodexProviderTests.CodexAppServerTransportOwnerTests', 26334, 5),
    ('RepoPromptTests.AgentRepromptSubmissionTests', 35354, 73),
    ('RepoPromptTests.AgentRunMCPToolServiceRespondDiagnosticsTests', 28044, 14),
    ('RepoPromptTests.AgentRunStartBudgetTests', 60169, 8),
    ('RepoPromptTests.AgentSavedSessionRuntimeLoadingTests', 168330, 25),
    ('RepoPromptTests.AgentSessionHandoffWorktreeBindingTests', 51116, 25),
    ('RepoPromptTests.AgentSessionLaneFirstSaveTests', 35365, 52),
    ('RepoPromptTests.AgentSessionLinkCatalogScaleTests', 26964, 1),
    ('RepoPromptTests.AgentSessionLinkCodexPromptAdapterTests', 29029, 77),
    ('RepoPromptTests.AgentSessionLinkExecutionRuntimeTests', 43522, 107),
    ('RepoPromptTests.AgentSessionLinkHandoffInheritanceTests', 70162, 134),
    ('RepoPromptTests.AgentSessionLinkRuntimeBridgeTests', 31462, 229),
    ('RepoPromptTests.AgentSessionTargetOperationAuthorizationTests', 175256, 68),
    ('RepoPromptTests.AgentSidebarRowInvalidationTests', 217891, 13),
    ('RepoPromptTests.AgentWorktreeBindingAdmissionTests', 208370, 69),
    ('RepoPromptTests.AgentWorktreeCanonicalAdmissionTests', 28933, 10),
    ('RepoPromptTests.CodemapAutomaticSelectionGraphNativeTests', 35955, 25),
    ('RepoPromptTests.CodexAppServerFramingTests', 34275, 5),
    ('RepoPromptTests.CodexResumeWedgeCommitTests', 26777, 115),
    ('RepoPromptTests.ContextBuilderMultiRootDiscoveryTests', 74533, 42),
    ('RepoPromptTests.ContextBuilderWorkspaceReadinessTests', 27876, 26),
    ('RepoPromptTests.MCPExportWatchdogIntegrationTests', 55372, 84),
    ('RepoPromptTests.MCPStateSubscriptionTests', 26922, 31),
    ('RepoPromptTests.NewWindowInitialSelectionTests', 29573, 161),
    ('RepoPromptTests.OracleGroupCancellationAdapterTests', 67291, 33),
    ('RepoPromptTests.RemoteMutationBehaviorTests', 55119, 20),
    ('RepoPromptTests.SessionAdminInventoryReadTests', 236204, 85),
    ('RepoPromptTests.SessionAdminWorktreeRecoveryTests', 210894, 36),
    ('RepoPromptTests.WorktreeBindingProviderRegressionTests', 128058, 31),
    ('RepoPromptVCSTests.GitDiffEngineCacheTests', 25579, 18),
    ('RepoPromptVCSTests.VCSServiceSharedWorktreeListingTests', 28762, 22),
    ('RepoPromptWorkspaceContextTests.WorkspaceCodemapGraphIncrementalIndexOwningTests', 28853, 8),
)
FALLBACK_METHOD_COST_MS = 250


def _validated_suite_estimates() -> dict[str, tuple[int, int]]:
    estimates: dict[str, tuple[int, int]] = {}
    for row in SLOW_SUITE_ESTIMATES:
        if not isinstance(row, tuple) or len(row) != 3:
            raise ValueError('malformed suite cost estimate row')
        suite, milliseconds, count = row
        if (not isinstance(suite, str)
                or not re.fullmatch(r'[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)+', suite)
                or suite in estimates
                or type(milliseconds) is not int or milliseconds <= 0
                or type(count) is not int or count <= 0):
            raise ValueError(f'invalid or duplicate suite cost estimate: {row!r}')
        estimates[suite] = (milliseconds, count)
    return estimates


def _suite_weight_ms(suite: str, count: int, estimates: Mapping[str, tuple[int, int]]) -> int:
    milliseconds, observed_count = estimates.get(suite, (0, 1))
    # Scale additions upward with integer ceil; removals never lower an estimate.
    scaled = (milliseconds * max(count, observed_count) + observed_count - 1) // observed_count
    return max(FALLBACK_METHOD_COST_MS * count, scaled)


def assign_suites_to_shards(
    method_counts: Mapping[str, int],
    shard_count: int,
) -> tuple[tuple[tuple[str, ...], ...], tuple[int, ...]]:
    if shard_count <= 0:
        raise ValueError("shard_count must be greater than zero")

    estimates = _validated_suite_estimates()
    weights = {}
    for suite, count in method_counts.items():
        if type(count) is not int or count <= 0:
            raise ValueError(f"invalid method count {count!r} for suite {suite}")
        weights[suite] = _suite_weight_ms(suite, count, estimates)
    shards: list[list[str]] = [[] for _ in range(shard_count)]
    loads = [0 for _ in range(shard_count)]
    weight_loads = [0 for _ in range(shard_count)]
    ordered_suites = sorted(
        method_counts.items(),
        key=lambda item: (-weights[item[0]], -item[1], item[0]),
    )
    for suite, method_count in ordered_suites:
        shard = min(range(shard_count), key=lambda index: (weight_loads[index], loads[index], index))
        shards[shard].append(suite)
        weight_loads[shard] += weights[suite]
        loads[shard] += method_count

    return (
        tuple(tuple(sorted(shard)) for shard in shards),
        tuple(loads),
    )


def select_shard(
    method_counts: Mapping[str, int],
    *,
    shard_count: int,
    shard_index: int,
) -> ShardSelection:
    validate_shard_args(shard_count, shard_index)
    shards, loads = assign_suites_to_shards(method_counts, shard_count)
    return ShardSelection(shards[shard_index - 1], loads)


def test_target_for_suite(suite: str) -> str:
    return suite.split(".", 1)[0]


def scratch_path_args(scratch_path: Path | None) -> tuple[str, ...]:
    return ("--scratch-path", str(scratch_path)) if scratch_path is not None else ()


def discover_test_bundles(
    swift_binary: str,
    cwd: Path | None,
    scratch_path: Path | None = None,
    prebuilt_bin_path: Path | None = None,
) -> dict[str, Path]:
    if prebuilt_bin_path is not None:
        bin_path = prebuilt_bin_path
    else:
        # Measurement and CI artifacts must follow SwiftPM's own product resolution.
        fast_dir = fast_bin_path(cwd) if cwd is not None and scratch_path is None and fast_dev_build_enabled() else None
        if fast_dir is not None and any(fast_dir.glob(XCTEST_BUNDLE_GLOB)):
            bin_path = fast_dir
        else:
            try:
                result = subprocess.run(
                    [swift_binary, "build", *scratch_path_args(scratch_path), "--show-bin-path"],
                    check=True,
                    capture_output=True,
                    cwd=cwd,
                    text=True,
                )
            except (OSError, subprocess.CalledProcessError):
                return {}
            bin_path = Path(result.stdout.strip())
    if not bin_path.is_dir():
        return {}
    return {
        path.name.removesuffix(".xctest"): path
        for path in sorted(bin_path.glob(XCTEST_BUNDLE_GLOB))
    }


def package_test_bundle(discovered: Mapping[str, Path]) -> Path | None:
    matches = [
        path
        for name, path in discovered.items()
        if name.endswith("PackageTests")
    ]
    return matches[0] if len(matches) == 1 else None


def target_bundles_for_suites(
    discovered: Mapping[str, Path],
    suites: Iterable[str],
) -> dict[str, Path]:
    targets = {test_target_for_suite(suite) for suite in suites}
    return {
        target: discovered[target]
        for target in sorted(targets)
        if target in discovered
    }


def xctest_binary_path() -> tuple[str, ...]:
    try:
        result = subprocess.run(
            ["xcrun", "--find", "xctest"],
            check=True,
            capture_output=True,
            text=True,
        )
        path = result.stdout.strip()
        if path:
            return (path,)
    except (OSError, subprocess.CalledProcessError):
        pass
    return ("xcrun", "xctest")


def resolve_bundle_selection(
    *,
    swift_binary: str,
    cwd: Path | None,
    suites: Sequence[str],
    prebuilt_bin_path: Path | None = None,
) -> BundleSelection:
    discovered = discover_test_bundles(swift_binary, cwd, prebuilt_bin_path=prebuilt_bin_path)
    if not discovered:
        return BundleSelection(None, {}, None)
    if len(discovered) == 1:
        return BundleSelection(next(iter(discovered.values())), {}, xctest_binary_path())

    package_bundle = package_test_bundle(discovered)
    if package_bundle is not None:
        return BundleSelection(package_bundle, {}, xctest_binary_path())

    target_bundles = target_bundles_for_suites(discovered, suites)
    missing_targets = sorted(
        {
            test_target_for_suite(suite)
            for suite in suites
            if test_target_for_suite(suite) not in target_bundles
        }
    )
    if missing_targets:
        raise ValueError(
            f"missing XCTest bundles for selected targets: {missing_targets}; "
            f"available bundles: {sorted(discovered)}"
        )
    return BundleSelection(None, target_bundles, xctest_binary_path())


def bundle_for_suite(
    suite: str,
    selection: BundleSelection,
) -> Path | None:
    if selection.package_bundle is not None:
        return selection.package_bundle
    return selection.target_bundles.get(test_target_for_suite(suite))


def command_for_suite(
    suite: str,
    *,
    swift_binary: str,
    bundle_selection: BundleSelection,
) -> tuple[str, ...]:
    bundle = bundle_for_suite(suite, bundle_selection)
    if bundle is not None:
        xctest_binary = bundle_selection.xctest_binary or ("xcrun", "xctest")
        return (*xctest_binary, "-XCTest", suite, str(bundle))
    return (swift_binary, "test", "--skip-build", "--filter", suite)


INHERITED_STORAGE_PREFERENCE_ENV = "REPOPROMPT_TEST_INHERITED_STORAGE_PREFERENCE"
USERDEFAULTS_SUITE_ENV = "REPOPROMPT_TEST_USERDEFAULTS_SUITE"
USERDEFAULTS_DYLIB_ENV = "REPOPROMPT_TEST_USERDEFAULTS_DYLIB"
MAX_FAILED_TRANSCRIPT_LINES = 200

_USERDEFAULTS_SANDBOX_SHIM_SOURCE = r"""
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <string.h>
#import <sysexits.h>
#import <unistd.h>

static NSUserDefaults *gIsolatedDefaults = nil;
static NSString *gIsolatedSuiteName = nil;

static NSUserDefaults *rpce_isolatedStandardUserDefaults(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return gIsolatedDefaults;
}

static void rpce_strip_self_from_dyld_insert(const char *self_path) {
    const char *current = getenv("DYLD_INSERT_LIBRARIES");
    if (!current || !*current) {
        return;
    }
    if (!self_path || strcmp(current, self_path) == 0) {
        unsetenv("DYLD_INSERT_LIBRARIES");
        return;
    }
    NSString *target = [NSString stringWithUTF8String:self_path];
    NSArray<NSString *> *parts = [[NSString stringWithUTF8String:current] componentsSeparatedByString:@":"];
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    for (NSString *part in parts) {
        if (part.length > 0 && ![part isEqualToString:target]) {
            [kept addObject:part];
        }
    }
    if (kept.count == 0) {
        unsetenv("DYLD_INSERT_LIBRARIES");
    } else {
        setenv("DYLD_INSERT_LIBRARIES", [[kept componentsJoinedByString:@":"] UTF8String], 1);
    }
}

__attribute__((destructor))
static void rpce_cleanup_isolated_user_defaults(void) {
    @autoreleasepool {
        if (gIsolatedDefaults && gIsolatedSuiteName) {
            [gIsolatedDefaults removePersistentDomainForName:gIsolatedSuiteName];
        }
    }
}

__attribute__((constructor))
static void rpce_install_isolated_user_defaults(void) {
    @autoreleasepool {
        const char *suite = getenv("REPOPROMPT_TEST_USERDEFAULTS_SUITE");
        NSString *suiteName = suite && *suite ? [NSString stringWithUTF8String:suite] : nil;
        const char *self_path = getenv("REPOPROMPT_TEST_USERDEFAULTS_DYLIB");
        rpce_strip_self_from_dyld_insert(self_path);
        unsetenv("REPOPROMPT_TEST_USERDEFAULTS_SUITE");
        unsetenv("REPOPROMPT_TEST_USERDEFAULTS_DYLIB");
        if (!suiteName.length) {
            _exit(EX_CONFIG);
        }
        Class host = [NSUserDefaults class];
        // The app and MCP test bundles can load into this same process. Publish
        // only a verified destination so their constructors reuse this object.
        const void *key = (const void *)sel_registerName("rp_test_isolated_standard_defaults");
        @synchronized (host) {
            NSUserDefaults *installed = objc_getAssociatedObject(host, key);
            if (installed) {
                if (installed != [NSUserDefaults standardUserDefaults]) {
                    _exit(EX_CONFIG);
                }
                return;
            }
            NSUserDefaults *isolated = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
            Method original = class_getClassMethod(host, @selector(standardUserDefaults));
            if (!isolated || !original) {
                _exit(EX_CONFIG);
            }
            gIsolatedSuiteName = suiteName;
            gIsolatedDefaults = isolated;
            method_setImplementation(original, (IMP)rpce_isolatedStandardUserDefaults);
            NSString *probe = NSUUID.UUID.UUIDString;
            [isolated setObject:probe forKey:probe];
            BOOL verified = [[[isolated persistentDomainForName:suiteName] objectForKey:probe] isEqual:probe];
            [isolated removeObjectForKey:probe];
            if (!verified || [NSUserDefaults standardUserDefaults] != isolated) {
                _exit(EX_CONFIG);
            }
            objc_setAssociatedObject(host, key, isolated, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}
""".lstrip()


_MACHO_MAGICS = frozenset(
    (
        b"\xfe\xed\xfa\xce",  # MH_MAGIC
        b"\xfe\xed\xfa\xcf",  # MH_MAGIC_64
        b"\xce\xfa\xed\xfe",  # MH_CIGAM
        b"\xcf\xfa\xed\xfe",  # MH_CIGAM_64
        b"\xca\xfe\xba\xbe",  # FAT_MAGIC
        b"\xbe\xba\xfe\xca",  # FAT_CIGAM
    )
)


def _is_macho_binary(executable: str) -> bool:
    """Whether `executable` resolves directly to a Mach-O binary rather than a `#!` script."""
    resolved = Path(executable)
    if not resolved.is_file():
        found = shutil.which(executable)
        if not found:
            return False
        resolved = Path(found)
    try:
        with resolved.open("rb") as handle:
            return handle.read(4) in _MACHO_MAGICS
    except OSError:
        return False


def compile_userdefaults_sandbox_dylib(
    sandbox_root: Path,
    run: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> Path | None:
    """Compile a test-only macOS DYLD_INSERT_LIBRARIES shim isolating UserDefaults.standard per suite.

    macOS cfprefsd shares the xctest tool's domain (`com.apple.dt.xctest.tool`) across all
    concurrent xctest processes regardless of HOME/CFFIXED_USER_HOME. Injecting this shim redirects
    `+[NSUserDefaults standardUserDefaults]` to a private per-suite domain while preserving
    NSArgumentDomain (`-XCTest`) and immediately strips itself from DYLD_INSERT_LIBRARIES so child
    processes never inherit it.
    """
    if sys.platform != "darwin":
        return None
    sandbox_root.mkdir(parents=True, exist_ok=True)
    source = sandbox_root / "rpce_userdefaults_sandbox.m"
    dylib = sandbox_root / "rpce_userdefaults_sandbox.dylib"
    source.write_text(_USERDEFAULTS_SANDBOX_SHIM_SOURCE, encoding="utf-8")
    try:
        run(
            [
                "xcrun", "clang", "-dynamiclib", "-fobjc-arc",
                "-framework", "Foundation",
                "-o", str(dylib), str(source),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        details = getattr(error, "stderr", "") or str(error)
        raise RuntimeError(f"failed to compile UserDefaults isolation shim: {details.strip()}") from error
    return dylib


def cleanup_userdefaults_suite(
    suite_name: str | None,
    run: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> None:
    """Best-effort cleanup for an isolated macOS defaults domain after a crashed/killed suite."""
    if sys.platform != "darwin" or not suite_name:
        return
    try:
        run(
            ["defaults", "delete", suite_name],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except OSError:
        pass


def read_inherited_storage_preference(
    run: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> str | None:
    """Read-only: the workspace-storage preference test processes inherit before the run starts.

    A fixture killed before restoring `GlobalCustomStorageURL` leaves it pinned in the xctest tool's
    defaults, which cfprefsd keeps outside the sandboxed HOME. The value is handed to the test process
    so the app ignores exactly that inherited value; nothing is written or deleted.
    """
    if sys.platform != "darwin":
        return None
    try:
        result = run(
            ["defaults", "read", "com.apple.dt.xctest.tool", "GlobalCustomStorageURL"],
            capture_output=True, text=True, check=False,
        )
    except OSError:
        return None
    value = (result.stdout or "").strip()
    return value if result.returncode == 0 and value else None


def isolated_suite_environment(
    sandbox_root: Path,
    suite: str,
    base_environment: Mapping[str, str] | None = None,
    inherited_storage_preference: Callable[[], str | None] | None = None,
    userdefaults_dylib: Path | None = None,
    userdefaults_suite: str | None = None,
) -> dict[str, str]:
    digest = hashlib.sha256(suite.encode("utf-8")).hexdigest()[:16]
    suite_root = sandbox_root / digest
    home = suite_root / "home"
    temporary = suite_root / "tmp"
    config = suite_root / "config"
    cache = suite_root / "cache"
    data = suite_root / "data"
    for directory in (home, temporary, config, cache, data):
        directory.mkdir(parents=True, exist_ok=True)
    (suite_root / SANDBOX_MARKER_NAME).touch(exist_ok=True)

    environment = dict(base_environment or os.environ)
    environment.update(
        {
            "HOME": str(home),
            "CFFIXED_USER_HOME": str(home),
            "TMPDIR": str(temporary),
            "TMP": str(temporary),
            "TEMP": str(temporary),
            "XDG_CONFIG_HOME": str(config),
            "XDG_CACHE_HOME": str(cache),
            "XDG_DATA_HOME": str(data),
            "REPOPROMPT_TEST_SANDBOX_ROOT": str(suite_root),
            "NSUnbufferedIO": "YES",
        }
    )
    if userdefaults_dylib is not None:
        suite_domain = userdefaults_suite or f"com.repoprompt.ce.test-sandbox.{uuid.uuid4().hex[:12]}.{digest}"
        existing_insert = environment.get("DYLD_INSERT_LIBRARIES", "")
        dylib_str = str(userdefaults_dylib)
        environment["DYLD_INSERT_LIBRARIES"] = f"{dylib_str}:{existing_insert}" if existing_insert else dylib_str
        environment[USERDEFAULTS_DYLIB_ENV] = dylib_str
        environment[USERDEFAULTS_SUITE_ENV] = suite_domain
    # Looked up at call time so the runner's own unit tests can stub the defaults read.
    inherited = (inherited_storage_preference or read_inherited_storage_preference)()
    environment.pop(INHERITED_STORAGE_PREFERENCE_ENV, None)
    if inherited:
        environment[INHERITED_STORAGE_PREFERENCE_ENV] = inherited
    return environment


def execute_command(
    command: Sequence[str],
    cwd: Path | None,
    environment: Mapping[str, str],
) -> int:
    try:
        return subprocess.run(
            list(command),
            check=False,
            cwd=cwd,
            env=dict(environment),
        ).returncode
    except OSError as error:
        print(f"Unable to launch {command[0]}: {error}", file=sys.stderr)
        return 127


XCTEST_HELPER_RELATIVE_PATH = Path("libexec/swift/pm/swiftpm-xctest-helper")
SWIFT_TESTING_HELPER_RELATIVE_PATH = Path("libexec/swift/pm/swiftpm-testing-helper")
# Swift Testing's EXIT_NO_TESTS_FOUND (EX_UNAVAILABLE); `swift test` treats it as success.
SWIFT_TESTING_NO_TESTS_EXIT = 69
BundleTestLister = Callable[[Path, Mapping[str, str]], Optional[list[str]]]


def sources_import_swift_testing(directory: Path) -> bool:
    """Whether any Swift file under `directory` imports Testing; unreadable files count as yes."""
    if not directory.is_dir():
        return False
    return sources_import_module(directory, "Testing")


def package_uses_swift_testing(root: Path) -> bool:
    """Direct XCTest execution would silently skip Swift Testing tests, so detect them."""
    return sources_import_swift_testing(root / "Tests")


def toolchain_helper_path(swift_binary: str, relative_path: Path) -> Path | None:
    try:
        result = subprocess.run(
            ["xcrun", "--find", swift_binary],
            check=True,
            capture_output=True,
            text=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    swift_path = Path(result.stdout.strip())
    helper = swift_path.parent.parent / relative_path
    return helper if helper.is_file() else None


def xctest_helper_path(swift_binary: str) -> Path | None:
    return toolchain_helper_path(swift_binary, XCTEST_HELPER_RELATIVE_PATH)


def swift_testing_helper_path(swift_binary: str) -> Path | None:
    return toolchain_helper_path(swift_binary, SWIFT_TESTING_HELPER_RELATIVE_PATH)


def swift_testing_command(helper: Path, bundle: Path, test_filter: str | None) -> tuple[str, ...]:
    """The `swift test --build-system swiftbuild` invocation of swiftpm-testing-helper, verbatim.

    Captured from SwiftPM 6.3.3's own process arguments. SwiftPM forwards `--filter` unchanged to
    Swift Testing, so passing it through keeps Swift Testing selection identical by construction.
    """
    binary = str(bundle / "Contents" / "MacOS" / bundle.stem)
    filter_arguments = ("--filter", test_filter) if test_filter else ()
    return (
        str(helper), "--test-bundle-path", binary, "--build-system", "swiftbuild",
        *filter_arguments, binary, "--testing-library", "swift-testing",
    )


def developer_library_environment(base: Mapping[str, str]) -> dict[str, str] | None:
    """Add the platform Developer frameworks that `swift test` exposes to test processes.

    The helper dlopens the bundle, which links XCTest and Testing through @rpath; without these
    paths the load fails. Returns None when the platform path cannot be resolved.
    """
    try:
        result = subprocess.run(
            ["xcrun", "--show-sdk-platform-path"], check=True, capture_output=True, text=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    developer = Path(result.stdout.strip()) / "Developer"
    if not developer.is_dir():
        return None
    additions = {
        "DYLD_FRAMEWORK_PATH": [developer / "Library/Frameworks", developer / "Library/PrivateFrameworks"],
        "DYLD_LIBRARY_PATH": [developer / "usr/lib"],
    }
    environment = dict(base)
    for key, paths in additions.items():
        entries = [str(path) for path in paths]
        if environment.get(key):
            entries.append(environment[key])
        environment[key] = ":".join(entries)
    return environment


def flatten_listed_tests(document: Mapping[str, object]) -> list[str]:
    """Flatten swiftpm-xctest-helper JSON into SwiftPM `Module.Class/method` specifiers."""
    specifiers: list[str] = []

    def is_leaf(node: object) -> bool:
        # Test methods carry no "tests" key; suites always do, even when empty ("tests": []).
        return isinstance(node, Mapping) and "tests" not in node

    def visit(node: Mapping[str, object]) -> None:
        children = node.get("tests")
        if not isinstance(children, list) or not children:
            return
        name = str(node.get("name", ""))
        if all(is_leaf(child) for child in children):
            specifiers.extend(f"{name}/{child.get('name')}" for child in children if child.get("name"))
            return
        for child in children:
            if isinstance(child, Mapping):
                visit(child)

    visit(document)
    return sorted(set(specifiers))


# The bundle constructor refuses unsafe launches with EX_CONFIG. Never retry that refusal.
PREFLIGHT_REFUSED = 78


class PreflightRefused(Exception):
    pass


def helper_bundle_lister(helper: Path) -> BundleTestLister:
    def list_tests(bundle: Path, environment: Mapping[str, str]) -> Optional[list[str]]:
        with tempfile.TemporaryDirectory(prefix="rpce-test-list-") as directory:
            output = Path(directory) / "tests.json"
            try:
                subprocess.run(
                    [str(helper), str(bundle), str(output)],
                    check=True,
                    capture_output=True,
                    text=True,
                    env=dict(environment),
                )
                return flatten_listed_tests(json.loads(output.read_text(encoding="utf-8")))
            except subprocess.CalledProcessError as error:
                details = ((error.stderr or "") + "\n" + (error.stdout or "")).strip()
                if error.returncode == PREFLIGHT_REFUSED:
                    raise PreflightRefused(details) from error
                if details:
                    print(f"swiftpm-xctest-helper failed for {bundle} (exit {error.returncode}):\n{details}",
                          file=sys.stderr, flush=True)
                return None
            except (OSError, ValueError) as error:
                print(f"swiftpm-xctest-helper failed for {bundle}: {error}", file=sys.stderr, flush=True)
                return None

    return list_tests


def module_runtime_environment(
    bundle: Path,
    base: Mapping[str, str],
    root: Path | None = None,
    scratch_path: Path | None = None,
) -> dict[str, str]:
    """Expose swiftbuild-emitted and vendored/artifact dynamic frameworks to xctest tools."""
    search_dirs: list[Path] = []

    def add_dir(path: Path) -> None:
        if path.is_dir() and path not in search_dirs:
            search_dirs.append(path)

    add_dir(bundle.parent)
    add_dir(bundle.parent / "PackageFrameworks")
    if root is not None:
        # The same framework may exist in multiple engines or measurement builds.
        # Only load artifacts from the scratch path used to compile this bundle.
        scratch_root = root / (scratch_path or Path(".build"))
        for base_dir in (root / "Vendor", scratch_root / "artifacts"):
            if not base_dir.is_dir():
                continue
            for framework in sorted(base_dir.rglob("*.framework")):
                parent_name = framework.parent.name
                if not parent_name.startswith("macos") or "maccatalyst" in parent_name:
                    continue
                binary = framework / framework.stem
                if binary.is_file():
                    try:
                        with binary.open("rb") as stream:
                            if stream.read(8) == b"!<arch>\n":
                                continue
                    except OSError:
                        continue
                add_dir(framework.parent)
    if not search_dirs:
        return dict(base)
    environment = dict(base)
    for key in ("DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"):
        entries = [str(path) for path in search_dirs]
        if environment.get(key):
            entries.append(environment[key])
        environment[key] = ":".join(entries)
    return environment


def is_portable_filter(test_filter: str) -> bool:
    """Whether Python `re` and SwiftPM's ICU regex (NSRegularExpression) agree on this filter.

    Accepts literals, escaped punctuation, `.`, `*`, `+`, `?`, `|`, anchors, plain groups, and
    simple character classes. Rejects the constructs whose syntax or meaning differs between the
    two engines: `\\<letter or digit>` escapes, `(?…)` groups, `{}` intervals, and nested or
    set-operation (`[[`, `&&`, `--`) and leading-`]` character classes.
    """
    in_class = False
    index = 0
    while index < len(test_filter):
        character = test_filter[index]
        if character == "\\":
            if index + 1 >= len(test_filter) or test_filter[index + 1].isalnum():
                return False
            index += 2
            continue
        if character in "{}":
            return False
        if in_class:
            if character == "[" or test_filter.startswith(("&&", "--"), index):
                return False
            if character == "]":
                in_class = False
        elif character == "[":
            if test_filter.startswith(("]", "^]"), index + 1):
                return False
            in_class = True
        elif test_filter.startswith("(?", index):
            return False
        index += 1
    if in_class:
        return False
    try:
        re.compile(test_filter)
    except re.error:
        return False
    return True


def select_xctest_specifiers(specifiers: Sequence[str], test_filter: str | None) -> list[str] | None:
    """Apply SwiftPM `--filter` regex semantics; collapse fully selected suites.

    Returns None when equivalence with SwiftPM's matching is not guaranteed (see
    `is_portable_filter`) so callers can fall back to SwiftPM or fail closed.
    """
    if not test_filter:
        return ["All"] if specifiers else []
    if not is_portable_filter(test_filter):
        return None
    pattern = re.compile(test_filter)
    selected = [specifier for specifier in specifiers if pattern.search(specifier)]
    by_suite: dict[str, list[str]] = {}
    for specifier in specifiers:
        by_suite.setdefault(specifier.split("/", 1)[0], []).append(specifier)
    selected_set = set(selected)
    selectors: list[str] = []
    for suite in sorted(by_suite):
        methods = by_suite[suite]
        chosen = [method for method in methods if method in selected_set]
        if not chosen:
            continue
        if len(chosen) == len(methods):
            selectors.append(suite)
        else:
            selectors.extend(chosen)
    return selectors


def split_top_level_alternation(pattern: str) -> list[str] | None:
    """Split a regex on top-level `|` outside `(...)`, `[...]`, and escapes."""
    branches: list[str] = []
    start = 0
    depth = 0
    in_class = False
    index = 0
    while index < len(pattern):
        ch = pattern[index]
        if ch == "\\":
            if index + 1 >= len(pattern):
                return None
            index += 2
            continue
        if in_class:
            if ch == "]":
                in_class = False
        elif ch == "[":
            in_class = True
        elif ch == "(":
            depth += 1
        elif ch == ")":
            if depth == 0:
                return None
            depth -= 1
        elif ch == "|" and depth == 0:
            branches.append(pattern[start:index])
            start = index + 1
        index += 1
    if depth != 0 or in_class:
        return None
    branches.append(pattern[start:])
    return branches


def _candidate_target_bundles(
    discovered: Mapping[str, Path],
    test_filter: str | None,
) -> list[tuple[str, Path]]:
    """Narrow per-target `.xctest` bundles when the filter names explicit target(s)."""
    items = sorted(discovered.items())
    if not test_filter:
        return items
    branches = split_top_level_alternation(test_filter)
    if not branches:
        return items
    # A SwiftPM filter is an unanchored regex. Only a literal target qualifier at
    # the start of every top-level alternative proves that other bundles cannot match.
    targets = set()
    for branch in branches:
        match = re.match(r"^\^([A-Za-z_][A-Za-z_0-9]*Tests)(?:\\\.|\.)(?![?*{])", branch)
        if not match or match.group(1) not in discovered:
            return items
        target = match.group(1)
        if not branch.startswith(f"^{target}\\.") and any(
            other != target and other.startswith(target) for other in discovered
        ):
            return items
        targets.add(target)
    return [(name, path) for name, path in items if name in targets]


def direct_xctest_bundle_invocations(
    *,
    swift_binary: str,
    cwd: Path | None,
    test_filter: str | None,
    environment: Mapping[str, str],
    lister: BundleTestLister | None = None,
    bundle_discovery: Optional[Callable[[str, Path | None], Mapping[str, Path]]] = None,
    xctest_binary: Optional[Callable[[], tuple[str, ...]]] = None,
    scratch_path: Path | None = None,
) -> list[tuple[Path, list[str], tuple[str, ...]]] | None:
    """Resolve one or more direct `(bundle, selectors, argv)` invocations, or None to fall back.

    Supports both legacy native aggregate bundles (`*PackageTests.xctest`) and Swift 6.4+
    Swift Build per-target bundles (`<Target>Tests.xctest`) so local runs never fall back to
    `swift test --skip-build` (which re-evaluates all package manifests under the sandboxed HOME).
    """
    root = cwd or Path.cwd()
    if package_uses_swift_testing(root):
        return None
    if test_filter and not is_portable_filter(test_filter):
        return None
    if bundle_discovery is None:
        discovered = discover_test_bundles(swift_binary, cwd, scratch_path)
    else:
        discovered = bundle_discovery(swift_binary, cwd)
    if not discovered:
        return None
    if lister is None:
        helper = xctest_helper_path(swift_binary)
        if helper is None:
            return None
        lister = helper_bundle_lister(helper)
    binary = (xctest_binary or xctest_binary_path)()

    package_bundle = package_test_bundle(discovered)
    if package_bundle is not None:
        specifiers = lister(package_bundle, environment)
        if specifiers is None:
            return None
        selectors = select_xctest_specifiers(specifiers, test_filter)
        if selectors is None:
            return None
        if not selectors:
            return []
        return [(package_bundle, selectors, (*binary, "-XCTest", ",".join(selectors), str(package_bundle)))]

    candidates = _candidate_target_bundles(discovered, test_filter)
    product_environments: dict[Path, dict[str, str]] = {}
    for _name, bundle in candidates:
        if bundle.parent not in product_environments:
            product_environments[bundle.parent] = module_runtime_environment(bundle, environment, root, scratch_path)

    if len(candidates) > 1:
        max_workers = min(6, len(candidates))
        with ThreadPoolExecutor(max_workers=max_workers) as pool:
            listed = list(
                pool.map(
                    lambda item: (item[1], lister(item[1], product_environments[item[1].parent])),
                    candidates,
                )
            )
    else:
        listed = [(bundle, lister(bundle, product_environments[bundle.parent])) for _name, bundle in candidates]

    invocations: list[tuple[Path, list[str], tuple[str, ...]]] = []
    for bundle, specifiers in listed:
        if specifiers is None:
            return None
        selectors = select_xctest_specifiers(specifiers, test_filter)
        if selectors is None:
            return None
        if selectors:
            invocations.append((bundle, selectors, (*binary, "-XCTest", ",".join(selectors), str(bundle))))
    return invocations


def direct_xctest_command(
    *,
    swift_binary: str,
    cwd: Path | None,
    test_filter: str | None,
    environment: Mapping[str, str],
    lister: BundleTestLister | None = None,
    bundle_discovery: Optional[Callable[[str, Path | None], Mapping[str, Path]]] = None,
    xctest_binary: Optional[Callable[[], tuple[str, ...]]] = None,
    scratch_path: Path | None = None,
) -> tuple[str, ...] | None:
    """Build a single direct xctest invocation, or None when SwiftPM or multi-bundle execution is needed."""
    invocations = direct_xctest_bundle_invocations(
        swift_binary=swift_binary,
        cwd=cwd,
        test_filter=test_filter,
        environment=environment,
        lister=lister,
        bundle_discovery=bundle_discovery,
        xctest_binary=xctest_binary,
        scratch_path=scratch_path,
    )
    if invocations is None:
        return None
    if not invocations:
        return ()
    if len(invocations) == 1:
        return invocations[0][2]
    return None


def _expand_parallel_suites(specifiers: Sequence[str], selectors: Sequence[str]) -> list[str]:
    if list(selectors) == ["All"]:
        return sorted({specifier.split("/", 1)[0] for specifier in specifiers})
    # Keep all selected methods of each suite in one XCTest process. Splitting
    # them across workers would run class fixtures more than once in parallel.
    by_suite: dict[str, list[str]] = {}
    for selector in selectors:
        by_suite.setdefault(selector.partition("/")[0], []).append(selector)
    return [",".join(group) for group in by_suite.values()]


def _run_local_bundle_selectors(
    *,
    bundle: Path,
    selectors: Sequence[str],
    specifiers: Sequence[str],
    swift_binary: str,
    cwd: Path | None,
    base_environment: Mapping[str, str],
    sandbox_root: Path,
    binary: tuple[str, ...],
    executor: CommandExecutor,
    jobs: int,
) -> int:
    xctest_env = {**base_environment, "SWIFT_TESTING_ENABLED": "0"}
    expanded = _expand_parallel_suites(specifiers, selectors)
    if jobs > 1 and len(expanded) > 1:
        return run_selected_suites(
            expanded,
            swift_binary=swift_binary,
            cwd=cwd,
            bundle_selection=BundleSelection(package_bundle=bundle, target_bundles={}, xctest_binary=binary),
            sandbox_root=sandbox_root,
            executor=executor,
            jobs=jobs,
            base_environment=xctest_env,
        )
    command = (*binary, "-XCTest", ",".join(selectors), str(bundle))
    return executor(command, cwd, xctest_env)


def run_local_tests(
    *,
    swift_binary: str,
    cwd: Path | None,
    test_filter: str | None = None,
    test_product: str | None = None,
    executor: CommandExecutor = execute_command,
    direct_command: Callable[..., tuple[str, ...] | None] = direct_xctest_command,
    scratch_path: Path | None = None,
    build_args: Sequence[str] = (),
    jobs: int = 1,
) -> int:
    """Build the package tests, then run the selection in a sandbox.

    `scratch_path` and `build_args` exist for measurement builds (plan P0.5): extra compiler or
    linker flags go to a separate scratch path, so they never invalidate the shared `.build`.
    """
    if build_args and scratch_path is None:
        print("::error::extra build arguments require a separate scratch path")
        return 2
    # Consume conductor's private receipt before any SwiftPM subprocess: manifest
    # caching keys on the environment, so a unique attempt path must not reach it.
    receipt = os.environ.pop("REPOPROMPT_CONDUCTOR_TEST_BUILD_RECEIPT", None)
    # Keep compilation and its caches outside the disposable runtime home.
    environment = dict(os.environ)
    fast_args = (
        tuple(fast_debug_build_args(config="debug", env=environment, measurement_build=scratch_path is not None))
        if scratch_path is None and not build_args
        else ()
    )
    swiftpm_args = (*scratch_path_args(scratch_path), *build_args)
    status = executor((swift_binary, "build", "--build-tests", *swiftpm_args, *fast_args), cwd, environment)
    if status != 0:
        return status
    # Conductor must not interpret assertion/runtime failures as a corrupt seed.
    # Its private receipt lives outside .build and is unique to this attempt.
    if receipt:
        # Advisory: an unavailable receipt retains conductor's existing recovery
        # behavior, but must not replace the actual test result with an I/O error.
        with contextlib.suppress(OSError):
            Path(receipt).touch()
    root = cwd or Path.cwd()
    with tempfile.TemporaryDirectory(prefix="rpce-local-tests-") as directory:
        sandbox_root = Path(directory)
        run_env = isolated_suite_environment(sandbox_root, "local", environment)
        command: tuple[str, ...] | None = None
        multi_invocations: list[tuple[Path, list[str], tuple[str, ...]]] | None = None
        if test_product is None:
            try:
                if direct_command is direct_xctest_command:
                    multi_invocations = direct_xctest_bundle_invocations(
                        swift_binary=swift_binary, cwd=cwd, test_filter=test_filter,
                        environment=run_env, scratch_path=scratch_path,
                    )
                    if multi_invocations is not None:
                        if not multi_invocations:
                            command = ()
                        elif len(multi_invocations) == 1:
                            command = multi_invocations[0][2]
                            run_env = module_runtime_environment(multi_invocations[0][0], run_env, root, scratch_path)
                else:
                    command = direct_command(
                        swift_binary=swift_binary, cwd=cwd, test_filter=test_filter, environment=run_env,
                        scratch_path=scratch_path,
                    )
            except PreflightRefused as error:
                print(f'::error::Test discovery refused: {error}', file=sys.stderr)
                return PREFLIGHT_REFUSED
        if command == ():
            print("No matching test cases were run")
            return 1 if os.environ.get('CI') == 'true' and executor is execute_command else 0
        if multi_invocations and len(multi_invocations) == 1 and jobs > 1 and os.environ.get('CI') != 'true':
            bundle, selectors, argv = multi_invocations[0]
            if "All" not in selectors and len(selectors) > 1:
                return _run_local_bundle_selectors(
                    bundle=bundle, selectors=selectors, specifiers=(),
                    swift_binary=swift_binary, cwd=cwd, base_environment=run_env,
                    sandbox_root=sandbox_root, binary=argv[:-3], executor=executor, jobs=jobs,
                )
        if (
            multi_invocations is not None
            and len(multi_invocations) > 1
            and os.environ.get('CI') != 'true'
        ):
            if jobs > 1:
                all_suites = [sel for _bundle, selectors, _argv in multi_invocations for sel in selectors]
                target_bundles = {bundle.stem: bundle for bundle, _sels, _argv in multi_invocations}
                if all(sel != "All" for sel in all_suites) and len(all_suites) > 1:
                    merged_env = dict(run_env)
                    product_bundles = {bundle.parent: bundle for bundle, _, _ in multi_invocations}
                    for bundle in product_bundles.values():
                        merged_env = module_runtime_environment(bundle, merged_env, root, scratch_path)
                    merged_env["SWIFT_TESTING_ENABLED"] = "0"
                    return run_selected_suites(
                        _expand_parallel_suites((), all_suites),
                        swift_binary=swift_binary,
                        cwd=cwd,
                        bundle_selection=BundleSelection(
                            package_bundle=None,
                            target_bundles=target_bundles,
                            xctest_binary=xctest_binary_path(),
                        ),
                        sandbox_root=sandbox_root,
                        executor=executor,
                        jobs=jobs,
                        base_environment=merged_env,
                    )
            first_failure = 0
            sequential_environments: dict[Path, dict[str, str]] = {}
            for bundle, _selectors, argv in multi_invocations:
                if bundle.parent not in sequential_environments:
                    sequential_environments[bundle.parent] = {
                        **module_runtime_environment(bundle, run_env, root, scratch_path), "SWIFT_TESTING_ENABLED": "0"
                    }
                rc = executor(argv, cwd, sequential_environments[bundle.parent])
                if rc != 0 and first_failure == 0:
                    first_failure = rc
            return first_failure
        if command is None:
            command = (swift_binary, "test", "--skip-build", *swiftpm_args)
            if test_product:
                command += ("--test-product", test_product)
            if test_filter:
                command += ("--filter", test_filter)
        if os.environ.get('CI') == 'true' and executor is execute_command:
            if test_filter and not is_portable_filter(test_filter):
                print('::error::CI cannot prove this test filter matches SwiftPM semantics')
                return 2
            try:
                methods = list_suite_methods(swift_binary, cwd, skip_build=True)
                expected = listed_tests('\n'.join(method for tests in methods.values() for method in tests))
                if test_product:
                    # CI must not infer product membership from an aggregate listing.
                    print('::error::CI test-product execution requires its own authoritative listing')
                    return 2
                if test_filter:
                    expected = [method for method in expected if re.search(test_filter, method)]
                if not expected:
                    raise ValueError('CI filter selected zero tests')
                status, transcript = execute_logged(command, cwd, run_env,
                                                    (cwd or Path.cwd()) / '.build/ci-test-results/local.log')
                verify_execution(expected, transcript, status)
                print(f'Filtered coverage: assigned={len(expected)}, executed={len(expected)}', flush=True)
                return 0
            except (ValueError, subprocess.CalledProcessError) as error:
                print(f'::error::CI local test execution: {error}')
                return 1
        return executor(command, cwd, run_env)


MODULE_TEST_TARGET_PATTERN = re.compile(r"^[A-Za-z][A-Za-z0-9_]*Tests$")


def module_build_command(
    swift_binary: str,
    module: str,
    *,
    env: Mapping[str, str] | None = None,
    scratch_path: Path | None | object = ...,
) -> tuple[str, ...]:
    effective_env = env if env is not None else os.environ
    resolved_scratch = (
        module_scratch_path(swift_binary, effective_env)
        if scratch_path is ...
        else scratch_path
    )
    fast_args = fast_debug_build_args(config="debug", env=effective_env)
    if not fast_args and effective_env.get("REPOPROMPT_CI_NO_DEBUG_INFO") == "1":
        fast_args.extend(["-debug-info-format", "none", "--disable-dead-strip"])
    args: list[str] = [swift_binary, "build", "--build-system", "swiftbuild"]
    if resolved_scratch is not None:
        args.extend(["--scratch-path", str(resolved_scratch)])
    args.extend(["--product", module, *fast_args])
    return tuple(args)


def module_bundle_path(
    swift_binary: str,
    cwd: Path | None,
    module: str,
    *,
    env: Mapping[str, str] | None = None,
    scratch_path: Path | None | object = ...,
) -> Path | None:
    effective_env = env if env is not None else os.environ
    resolved_scratch = (
        module_scratch_path(swift_binary, effective_env)
        if scratch_path is ...
        else scratch_path
    )
    fast_dir = (
        fast_bin_path(cwd, scratch_path=resolved_scratch, swiftbuild=True)
        if fast_dev_build_enabled(env=effective_env) else None
    )
    if fast_dir is not None:
        candidate = fast_dir / f"{module}.xctest"
        if candidate.is_dir():
            return candidate
    cmd = [swift_binary, "build", "--build-system", "swiftbuild"]
    if resolved_scratch is not None:
        cmd.extend(["--scratch-path", str(resolved_scratch)])
    cmd.append("--show-bin-path")
    try:
        result = subprocess.run(
            cmd,
            check=True, capture_output=True, cwd=cwd, text=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    bundle = Path(result.stdout.strip()) / f"{module}.xctest"
    if not bundle.is_absolute() and cwd is not None:
        bundle = cwd / bundle
    return bundle if bundle.is_dir() else None


def run_module_tests(
    *,
    swift_binary: str,
    cwd: Path | None,
    module: str,
    test_filter: str | None = None,
    executor: CommandExecutor = execute_command,
    bundle_locator: Callable[[str, Path | None, str], Path | None] = module_bundle_path,
    lister: BundleTestLister | None = None,
    xctest_binary: Optional[Callable[[], tuple[str, ...]]] = None,
    testing_helper: Optional[Callable[[str], Path | None]] = None,
    testing_environment: Optional[Callable[[Mapping[str, str]], dict[str, str] | None]] = None,
    jobs: int = 1,
) -> int:
    """Build only one test target's dependency closure and run its bundle directly.

    Native SwiftPM links every test target into one aggregate bundle, so a focused run always
    builds and links the whole package. The Swift Build engine emits one bundle per test target,
    which keeps a module's test loop independent of unrelated targets (plan P0.3/P1.3).

    Like `swift test`, XCTest runs first, then Swift Testing when `Tests/<module>` imports it;
    both always run, and the run fails if either fails. Anything that could make selection
    differ from SwiftPM's fails closed instead of silently running fewer tests.
    """
    # Consume conductor's private receipt before any SwiftPM subprocess: manifest
    # caching keys on the environment, so a unique attempt path must not reach it.
    receipt = os.environ.pop("REPOPROMPT_CONDUCTOR_TEST_BUILD_RECEIPT", None)
    if not MODULE_TEST_TARGET_PATTERN.match(module):
        print(f"::error::--module must name a test target (got {module!r})")
        return 2
    test_sources = (cwd or Path.cwd()) / "Tests" / module
    if not test_sources.is_dir():
        print(f"::error::{test_sources} not found; cannot tell whether {module} uses Swift Testing")
        return 2
    testing_helper_binary: Path | None = None
    if sources_import_swift_testing(test_sources):
        testing_helper_binary = (testing_helper or swift_testing_helper_path)(swift_binary)
        if testing_helper_binary is None:
            print(f"::error::{module} imports Testing but swiftpm-testing-helper is unavailable")
            return 2
    if test_filter and not is_portable_filter(test_filter):
        print(f"::error::--filter {test_filter!r} uses regex syntax whose XCTest matching could differ "
              "from SwiftPM's; use a plain name or alternation, or run without --module")
        return 2
    environment = dict(os.environ)
    resolved_scratch = module_scratch_path(swift_binary, environment)
    if receipt:
        with contextlib.suppress(OSError):
            Path(receipt).with_suffix(".started").touch()
    status = executor(
        module_build_command(swift_binary, module, env=environment, scratch_path=resolved_scratch),
        cwd,
        environment,
    )
    if status != 0:
        return status
    if receipt:
        with contextlib.suppress(OSError):
            Path(receipt).touch()
    bundle = (
        module_bundle_path(swift_binary, cwd, module, env=environment, scratch_path=resolved_scratch)
        if bundle_locator is module_bundle_path else bundle_locator(swift_binary, cwd, module)
    )
    if bundle is None:
        scratch_label = resolved_scratch if resolved_scratch is not None else Path(".build")
        print(f"::error::built bundle for {module} was not found under {scratch_label}")
        return 2
    with tempfile.TemporaryDirectory(prefix="rpce-module-tests-") as directory:
        sandbox_root = Path(directory)
        run_env = isolated_suite_environment(sandbox_root, module, environment)
        run_env = module_runtime_environment(bundle, run_env, cwd or Path.cwd(), resolved_scratch)
        if lister is None:
            helper = xctest_helper_path(swift_binary)
            if helper is None:
                print("::error::swiftpm-xctest-helper is unavailable; cannot list module tests")
                return 2
            lister = helper_bundle_lister(helper)
        try:
            specifiers = lister(bundle, run_env)
        except PreflightRefused as error:
            print(f'::error::Test discovery refused: {error}', file=sys.stderr)
            return PREFLIGHT_REFUSED
        if specifiers is None:
            print(f"::error::could not list tests in {bundle}")
            return 2
        selectors = select_xctest_specifiers(specifiers, test_filter)
        if selectors is None:
            print(f"::error::--filter could not be applied to XCTest: {test_filter!r}")
            return 2
        xctest_status = 0
        if selectors:
            binary = (xctest_binary or xctest_binary_path)()
            # As `swift test` does: otherwise xctest also hosts the Swift Testing tests, running them twice.
            xctest_environment = {**run_env, "SWIFT_TESTING_ENABLED": "0"}
            command = (*binary, "-XCTest", ",".join(selectors), str(bundle))
            if os.environ.get('CI') == 'true' and executor is execute_command:
                expected = [s for s in specifiers if not test_filter or re.search(test_filter, s)]
                log_path = (cwd or Path.cwd()) / f'.build/ci-test-results/module-{module}.log'
                xctest_status, transcript = execute_logged(command, cwd, xctest_environment, log_path)
                try:
                    verify_execution(expected, transcript, xctest_status)
                except ValueError as error:
                    print(f'::error::{module}: {error}')
                    return xctest_status or 1
                print(f'Module coverage: {module} assigned={len(expected)}, executed={len(expected)}', flush=True)
            elif jobs > 1:
                xctest_status = _run_local_bundle_selectors(
                    bundle=bundle,
                    selectors=selectors,
                    specifiers=specifiers,
                    swift_binary=swift_binary,
                    cwd=cwd,
                    base_environment=run_env,
                    sandbox_root=sandbox_root,
                    binary=binary,
                    executor=executor,
                    jobs=jobs,
                )
            else:
                xctest_status = executor(command, cwd, xctest_environment)
        elif testing_helper_binary is None:
            print("No matching test cases were run")
            return 1 if os.environ.get('CI') == 'true' else 0
        if xctest_status == PREFLIGHT_REFUSED or testing_helper_binary is None:
            return xctest_status
        testing_env = (testing_environment or developer_library_environment)(run_env)
        if testing_env is None:
            print("::error::could not resolve the platform Developer frameworks for Swift Testing")
            return 2
        testing_status = executor(swift_testing_command(testing_helper_binary, bundle, test_filter), cwd, testing_env)
        if testing_status == SWIFT_TESTING_NO_TESTS_EXIT:
            testing_status = 0
        return xctest_status or testing_status


def suite_timeout_seconds(environment: Mapping[str, str]) -> float:
    """Leave time for diagnostics/other suites before the hosted job's 30 minute limit."""
    raw = environment.get('CI_SUITE_TIMEOUT_SECONDS', '900')
    try:
        seconds = float(raw)
    except ValueError:
        raise ValueError('CI_SUITE_TIMEOUT_SECONDS must be finite and in (0, 1200]') from None
    if not math.isfinite(seconds) or not 0 < seconds <= 1200:
        raise ValueError('CI_SUITE_TIMEOUT_SECONDS must be finite and in (0, 1200]')
    return seconds


def execute_logged(
    command,
    cwd,
    environment,
    log_path: Path,
    *,
    stream_output: bool = True,
    install_sigterm: bool = True,
    cancel_event: threading.Event | None = None,
    active_processes: set[subprocess.Popen] | None = None,
    active_lock: threading.Lock | None = None,
) -> tuple[int, str]:
    """Capture output under a wall deadline, including silent/partial-line hangs.

    Each suite owns a process session. Timeout is a failing attempt (124), never a retry
    or a success receipt. Descendants cannot keep the output reader alive indefinitely.
    """
    seconds = suite_timeout_seconds(environment)  # Reject bad configuration before spawning.
    log_path.parent.mkdir(parents=True, exist_ok=True)
    chunks = []
    last_started = 'no test case start observed'
    pending_line = ''
    with log_path.open('a', encoding='utf-8') as log:
        def emit(text):
            nonlocal last_started, pending_line
            chunks.append(text)
            log.write(text)
            log.flush()
            if stream_output:
                print(text, end='', flush=True)
            pending_line += text
            while '\n' in pending_line:
                line, pending_line = pending_line.split('\n', 1)
                if 'Test Case ' in line and ' started' in line:
                    last_started = line

        log.write('$ ' + ' '.join(command) + '\n')
        log.flush()
        if cancel_event is not None and cancel_event.is_set():
            return 143, ''
        try:
            process = subprocess.Popen(list(command), cwd=cwd, env=dict(environment),
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                       start_new_session=True)
        except OSError as error:
            emit(str(error) + '\n')
            return 127, ''.join(chunks)
        if active_processes is not None and active_lock is not None:
            with active_lock:
                active_processes.add(process)
        assert process.stdout is not None
        deadline = time.monotonic() + seconds
        timed_out = False
        session_stopped = False

        def cancellation_guard():
            return (process_session.defer_cancellation_during_cleanup()
                    if install_sigterm else contextlib.nullcontext())

        def leader_running():
            # After pipe EOF a live child still needs polling. A signal exception
            # inside Popen.poll() can strand the waitpid lock needed by cleanup.
            with cancellation_guard():
                return process.poll() is None

        def stop_session():
            nonlocal session_stopped
            if not session_stopped:
                with cancellation_guard():
                    process_session.terminate_session(process, escalation=((signal.SIGKILL, 1),))
                    process.wait(timeout=5)
                    session_stopped = True

        decoder = codecs.getincrementaldecoder('utf-8')(errors='replace')

        def terminate_runner(signum, _frame):
            # SIGTERM's default action bypasses finally; unwind to kill the detached suite.
            raise SystemExit(128 + signum)

        previous_sigterm = signal.getsignal(signal.SIGTERM) if install_sigterm else None
        try:
            if install_sigterm:
                signal.signal(signal.SIGTERM, terminate_runner)
            with process.stdout, selectors.DefaultSelector() as selector:
                os.set_blocking(process.stdout.fileno(), False)
                selector.register(process.stdout, selectors.EVENT_READ)
                while selector.get_map() or leader_running():
                    if cancel_event is not None and cancel_event.is_set():
                        stop_session()
                        break
                    now = time.monotonic()
                    if now >= deadline:
                        if not timed_out:
                            emit(f'\n::error::Suite {command!r} exceeded {seconds:g}s; '
                                 f'last started: {last_started}\n')
                            timed_out = True
                            process_session.signal_session(process.pid, signal.SIGTERM)
                            deadline = time.monotonic() + 5
                        else:
                            stop_session()
                            break
                    for key, _ in selector.select(timeout=min(0.1, max(0, deadline - time.monotonic()))):
                        data = os.read(key.fd, 65536)
                        if data:
                            emit(decoder.decode(data))
                        else:
                            selector.unregister(key.fileobj)
                if timed_out:
                    # Also kill descendants which closed stdout or survived their leader.
                    stop_session()
                    # Drain only bytes already available; never wait on a surviving pipe owner.
                    for _ in range(16):
                        try:
                            data = os.read(process.stdout.fileno(), 65536)
                        except BlockingIOError:
                            break
                        if not data:
                            break
                        emit(decoder.decode(data))
                emit(decoder.decode(b'', final=True))
            status = process.wait(timeout=5)
            return (124 if timed_out else status), ''.join(chunks)
        finally:
            try:
                stop_session()
            finally:
                if active_processes is not None and active_lock is not None:
                    with active_lock:
                        active_processes.discard(process)
                if install_sigterm and previous_sigterm is not None:
                    signal.signal(signal.SIGTERM, previous_sigterm)


def run_selected_suites(
    suites: Sequence[str],
    *,
    swift_binary: str,
    cwd: Path | None,
    bundle_selection: BundleSelection,
    sandbox_root: Path,
    executor: CommandExecutor = execute_command,
    output: TextIO = sys.stdout,
    suite_methods: Mapping[str, Sequence[str]] | None = None,
    receipt_path: Path | None = None,
    shard_count: int = 1,
    shard_index: int = 1,
    jobs: int = 1,
    base_environment: Mapping[str, str] | None = None,
) -> int:
    if jobs < 1:
        print('::error::--jobs must be >= 1', file=output)
        return 2
    executed = []
    skipped = []
    failures = []
    if suite_methods is not None and (not suites or receipt_path is None):
        print('::error::empty shard or missing receipt destination', file=output)
        return 2
    if receipt_path is not None:
        receipt_path.unlink(missing_ok=True)  # Never reuse a receipt from an interrupted attempt.
        receipt_path.with_suffix('.log').unlink(missing_ok=True)

    def record_suite_result(suite: str, sandbox_dir: str, return_code: int, transcript: str | None) -> None:
        print(f"::group::{suite}", file=output, flush=True)
        print(f"sandbox={sandbox_dir}", file=output)
        verification_error: str | None = None
        if suite_methods is not None and transcript is not None:
            try:
                result = verify_execution(list(suite_methods[suite]), transcript, return_code)
            except ValueError as error:
                verification_error = str(error)
                return_code = return_code or 1
            else:
                executed.extend(result['executed'])
                skipped.extend(result['skipped'])
        if return_code != 0 and transcript:
            lines = transcript.splitlines()
            if len(lines) > MAX_FAILED_TRANSCRIPT_LINES:
                omitted = len(lines) - MAX_FAILED_TRANSCRIPT_LINES
                print(f"... ({omitted} earlier lines omitted; see full shard log artifact) ...", file=output)
                lines = lines[-MAX_FAILED_TRANSCRIPT_LINES:]
            print("\n".join(lines), file=output, flush=True)
        if verification_error is not None:
            print(f'::error::{suite}: {verification_error}', file=output, flush=True)
        print("::endgroup::", file=output, flush=True)
        if return_code != 0:
            print(
                f"::error::{suite} failed with exit status {return_code}",
                file=output,
                flush=True,
            )
            failures.append((suite, return_code))

    if jobs == 1 or len(suites) <= 1:
        for suite in suites:
            command = command_for_suite(
                suite,
                swift_binary=swift_binary,
                bundle_selection=bundle_selection,
            )
            environment = isolated_suite_environment(sandbox_root, suite, base_environment=base_environment)
            if suite_methods is None:
                print(f"::group::{suite}", file=output, flush=True)
                print(f"sandbox={environment['REPOPROMPT_TEST_SANDBOX_ROOT']}", file=output)
                return_code = executor(command, cwd, environment)
                print("::endgroup::", file=output, flush=True)
                if return_code != 0:
                    print(f"::error::{suite} failed with exit status {return_code}", file=output, flush=True)
                    failures.append((suite, return_code))
            else:
                environment['SWIFT_TESTING_ENABLED'] = '0'
                print(f"::group::{suite}", file=output, flush=True)
                print(f"sandbox={environment['REPOPROMPT_TEST_SANDBOX_ROOT']}", file=output)
                return_code, transcript = execute_logged(command, cwd, environment, receipt_path.with_suffix('.log'))
                try:
                    result = verify_execution(list(suite_methods[suite]), transcript, return_code)
                except ValueError as error:
                    print(f'::error::{suite}: {error}', file=output, flush=True)
                    return_code = return_code or 1
                else:
                    executed.extend(result['executed'])
                    skipped.extend(result['skipped'])
                print("::endgroup::", file=output, flush=True)
                if return_code != 0:
                    print(f"::error::{suite} failed with exit status {return_code}", file=output, flush=True)
                    failures.append((suite, return_code))
    else:
        userdefaults_dylib: Path | None = None
        if sys.platform == "darwin":
            try:
                userdefaults_dylib = compile_userdefaults_sandbox_dylib(sandbox_root)
            except RuntimeError as error:
                print(f"::error::{error}", file=output, flush=True)
                return 2
        run_token = uuid.uuid4().hex[:12]
        # Schedule slowest suites first (LPT by weight, then method count) so
        # low-method-count slow integration suites start at t=0 rather than tail-straggling.
        if suite_methods is not None:
            estimates = _validated_suite_estimates()
            ordered = sorted(
                suites,
                key=lambda s: (-_suite_weight_ms(s, len(suite_methods[s]), estimates), -len(suite_methods[s]), s),
            )
        else:
            ordered = list(suites)
        cancel_event = threading.Event()
        active_processes: set[subprocess.Popen] = set()
        active_lock = threading.Lock()
        in_main_thread = threading.current_thread() is threading.main_thread()
        previous_sigterm = signal.getsignal(signal.SIGTERM) if in_main_thread else None

        def stop_active_suites():
            cancel_event.set()
            with active_lock:
                procs = list(active_processes)
            for proc in procs:
                process_session.terminate_session(proc, escalation=((signal.SIGKILL, 1),))

        def handle_sigterm(signum, _frame):
            # Keep repeated signals out of both the active set and child wait locks.
            with process_session.defer_cancellation_during_cleanup():
                stop_active_suites()
                raise SystemExit(128 + signum)

        def run_one(suite: str) -> tuple[str, str, int, str | None, Path | None]:
            command = command_for_suite(
                suite,
                swift_binary=swift_binary,
                bundle_selection=bundle_selection,
            )
            inject_dylib = userdefaults_dylib if (userdefaults_dylib is not None and _is_macho_binary(command[0])) else None
            digest = hashlib.sha256(suite.encode("utf-8")).hexdigest()[:16]
            suite_domain = f"com.repoprompt.ce.test-sandbox.{run_token}.{digest}" if inject_dylib is not None else None
            environment = isolated_suite_environment(
                sandbox_root,
                suite,
                base_environment=base_environment,
                userdefaults_dylib=inject_dylib,
                userdefaults_suite=suite_domain,
            )
            sandbox_dir = environment['REPOPROMPT_TEST_SANDBOX_ROOT']
            if suite_methods is None and executor is not execute_command:
                try:
                    if cancel_event.is_set():
                        return suite, sandbox_dir, 128 + signal.SIGTERM, None, None
                    return_code = executor(command, cwd, environment)
                finally:
                    cleanup_userdefaults_suite(suite_domain)
                return suite, sandbox_dir, return_code, None, None
            environment['SWIFT_TESTING_ENABLED'] = '0'
            per_suite_log = Path(sandbox_dir) / 'suite.log'
            return_code = 1
            try:
                return_code, transcript = execute_logged(
                    command, cwd, environment, per_suite_log,
                    stream_output=suite_methods is None, install_sigterm=False,
                    cancel_event=cancel_event,
                    active_processes=active_processes, active_lock=active_lock,
                )
            finally:
                if return_code != 0 or suite_methods is None:
                    cleanup_userdefaults_suite(suite_domain)
            return suite, sandbox_dir, return_code, transcript if suite_methods is not None else None, per_suite_log

        if in_main_thread:
            signal.signal(signal.SIGTERM, handle_sigterm)
        try:
            combined_log = receipt_path.with_suffix('.log') if receipt_path is not None else None
            if combined_log is not None:
                combined_log.parent.mkdir(parents=True, exist_ok=True)
            with ThreadPoolExecutor(max_workers=jobs) as pool:
                futures = [pool.submit(run_one, suite) for suite in ordered]
                for future in as_completed(futures):
                    suite, sandbox_dir, return_code, transcript, per_suite_log = future.result()
                    if combined_log is not None and per_suite_log is not None and per_suite_log.is_file():
                        with combined_log.open('a', encoding='utf-8') as out_log:
                            out_log.write(per_suite_log.read_text(encoding='utf-8', errors='replace'))
                    record_suite_result(suite, sandbox_dir, return_code, transcript)
        finally:
            try:
                guard = (process_session.defer_cancellation_during_cleanup()
                         if in_main_thread else contextlib.nullcontext())
                with guard:
                    stop_active_suites()
            finally:
                if in_main_thread and previous_sigterm is not None:
                    signal.signal(signal.SIGTERM, previous_sigterm)
    if failures:
        print(f'::error::Shard {shard_index}/{shard_count}: {len(failures)} of {len(suites)} suites failed; '
              'all assigned suites were attempted once, no success receipt was published',
              file=output, flush=True)
        for suite, status in failures:
            print(f'  {suite}: exit {status}', file=output, flush=True)
        return failures[0][1]
    if suite_methods is not None:
        full_listing = listed_tests('\n'.join(method for methods in suite_methods.values() for method in methods))
        assigned = sorted(method for suite in suites for method in suite_methods[suite])
        receipt = {'schema': 1, 'shard_index': shard_index, 'shard_count': shard_count,
                   'listing_sha256': listing_digest(full_listing), 'assigned': assigned,
                   'executed': sorted(executed), 'skipped': sorted(skipped)}
        identity = build_identity(cwd or Path.cwd())
        if identity is not None:
            receipt['admission'] = identity['context']
            receipt['producer'] = f'build-and-test-{shard_index}'
        receipt_path.write_text(json.dumps(receipt, sort_keys=True) + '\n')
        print(f'Coverage: assigned={len(assigned)}, executed={len(executed)}, skipped={len(skipped)}',
              file=output, flush=True)
    return 0


def print_selection_summary(
    *,
    selection: ShardSelection,
    suite_methods: Mapping[str, Sequence[str]],
    shard_count: int,
    shard_index: int,
    output: TextIO,
) -> None:
    method_count = sum(len(suite_methods[suite]) for suite in selection.suites)
    print(
        f"Selected test shard {shard_index}/{shard_count}: "
        f"{len(selection.suites)} suites, {method_count} methods; "
        f"all shard method loads={list(selection.method_loads)}",
        file=output,
    )


def verify_transferred_build(root: Path) -> str | None:
    """Fail closed before shard discovery when test products or gate attestations are missing."""
    try:
        validate_ci_artifact(root)
    except ValueError as error:
        return str(error)
    return None


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run deterministic RepoPrompt CE XCTest suites."
    )
    parser.add_argument("--local", action="store_true", help="Build, then run sandboxed local tests with SwiftPM selection")
    parser.add_argument("--skip-build", action="store_true", help="CI shard: discover and run transferred test bundles without compiling")
    parser.add_argument("--filter", dest="test_filter")
    parser.add_argument("--test-product")
    parser.add_argument("--module", help="Build and run only this test target (Swift Build engine)")
    parser.add_argument("--swift-binary", default="swift")
    parser.add_argument("--cwd", type=Path, default=None)
    parser.add_argument("--shard-count", type=int, default=1)
    parser.add_argument("--shard-index", type=int, default=1)
    parser.add_argument("--jobs", type=int, help="Concurrent isolated suite workers per shard")
    parser.add_argument("--scratch-path", type=Path, help="Measurement builds: SwiftPM scratch path for --local")
    parser.add_argument(
        "--build-arg", dest="build_args", action="append", default=[],
        help="Measurement builds: extra SwiftPM build argument (use --build-arg=VALUE); requires --scratch-path",
    )
    args = parser.parse_args(argv)
    if args.jobs is None:
        raw_jobs = os.environ.get("REPOPROMPT_LOCAL_TEST_JOBS", "").strip() if args.local else ""
        if raw_jobs and not raw_jobs.isdecimal():
            parser.error("REPOPROMPT_LOCAL_TEST_JOBS must be a positive integer")
        args.jobs = int(raw_jobs or "1")
    if args.jobs < 1:
        parser.error("--jobs must be >= 1")
    if args.local and args.skip_build:
        parser.error("--local cannot be combined with --skip-build")
    if args.local and (args.shard_count != 1 or args.shard_index != 1):
        parser.error("--local cannot be combined with sharding")
    if not args.local and (args.test_filter or args.test_product or args.module):
        parser.error("--filter, --test-product, and --module require --local")
    if args.module and args.test_product:
        parser.error("--module cannot be combined with --test-product")
    if (args.scratch_path or args.build_args) and (not args.local or args.module):
        parser.error("--scratch-path and --build-arg apply only to --local runs without --module")
    if args.build_args and not args.scratch_path:
        parser.error("--build-arg requires --scratch-path")
    return args


def main(argv: Sequence[str]) -> int:
    args = parse_args(argv)
    if args.local and args.module:
        return run_module_tests(
            swift_binary=args.swift_binary, cwd=args.cwd,
            module=args.module, test_filter=args.test_filter,
            jobs=args.jobs,
        )
    if args.local:
        return run_local_tests(
            swift_binary=args.swift_binary, cwd=args.cwd,
            test_filter=args.test_filter, test_product=args.test_product,
            scratch_path=args.scratch_path, build_args=tuple(args.build_args),
            jobs=args.jobs,
        )
    prebuilt_bin_path = None
    if args.skip_build:
        root = args.cwd or Path.cwd()
        try:
            prebuilt_bin_path = validate_ci_artifact(root)
        except ValueError as error:
            print(f"::error::{error}", file=sys.stderr)
            return 2
    try:
        validate_shard_args(args.shard_count, args.shard_index)
        if args.skip_build:
            listing = ((args.cwd or Path.cwd()) / '.build/modularization/ci-test-list.txt').read_text(encoding='utf-8')
            suite_methods = parse_suite_methods("\n".join(listed_tests(listing)))
        else:
            suite_methods = list_suite_methods(args.swift_binary, args.cwd)
    except ValueError as error:
        print(f"::error::{error}")
        return 2
    except subprocess.CalledProcessError as error:
        print(f"::error::swift test list failed with status {error.returncode}")
        if error.stdout:
            print(error.stdout, end="")
        if error.stderr:
            print(error.stderr, end="", file=sys.stderr)
        return error.returncode or 1

    selected_suites = tuple(sorted(suite_methods))
    method_counts = {
        suite: len(suite_methods[suite])
        for suite in selected_suites
    }
    try:
        selection = select_shard(
            method_counts,
            shard_count=args.shard_count,
            shard_index=args.shard_index,
        )
    except ValueError as error:
        print(f"::error::{error}")
        return 2

    print_selection_summary(
        selection=selection,
        suite_methods=suite_methods,
        shard_count=args.shard_count,
        shard_index=args.shard_index,
        output=sys.stdout,
    )
    if not selection.suites:
        print("::error::empty shard; refusing silent success")
        return 2

    try:
        bundle_selection = resolve_bundle_selection(
            swift_binary=args.swift_binary,
            cwd=args.cwd,
            suites=selection.suites,
            prebuilt_bin_path=prebuilt_bin_path,
        )
    except ValueError as error:
        print(f"::error::{error}")
        return 2

    with tempfile.TemporaryDirectory(prefix="rpce-tests-") as directory:
        return run_selected_suites(
            selection.suites,
            swift_binary=args.swift_binary,
            cwd=args.cwd,
            bundle_selection=bundle_selection,
            sandbox_root=Path(directory),
            suite_methods=suite_methods,
            receipt_path=(args.cwd or Path.cwd()) / f'.build/ci-test-results/shard-{args.shard_index}.json',
            shard_count=args.shard_count, shard_index=args.shard_index,
            jobs=args.jobs,
        )


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
