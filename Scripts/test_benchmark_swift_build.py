#!/usr/bin/env python3
"""Portable tests for benchmark scoring and evidence ownership; no builds."""
import argparse
import contextlib
import io
import json
from pathlib import Path
import sqlite3
import tempfile
import threading
import unittest
from unittest import mock

import benchmark_swift_build as benchmark


class EvidenceTests(unittest.TestCase):
    def test_headline_requires_both_disjoint_waits(self):
        parts = dict(totalSeconds=101.25, queueSeconds=2, heavySlotWaitSeconds=30)
        self.assertEqual(benchmark.headline(parts), 69.25)
        del parts["heavySlotWaitSeconds"]
        self.assertIsNone(benchmark.headline(parts))

    def test_receipt_checks_identity_and_exit(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "fixture.log"
            job = dict(ticket="fixture", operation="swift-build", state="failed", exitCode=2, logPath=str(path))
            timing = path.with_suffix(".timing.json")
            timing.write_text(json.dumps(job))
            self.assertEqual(benchmark.receipt(job, "swift-build"), job)
            with self.assertRaisesRegex(RuntimeError, "does not match terminal"):
                benchmark.receipt(job, "test")
            timing.write_text(json.dumps(job | {"ticket": "someone-else"}))
            with self.assertRaisesRegex(RuntimeError, "does not match terminal"):
                benchmark.receipt(job, "swift-build")

    def test_partial_phase_and_overlapping_activity(self):
        sampled = [(1, {"swiftFrontend"}), (2, {"swiftFrontend", "link"}), (3, {"link"}), (12, {"dsymutil"})]
        marks = dict(buildCompleted=3., processFinished=5., finished=5.5)
        result = benchmark.phase_evidence(sampled, [3.2, 4.5], marks, False)
        self.assertEqual(result["swiftFrontend"]["seconds"], 1.5)
        self.assertEqual(result["link"]["seconds"], 1.5)
        self.assertIsNone(result["dsymutil"]["seconds"])
        self.assertEqual(result["postCompletionDiagnostics"]["seconds"], 1.5)
        self.assertEqual(result["conductorAfterProcess"]["seconds"], 0.5)
        self.assertIsNone(benchmark.phase_evidence(sampled, [4.5], marks, True)
                          ["postCompletionDiagnostics"]["seconds"])

    def test_log_evidence_counts_only_unique_compile_records(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "test.log"
            log.write_text("[2/10] Compiling RepoPromptApp Some.swift\n"
                           "[3 / 10] Compiling RepoPromptApp Some.swift\n"
                           "[4 / 10] Other.swift\nwarning: NotACompile.swift\n")
            self.assertEqual(benchmark.log_evidence(log)[0], {"RepoPromptApp": 1})
            log.write_text("[4 / 10] RepoPrompt-product\n")
            self.assertIsNone(benchmark.log_evidence(log)[0])

    def test_app_object_snapshot_ignores_non_source_objects(self):
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            objects = scratch / "out/Intermediates.noindex/RepoPromptCE.build/Debug/RepoPromptApp-t.build/Objects-normal/arm64"
            objects.mkdir(parents=True)
            (objects / "RepoPromptApp-OutputFileMap.json").write_text(json.dumps({
                "/sources/EditMe.swift": {"object": str(objects / "EditMe.o")},
                "/sources/With Space.swift": {"object": str(objects / "With Space.o")},
                "": {"object": str(objects / "RepoPromptApp.o")},
            }))
            for name in ["EditMe.o", "With Space.o", "RepoPromptApp.o"]:
                (objects / name).touch()
            self.assertEqual({p.name for p in benchmark.app_objects(scratch)}, {"EditMe.o", "With Space.o"})

    def test_engine_trace_uses_task_intervals_inside_owned_process_window(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "build.db"
            with sqlite3.connect(path) as db:
                db.executescript("CREATE TABLE key_names (id INTEGER, key);"
                                 "CREATE TABLE rule_results (key_id INTEGER, start REAL, end REAL);")
                db.executemany("INSERT INTO key_names VALUES (?, ?)", [
                    (1, b"X\xc0swift-driver-job-execution"), (2, b"X\xc1swift-driver-job-execution"),
                    (3, "CP2:target-RepoPrompt-product-:Debug:Ld app"), (4, "CP2:Debug:GenerateDSYMFile prior"),
                ])
                db.executemany("INSERT INTO rule_results VALUES (?, ?, ?)", [
                    (1, 15., 18.), (2, 16., 21.), (3, 21., 22.), (4, 5., 10.),
                ])
            result = benchmark.engine_trace(path, {"processStarted": 112., "processFinished": 123.}, 100.)
            self.assertEqual(result["swiftDriver"], {"unionSeconds": 6.0, "tasks": 2})
            self.assertEqual(result["productLink"], {"unionSeconds": 1.0, "tasks": 1})
            self.assertEqual(result["dsymutil"], {"unionSeconds": None, "tasks": 0})

    def test_status_identity_cannot_drift_to_a_different_ticket(self):
        row = {"ticket": "mine", "requestKey": "benchmark-fixture"}
        with self.assertRaisesRegex(RuntimeError, "does not match submitted ticket"):
            benchmark.verify_job({"ticket": "other", "requestKey": "benchmark-fixture"}, row)
        with self.assertRaisesRegex(RuntimeError, "does not match submitted ticket"):
            benchmark.verify_job({"ticket": "mine", "requestKey": "other"}, row)

    def finish(self, text, *, test_filter=None, maximum=None, elapsed=3, truncated=False, existing=False):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            if existing:
                (root / ".build/measure/sample").mkdir(parents=True)
            args = argparse.Namespace(scratch="sample", filter=test_filter, scenario="S1", fixture=None,
                                      cold=False, max_seconds=maximum, results=root / "results.jsonl")
            log = root / "mine.log"
            log.write_text(text)
            running = dict(ticket="mine", requestKey="benchmark-fixture", state="running", logPath=str(log))
            terminal = running | dict(state="completed", exitCode=0, processStartedAt=2.,
                                      processFinishedAt=2. + elapsed, logTruncated=truncated)
            marks = dict(processStarted=2., buildCompleted=3., processFinished=2. + elapsed)
            segments = dict(totalSeconds=6. + elapsed, queueSeconds=2., heavySlotWaitSeconds=3.)
            log.with_suffix(".timing.json").write_text(json.dumps(terminal | {
                "operation": "test" if test_filter else "swift-build",
                "phaseTimings": {"segments": segments, "marks": marks}}))
            host = dict(at=1, freeBytes=20 * benchmark.GIB, swapUsedBytes=0, load=(1, 1, 1))
            with mock.patch.object(benchmark, "ROOT", root), mock.patch.object(benchmark, "resources", return_value=host), \
                    mock.patch.object(benchmark, "command", return_value=mock.Mock(returncode=0, stdout="a" * 40)), \
                    mock.patch.object(benchmark.uuid, "uuid4", return_value="fixture"), \
                    mock.patch.object(benchmark.threading, "Thread"), \
                    mock.patch.object(benchmark, "conductor", side_effect=[running, terminal]) as rpc:
                result = benchmark.run(args)
            return result, json.loads(args.results.read_text()), rpc.call_args_list[0].args

    def test_cold_and_incremental_results_never_share_a_median(self):
        first = self.finish("", elapsed=1)[1]
        next_run = self.finish("", elapsed=9, existing=True)[1]
        self.assertIs(first["cold"], True)
        self.assertIs(next_run["cold"], False)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "results.jsonl"
            path.write_text(json.dumps(first) + "\n" + json.dumps(next_run) + "\n")
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                benchmark.report(path)
            self.assertEqual(output.getvalue().count("1 / 1"), 2)

    def test_empty_filters_and_nonpositive_deadlines_fail_before_submission(self):
        with tempfile.TemporaryDirectory() as tmp:
            results = Path(tmp) / "unused"
            with mock.patch.object(benchmark, "conductor") as rpc:
                for selection, maximum in (("", None), ("   ", None), ("Real", 0), (None, -1)):
                    with self.subTest(selection=selection, maximum=maximum), self.assertRaises(ValueError):
                        benchmark.run(argparse.Namespace(scratch="sample", filter=selection, max_seconds=maximum,
                                                         scenario="S1", fixture=None, cold=False, results=results))
                rpc.assert_not_called()
                self.assertFalse(results.exists())

    def test_unknown_revision_cannot_mix_workloads(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            args = argparse.Namespace(scratch="sample", scenario="S1", filter=None, fixture=None,
                                      cold=False, max_seconds=None, results=root / "results.jsonl")
            host = dict(at=1, freeBytes=20 * benchmark.GIB, swapUsedBytes=0, load=(1, 1, 1))
            with mock.patch.object(benchmark, "ROOT", root), mock.patch.object(benchmark, "conductor") as rpc, \
                    mock.patch.object(benchmark, "resources", return_value=host), mock.patch.object(benchmark.threading, "Thread"), \
                    mock.patch.object(benchmark, "command", return_value=mock.Mock(returncode=128, stdout="HEAD")):
                with self.assertRaisesRegex(ValueError, "revision"):
                    benchmark.run(args)
                rpc.assert_not_called()
        row = dict(operation="swift-build", state="completed", exitCode=0, seconds=1.)
        for invalid in (None, "", "HEAD", "abcdef1"):
            self.assertFalse(benchmark.scoreable(row | dict(head=invalid)))
        for valid in ("a" * 40, "b" * 64):
            self.assertTrue(benchmark.scoreable(row | dict(head=valid)))

    def test_cancel_recovery_pins_the_resolved_ticket(self):
        row = {"ticket": None, "requestKey": "benchmark-fixture"}
        running = dict(ticket="mine", requestKey=row["requestKey"], state="running", cancelRequested=True)
        other = running | dict(ticket="other", state="canceled")
        with mock.patch.object(benchmark, "conductor", side_effect=[OSError("lost"), running, other]) as rpc:
            with self.assertRaisesRegex(RuntimeError, "does not match"):
                benchmark.cancel_owned(row)
        self.assertEqual(rpc.call_args_list[-1].args[:3], ("job", "wait", "mine"))

    def test_excludes_empty_or_unverifiable_test_selections(self):
        for log, truncated in [("No matching test cases were run\n", False),
                               ("Executed 0 tests, with 0 failures\n", False),
                               ("Executed 2 tests, with 0 failures\n", True)]:
            with self.subTest(log=log):
                status, row, _ = self.finish(log, test_filter="Missing", truncated=truncated)
                self.assertEqual(status, 1)
                self.assertFalse(benchmark.scoreable(row))
        for line in ("Executed 1 test, with 0 failures (0 unexpected) in 0.45 seconds",
                     "✔ Test run with 2 tests in 1 suite passed after 0.10 seconds."):
            status, row, _ = self.finish(line + "\n", test_filter="Real")
            self.assertEqual(status, 0)
            self.assertTrue(benchmark.scoreable(row))

    def test_process_deadline_is_enforced_even_if_status_immediately_finishes(self):
        status, row, argv = self.finish("", maximum=4, elapsed=5)
        self.assertIn("--timeout", argv)
        self.assertEqual(argv[argv.index("--timeout") + 1], "4")
        self.assertEqual(status, 1)
        self.assertFalse(benchmark.scoreable(row))
        self.assertEqual(self.finish("", maximum=4, elapsed=3)[0], 0)

    def test_terminal_log_diagnostics_and_unknown_contention(self):
        status, row, _ = self.finish("Build complete! (1.0s)\nwarning: emitted after completion\n")
        self.assertEqual(status, 0)
        self.assertIsNotNone(row["phases"]["postCompletionDiagnostics"]["seconds"])
        self.assertIsNone(row["contended"])
        _, tested, _ = self.finish("Build complete! (1.0s)\nTest Suite 'Real' started\n"
                                   "warning: from tests\nExecuted 2 tests, with 0 failures\n", test_filter="Real")
        self.assertIsNone(tested["phases"]["postCompletionDiagnostics"]["seconds"])

    def test_cancel_reconciles_a_lost_response_under_the_same_key(self):
        row = {"ticket": None, "requestKey": "benchmark-fixture"}
        terminal = dict(ticket="mine", requestKey=row["requestKey"], state="canceled")
        with mock.patch.object(benchmark, "conductor", side_effect=[OSError("lost"), terminal]) as rpc:
            self.assertEqual(benchmark.cancel_owned(row), terminal)
        self.assertEqual(rpc.call_args_list[-1].args, ("job", "status", "--request-key", row["requestKey"]))

    def test_report_separates_incompatible_runs_and_counts_unknown_contention(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "results.jsonl"
            row = dict(scenario="S1", head="1" * 40, contended=None, state="completed", seconds=1., exitCode=0)
            other = row | dict(head="2" * 40, seconds=9.)
            path.write_text(json.dumps(row) + "\n" + json.dumps(other) + "\n")
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                benchmark.report(path)
            self.assertIn("Unknown", output.getvalue())
            self.assertIn("1.000", output.getvalue())
            self.assertIn("9.000", output.getvalue())
            self.assertNotIn("5.000", output.getvalue())

    def test_disk_abort_cancels_only_owned_ticket_and_appends_row(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            args = argparse.Namespace(scratch="cold", filter=None, scenario="S1", fixture=None, cold=True,
                                      max_seconds=None, results=root / "results.jsonl")
            log = root / "mine.log"
            log.touch()
            running = dict(ticket="mine", requestKey="benchmark-fixture", state="running", logPath=str(log))
            canceled = running | {"state": "canceled", "exitCode": 130}
            log.with_suffix(".timing.json").write_text(json.dumps(canceled | {
                "operation": "swift-build", "phaseTimings": {"segments": {}, "marks": {}}}))
            host = dict(at=1, freeBytes=20 * benchmark.GIB, swapUsedBytes=256, load=(18, 18, 18))
            with mock.patch.object(benchmark, "ROOT", root), mock.patch.object(benchmark, "resources", return_value=host), \
                    mock.patch.object(benchmark, "command", return_value=mock.Mock(returncode=0, stdout="a" * 40)), \
                    mock.patch.object(benchmark.uuid, "uuid4", return_value="fixture"), \
                    mock.patch.object(benchmark.threading, "Thread"), \
                    mock.patch.object(benchmark.shutil, "disk_usage", return_value=mock.Mock(free=11 * benchmark.GIB)), \
                    mock.patch.object(benchmark, "conductor", side_effect=[running, running, canceled, canceled]) as rpc:
                self.assertEqual(benchmark.run(args), 1)
            self.assertEqual(rpc.call_args_list[-2].args, ("job", "cancel", "mine"))
            self.assertEqual(rpc.call_args_list[-1].args[:3], ("job", "wait", "mine"))
            row = json.loads(args.results.read_text())
            self.assertEqual(row["exitCode"], 130)
            self.assertTrue(row["contended"])
            self.assertIn("below 12 GiB", row["error"])
            self.assertIsNone(row["seconds"])

    def test_disk_watchdog_cancels_while_status_rpc_is_blocked(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            args = argparse.Namespace(scratch="cold", filter=None, scenario="S1", fixture=None, cold=True,
                                      max_seconds=None, results=root / "results.jsonl")
            status_entered, canceled = threading.Event(), threading.Event()
            log = root / "mine.log"
            log.touch()
            job = dict(ticket="mine", requestKey="benchmark-fixture", state="running", logPath=str(log))
            terminal = job | {"state": "canceled", "exitCode": 130}
            log.with_suffix(".timing.json").write_text(json.dumps(terminal | {
                "operation": "swift-build", "phaseTimings": {"segments": {}, "marks": {}}}))

            def fake_rpc(*argv):
                if argv[:2] == ("job", "status"):
                    status_entered.set()
                    self.assertTrue(canceled.wait(3), "disk guard did not run independently")
                    return terminal
                if argv[:2] == ("job", "cancel"):
                    self.assertEqual(argv[2:], ("mine",))
                    canceled.set()
                    return terminal
                return job

            def disk(_):
                return mock.Mock(free=(11 if status_entered.is_set() else 20) * benchmark.GIB)

            host = dict(at=1, freeBytes=20 * benchmark.GIB, swapUsedBytes=256, load=(1, 1, 1))
            with mock.patch.object(benchmark, "ROOT", root), mock.patch.object(benchmark, "resources", return_value=host), \
                    mock.patch.object(benchmark, "command", return_value=mock.Mock(returncode=0, stdout="a" * 40)), \
                    mock.patch.object(benchmark.uuid, "uuid4", return_value="fixture"), \
                    mock.patch.object(benchmark.shutil, "disk_usage", side_effect=disk), \
                    mock.patch.object(benchmark, "conductor", side_effect=fake_rpc):
                self.assertEqual(benchmark.run(args), 1)
            row = json.loads(args.results.read_text())
            self.assertEqual(row["minFreeBytes"], 11 * benchmark.GIB)
            self.assertIn("disk below 12 GiB", row["error"])


if __name__ == "__main__":
    unittest.main()
