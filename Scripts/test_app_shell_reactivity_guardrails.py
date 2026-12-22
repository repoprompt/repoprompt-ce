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
            self.assertEqual(
                guardrails.load_baseline(root / guardrails.DEFAULT_BASELINE),
                {
                    "Sources/RepoPrompt/App/AppActivationCoordinator.swift": {"did_become_active_observer": 1},
                    "Sources/RepoPrompt/App/LegacyCoordinator.swift": {"app_observable_object": 1},
                },
            )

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
                baseline = root / guardrails.DEFAULT_BASELINE
                before = baseline.read_bytes()
                code, _, err = self.run_main("update", "--root", tmp, "--allow-regression")
                self.assertEqual(code, 1)
                self.assertIn(expected_rule, err)
                self.assertEqual(baseline.read_bytes(), before)

    def test_on_receive_checks_the_publisher_and_not_the_action(self) -> None:
        source = """
extension View {
    func watch() -> some View {
        onReceive(NotificationCenter.default.publisher(
            for: UserDefaults.didChangeNotification, object: nil
        ).receive(on: RunLoop.main)) { _ in }
            .onReceive(other, perform: { _ in
                inspect(UserDefaults.didChangeNotification, NSWindow.didBecomeKeyNotification)
            },)
    }
}
"""
        violations, _, _ = guardrails.scan_file("Page.swift", source, is_app_shell=False)
        self.assertEqual(len(violations), 1)
        self.assertIn("view_on_receive_userdefaults_did_change: Page.swift:4:", violations[0])

    def test_local_notification_publisher_and_scoped_names(self) -> None:
        source = """
func bad() -> some View {
    let events = NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
    return VStack { Text("x") }.onReceive(events.receive(on: RunLoop.main)) { _ in }
}
func clean() -> some View {
    let events = other
    return VStack {
        let events = center.publisher(for: UserDefaults.didChangeNotification)
        Text("y")
    }.onReceive(events) { _ in }
}
"""
        violations, _, _ = guardrails.scan_file("Page.swift", source, is_app_shell=False)
        self.assertEqual(len(violations), 1)
        self.assertIn("view_on_receive_activation_notification: Page.swift:4:", violations[0])

    def test_merged_publisher_keeps_both_inputs_visible(self) -> None:
        source = """
let events = center.publisher(for: UserDefaults.didChangeNotification)
Text("x").onReceive(events.merge(with: center.publisher(for: NSWindow.didBecomeKeyNotification))) { _ in }
"""
        issues, _, _ = guardrails.scan_file("Page.swift", source, is_app_shell=False)
        self.assertEqual([issue.split(":")[0] for issue in issues], [
            "view_on_receive_userdefaults_did_change",
            "view_on_receive_activation_notification",
        ])

    def test_malformed_baseline_is_not_replaced(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_fixture(root)
            for data in ("[]", '{"file_ceilings":{"Foo.swift":{"app_observable_object":true}}}'):
                write(root, str(guardrails.DEFAULT_BASELINE), data)
                for command in ("check", "update"):
                    code, _, err = self.run_main(command, "--root", tmp)
                    self.assertEqual(code, 1)
                    self.assertIn("app shell reactivity guardrails:", err)
                    self.assertEqual((root / guardrails.DEFAULT_BASELINE).read_text(encoding="utf-8"), data)

    def test_timer_checks_only_its_own_run_loop_mode(self) -> None:
        for mode in (".common", "(.common)", "RunLoop.Mode.common", "Foundation.RunLoop.Mode.common"):
            with self.subTest(mode=mode):
                text = f"Foundation.Timer.publish(every: 5, on: .main, in: {mode})"
                failures, _, _ = guardrails.scan_file("Timer.swift", text, is_app_shell=False)
                self.assertEqual(len(failures), 1)
                self.assertIn("timer_publish_common_mode", failures[0])
        text = "Timer.publish(every: interval(in: .common), on: .main, in: .default)"
        self.assertFalse(guardrails.scan_file("Timer.swift", text, is_app_shell=False)[0])

    def test_observable_object_conformances_ignore_generic_constraints(self) -> None:
        text = """
final class Holder<T>: NSObject where T: ObservableObject {}
final class Box<T: ObservableObject>: Wrapper<T> {}
final class Observer {}
extension Observer: Combine.ObservableObject {}
final class ViewModel<T>: NSObject,
    ObservableObject where T: Equatable {}
final class Isolated: @MainActor ObservableObject {}
"""
        _, counts, details = guardrails.scan_file("Models.swift", text, is_app_shell=True)
        self.assertEqual(counts, {"app_observable_object": 3})
        self.assertEqual(details["app_observable_object"], ["Models.swift:5", "Models.swift:6", "Models.swift:8"])
        self.assertEqual(guardrails.scan_file("Models.swift", text, is_app_shell=False)[1], {})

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
