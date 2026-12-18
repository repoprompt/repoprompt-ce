#!/usr/bin/env python3
"""Unit tests for the build-modularization metrics and ratchet checks."""

from __future__ import annotations

import contextlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import modularization_metrics as mm  # noqa: E402


def write(root: Path, relative: str, text: str) -> None:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def make_fixture(root: Path) -> None:
    # Foundation-level utility wrongly depends upward on an App-level type.
    write(root, "Sources/RepoPrompt/Infrastructure/Utilities/Helper.swift",
          "struct HelperThing {\n    let font = FontPresetValue()\n}\n")
    write(root, "Sources/RepoPrompt/App/FontPresetValue.swift",
          "struct FontPresetValue {\n    static let shared = FontPresetValue()\n    let helper = HelperThing()\n}\n"
          "// HelperThing.shared in a comment must not count\n"
          "let label = \"UserDefaults.standard\"\n")
    write(root, "Sources/RepoPrompt/Features/Chat/ChatThing.swift",
          "struct ChatThingModel {\n    func run() { _ = FontPresetValue.shared; _ = UserDefaults.standard }\n}\n")
    write(root, "Sources/RepoPromptShared/Shared.swift", "struct SharedValue {}\n")
    write(root, "Tests/RepoPromptTests/ChatTests.swift",
          "@testable import RepoPromptApp\nfunc testIt() async throws { try await Task.sleep(for: .seconds(1)) }\n")


class StripTests(unittest.TestCase):
    def test_strips_comments_and_strings(self) -> None:
        stripped = mm.strip_swift('let a = "x.shared" // Foo.shared\n/* Bar.shared */ let b = 1\n')
        self.assertNotIn("shared", stripped)
        self.assertIn("let b = 1", stripped)


class ComponentTests(unittest.TestCase):
    def test_component_and_rank(self) -> None:
        self.assertEqual(mm.component_for("App/WindowState.swift"), "App")
        self.assertEqual(mm.component_for("App/Sparkle/X.swift"), "App/Sparkle")
        self.assertEqual(mm.component_for("Features/AgentMode/Runtime/Codex/A.swift"), "Features/AgentMode/Runtime")
        self.assertEqual(mm.layer_rank("Infrastructure/Utilities"), 0)
        self.assertEqual(mm.layer_rank("Infrastructure/MCP/ViewModels"), 9)
        self.assertEqual(mm.layer_rank("App"), 12)


class SCCTests(unittest.TestCase):
    def test_finds_cycle(self) -> None:
        graph = {"a": {"b"}, "b": {"c"}, "c": {"a"}, "d": {"a"}}
        components = mm.strongly_connected_components(graph)
        self.assertIn(["a", "b", "c"], components)
        self.assertIn(["d"], components)

    def test_deep_chain_is_iterative(self) -> None:
        graph = {str(i): {str(i + 1)} for i in range(5000)}
        self.assertEqual(len(mm.strongly_connected_components(graph)), 5001)


class CollectTests(unittest.TestCase):
    def test_collects_fixture_metrics(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            metrics, details = mm.collect(root)
        self.assertEqual(metrics["app_target_swift_files"], 3)
        self.assertEqual(metrics["app_static_shared_declarations"], 1)
        self.assertEqual(metrics["app_shared_accessor_uses"], 1)  # only the real call site; comment excluded
        self.assertEqual(metrics["app_userdefaults_standard_uses"], 1)
        self.assertEqual(metrics["tests_app_target_swift_files"], 1)
        self.assertEqual(metrics["tests_app_target_swift_lines"], 2)
        self.assertEqual(metrics["tests_testable_import_app_files"], 1)
        self.assertEqual(metrics["tests_sleep_calls"], 1)
        self.assertEqual(metrics["app_wrong_way_file_edges"], 1)  # Utilities -> App; unranked Features/Chat ignored
        self.assertEqual(metrics["app_largest_cycle_components"], 2)
        self.assertEqual(details["top_wrong_way_targets"][0]["file"], "App/FontPresetValue.swift")

    def test_testable_app_import_counts_swift_imports(self) -> None:
        cases = (
            ("leading SPI", "@_spi(TestSupport) @testable import RepoPromptApp\n", 1),
            ("trailing SPI", "@testable @_spi(TestSupport) import RepoPromptApp\n", 1),
            ("conditional", "#if DEBUG\n    @testable import RepoPromptApp\n#endif\n", 1),
            ("scoped with a comment", "@testable /* comment */ import struct RepoPromptApp.Model\n", 1),
            (
                "comment delimiters inside strings",
                'let opening = "/*"\n@testable import RepoPromptApp\nlet closing = "*/"\n',
                1,
            ),
            (
                "quoted strings within interpolation",
                'let delimiters = "\\("/*") \\("*/")"\n@testable import RepoPromptApp\n',
                1,
            ),
            ("multiple imports in one file", "@testable import RepoPromptApp\n@testable import RepoPromptApp\n", 1),
            ("regular import", "import RepoPromptApp\n", 0),
            ("nested comment", "/*\n/* nested */\n@testable import RepoPromptApp\n*/\n", 0),
            ("raw multiline string", 'let fixture = #"""\n@testable import RepoPromptApp\n"""#\n', 0),
        )
        for name, code, expected in cases:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                write(root, "Tests/RepoPromptTests/FixtureTests.swift", code)
                metrics, _ = mm.collect(root)
                self.assertEqual(metrics["tests_testable_import_app_files"], expected)


class RatchetCommandTests(unittest.TestCase):
    def test_lexical_collision_and_fake_clock_are_informational(self) -> None:
        self.assertIn("app_largest_cycle_components", mm.TRACKED_METRICS)
        self.assertIn("tests_sleep_calls", mm.TRACKED_METRICS)
        self.assertEqual(len(mm._SLEEP.findall("func sleep(until deadline: Instant) {}")), 1)
        baseline = {name: 0 for name in mm.RATCHETED_METRICS}
        baseline["app_target_swift_lines"] = 0
        current = {**baseline, "app_largest_cycle_components": 68, "tests_sleep_calls": 50}
        self.assertEqual(mm.regressions(current, baseline), [])

    def run_main(self, *args: str) -> int:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return mm.main(list(args))

    def test_update_then_check_and_refuse_regression(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
            self.assertEqual(self.run_main("check", "--root", tmp, "--baseline", str(baseline)), 0)
            document = json.loads(baseline.read_text())
            self.assertEqual(document["ratcheted"], list(mm.RATCHETED_METRICS))

            write(root, "Sources/RepoPrompt/Features/Chat/More.swift",
                  "struct MoreThing { static let shared = MoreThing() }\n")
            self.assertEqual(self.run_main("check", "--root", tmp, "--baseline", str(baseline)), 1)
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 1)
            self.assertEqual(
                self.run_main("update", "--root", tmp, "--baseline", str(baseline), "--allow-regression"), 0
            )
            self.assertEqual(self.run_main("check", "--root", tmp, "--baseline", str(baseline)), 0)

    def test_update_refuses_app_lines_growth_within_headroom(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
            before = json.loads(baseline.read_text())["metrics"]["app_target_swift_lines"]
            write(root, "Sources/RepoPrompt/Features/Chat/Growth.swift", "let growth = 0\n" * 1500)
            # Within headroom: `check` passes, but `update` must not raise the baseline.
            self.assertEqual(self.run_main("check", "--root", tmp, "--baseline", str(baseline)), 0)
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 1)
            self.assertEqual(json.loads(baseline.read_text())["metrics"]["app_target_swift_lines"], before)
            self.assertEqual(
                self.run_main("update", "--root", tmp, "--baseline", str(baseline), "--allow-regression"), 0
            )
            self.assertEqual(json.loads(baseline.read_text())["metrics"]["app_target_swift_lines"], before + 1500)

    def run_cli(self, root: Path, baseline: Path, command: str = "check") -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT_DIR / "modularization_metrics.py"), command,
             "--root", str(root), "--baseline", str(baseline)],
            capture_output=True, text=True, check=False,
        )

    def test_check_reports_app_line_excess_as_advisory(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
            original = baseline.read_bytes()
            before = json.loads(original)["metrics"]["app_target_swift_lines"]
            # Separate files keep every per-file mandatory ratchet unchanged.
            write(root, "Sources/RepoPrompt/Features/Chat/GrowthA.swift", "let growth = 0\n" * 1000)
            write(root, "Sources/RepoPrompt/Features/Chat/GrowthB.swift", "let growth = 0\n" * 1000)
            at_reference = self.run_cli(root, baseline)
            self.assertEqual(at_reference.returncode, 0, at_reference.stderr)
            self.assertNotIn("modularization advisory:", at_reference.stdout)

            write(root, "Sources/RepoPrompt/Features/Chat/GrowthB.swift", "let growth = 0\n" * 1001)
            over_reference = self.run_cli(root, baseline)
            self.assertEqual(over_reference.returncode, 0, over_reference.stderr)
            self.assertEqual(over_reference.stderr, "")
            self.assertIn(
                f"modularization advisory: app_target_swift_lines: {before + 2001} > "
                f"reference {before + 2000} (excess 1; not gated)", over_reference.stdout,
            )
            self.assertIn("modularization ratchets: ok", over_reference.stdout)
            self.assertEqual(baseline.read_bytes(), original)
            # Making `check` advisory does not authorize raising recorded baselines.
            update = self.run_cli(root, baseline, "update")
            self.assertEqual(update.returncode, 1)
            self.assertIn("refusing to raise baseline", update.stderr)
            self.assertEqual(baseline.read_bytes(), original)

    def test_check_retains_each_mandatory_ratchet_failure_with_app_advisory(self) -> None:
        cases = (
            ("app_files_over_5000_lines", "Sources/RepoPrompt/Features/Chat/Large.swift",
             "let value = 0\n" * 4999, "let value = 0\n" * 5001),
            ("app_files_over_2000_lines", "Sources/RepoPrompt/Features/Chat/Large.swift",
             "let value = 0\n" * 1999, "let value = 0\n" * 2001),
            ("app_type_families_over_10000_lines", "Sources/RepoPrompt/Features/Chat/Huge+Part6.swift",
             "let value = 0\n" * 1000, "let value = 0\n" * 1002),
            ("app_type_families_over_5000_lines", "Sources/RepoPrompt/Features/Chat/Split+Part4.swift",
             "let value = 0\n" * 500, "let value = 0\n" * 502),
            ("tests_testable_import_app_files", "Tests/RepoPromptTests/MoreTests.swift",
             "", "@testable import RepoPromptApp\n"),
            ("app_static_shared_declarations", "Sources/RepoPrompt/Features/Chat/More.swift",
             "", "struct MoreThing { static let shared = MoreThing() }\n"),
        )
        for name, path, before_text, after_text in cases:
            with self.subTest(metric=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                make_fixture(root)
                if name == "app_type_families_over_10000_lines":
                    for part in range(1, 6):
                        write(root, f"Sources/RepoPrompt/Features/Chat/Huge+Part{part}.swift", "let value = 0\n" * 1800)
                elif name == "app_type_families_over_5000_lines":
                    for part in range(1, 4):
                        write(root, f"Sources/RepoPrompt/Features/Chat/Split+Part{part}.swift", "let value = 0\n" * 1500)
                write(root, path, before_text)
                baseline = root / "ratchets.json"
                self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
                original = baseline.read_bytes()
                recorded = json.loads(original)["metrics"]
                write(root, "Sources/RepoPrompt/Features/Chat/GrowthA.swift", "let growth = 0\n" * 1000)
                write(root, "Sources/RepoPrompt/Features/Chat/GrowthB.swift", "let growth = 0\n" * 1001)
                write(root, path, after_text)
                result = self.run_cli(root, baseline)
                self.assertEqual(result.returncode, 1)
                self.assertIn("modularization advisory: app_target_swift_lines:", result.stdout)
                self.assertIn("not gated", result.stdout)
                expected_line = f"  - {name}: {recorded[name] + 1} > baseline {recorded[name]}"
                if name == "app_files_over_5000_lines":
                    family = "app_type_families_over_5000_lines"
                    expected_line += f"\n  - {family}: {recorded[family] + 1} > baseline {recorded[family]}"
                self.assertEqual(result.stderr, f"modularization ratchets regressed:\n{expected_line}\n")
                self.assertEqual(baseline.read_bytes(), original)

    def test_check_missing_baseline_keys_remain_cli_failures(self) -> None:
        for name in ("app_target_swift_lines",) + mm.RATCHETED_METRICS:
            with self.subTest(metric=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                make_fixture(root)
                baseline = root / "ratchets.json"
                metrics, details = mm.collect(root)
                del metrics[name]
                mm.write_baseline(baseline, metrics, details)
                original = baseline.read_bytes()
                result = self.run_cli(root, baseline)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(
                    result.stderr,
                    f"modularization ratchets regressed:\n  - {name}: missing from baseline\n",
                )
                self.assertEqual(baseline.read_bytes(), original)

    def test_check_invalid_baseline_documents_remain_cli_failures(self) -> None:
        cases = (
            ("invalid JSON", "{", "JSONDecodeError"),
            ("missing metrics", "{}", "KeyError"),
            ("invalid metric value", '{"metrics": {"app_target_swift_lines": "invalid"}}', "ValueError"),
        )
        for label, document, error in cases:
            with self.subTest(document=label), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                make_fixture(root)
                baseline = root / "ratchets.json"
                baseline.write_text(document, encoding="utf-8")
                result = self.run_cli(root, baseline)
                self.assertEqual(result.returncode, 1)
                self.assertIn(error, result.stderr)
                self.assertNotIn("modularization ratchets: ok", result.stdout)
                self.assertEqual(baseline.read_text(encoding="utf-8"), document)

    def test_baseline_raises_covers_tracked_metrics(self) -> None:
        baseline = {name: 5 for name in mm.RATCHETED_METRICS + mm.TRACKED_METRICS}
        current = dict(baseline, tests_sleep_calls=6)
        self.assertEqual(mm.baseline_raises(current, baseline), ["tests_sleep_calls: 5 -> 6"])
        self.assertEqual(mm.baseline_raises(dict(baseline, tests_sleep_calls=4), baseline), [])

    def test_app_test_size_metrics_track_only_repo_prompt_tests_and_refuse_upward_update(self) -> None:
        self.assertIn("tests_app_target_swift_files", mm.TRACKED_METRICS)
        self.assertIn("tests_app_target_swift_lines", mm.TRACKED_METRICS)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            write(root, "Tests/RepoPromptCodeMapCoreTests/CoreTests.swift", "let ignored = 1\n" * 10)
            baseline = root / "ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
            recorded = json.loads(baseline.read_text(encoding="utf-8"))["metrics"]
            self.assertEqual(recorded["tests_app_target_swift_files"], 1)
            self.assertEqual(recorded["tests_app_target_swift_lines"], 2)

            # Adding tests in an app-free module target must not grow RepoPromptTests size.
            write(root, "Tests/RepoPromptCodeMapCoreTests/MoreCoreTests.swift", "let alsoIgnored = 2\n" * 5)
            module_only = self.run_cli(root, baseline)
            self.assertEqual(module_only.returncode, 0, module_only.stderr)
            self.assertNotIn("tracked metrics grew", module_only.stdout)

            # Growing Tests/RepoPromptTests reports tracked drift and refuses upward update without override.
            write(root, "Tests/RepoPromptTests/ExtraTests.swift", "func testExtra() {}\n" * 3)
            grown = self.run_cli(root, baseline)
            self.assertEqual(grown.returncode, 0, grown.stderr)
            self.assertIn("tests_app_target_swift_files: 1 -> 2", grown.stdout)
            self.assertIn("tests_app_target_swift_lines: 2 -> 5", grown.stdout)
            refused = self.run_cli(root, baseline, "update")
            self.assertEqual(refused.returncode, 1)
            self.assertIn("refusing to raise baseline", refused.stderr)
            self.assertIn("tests_app_target_swift_files: 1 -> 2", refused.stderr)
            self.assertIn("tests_app_target_swift_lines: 2 -> 5", refused.stderr)

            # Shrinking Tests/RepoPromptTests reports improvement and allows plain downward update.
            (root / "Tests/RepoPromptTests/ExtraTests.swift").unlink()
            write(root, "Tests/RepoPromptTests/ChatTests.swift", "@testable import RepoPromptApp\n")
            improved = self.run_cli(root, baseline)
            self.assertEqual(improved.returncode, 0, improved.stderr)
            self.assertIn("tests_app_target_swift_lines: 2 -> 1", improved.stdout)
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
            updated = json.loads(baseline.read_text(encoding="utf-8"))["metrics"]
            self.assertEqual(updated["tests_app_target_swift_lines"], 1)

    def test_check_fails_without_baseline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            make_fixture(Path(tmp))
            self.assertEqual(self.run_main("check", "--root", tmp, "--baseline", str(Path(tmp) / "none.json")), 1)

    def test_type_family_metrics_group_extension_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            write(root, "Sources/RepoPrompt/Features/Chat/GodClass.swift", "let a = 1\n" * 1800)
            write(root, "Sources/RepoPrompt/Features/Chat/GodClass+One.swift", "let b = 1\n" * 1800)
            write(root, "Sources/RepoPrompt/Features/Chat/GodClass+Two.swift", "let c = 1\n" * 1800)
            metrics, details = mm.collect(root)
        self.assertEqual(metrics["app_files_over_2000_lines"], 0)
        self.assertEqual(metrics["app_type_families_over_5000_lines"], 1)
        self.assertEqual(metrics["app_type_families_over_10000_lines"], 0)
        self.assertEqual(metrics["app_largest_type_family_lines"], 5400)
        self.assertEqual(details["largest_type_families"][0], {"family": "GodClass", "files": 3, "lines": 5400})

    def test_regressions_reports_missing_metric(self) -> None:
        problems = mm.regressions({name: 0 for name in mm.RATCHETED_METRICS}, {})
        self.assertEqual(len(problems), len(mm.RATCHETED_METRICS) + 1)

    def test_masked_seams_include_interpolation_but_ignore_literal_text(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            write(root, "Sources/RepoPrompt/App/WindowState.swift", "final class WindowState {}\n")
            path = "Sources/RepoPrompt/Features/AgentMode/Runtime/Run.swift"
            pair = "Features/AgentMode/Runtime -> App"
            write(root, path, 'let text = "WindowState"\n')
            self.assertEqual(mm.collect(root)[1]["seam_pair_ceilings"][pair], 0)
            write(root, path, 'let text = "\\(WindowState.self)"\n')
            self.assertEqual(mm.collect(root)[1]["seam_pair_ceilings"][pair], 1)

    def test_protocol_requirements_include_wrapped_headers_and_inline_members(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            body = "; ".join(f"func f{i}()" for i in range(16))
            write(root, "Sources/RepoPrompt/App/Requests.swift",
                  "protocol Requests: AnyObject,\n    Sendable {\n    " + body + "\n}\n")
            self.assertEqual(mm.collect(root)[1]["mega_protocol_ceilings"]["Requests"], 16)

    def test_missing_ceiling_sections_do_not_turn_off_checks_or_allow_updates(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
            doc = json.loads(baseline.read_text())
            for key in ("declaration_type_family_ceilings", "seam_pair_ceilings", "mega_protocol_ceilings"):
                partial = doc.copy()
                del partial[key]
                for incomplete in (partial, dict(partial, **{key: None})):
                    original = json.dumps(incomplete)
                    baseline.write_text(original)
                    for cmd in ("check", "update"):
                        result = self.run_cli(root, baseline, cmd)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(key, result.stderr)
                        self.assertEqual(baseline.read_text(), original)

    def test_declaration_type_family_ceiling_catches_cross_filename_extension_growth(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "ratchets.json"
            body = "    func f() {}\n" * 1300
            write(root, "Sources/RepoPrompt/Features/Chat/BigThing.swift", f"final class BigThing {{\n{body}}}\n")
            write(root, "Sources/RepoPrompt/Features/Chat/SneakyHelper.swift", f"extension BigThing {{\n{body}}}\n")
            # Total declared lines for BigThing across two differently named files > 2500.
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
            doc = json.loads(baseline.read_text(encoding="utf-8"))
            self.assertIn("BigThing", doc["declaration_type_family_ceilings"])
            before = doc["declaration_type_family_ceilings"]["BigThing"]
            self.assertGreater(before, 2500)

            # Adding lines to BigThing via a third unrelated filename must fail check.
            write(root, "Sources/RepoPrompt/Features/Chat/AnotherUnrelatedName.swift", "extension BigThing {\n    func g() {}\n}\n")
            result = self.run_cli(root, baseline)
            self.assertEqual(result.returncode, 1)
            self.assertIn("declaration_type_family[BigThing]:", result.stderr)

            # A brand-new unlisted type family > 2500 LOC must also fail check.
            (root / "Sources/RepoPrompt/Features/Chat/AnotherUnrelatedName.swift").unlink()
            huge = "    func h() {}\n" * 2600
            write(root, "Sources/RepoPrompt/Features/Chat/BrandNewGod.swift", f"struct BrandNewGod {{\n{huge}}}\n")
            result2 = self.run_cli(root, baseline)
            self.assertEqual(result2.returncode, 1)
            self.assertIn("declaration_type_family[BrandNewGod]:", result2.stderr)

    def test_seam_pair_ceiling_catches_new_watched_wrong_way_type_edge(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            write(root, "Sources/RepoPrompt/App/WindowState.swift", "final class WindowState {}\n")
            write(root, "Sources/RepoPrompt/Features/AgentMode/Runtime/Engine.swift", "final class AgentEngine {}\n")
            baseline = root / "ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)
            doc = json.loads(baseline.read_text(encoding="utf-8"))
            self.assertEqual(doc["seam_pair_ceilings"]["Features/AgentMode/Runtime -> App"], 0)

            # Adding a wrong-way reference from Runtime -> App fails check immediately.
            write(
                root,
                "Sources/RepoPrompt/Features/AgentMode/Runtime/Engine.swift",
                "final class AgentEngine { var host: WindowState? }\n",
            )
            result = self.run_cli(root, baseline)
            self.assertEqual(result.returncode, 1)
            self.assertIn("seam_pair[Features/AgentMode/Runtime -> App]: 1 > ceiling 0", result.stderr)

    def test_mega_protocol_ceiling_rejects_new_protocol_over_fifteen_requirements(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline)), 0)

            reqs_15 = "\n".join(f"    func m{i}()" for i in range(15))
            write(root, "Sources/RepoPrompt/Features/Chat/OkProto.swift", f"protocol OkProto {{\n{reqs_15}\n}}\n")
            self.assertEqual(self.run_cli(root, baseline).returncode, 0)

            reqs_16 = "\n".join(f"    func m{i}()" for i in range(16))
            write(root, "Sources/RepoPrompt/Features/Chat/TooBigProto.swift", f"protocol TooBigProto {{\n{reqs_16}\n}}\n")
            result = self.run_cli(root, baseline)
            self.assertEqual(result.returncode, 1)
            self.assertIn("mega_protocol[TooBigProto]: 16 > ceiling 15", result.stderr)


if __name__ == "__main__":
    unittest.main()
