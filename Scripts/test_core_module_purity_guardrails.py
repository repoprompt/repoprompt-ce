#!/usr/bin/env python3
"""Unit tests for core-module purity guardrails."""

from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import core_module_purity_guardrails as purity  # noqa: E402


def write(root: Path, relative: str, text: str) -> None:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def make_fixture(root: Path) -> None:
    catalog = {
        "modules": {
            "RepoPromptCoreClean": {
                "source_root": "Sources/RepoPromptCoreClean",
                "app_free_tests": True,
            },
            "RepoPromptCoreLegacy": {
                "source_root": "Sources/RepoPromptCoreLegacy",
                "app_free_tests": True,
            },
            "RepoPromptShared": {
                "source_root": "Sources/RepoPromptShared",
                "app_free_tests": False,
            },
            "RepoPromptDesignSystem": {
                "source_root": "Sources/RepoPromptDesignSystem",
                "app_free_tests": True,
            },
            "RepoPromptApp": {
                "source_root": "Sources/RepoPrompt",
                "app_free_tests": False,
            },
        }
    }
    write(root, "Scripts/modularization/modules.json", json.dumps(catalog))
    write(
        root,
        "Sources/RepoPromptCoreClean/Clean.swift",
        'import Foundation\n// import Combine\nlet text = "UserDefaults.standard @MainActor DispatchSemaphore"\n',
    )
    write(
        root,
        "Sources/RepoPromptCoreLegacy/Legacy.swift",
        "import Foundation\nimport Combine\n@MainActor struct Legacy { let d = UserDefaults.standard }\n",
    )
    write(root, "Sources/RepoPromptShared/Shared.swift", "import Foundation\nlet s = Bundle.main.bundlePath\n")
    write(root, "Sources/RepoPromptDesignSystem/UI.swift", "import SwiftUI\nimport AppKit\n")
    write(root, "Sources/RepoPrompt/App.swift", "import SwiftUI\nlet x = UserDefaults.standard\n")


class CoreModulePurityTests(unittest.TestCase):
    def run_main(self, *args: str) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = purity.main(list(args))
        return code, stdout.getvalue(), stderr.getvalue()

    def test_missing_or_empty_module_cannot_clear_the_baseline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / purity.DEFAULT_BASELINE
            self.assertEqual(self.run_main("update", "--root", tmp)[0], 0)
            original = baseline.read_bytes()
            directory = root / "Sources/RepoPromptCoreLegacy"
            (directory / "Legacy.swift").unlink()
            for missing in (False, True):
                if missing:
                    directory.rmdir()
                for command in ("check", "update"):
                    code, _, error = self.run_main(command, "--root", tmp)
                    self.assertEqual(code, 2)
                    self.assertIn("RepoPromptCoreLegacy", error)
                    self.assertEqual(baseline.read_bytes(), original)

    def test_checkout_in_build_directory_retains_executable_interpolations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / ".build/checkouts/repo"
            make_fixture(root)
            write(root, "Sources/RepoPromptCoreClean/.build/Generated.swift", "import SwiftUI\n")
            write(root, "Sources/RepoPromptCoreClean/More.swift",
                  'let a = UserDefaults /* comment */\n    .standard\n'
                  'let b = #"literal Bundle.main \\\\#(notCode)"#\n'
                  'let c = #"\\#(Bundle.main)"#\n'
                  'let d = "\\(f("Bundle.main", "\\(UserDefaults.standard)", /* Bundle.main */ 1))"\n'
                  'let e = #/UserDefaults.standard/#\n'
                  'let f = "literal \\\\(DispatchSemaphore())"\n')
            violations, counts, details = purity.collect(root)
            self.assertEqual(violations, [])
            self.assertEqual(counts["RepoPromptCoreClean"], {"bundle_main": 1, "userdefaults_standard": 2})
            self.assertEqual(details["RepoPromptCoreClean"]["bundle_main"], ["Sources/RepoPromptCoreClean/More.swift:4"])

    def test_collect_ignores_comments_strings_and_ui_modules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            ui_violations, counts, _ = purity.collect(root)
        self.assertEqual(ui_violations, [])
        self.assertNotIn("RepoPromptCoreClean", counts)
        self.assertNotIn("RepoPromptDesignSystem", counts)
        self.assertNotIn("RepoPromptApp", counts)
        self.assertEqual(
            counts["RepoPromptCoreLegacy"],
            {"import_combine": 1, "main_actor": 1, "userdefaults_standard": 1},
        )
        self.assertEqual(counts["RepoPromptShared"], {"bundle_main": 1})

    def test_hard_ban_on_appkit_and_swiftui_in_core_modules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            code, _, _ = self.run_main("update", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0)

            write(root, "Sources/RepoPromptCoreClean/Leak.swift", "import AppKit\n")
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("forbidden UI imports", err)
            self.assertIn("RepoPromptCoreClean", err)

            # Even --allow-regression cannot bypass the hard AppKit/SwiftUI ban.
            code, _, err = self.run_main(
                "update", "--root", tmp, "--baseline", str(baseline), "--allow-regression"
            )
            self.assertEqual(code, 1)
            self.assertIn("forbidden UI imports", err)

    def test_unlisted_clean_module_defaults_to_zero_ceiling(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            code, _, _ = self.run_main("update", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0)
            code, out, _ = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0)
            self.assertIn("core module purity guardrails: ok", out)

            write(
                root,
                "Sources/RepoPromptCoreClean/SemaphoreLeak.swift",
                "import Dispatch\nlet sem = DispatchSemaphore(value: 0)\n",
            )
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("RepoPromptCoreClean.dispatch_semaphore: 1 > ceiling 0", err)

            code, _, err = self.run_main("update", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("refusing to raise core purity ceilings", err)

    def test_improvement_reports_and_tightens_ceiling(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline))[0], 0)

            write(root, "Sources/RepoPromptShared/Shared.swift", "import Foundation\n")
            code, out, _ = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0)
            self.assertIn("RepoPromptShared.bundle_main: 1 -> 0", out)

            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline))[0], 0)
            updated = json.loads(baseline.read_text(encoding="utf-8"))["ceilings"]
            self.assertNotIn("RepoPromptShared", updated)

    def test_fails_closed_on_unterminated_string_literal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline))[0], 0)
            write(root, "Sources/RepoPromptCoreClean/Broken.swift", 'let broken = "unterminated\n')
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 2)
            self.assertIn("failed closed", err)

    def test_per_file_quarantine_blocks_shifting_main_actor_budget_to_new_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline))[0], 0)

            # Remove @MainActor from Legacy.swift and add one to a brand-new file in the same module.
            # Module total stays 1, but per-file quarantine must reject the new file (ceiling 0).
            write(
                root,
                "Sources/RepoPromptCoreLegacy/Legacy.swift",
                "import Foundation\nimport Combine\nstruct Legacy { let d = UserDefaults.standard }\n",
            )
            write(
                root,
                "Sources/RepoPromptCoreLegacy/NewPolluted.swift",
                "@MainActor struct NewPolluted {}\n",
            )
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("Sources/RepoPromptCoreLegacy/NewPolluted.swift.main_actor: 1 > file ceiling 0", err)

    def test_only_stored_properties_consume_escape_hatch_ceilings(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            prefix = "Sources/RepoPromptCoreClean/"
            write(root, prefix + "Local.swift", """final class Local {
    var computed: AnyObject?
    {
        var result: AnyObject?
        return result
    }
    func f() {
        let local: [AnyObject] = []
    }
}
""")
            write(root, prefix + "Stored.swift", """final class Stored {
    private(set) var owner: AnyObject?
    static var cache: [AnyObject] = []
    struct Nested { let ref: AnyObject }
}
""")
            _, _, counts, _ = purity.collect_with_files(root)
            self.assertNotIn(prefix + "Local.swift", counts)
            self.assertEqual(counts[prefix + "Stored.swift"]["type_erased_storage"], 3)

    def test_closure_counts_ignore_getters_and_detect_multiline_structs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            prefix = "Sources/RepoPromptCoreClean/"
            hooks = "".join(f"    let f{i}: () -> Void\n" for i in range(8))
            write(root, prefix + "Computed.swift",
                  "struct Computed {\n" + hooks + "    var extra: () -> Void { {} }\n}\n")
            write(root, prefix + "Stored.swift",
                  "struct Stored\n{\n" + hooks + "    private(set) var extra: ((\n        Int\n    ) -> Void)?\n}\n")
            _, _, counts, _ = purity.collect_with_files(root)
            self.assertNotIn(prefix + "Computed.swift", counts)
            self.assertEqual(counts[prefix + "Stored.swift"]["closure_bag_struct"], 1)

    def test_missing_file_ceilings_cannot_disable_quarantine(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / purity.DEFAULT_BASELINE
            self.assertEqual(self.run_main("update", "--root", tmp)[0], 0)
            doc = json.loads(baseline.read_text())
            del doc["file_ceilings"]
            for incomplete in (doc, dict(doc, file_ceilings=None)):
                original = json.dumps(incomplete)
                baseline.write_text(original)
                for cmd in ("check", "update"):
                    code, _, error = self.run_main(cmd, "--root", tmp)
                    self.assertNotEqual(code, 0)
                    self.assertIn("file_ceilings", error)
                    self.assertEqual(baseline.read_text(), original)

    def test_type_erased_storage_catches_anyobject_slots_and_ignores_json_dicts_and_computed_props(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline))[0], 0)

            # Allowed: JSON [String: Any] and computed getter returning AnyObject.
            write(
                root,
                "Sources/RepoPromptCoreClean/Allowed.swift",
                "struct JSONBox {\n"
                "    let payload: [String: Any]\n"
                "    var computedOwner: AnyObject { NSObject() }\n"
                "}\n",
            )
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0, err)

            # Forbidden: stored AnyObject? property (with or without didSet).
            write(
                root,
                "Sources/RepoPromptCoreClean/Backdoor.swift",
                "final class Backdoor {\n"
                "    package var appServicesStorage: AnyObject?\n"
                "    package var controllerStorage: AnyObject? {\n"
                "        didSet { _ = oldValue }\n"
                "    }\n"
                "}\n",
            )
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("RepoPromptCoreClean.type_erased_storage: 2 > ceiling 0", err)
            self.assertIn("Sources/RepoPromptCoreClean/Backdoor.swift.type_erased_storage: 2 > file ceiling 0", err)

    def test_closure_bag_struct_flags_over_eight_direct_closure_properties(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            baseline = root / "core-purity-ratchets.json"
            self.assertEqual(self.run_main("update", "--root", tmp, "--baseline", str(baseline))[0], 0)

            # 8 direct closure properties + 2 inside a method body must pass.
            props_8 = "\n".join(f"    let f{i}: () -> Void" for i in range(8))
            write(
                root,
                "Sources/RepoPromptCoreClean/SmallHooks.swift",
                f"struct SmallHooks {{\n{props_8}\n"
                "    func helper() {\n"
                "        let local1: () -> Void = {}\n"
                "        let local2: () -> Void = {}\n"
                "        local1(); local2()\n"
                "    }\n"
                "}\n",
            )
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 0, err)

            # 9 direct closure properties must fail.
            props_9 = "\n".join(f"    let f{i}: () -> Void" for i in range(9))
            write(
                root,
                "Sources/RepoPromptCoreClean/ScopeHooks.swift",
                f"struct ScopeHooks {{\n{props_9}\n}}\n",
            )
            code, _, err = self.run_main("check", "--root", tmp, "--baseline", str(baseline))
            self.assertEqual(code, 1)
            self.assertIn("RepoPromptCoreClean.closure_bag_struct: 1 > ceiling 0", err)
            self.assertIn("Sources/RepoPromptCoreClean/ScopeHooks.swift.closure_bag_struct: 1 > file ceiling 0", err)


if __name__ == "__main__":
    unittest.main()
