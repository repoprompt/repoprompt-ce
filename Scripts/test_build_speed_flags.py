#!/usr/bin/env python3
"""Unit tests for shared local build-speed flags, swiftbuild routing, and fast bin discovery."""

from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import threading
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


class CrossWorktreeDependencySeedTests(unittest.TestCase):
    @staticmethod
    def _client_env():
        return {k: os.environ[k] for k in ("PATH", "DEVELOPER_DIR", "TOOLCHAINS") if k in os.environ}

    @classmethod
    def setUpClass(cls):
        # Exercise Git's real detached HEAD and dirty state once per class.
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        checkout = cls.checkout = Path(tmp.name).resolve()
        git_env = dict(PATH=os.environ["PATH"], HOME=str(checkout), GIT_CONFIG_NOSYSTEM="1")

        def git(*args):
            return subprocess.check_output(["git", *args], cwd=checkout, env=git_env, text=True).strip()

        git("init", "-q")
        (checkout / "Package.swift").write_text("// resolved dependency\n")
        git("add", "Package.swift")
        git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            "commit", "-q", "-m", "Fixture")
        cls.revision = git("rev-parse", "HEAD")
        git("checkout", "--detach", "--quiet", cls.revision)

    @classmethod
    def _populate_resolved_build(cls, repo: Path) -> None:
        build = repo / ".build"
        (repo / "Package.swift").write_text("// manifest\n")
        (repo / "Vendor/Sparkle/Sparkle.xcframework").mkdir(parents=True)
        (build / "repositories/swift-log-abc123/objects").mkdir(parents=True)
        sdk = build / "artifacts/swift-log/Iroh/Iroh.xcframework"
        (sdk / "macos-arm64").mkdir(parents=True)
        (sdk / "macos-arm64/libIroh.a").write_bytes(b"fixture")
        (sdk / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": [
            {"LibraryIdentifier": "macos-arm64", "LibraryPath": "libIroh.a", "BinaryPath": "libIroh.a"},
        ]}))
        checkout = build / "checkouts/swift-log"
        shutil.copytree(cls.checkout, checkout)
        revision = cls.revision
        reference = {"identity": "swift-log", "kind": "remoteSourceControl",
                     "location": "https://example.invalid/swift-log.git"}
        pin = {**reference, "state": {"revision": revision}}
        (repo / "Package.resolved").write_text(json.dumps({"pins": [pin], "version": 3}))
        git_dir = checkout / ".git"
        cfg = git_dir / "config"
        with cfg.open("a") as stream:
            stream.write(f'[remote "origin"]\n\turl = {repo}/.build/repositories/swift-log-abc123\n')
        os.chmod(cfg, 0o444)
        alt = git_dir / "objects/info/alternates"
        alt.write_text(f"{repo}/.build/repositories/swift-log-abc123/objects\n")
        os.chmod(alt, 0o444)
        ws = {
            "version": 7,
            "object": {
                "artifacts": [
                    {"path": f"{repo}/.build/artifacts/swift-log/Iroh/Iroh.xcframework",
                     "targetName": "Iroh", "kind": {"xcframework": {}},
                     "source": {"type": "remote", "checksum": "1" * 64}, "packageRef": reference},
                    {"path": f"{repo}/Vendor/Sparkle/Sparkle.xcframework", "source": {"type": "local"},
                     "packageRef": {"kind": "root", "identity": repo.name, "name": repo.name, "location": str(repo)}},
                ],
                "dependencies": [{"subpath": "swift-log", "packageRef": reference,
                                  "state": {"name": "sourceControlCheckout", "checkoutState": pin["state"]}}],
            },
        }
        (build / "workspace-state.json").write_text(json.dumps(ws, indent=2))

    @staticmethod
    def _copy_clone(src: Path, dst: Path) -> bool:
        shutil.copytree(src, dst, symlinks=True)
        return True

    def _dependency_fixture(self, **kwargs):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        repo = root / "source"
        repo.mkdir()
        self._populate_resolved_build(repo)
        manager = conductor.BuildCacheManager(
            repo, store_root=root / "cache", probe_provider=lambda: {"swiftVersion": "6.4.4"},
            clone_runner=self._copy_clone, **kwargs,
        )
        context = manager.prepare("swift-build", {"product": "RepoPrompt"}, self._client_env())
        return manager, context, repo

    def test_changed_lock_or_manifest_never_publishes_the_old_build(self):
        for target in ("Package.resolved", "Package.swift"):
            with self.subTest(target=target):
                mgr, context, repo = self._dependency_fixture()
                source = repo / target
                source.write_text(source.read_text() + "\n")
                self.assertEqual(mgr.publish_dependency_seed(context)["state"], "publicationSkipped")
                self.assertFalse(list(mgr.deps_root.glob("*/seed")))

    def test_lock_change_while_copying_refuses_the_swap(self):
        mgr, context, repo = self._dependency_fixture()
        def copy_and_edit(src, dst):
            (repo / "Package.resolved").write_text('{"pins": []}')
            return self._copy_clone(src, dst)
        mgr._clone_runner = copy_and_edit
        self.assertEqual(mgr.publish_dependency_seed(context)["state"], "publicationSkipped")
        self.assertFalse(list(mgr.deps_root.glob("*/seed*")))

    def test_only_clean_complete_pinned_dependencies_can_be_shared(self):
        for change in ("checkout", "info", "tracked", "untracked", "revision", "missing", "edited", "external", "artifact"):
            with self.subTest(change=change):
                mgr, context, repo = self._dependency_fixture()
                build = repo / ".build"
                checkout = build / "checkouts/swift-log"
                workspace = build / "workspace-state.json"
                state = json.loads(workspace.read_text())
                dep = state["object"]["dependencies"][0]
                if change in {"checkout", "info"}:
                    source = checkout if change == "checkout" else checkout / ".git/objects/info"
                    outside = repo / "linked"
                    source.rename(outside)
                    source.symlink_to(outside, target_is_directory=True)
                elif change in {"tracked", "untracked"}:
                    (checkout / ("Package.swift" if change == "tracked" else "Extra.swift")).write_text("// edit\n")
                elif change == "missing":
                    checkout.rename(repo / "elsewhere")
                elif change == "revision":
                    dep["state"]["checkoutState"]["revision"] = "b" * 40
                elif change == "edited":
                    dep["state"]["name"] = "edited"
                else:
                    state["object"]["artifacts"][0]["path"] = str(repo.parent if change == "external" else build / "artifacts/missing")
                workspace.write_text(json.dumps(state))
                self.assertEqual(mgr.publish_dependency_seed(context)["state"], "publicationSkipped")
                self.assertFalse(list(mgr.deps_root.glob("*/seed")))

    def test_dependency_retry_refuses_a_different_install_of_the_same_key(self):
        mgr, context, repo = self._dependency_fixture()
        root = repo.parent
        marker = repo / ".build/.conductor-cache-provenance.json"
        key = "1" * 64
        marker.write_text(json.dumps({"key": key, "seedKind": "dependencies", "installation": "replacement"}))
        with mock.patch.object(conductor, "_run_cache_attempt", return_value=(1, False)), \
                mock.patch.object(conductor, "_remove_cache_build_for_retry", return_value=True) as remove, \
                mock.patch.object(conductor, "_await_cache_retry_wrapper_gate"):
            self.assertEqual(conductor.operation_cache_retry(repo, {
                "argv": ["swift", "build"], "key": key, "dependencyInstallation": "original",
                "outcomePath": str(root / "result.json"), "ticket": "fixture",
                "attemptRecordPath": str(root / "fixture.cache-attempt.json"),
            }), 1)
        remove.assert_not_called()

    def test_dependency_budget_and_retention_obey_daemon_policy(self):
        mgr, context, repo = self._dependency_fixture()
        pub = mgr.publish_dependency_seed(context)
        self.assertEqual(pub["state"], "published", pub)
        mgr.env["REPOPROMPT_DEV_BUILD_CACHE_DEPS_LIMIT_BYTES"] = "0"
        mgr._retention_scope_valid = False
        self.assertEqual(mgr.enforce_retention()["dependencyCache"]["evictedKeys"], [])
        self.assertTrue((mgr.deps_root / pub["key"] / "seed").is_dir())
        daemon = mock.Mock(build_cache=None)
        daemon.paths.repo_root = repo
        daemon.condition = threading.Condition()
        daemon._observed_cache_roots = []
        budget = "REPOPROMPT_DEV_BUILD_CACHE_DEPS_LIMIT_BYTES"
        with mock.patch.dict(os.environ, {budget: "0"}):
            manager = conductor.DaemonState._build_cache_manager(
                daemon, {"REPOPROMPT_DEV_BUILD_CACHE_DIR": str(mgr.cache_root), budget: "99999999"}
            )
        self.assertEqual(manager._deps_retention_limit_bytes(), 0)

    def test_module_cache_uses_only_the_daemons_toolchain(self):
        mgr, _, _ = self._dependency_fixture()
        for name in ("PATH", "DEVELOPER_DIR", "TOOLCHAINS"):
            with self.subTest(name=name):
                self.assertIsNone(mgr.prepare("test", {"module": "CoreTests"}, {
                    **self._client_env(), name: "different-from-daemon", "REPOPROMPT_DEFAULT_BUILD_SYSTEM": "swiftbuild",
                }))

            with self.subTest(removed=name), mock.patch.dict(os.environ, {name: "/daemon-only"}):
                client = self._client_env()
                del client[name]
                client["REPOPROMPT_DEFAULT_BUILD_SYSTEM"] = "swiftbuild"
                self.assertIsNone(mgr.prepare("test", {"module": "CoreTests"}, client))

    def test_incomplete_or_unpinned_xcframework_is_not_shared(self):
        mgr, context, repo = self._dependency_fixture()
        path = repo / ".build/workspace-state.json"
        body = json.loads(path.read_text())
        sdk = Path(body["object"]["artifacts"][0]["path"])
        for change in ("checksum", "packageRef", "library"):
            with self.subTest(change=change):
                state = json.loads(json.dumps(body))
                remote = state["object"]["artifacts"][0]
                if change == "checksum":
                    del remote["source"]["checksum"]
                elif change == "packageRef":
                    remote["packageRef"]["identity"] = "absent"
                else:
                    (sdk / "macos-arm64/libIroh.a").unlink()
                path.write_text(json.dumps(state))
                self.assertEqual(mgr.publish_dependency_seed(context)["state"], "publicationSkipped")
                self.assertFalse(list(mgr.deps_root.glob("*/seed")))

    def test_reader_drift_or_partial_clone_does_not_retire_a_valid_shared_seed(self):
        mgr, context, repo = self._dependency_fixture()
        pub = mgr.publish_dependency_seed(context)
        self.assertEqual(pub["state"], "published", pub)
        shared = mgr.deps_root / pub["key"] / "seed"
        for scenario in ("lock", "incomplete", "intact", "damagedSeed"):
            with self.subTest(scenario=scenario):
                dest = repo.parent / scenario
                (dest / "Vendor/Sparkle/Sparkle.xcframework").mkdir(parents=True)
                for name in ("Package.resolved", "Package.swift"):
                    (dest / name).write_bytes((repo / name).read_bytes())
                relative = "artifacts/swift-log/Iroh/Iroh.xcframework/macos-arm64/libIroh.a"
                if scenario == "damagedSeed":
                    (shared / ".build" / relative).unlink()

                def clone(src, dst):
                    self._copy_clone(src, dst)
                    if scenario == "lock":
                        (dest / "Package.resolved").write_text('{"pins":[]}')
                    elif scenario == "incomplete":
                        (dst / relative).unlink()
                    return True

                reader = conductor.BuildCacheManager(
                    dest, store_root=mgr.cache_root, probe_provider=mgr._probe_provider, clone_runner=clone,
                )
                result = reader.prepare("swift-build", {"product": "RepoPrompt"}, self._client_env())
                self.assertEqual(result.seeded, scenario == "intact", result.status)
                self.assertEqual((dest / ".build").exists(), scenario == "intact")
                self.assertEqual(shared.exists(), scenario != "damagedSeed")
                self.assertFalse(list(dest.glob(".build.seed-tmp-*")))

    def test_module_setup_failure_does_not_retry_the_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".build").mkdir()
            key = "a" * 64
            (root / ".build/.conductor-cache-provenance.json").write_text(json.dumps({
                "key": key, "seedKind": "dependencies", "installation": "same",
            }))
            outcome = root / "result.json"
            with mock.patch.object(conductor, "_run_cache_attempt", return_value=(2, False)) as attempt, \
                    mock.patch.object(conductor, "_remove_cache_build_for_retry") as remove, \
                    mock.patch.object(conductor, "_await_cache_retry_wrapper_gate"):
                self.assertEqual(conductor.operation_cache_retry(root, {
                    "argv": ["module-test"], "key": key, "dependencyInstallation": "same",
                    "testBuildReceipt": True, "moduleTest": True,
                    "outcomePath": str(outcome), "ticket": "fixture",
                    "attemptRecordPath": str(root / "fixture.cache-attempt.json"),
                }), 2)
                attempt.assert_called_once()
                remove.assert_not_called()
                self.assertEqual(json.loads(outcome.read_text())["reason"], "module build never started")

    def test_cross_worktree_dependency_seed_publishes_relocates_and_quarantines(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            cache_root = root / "cache"
            repo_a = root / "worktree-a"
            repo_b = root / "worktree-b"
            repo_c = root / "worktree-c"
            repo_a.mkdir()
            repo_b.mkdir()
            repo_c.mkdir()
            self._populate_resolved_build(repo_a)

            probe = lambda: {"swiftVersion": "6.4.4", "sdkBuild": "26A1"}
            mgr_a = conductor.BuildCacheManager(
                repo_a, store_root=cache_root, probe_provider=probe, clone_runner=self._copy_clone
            )
            ctx_a = mgr_a.prepare("swift-build", {"product": "RepoPrompt"}, self._client_env())
            self.assertIsNotNone(ctx_a)
            self.assertEqual(ctx_a.status["state"], "warmLocal")

            pub = mgr_a.publish_dependency_seed(ctx_a)
            self.assertEqual(pub["state"], "published", pub)
            dep_key = pub["key"]
            # Repeat publish hits the shared-lock fast path without re-cloning.
            repeat = mgr_a.publish_dependency_seed(ctx_a)
            self.assertEqual(repeat["state"], "alreadyPublished")
            self.assertEqual(repeat["key"], dep_key)

            # Brand-new cold worktree B with same Package.resolved gets seededDependencies.
            (repo_b / "Package.swift").write_text("// manifest with different targets\n")
            (repo_b / "Package.resolved").write_text((repo_a / "Package.resolved").read_text())
            (repo_b / "Vendor/Sparkle/Sparkle.xcframework").mkdir(parents=True)
            mgr_b = conductor.BuildCacheManager(
                repo_b, store_root=cache_root, probe_provider=probe, clone_runner=self._copy_clone
            )
            ctx_b = mgr_b.prepare(
                "test",
                {"module": "RepoPromptFoundationTests"},
                {**self._client_env(), "REPOPROMPT_DEFAULT_BUILD_SYSTEM": "swiftbuild"},
            )
            self.assertIsNotNone(ctx_b)
            self.assertTrue(ctx_b.seeded)
            self.assertEqual(ctx_b.seed_key, dep_key)
            self.assertEqual(ctx_b.status["state"], "seededDependencies")
            self.assertEqual(ctx_b.status["dependencyKey"], dep_key)

            # Verify workspace-state.json and read-only git metadata were relocated to repo_b.
            relocated_ws = json.loads((repo_b / ".build/workspace-state.json").read_text())
            self.assertEqual(
                [a["path"] for a in relocated_ws["object"]["artifacts"]],
                [
                    f"{repo_b}/.build/artifacts/swift-log/Iroh/Iroh.xcframework",
                    f"{repo_b}/Vendor/Sparkle/Sparkle.xcframework",
                ],
            )
            cfg_b = repo_b / ".build/checkouts/swift-log/.git/config"
            alt_b = repo_b / ".build/checkouts/swift-log/.git/objects/info/alternates"
            self.assertIn(f"{repo_b}/.build/repositories/swift-log-abc123", cfg_b.read_text())
            self.assertNotIn(str(repo_a), cfg_b.read_text())
            self.assertEqual(alt_b.read_text().strip(), f"{repo_b}/.build/repositories/swift-log-abc123/objects")
            self.assertEqual(cfg_b.lstat().st_mode & 0o777, 0o444)
            root_ref = relocated_ws["object"]["artifacts"][1]["packageRef"]
            self.assertEqual(root_ref, {"kind": "root", "location": str(repo_b),
                                        "name": repo_b.name, "identity": repo_b.name})

            # Missing local vendored XCFramework in repo_c refuses relocation and stays coldMiss.
            (repo_c / "Package.swift").write_text("// manifest\n")
            (repo_c / "Package.resolved").write_text((repo_a / "Package.resolved").read_text())
            mgr_c = conductor.BuildCacheManager(
                repo_c, store_root=cache_root, probe_provider=probe, clone_runner=self._copy_clone
            )
            ctx_c = mgr_c.prepare("swift-build", {"product": "RepoPrompt"}, self._client_env())
            self.assertIsNotNone(ctx_c)
            self.assertFalse(ctx_c.seeded)
            self.assertEqual(ctx_c.status["state"], "coldMiss")
            self.assertFalse((repo_c / ".build").exists())

            # Different Package.resolved produces a different dependency key and misses cleanly.
            (repo_c / "Vendor/Sparkle/Sparkle.xcframework").mkdir(parents=True)
            (repo_c / "Package.resolved").write_text('{"pins": [{"identity": "other"}], "version": 3}\n')
            ctx_c2 = mgr_c.prepare("swift-build", {"product": "RepoPrompt"}, self._client_env())
            self.assertFalse(ctx_c2.seeded)
            self.assertEqual(ctx_c2.status["state"], "coldMiss")

            # Two confirmed failures quarantine the dependency seed.
            provenance = json.loads((repo_b / ".build/.conductor-cache-provenance.json").read_text())
            self.assertEqual(provenance["seedKind"], "dependencies")
            first_fail = mgr_b.confirm_seeded_failure(dep_key, provenance)
            self.assertEqual(first_fail, {"suspectCount": 1, "quarantined": False})
            second_fail = mgr_b.confirm_seeded_failure(dep_key, provenance)
            self.assertEqual(second_fail, {"suspectCount": 2, "quarantined": True})
            self.assertFalse((cache_root / "deps-v1" / dep_key / "seed").exists())
            self.assertEqual(mgr_b.publish_dependency_seed(ctx_b)["state"], "publicationSkipped")
            successor = mgr_a.publish_dependency_seed(ctx_a)
            self.assertEqual(successor["state"], "published", successor)
            self.assertGreater(successor["generation"], provenance["generation"])
            self.assertIn("suspectBookkeepingSkipped", mgr_b.confirm_seeded_failure(dep_key, provenance))
            self.assertEqual(json.loads((cache_root / "deps-v1" / dep_key / "meta.json").read_text())["suspectCount"], 0)

    def test_dependency_cache_retention_evicts_oldest_over_budget(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            cache_root = root / "cache"
            repo = root / "repo"
            repo.mkdir()
            self._populate_resolved_build(repo)
            now_box = [1000.0]
            probe = lambda: {"swiftVersion": "6.4.4", "sdkBuild": "26A1"}
            mgr = conductor.BuildCacheManager(
                repo,
                store_root=cache_root,
                probe_provider=probe,
                clone_runner=self._copy_clone,
                clock=lambda: now_box[0],
                env={"REPOPROMPT_DEV_BUILD_CACHE_DEPS_LIMIT_BYTES": str(1024 * 1024)},
            )
            ctx1 = mgr.prepare("swift-build", {"product": "RepoPrompt"}, self._client_env())
            pub1 = mgr.publish_dependency_seed(ctx1)
            self.assertEqual(pub1["state"], "published", pub1)

            now_box[0] = 2000.0
            # A new lockfile origin can preserve the same checkout pins.
            lock = repo / "Package.resolved"
            lock.write_text(json.dumps(dict(json.loads(lock.read_text()), originHash="updated")))
            ctx2 = mgr.prepare("swift-build", {"product": "RepoPrompt"}, self._client_env())
            pub2 = mgr.publish_dependency_seed(ctx2)
            self.assertEqual(pub2["state"], "published", pub2)

            # Tighten budget to hold only one seed and enforce retention.
            mgr_tight = conductor.BuildCacheManager(
                repo,
                store_root=cache_root,
                probe_provider=probe,
                clone_runner=self._copy_clone,
                clock=lambda: now_box[0],
                env={"REPOPROMPT_DEV_BUILD_CACHE_DEPS_LIMIT_BYTES": str(pub2["sizeBytes"])},
            )
            ret = mgr_tight.enforce_retention()
            self.assertEqual(ret["dependencyCache"]["evictedKeys"], [pub1["key"]])
            self.assertFalse((cache_root / "deps-v1" / pub1["key"] / "seed").exists())
            self.assertTrue((cache_root / "deps-v1" / pub2["key"] / "seed").is_dir())

    def test_run_module_tests_touches_conductor_build_receipt_only_after_build_succeeds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Tests/CoreTests").mkdir(parents=True)
            (root / "Tests/CoreTests/CoreTests.swift").write_text("import XCTest\n")
            bundle = root / ".build/out/Products/Debug/CoreTests.xctest"
            bundle.mkdir(parents=True)
            receipt_ok = root / "receipt-ok"
            seen_envs: list[dict[str, str]] = []

            def fake_exec(cmd, _cwd, env):
                seen_envs.append(dict(env))
                return 0 if cmd[0] == "swift" else 1

            with mock.patch.dict(os.environ, {"REPOPROMPT_CONDUCTOR_TEST_BUILD_RECEIPT": str(receipt_ok)}):
                rc = runner.run_module_tests(
                    swift_binary="swift",
                    cwd=root,
                    module="CoreTests",
                    executor=fake_exec,
                    bundle_locator=lambda _s, _c, _m: bundle,
                    lister=lambda _b, _e: ["CoreTests.Suite/testOne"],
                    xctest_binary=lambda: ("/x/xctest",),
                )
            self.assertEqual(rc, 1)
            self.assertTrue(receipt_ok.is_file())
            self.assertTrue(receipt_ok.with_suffix(".started").is_file())
            self.assertNotIn("REPOPROMPT_CONDUCTOR_TEST_BUILD_RECEIPT", seen_envs[0])

            receipt_fail = root / "receipt-fail"
            with mock.patch.dict(os.environ, {"REPOPROMPT_CONDUCTOR_TEST_BUILD_RECEIPT": str(receipt_fail)}):
                rc_fail = runner.run_module_tests(
                    swift_binary="swift",
                    cwd=root,
                    module="CoreTests",
                    executor=lambda _cmd, _cwd, _env: 1,
                    bundle_locator=lambda _s, _c, _m: bundle,
                )
            self.assertEqual(rc_fail, 1)
            self.assertFalse(receipt_fail.exists())
            self.assertTrue(receipt_fail.with_suffix(".started").is_file())


if __name__ == "__main__":
    unittest.main()
