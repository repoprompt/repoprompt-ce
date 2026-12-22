#!/usr/bin/env python3
"""Unit tests for App-shell reactivity guardrails."""

from __future__ import annotations

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import app_shell_reactivity_guardrails as guardrails  # noqa: E402


def write(root: Path, relative: str, text: str) -> None:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def make_fixture(root: Path) -> None:
    write(
        root,
        "Sources/RepoPrompt/App/AppActivationCoordinator.swift",
        """
import AppKit
final class AppActivationCoordinator {
    func start() {
        _ = NSApplication.didBecomeActiveNotification
    }
}
""",
    )
    write(
        root,
        "Sources/RepoPrompt/App/LegacyCoordinator.swift",
        """
import Combine
final class LegacyCoordinator: ObservableObject {}
""",
    )
    write(
        root,
        "Sources/RepoPrompt/Features/CleanView.swift",
        """
import SwiftUI
// .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification))
// Timer.publish(every: 3, on: .main, in: .common)
let doc = "NSApplication.didBecomeActiveNotification"
struct CleanView: View {
    var body: some View {
        let _ = Timer.publish(every: 3, tolerance: 0.75, on: .main, in: .default)
        Text("ok")
    }
}
""",
    )


class AppShellReactivityGuardrailsTests(unittest.TestCase):
    def run_main(self, *args: str) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = guardrails.main(list(args))
        return code, stdout.getvalue(), stderr.getvalue()

    def test_clean_fixture_passes_and_ignores_comments_strings_and_default_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            code, _, err = self.run_main("update", "--root", tmp)
            self.assertEqual(code, 0, err)
            code, out, err = self.run_main("check", "--root", tmp)
            self.assertEqual(code, 0, err)
            self.assertIn("app shell reactivity guardrails: ok", out)

    def test_hard_bans_reject_on_receive_userdefaults_activation_and_common_timer(self) -> None:
        cases = [
            (
                "view_on_receive_userdefaults_did_change",
                """
import SwiftUI
struct BadPill: View {
    var body: some View {
        Text("x")
            .onReceive(
                NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            ) { _ in }
    }
}
""",
            ),
            (
                "view_on_receive_activation_notification",
                """
import AppKit
import SwiftUI
struct BadView: View {
    var body: some View {
        Text("x")
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in }
    }
}
""",
            ),
            (
                "timer_publish_common_mode",
                """
import Foundation
let timer = Timer.publish(
    every: 3,
    on: .main,
    in: .common
)
""",
            ),
        ]
        for expected_rule, source in cases:
            with self.subTest(rule=expected_rule), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                make_fixture(root)
                self.assertEqual(self.run_main("update", "--root", tmp)[0], 0)
                write(root, "Sources/RepoPrompt/Features/Bad.swift", source)
                code, _, err = self.run_main("check", "--root", tmp)
                self.assertEqual(code, 1)
                self.assertIn(expected_rule, err)

    def test_unlisted_new_files_cannot_add_did_become_active_or_app_observable_object(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            self.assertEqual(self.run_main("update", "--root", tmp)[0], 0)

            write(
                root,
                "Sources/RepoPrompt/App/NewShellCoordinator.swift",
                "import Combine\nfinal class NewShellCoordinator: ObservableObject {}\n",
            )
            write(
                root,
                "Sources/RepoPrompt/Features/SneakyObserver.swift",
                "import AppKit\nlet n = NSApplication.didBecomeActiveNotification\n",
            )
            code, _, err = self.run_main("check", "--root", tmp)
            self.assertEqual(code, 1)
            self.assertIn("Sources/RepoPrompt/App/NewShellCoordinator.swift.app_observable_object: 1 > file ceiling 0", err)
            self.assertIn("Sources/RepoPrompt/Features/SneakyObserver.swift.did_become_active_observer: 1 > file ceiling 0", err)

            # `update` refuses regression unless --allow-regression is passed.
            code, _, err = self.run_main("update", "--root", tmp)
            self.assertEqual(code, 1)
            self.assertIn("refusing to raise", err)

    def test_improvements_pass_check_and_report_tightening(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            self.assertEqual(self.run_main("update", "--root", tmp)[0], 0)

            # Migrate LegacyCoordinator off ObservableObject.
            write(
                root,
                "Sources/RepoPrompt/App/LegacyCoordinator.swift",
                "import Observation\n@Observable final class LegacyCoordinator {}\n",
            )
            code, out, err = self.run_main("check", "--root", tmp)
            self.assertEqual(code, 0, err)
            self.assertIn("improved", out)
            self.assertIn("LegacyCoordinator.swift.app_observable_object: 1 -> 0", out)

    def test_missing_app_directory_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            code, _, err = self.run_main("check", "--root", tmp)
            self.assertEqual(code, 2)
            self.assertIn("failed closed", err)


if __name__ == "__main__":
    unittest.main()
