#!/usr/bin/env python3
"""Unit tests for shared local build-speed flags, swiftbuild routing, and fast bin discovery."""

from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import build_speed_flags as speed  # noqa: E402
import ci_app_test_runner as runner  # noqa: E402
import conductor  # noqa: E402
import modularization_test_target as target  # noqa: E402


class BuildSpeedFlagsTests(unittest.TestCase):
    def test_fast_debug_args_disabled_in_ci_release_measurement_and_opt_out(self) -> None:
        self.assertEqual(speed.fast_debug_build_args(config="release", env={}), [])
        self.assertEqual(speed.fast_debug_build_args(config="debug", env={"CI": "true"}), [])
        self.assertEqual(
            speed.fast_debug_build_args(config="debug", env={}, measurement_build=True),
            [],
        )
        self.assertEqual(
            speed.fast_debug_build_args(config="debug", env={"REPOPROMPT_FAST_DEV_BUILD": "0"}),
            [],
        )

        for key in ("CI", "GITHUB_ACTIONS", "REPOPROMPT_ENABLE_SENTRY"):
            with self.subTest(key=key):
                env = {key: "true", "REPOPROMPT_FAST_DEV_BUILD": "1"}
                self.assertEqual(speed.fast_debug_build_args(env=env), [])

    def test_fast_debug_args_default_and_overrides(self) -> None:
        args = speed.fast_debug_build_args(
            config="debug",
            env={"REPOPROMPT_SWIFT_BUILD_JOBS": "5"},
        )
        self.assertIn("--disable-index-store", args)
        self.assertIn("-debug-info-format", args)
        self.assertIn("none", args)
        self.assertNotIn("-gline-tables-only", args)
        self.assertIn("--disable-dead-strip", args)
        self.assertNotIn("-no_deduplicate", args)
        self.assertEqual(args[-2:], ["-j", "5"])

        with_idx = speed.fast_debug_build_args(
            config="debug",
            env={"REPOPROMPT_ENABLE_INDEX_STORE": "1", "REPOPROMPT_SWIFT_BUILD_JOBS": "4"},
        )
        self.assertNotIn("--disable-index-store", with_idx)

        line_tables = speed.fast_debug_build_args(
            config="debug",
            env={"REPOPROMPT_DEBUG_INFO_MODE": "line-tables", "REPOPROMPT_SWIFT_BUILD_JOBS": "4"},
        )
        self.assertIn("-gline-tables-only", line_tables)
        self.assertNotIn("-debug-info-format", line_tables)

        full_dbg = speed.fast_debug_build_args(
            config="debug",
            env={"REPOPROMPT_FULL_DEBUG_INFO": "1", "REPOPROMPT_SWIFT_BUILD_JOBS": "4"},
        )
        self.assertNotIn("-debug-info-format", full_dbg)
        self.assertNotIn("-gline-tables-only", full_dbg)

        sentry = speed.fast_debug_build_args(
            config="debug",
            sentry_enabled=True,
            env={"REPOPROMPT_SWIFT_BUILD_JOBS": "4"},
        )
        self.assertEqual(sentry, [])

    def test_recommended_jobs_prevents_swap_oversubscription(self) -> None:
        mac_24g_8c = (8, 4, 24 * 1024**3)
        self.assertEqual(
            speed.recommended_swift_build_jobs({}, concurrent_heavy_slots=1, hardware=mac_24g_8c),
            6,
        )
        self.assertEqual(
            speed.recommended_swift_build_jobs({}, concurrent_heavy_slots=2, hardware=mac_24g_8c),
            3,
        )
        mac_64g_16c = (16, 12, 64 * 1024**3)
        self.assertEqual(
            speed.recommended_swift_build_jobs({}, concurrent_heavy_slots=1, hardware=mac_64g_16c),
            14,
        )

    def test_compiler_budget_reaches_the_app_free_module_build(self) -> None:
        registry = conductor.OperationRegistry(Path.cwd())
        args = {"module": "RepoPromptFoundationTests"}
        env = {"REPOPROMPT_DEV_HEAVY_SLOTS": "2", "REPOPROMPT_DEFAULT_BUILD_SYSTEM": "swiftbuild"}
        with mock.patch.object(speed, "host_hardware_profile", return_value=(8, 4, 24 * 1024**3)):
            request = {"operation": "test", "args": args, "env": env}
            job_env = registry.prepare(request)[3]
            self.assertNotIn("REPOPROMPT_SWIFT_BUILD_JOBS", env)
            command = runner.module_build_command("swift", args["module"], env=job_env)
            self.assertEqual(command[-2:], ("-j", "3"))
            override = dict(env, REPOPROMPT_SWIFT_BUILD_JOBS="1")
            job_env = registry.prepare(dict(request, env=override))[3]
            self.assertEqual(job_env["REPOPROMPT_SWIFT_BUILD_JOBS"], "1")
            for key in ("CI", "REPOPROMPT_ENABLE_SENTRY"):
                self.assertNotIn("REPOPROMPT_SWIFT_BUILD_JOBS", registry.prepare(dict(request, env={key: "1"}))[3])
            self.assertEqual(conductor.heavy_job_class("test", {"module": "RepoPromptTests"}), "app-or-aggregate")
            self.assertNotIn("REPOPROMPT_SWIFT_BUILD_JOBS",
                             registry.prepare(dict(request, args={"module": "RepoPromptTests"}))[3])
        self.assertEqual(speed.recommended_swift_build_jobs(
            {}, concurrent_heavy_slots=2, hardware=(4, 2, 8 * 1024**3)), 1)

    def test_preclone_estimate_excludes_all_sanitized_content(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / ".build"
            retained = root / "out/objects/main.o"
            retained.parent.mkdir(parents=True)
            retained.write_bytes(os.urandom(8192))
            os.link(retained, root / "hardlink")
            outside = Path(tmp) / "external"
            outside.mkdir()
            (outside / "external.dat").write_bytes(os.urandom(8192))
            (root / "symlink").symlink_to(outside)
            for rel in ("swiftbuild", "xcode", "out/ModuleCache", "other/ModuleCache.noindex",
                        "out/scratch/SDKStatCaches.noindex", "measure", "xcode-custom",
                        "out/Products/Debug/RepoPrompt.dSYM",
                        "out/Products/Debug/RepoPromptTests.xctest/Contents/MacOS/RepoPromptTests.dSYM"):
                path = root / rel
                path.mkdir(parents=True)
                (path / "discarded").write_bytes(os.urandom(8192))
            (retained.parent / "build.log").write_bytes(os.urandom(8192))
            inputs = [
                root / "checkouts/SDK/Resources/Debug/Imported.dSYM/keep",
                root / "artifacts/SDK/Vendor.xcframework/Products/Debug/SDK.framework.dSYM/keep",
                root / "repositories/Vendor.dSYM/keep",
            ]
            for resource in inputs:
                resource.parent.mkdir(parents=True)
                resource.write_bytes(os.urandom(8192))
            estimate = conductor.BuildCacheManager._pre_clone_retained_usage_bytes
            expected = sum(item.stat().st_blocks * 512 for item in [retained, *inputs])
            self.assertEqual(estimate(root), expected)
            conductor.BuildCacheManager._sanitize_seed(root)
            self.assertFalse((root / "out/Products/Debug/RepoPrompt.dSYM").exists())
            self.assertFalse((root / "out/Products/Debug/RepoPromptTests.xctest/Contents/MacOS/RepoPromptTests.dSYM").exists())
            self.assertTrue(retained.is_file())
            self.assertTrue(all(item.is_file() for item in inputs))
            self.assertEqual(estimate(root), expected)
            with mock.patch.object(conductor.os, "scandir", side_effect=PermissionError):
                self.assertIsNone(estimate(root))

    def test_module_scratch_path_unifies_on_swiftbuild_and_isolates_on_native(self) -> None:
        self.assertIsNone(
            speed.module_scratch_path("swift", {"REPOPROMPT_DEFAULT_BUILD_SYSTEM": "swiftbuild"})
        )
        self.assertEqual(
            speed.module_scratch_path("swift", {"REPOPROMPT_DEFAULT_BUILD_SYSTEM": "native"}),
            Path(".build/swiftbuild"),
        )
        self.assertEqual(
            speed.module_scratch_path("swift", {"REPOPROMPT_MODULE_SCRATCH_PATH": ".build/custom"}),
            Path(".build/custom"),
        )
        self.assertIsNone(
            speed.module_scratch_path("swift", {"REPOPROMPT_MODULE_SCRATCH_PATH": ".build"})
        )

    def test_fast_bin_path_requires_real_products(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            products = root / ".build/out/Products/Debug"
            products.mkdir(parents=True)
            self.assertIsNone(speed.fast_bin_path(root, swiftbuild=True))
            (products / "CoreTests.xctest").mkdir()
            self.assertEqual(speed.fast_bin_path(root, swiftbuild=True), products.resolve())
            with mock.patch.object(speed.platform, "machine", return_value="arm64"):
                native = root / ".build/arm64-apple-macosx/debug"
                native.mkdir(parents=True)
                (native / "CoreTests.xctest").mkdir()
                self.assertIsNone(speed.fast_bin_path(root))
                self.assertEqual(speed.fast_bin_path(root, swiftbuild=True), products.resolve())
                self.assertEqual(speed.fast_bin_path(root, swiftbuild=False), native.resolve())


class RoutingAndDirectMultiBundleTests(unittest.TestCase):
    def test_resolve_includes_app_tests_and_single_target_alternations_when_enabled(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            catalog = {
                "modules": {
                    "RepoPromptApp": {
                        "source_root": "Sources/RepoPrompt",
                        "allowed_dependencies": ["Core"],
                        "test_target": "RepoPromptTests",
                    },
                    "Core": {
                        "source_root": "Sources/Core",
                        "allowed_dependencies": [],
                        "test_target": "CoreTests",
                        "app_free_tests": True,
                    },
                    "CoreTests": {"source_root": "Tests/CoreTests", "allowed_dependencies": ["Core"]},
                    "RepoPromptTests": {
                        "source_root": "Tests/RepoPromptTests",
                        "allowed_dependencies": ["RepoPromptApp"],
                    },
                }
            }
            (root / "Scripts/modularization").mkdir(parents=True)
            (root / "Scripts/modularization/modules.json").write_text(json.dumps(catalog))
            (root / "Tests/CoreTests").mkdir(parents=True)
            (root / "Tests/RepoPromptTests").mkdir(parents=True)
            (root / "Tests/CoreTests/FeatureTests.swift").write_text(
                "final class FeatureTests { func testFeature() {} }\n"
            )
            (root / "Tests/RepoPromptTests/AlphaAppTests.swift").write_text(
                "final class AlphaAppTests { func testOne() {} func testTwo() {} }\n"
            )
            (root / "Tests/RepoPromptTests/BetaAppTests.swift").write_text(
                "final class BetaAppTests { func testBetaOnly() {} }\n"
            )

            self.assertIsNone(target.resolve(root, "AlphaAppTests", include_app_tests=False))
            self.assertEqual(target.resolve(root, "AlphaAppTests", include_app_tests=True), "RepoPromptTests")
            self.assertEqual(
                target.resolve(root, "RepoPromptTests.AlphaAppTests/testFoo", include_app_tests=True),
                "RepoPromptTests",
            )
            self.assertEqual(
                target.resolve(root, "AlphaAppTests|BetaAppTests", include_app_tests=True),
                "RepoPromptTests",
            )
            self.assertEqual(
                target.resolve(root, "RepoPromptTests.(AlphaAppTests|BetaAppTests)", include_app_tests=True),
                "RepoPromptTests",
            )
            self.assertEqual(
                target.resolve(root, "RepoPromptTests.AlphaAppTests/test(One|Two)", include_app_tests=True),
                "RepoPromptTests",
            )
            self.assertEqual(
                target.resolve(root, "AlphaAppTests/test(One|Two)|BetaAppTests", include_app_tests=True),
                "RepoPromptTests",
            )
            self.assertEqual(
                target.resolve(root, "testOne|testBetaOnly", include_app_tests=True),
                "RepoPromptTests",
            )
            self.assertEqual(
                target.resolve(root, "RepoPromptTests.(AlphaAppTests)|/(testBetaOnly)", include_app_tests=True),
                "RepoPromptTests",
            )
            # Non-portable regex syntax must stay off --module so run_module_tests never rejects it.
            self.assertIsNone(
                target.resolve(root, "RepoPromptTests.AlphaAppTests/test{1,2}", include_app_tests=True)
            )
            self.assertIsNone(
                target.resolve(root, "FeatureTests|AlphaAppTests", include_app_tests=True)
            )
            self.assertIsNone(
                target.resolve(root, "testFeature|testOne", include_app_tests=True)
            )

            (root / "Tests/CoreTests/DomainAlphaAppTests.swift").write_text("final class DomainAlphaAppTests {}\n")
            self.assertIsNone(target.resolve(root, "AlphaAppTests", include_app_tests=True))
            self.assertIsNone(target.resolve(root, "AlphaAppTests|BetaAppTests", include_app_tests=True))
            # Anchored or exclusive target qualifier still routes cleanly even when suite substring collides.
            self.assertEqual(
                target.resolve(root, "RepoPromptTests.(AlphaAppTests|BetaAppTests)", include_app_tests=True),
                "RepoPromptTests",
            )
            # A wildcard dot may consume the slash before a method on another module's suite.
            # Swift allows comments and escaped identifiers between a declaration and its name.
            for declaration in ('class `FakeRepoPromptTests`', 'class /* suite */ FakeRepoPromptTests'):
                (root / "Tests/CoreTests/Collision.swift").write_text(
                    f"final {declaration}: XCTestCase {{ func testShadow() {{}} }}\n"
                )
                self.assertIsNone(
                    target.resolve(root, "RepoPromptTests.(AlphaAppTests|testShadow)", include_app_tests=True),
                    declaration,
                )
            # If another target declares a type containing the target name, unanchored prefix falls back safely.
            (root / "Tests/CoreTests/Collision.swift").write_text("final class FakeRepoPromptTestsHelper {}\n")
            self.assertIsNone(
                target.resolve(root, "RepoPromptTests.(AlphaAppTests|BetaAppTests)", include_app_tests=True)
            )
            self.assertEqual(
                target.resolve(root, r"^RepoPromptTests\.(AlphaAppTests|BetaAppTests)", include_app_tests=True),
                "RepoPromptTests",
            )

    def test_direct_xctest_supports_swiftbuild_per_target_bundles(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            discovered = {
                "CoreTests": root / "CoreTests.xctest",
                "RepoPromptTests": root / "RepoPromptTests.xctest",
            }
            listed_by_bundle = {
                root / "CoreTests.xctest": ["CoreTests.FeatureTests/testOne"],
                root / "RepoPromptTests.xctest": ["RepoPromptTests.AppTests/testTwo"],
            }
            inspected: list[Path] = []

            def lister(bundle: Path, _env):
                inspected.append(bundle)
                return listed_by_bundle[bundle]

            cmd = runner.direct_xctest_command(
                swift_binary="swift",
                cwd=root,
                test_filter=r"^RepoPromptTests\.(AppTests|OtherTests)",
                environment={"HOME": "/sandbox"},
                lister=lister,
                bundle_discovery=lambda _s, _c: discovered,
                xctest_binary=lambda: ("/x/xctest",),
            )
            self.assertEqual(
                cmd,
                ("/x/xctest", "-XCTest", "RepoPromptTests.AppTests", str(root / "RepoPromptTests.xctest")),
            )
            self.assertEqual(inspected, [root / "RepoPromptTests.xctest"])

            invocations = runner.direct_xctest_bundle_invocations(
                swift_binary="swift",
                cwd=root,
                test_filter="FeatureTests|AppTests",
                environment={"HOME": "/sandbox"},
                lister=lister,
                bundle_discovery=lambda _s, _c: discovered,
                xctest_binary=lambda: ("/x/xctest",),
            )
            self.assertIsNotNone(invocations)
            self.assertEqual(len(invocations), 2)

            for pattern in ("FeatureTests.*", "FeatureTests.*|RepoPromptTests.AppTests"):
                with self.subTest(pattern=pattern):
                    inspected.clear()
                    selected = runner.direct_xctest_bundle_invocations(
                        swift_binary="swift", cwd=root, test_filter=pattern, environment={"HOME": "/sandbox"},
                        lister=lister, bundle_discovery=lambda _s, _c: discovered,
                        xctest_binary=lambda: ("/x/xctest",),
                    )
                    self.assertEqual(set(inspected), set(discovered.values()))
                    self.assertEqual(len(selected), 2 if "|" in pattern else 1)
                    self.assertEqual(selected[0][1], ["CoreTests.FeatureTests"])

    def test_job_builds_app_index_respects_disabled_index_store(self) -> None:
        self.assertFalse(conductor.job_builds_app_index("build", {}, env={}))
        self.assertTrue(
            conductor.job_builds_app_index("build", {}, env={"REPOPROMPT_ENABLE_INDEX_STORE": "1"})
        )
        self.assertTrue(conductor.job_builds_app_index("build", {}, env={"CI": "true"}))
        self.assertTrue(conductor.job_builds_app_index("ci-build-tests", {}, env={}))

    def test_dev_test_command_defaults_parallel_jobs_locally_and_respects_overrides(self) -> None:
        import modularization_dev_test as dev_test

        with mock.patch.dict(os.environ, {"REPOPROMPT_DEFAULT_BUILD_SYSTEM": "swiftbuild"}, clear=False):
            os.environ.pop("CI", None)
            os.environ.pop("REPOPROMPT_LOCAL_TEST_JOBS", None)
            cmd = dev_test.command("RepoPromptFoundationTests", None, None)
            self.assertIn("--module", cmd)
            self.assertIn("--jobs", cmd)
            seq = dev_test.command("RepoPromptFoundationTests", None, None, jobs=1)
            self.assertEqual(seq[-2:], ["--jobs", "1"])
            with self.assertRaises(ValueError):
                dev_test.command("RepoPromptFoundationTests", None, None, jobs=0)
            with mock.patch.dict(os.environ, {"REPOPROMPT_LOCAL_TEST_JOBS": "1"}):
                env_seq = dev_test.command("RepoPromptFoundationTests", None, None)
                self.assertNotIn("--jobs", env_seq)

    def test_single_bundle_local_tests_run_multiple_suites_in_parallel(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bundle = root / ".build/out/Products/Debug/RepoPromptTests.xctest"
            bundle.mkdir(parents=True)
            executed: list[tuple[str, ...]] = []

            def fake_executor(cmd, _cwd, _env):
                executed.append(tuple(cmd))
                return 0

            with (
                mock.patch.object(
                    runner,
                    "direct_xctest_bundle_invocations",
                    return_value=[
                        (
                            bundle,
                            ["RepoPromptTests.AlphaTests/testA", "RepoPromptTests.AlphaTests/testB", "RepoPromptTests.BetaTests"],
                            ("/x/xctest", "-XCTest",
                             "RepoPromptTests.AlphaTests/testA,RepoPromptTests.AlphaTests/testB,RepoPromptTests.BetaTests",
                             str(bundle)),
                        )
                    ],
                ),
                mock.patch.object(runner, "xctest_binary_path", return_value=("/x/xctest",)),
                mock.patch.dict(os.environ, {"CI": ""}, clear=False),
            ):
                rc = runner.run_local_tests(
                    swift_binary="swift",
                    cwd=root,
                    test_filter="AlphaTests/test(A|B)|BetaTests",
                    executor=fake_executor,
                    jobs=2,
                )
            self.assertEqual(rc, 0)
            xctest_calls = [cmd for cmd in executed if cmd and cmd[0] == "/x/xctest"]
            self.assertEqual(len(xctest_calls), 2)
            self.assertEqual(
                {cmd[2] for cmd in xctest_calls},
                {"RepoPromptTests.AlphaTests/testA,RepoPromptTests.AlphaTests/testB", "RepoPromptTests.BetaTests"},
            )

    def test_build_cache_snapshot_keys_on_effective_fast_debug_flags(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            (repo / "Package.swift").write_text("// manifest\n")
            (repo / "Package.resolved").write_text("{}\n")
            manager = conductor.BuildCacheManager(
                repo,
                store_root=Path(tmp) / "cache",
                probe_provider=lambda: {"swiftVersion": "6.4"},
                startup_hygiene=False,
            )
            default_snap = manager.snapshot("debug", {})
            line_tables_snap = manager.snapshot("debug", {"REPOPROMPT_DEBUG_INFO_MODE": "line-tables"})
            self.assertIn("-debug-info-format", default_snap.payload["fastDebugFlags"])
            self.assertIn("-gline-tables-only", line_tables_snap.payload["fastDebugFlags"])
            self.assertNotEqual(default_snap.key, line_tables_snap.key)
            for key in ("CI", "GITHUB_ACTIONS"):
                with self.subTest(key=key):
                    initial = manager.snapshot("debug", {key: "true"})
                    self.assertEqual(initial.payload["fastDebugFlags"], [])
                    reconstructed = manager.snapshot("debug", initial.payload["environment"])
                    self.assertEqual(initial.key, reconstructed.key)


if __name__ == "__main__":
    unittest.main()
