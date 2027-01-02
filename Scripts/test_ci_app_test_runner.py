#!/usr/bin/env python3
"""Pure self-tests for the CI app-test runner."""

from __future__ import annotations

import io
import contextlib
import hashlib
import json
import os
import re
import signal
import socket
import time
import tarfile
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import ci_app_test_runner as runner  # noqa: E402
import modularization_ci_artifact as artifact  # noqa: E402
import swift_imports  # noqa: E402

_REAL_INHERITED_STORAGE_READER = runner.read_inherited_storage_preference


def setUpModule() -> None:
    # Pure self-tests never read the machine's real defaults; the reader has dedicated fakes below.
    runner.read_inherited_storage_preference = lambda *args, **kwargs: None


def tearDownModule() -> None:
    runner.read_inherited_storage_preference = _REAL_INHERITED_STORAGE_READER


class LoggedSuiteDeadlineTests(unittest.TestCase):
    def assert_process_stopped(self, pid):
        result = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True)
        self.assertFalse(result.stderr, 'process inspection must succeed: ' + result.stderr)
        self.assertTrue(result.returncode != 0 or result.stdout.strip().startswith('Z'), result.stdout)

    def run_logged(self, source, *, seconds='1'):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / 'suite.log'
            started = time.monotonic()
            command = [sys.executable, '-u', '-c', source]
            with contextlib.redirect_stdout(io.StringIO()):
                status, transcript = runner.execute_logged(
                    command, None, {**os.environ, 'CI_SUITE_TIMEOUT_SECONDS': seconds}, log,
                )
            self.assertEqual(log.read_text(), '$ ' + ' '.join(command) + '\n' + transcript)
            self.assertLess(time.monotonic() - started, 10)
            return status, transcript

    def test_silent_suite_has_a_wall_deadline(self):
        status, transcript = self.run_logged('import time; time.sleep(60)')
        self.assertEqual(status, 124)
        self.assertIn('exceeded 1s', transcript)
        self.assertIn('no test case start observed', transcript)

    def test_timeout_reports_last_start_and_kills_pipe_holding_descendant(self):
        # Foundation Process children own a process group but share their parent's session.
        source = '''
import os, signal, sys, time
reader, writer = os.pipe()
pid = os.fork()
if pid == 0:
    os.close(reader)
    os.setpgrp()
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    os.write(1, ('grandchild=' + str(os.getpid()) + '\\n').encode())
    os.write(writer, b'ready')
    os.close(writer)
    while True: signal.pause()
os.close(writer)
os.read(reader, 5)
os.close(reader)
print('leader=' + str(os.getpid()), flush=True)
print("Test Case '-[Fixture testHung]' started.", flush=True)
print('partial output', end='', flush=True)
while True: signal.pause()
'''
        status, transcript = self.run_logged(source)
        self.assertEqual(status, 124)
        self.assertIn("last started: Test Case '-[Fixture testHung]' started.", transcript)
        self.assertIn('partial output', transcript)
        pids = []
        for line in transcript.splitlines():
            if line.startswith(('leader=', 'grandchild=')):
                pid = int(line.split('=')[1])
                pids.append(pid)
                # A killed orphan can briefly remain a zombie pending init's reap;
                # it must never be executing or retain the group's output pipe.
                self.assert_process_stopped(pid)
        self.assertEqual(len(set(pids)), 2, 'both owned processes must be observed and checked')

    def test_ordinary_exit_stops_own_group_descendant_without_signaling_another_session(self):
        source = '''
import os, signal
reader, writer = os.pipe()
if os.fork() == 0:
    os.close(reader)
    os.setpgrp()
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    print('grandchild=' + str(os.getpid()), flush=True)
    os.close(1)
    os.close(2)
    os.write(writer, b'ready')
    os.close(writer)
    while True: signal.pause()
os.close(writer)
os.read(reader, 5)
os.close(reader)
os._exit(7)
'''
        unrelated = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'],
                                     start_new_session=True)
        child_pid = None
        try:
            status, transcript = self.run_logged(source)
            child_pid = int(next(line.split('=')[1] for line in transcript.splitlines()
                                 if line.startswith('grandchild=')))
            self.assertEqual(status, 7)
            self.assertIsNone(unrelated.poll(), 'a suite must not signal another session')
            self.assert_process_stopped(child_pid)
        finally:
            unrelated.kill()
            unrelated.wait(timeout=5)
            if child_pid is not None:
                try:
                    os.kill(child_pid, 9)
                except ProcessLookupError:
                    pass

    def test_leader_exit_does_not_disable_deadline_for_inherited_pipe(self):
        status, transcript = self.run_logged('''
import os, signal
if os.fork() == 0:
    os.setpgrp()
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    while True: signal.pause()
os._exit(0)
''')
        self.assertEqual(status, 124)
        self.assertIn('exceeded 1s', transcript)

    def test_ordinary_exit_preserves_status_stdout_stderr_and_partial_line(self):
        status, transcript = self.run_logged(
            "import sys; print('stdout', flush=True); print('stderr', file=sys.stderr, flush=True); "
            "sys.stdout.write('tail'); sys.exit(7)", seconds='5')
        self.assertEqual(status, 7)
        self.assertEqual(transcript, 'stdout\nstderr\ntail')

    def test_runner_sigterm_cleans_up_detached_suite_and_descendant(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / 'suite.log'
            source = '''
import os, signal
pid = os.fork()
if pid == 0:
    os.setpgrp()
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    os.write(1, ('grandchild=' + str(os.getpid()) + '\\n').encode())
    while True: signal.pause()
os.write(1, ('leader=' + str(os.getpid()) + '\\n').encode())
while True: signal.pause()
'''
            wrapper = (
                'import ci_app_test_runner as r, os; from pathlib import Path; '
                f'r.execute_logged({[sys.executable, "-u", "-c", source]!r}, None, '
                f'dict(os.environ), Path({str(log)!r}))'
            )
            process = subprocess.Popen(
                [sys.executable, '-c', wrapper], cwd=SCRIPT_DIR,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            )
            try:
                # Every child prints before parking. A bounded pipe wait, not a timing sleep.
                import selectors
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    observed = ''
                    deadline = time.monotonic() + 5
                    pids = {}
                    while pids.keys() != {'leader', 'grandchild'}:
                        self.assertGreater(deadline, time.monotonic(), observed)
                        for key, _ in selector.select(max(0, deadline - time.monotonic())):
                            observed += os.read(key.fd, 65536).decode()
                        # Pipe reads may split records. Require the terminating newline so a
                        # partial PID (or just its label) cannot satisfy the readiness barrier.
                        pids = dict(re.findall(r'(leader|grandchild)=(\d+)\n', observed))
                process.terminate()
                output, _ = process.communicate(timeout=5)
                self.assertEqual(process.returncode, 143, observed + output)
                for pid in pids.values():
                    self.assert_process_stopped(int(pid))
            finally:
                if process.poll() is None:
                    process.kill()
                process.communicate(timeout=5)

    def test_repeated_cancellation_cannot_interrupt_owned_session_cleanup(self):
        cases = ((True, signal.SIGTERM, 143), (True, signal.SIGINT, 143),
                 (False, signal.SIGTERM, 143), (False, signal.SIGINT, 130))
        for already_cancelling, repeated_signal, expected_status in cases:
            with self.subTest(already_cancelling=already_cancelling, repeated_signal=repeated_signal), \
                    tempfile.TemporaryDirectory() as directory:
                log = Path(directory) / 'suite.log'
                control, barrier = socket.socketpair()
                control.settimeout(5)
                source = (
                    "import os, signal; print('leader=' + str(os.getpid()), flush=True); "
                    "os.close(1); os.close(2); " + ("signal.pause()" if already_cancelling else "os._exit(7)")
                )
                wrapper = f'''
import ci_app_test_runner as runner, os, socket
from pathlib import Path
barrier = socket.socket(fileno={barrier.fileno()})
if {already_cancelling!r}:
    # The leader closes both pipes before parking. Interrupt the first poll
    # while the wrapper would otherwise be vulnerable to a stranded wait lock.
    poll = runner.subprocess.Popen.poll
    def gated_poll(process):
        runner.subprocess.Popen.poll = poll
        barrier.sendall(b'P')
        barrier.recv(1)
        status = poll(process)
        barrier.sendall(b'D')
        return status
    runner.subprocess.Popen.poll = gated_poll
inventory = runner.process_session.session_process_groups
def gated_inventory(session_id):
    runner.process_session.session_process_groups = inventory
    barrier.sendall(b'R')
    barrier.recv(1)
    return inventory(session_id)
runner.process_session.session_process_groups = gated_inventory
runner.execute_logged({[sys.executable, '-u', '-c', source]!r}, None,
                      dict(os.environ), Path({str(log)!r}))
'''
                process = subprocess.Popen([sys.executable, '-c', wrapper], cwd=SCRIPT_DIR,
                                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                           pass_fds=(barrier.fileno(),))
                barrier.close()
                child_pid = None
                try:
                    import selectors
                    with selectors.DefaultSelector() as selector:
                        selector.register(process.stdout, selectors.EVENT_READ)
                        observed = b''
                        deadline = time.monotonic() + 5
                        while b'\n' not in observed:
                            self.assertGreater(deadline, time.monotonic(), observed)
                            for key, _ in selector.select(max(0, deadline - time.monotonic())):
                                observed += os.read(key.fd, 65536)
                    child_pid = int(observed.split(b'leader=')[1].splitlines()[0])
                    if already_cancelling:
                        self.assertEqual(control.recv(1), b'P')
                        process.terminate()
                        control.sendall(b'G')
                        self.assertEqual(control.recv(1), b'D', 'cancellation interrupted the leader poll')
                    self.assertEqual(control.recv(1), b'R')
                    os.kill(process.pid, repeated_signal)
                    control.sendall(b'G')
                    output, _ = process.communicate(timeout=5)
                    self.assertEqual(process.returncode, expected_status, observed + output)
                    self.assert_process_stopped(child_pid)
                finally:
                    control.close()
                    if process.poll() is None:
                        process.kill()
                    process.communicate(timeout=5)
                    if child_pid is not None:
                        try:
                            os.kill(child_pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass

    def test_parallel_cancellation_cannot_reenter_child_cleanup(self):
        for local in (False, True):
            with self.subTest(local=local):
                self._assert_parallel_cancellation(local=local)

    def _assert_parallel_cancellation(self, *, local):
        suites = {'Core.Alpha': ('Core.Alpha/testOne',), 'Core.Beta': ('Core.Beta/testOne',)}
        stopping = []
        active = None

        def register(*args, active_processes, active_lock, **kwargs):
            nonlocal active
            self.assertFalse(kwargs["cancel_event"].is_set())
            self.assertEqual(kwargs["stream_output"], local)
            with active_lock:
                active = active_processes
                active.add(object())
            return 0, ''

        def cancel(futures):
            for future in futures:
                future.result(timeout=5)
            self.assertEqual(len(active), 2)
            signal.raise_signal(signal.SIGTERM)

        def terminate(process, **kwargs):
            stopping.append(process)
            if len(stopping) == 1:
                # A second signal must not try to reacquire the first child's wait lock.
                signal.raise_signal(signal.SIGTERM)
            active.remove(process)

        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.object(runner, 'compile_userdefaults_sandbox_dylib', return_value=None), \
                mock.patch.object(runner, 'execute_logged', register), \
                mock.patch.object(runner, 'as_completed', cancel), \
                mock.patch.object(runner.process_session, 'terminate_session', terminate):
            root = Path(directory)
            receipt = root / 'shard.json'
            with self.assertRaises(SystemExit) as cancelled:
                runner.run_selected_suites(
                    tuple(suites), swift_binary='swift', cwd=root, sandbox_root=root / 'sandbox',
                    bundle_selection=runner.BundleSelection(root / 'Tests.xctest', {}, ('xctest',)),
                    suite_methods=None if local else suites, receipt_path=None if local else receipt, jobs=2,
                )
            self.assertEqual(cancelled.exception.code, 143)
            self.assertEqual(len(stopping), 2)
            self.assertFalse(active)
            self.assertFalse(receipt.exists())

    def test_timed_out_suite_removes_stale_success_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            receipt = root / 'shard-1.json'
            receipt.write_text('stale success')
            command = (sys.executable, '-c', 'import time; time.sleep(60)')
            with mock.patch.object(runner, 'command_for_suite', return_value=command), \
                    mock.patch.dict(os.environ, {'CI_SUITE_TIMEOUT_SECONDS': '0.1'}), \
                    contextlib.redirect_stdout(io.StringIO()):
                status = runner.run_selected_suites(
                    ['Fixture.Suite'], swift_binary='unused', cwd=None,
                    bundle_selection=runner.BundleSelection(None, {}, None),
                    sandbox_root=root / 'sandbox', suite_methods={'Fixture.Suite': ['Fixture.Suite/testHung']},
                    receipt_path=receipt, output=io.StringIO(),
                )
            self.assertEqual(status, 124)
            self.assertFalse(receipt.exists(), 'a timeout must never attest successful execution')
            self.assertIn('exceeded 0.1s', receipt.with_suffix('.log').read_text())

    def test_invalid_deadline_is_rejected_before_spawn(self):
        for value in ('0', '-1', 'nan', 'inf', '1201', 'not-a-number'):
            with self.subTest(value=value), mock.patch.object(runner.subprocess, 'Popen') as spawn:
                with self.assertRaisesRegex(ValueError, 'CI_SUITE_TIMEOUT_SECONDS'):
                    runner.execute_logged(['unused'], None, {'CI_SUITE_TIMEOUT_SECONDS': value}, Path('unused'))
                spawn.assert_not_called()

    def test_unverified_cleanup_stops_the_shard_without_a_success_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            receipt = root / 'shard-1.json'
            receipt.write_text('stale success')
            with mock.patch.object(runner, 'command_for_suite',
                                   return_value=(sys.executable, '-c', 'pass')) as commands, \
                    mock.patch.object(runner.process_session, 'session_process_groups',
                                      side_effect=RuntimeError('inventory failed')), \
                    contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(RuntimeError, 'inventory failed'):
                    runner.run_selected_suites(
                        ['Fixture.First', 'Fixture.Second'], swift_binary='unused', cwd=None,
                        bundle_selection=runner.BundleSelection(None, {}, None),
                        sandbox_root=root / 'sandbox',
                        suite_methods={'Fixture.First': ['Fixture.First/testClean'],
                                       'Fixture.Second': ['Fixture.Second/testClean']},
                        receipt_path=receipt, output=io.StringIO(),
                    )
            commands.assert_called_once()
            self.assertFalse(receipt.exists())


class InheritedStoragePreferenceTests(unittest.TestCase):
    """The pre-run storage preference is read, never written, and handed to the test process."""

    @staticmethod
    def fake_defaults(returncode: int, stdout: str):
        calls: list[list[str]] = []

        def run(command, **_kwargs):
            calls.append(list(command))
            return subprocess.CompletedProcess(command, returncode, stdout=stdout, stderr="")

        return run, calls

    @unittest.skipUnless(sys.platform == "darwin", "macOS defaults only")
    def test_reader_only_reads_the_preference(self) -> None:
        run, calls = self.fake_defaults(0, "/var/folders/x/T/old-run/Workspaces\n")
        self.assertEqual(_REAL_INHERITED_STORAGE_READER(run=run), "/var/folders/x/T/old-run/Workspaces")
        self.assertEqual([call[1] for call in calls], ["read"], "never writes or deletes defaults")
        run, _ = self.fake_defaults(1, "")
        self.assertIsNone(_REAL_INHERITED_STORAGE_READER(run=run))

    def test_suite_environment_hands_the_inherited_value_to_the_test_process(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            environment = runner.isolated_suite_environment(
                Path(directory), "local", {runner.INHERITED_STORAGE_PREFERENCE_ENV: "stale-parent-value"},
                inherited_storage_preference=lambda: "/var/folders/x/T/old-run/Workspaces",
            )
            self.assertEqual(environment[runner.INHERITED_STORAGE_PREFERENCE_ENV], "/var/folders/x/T/old-run/Workspaces")
            cleared = runner.isolated_suite_environment(
                Path(directory), "local", {runner.INHERITED_STORAGE_PREFERENCE_ENV: "stale-parent-value"},
                inherited_storage_preference=lambda: None,
            )
            self.assertNotIn(runner.INHERITED_STORAGE_PREFERENCE_ENV, cleared)


class InterpreterCompatibilityTests(unittest.TestCase):
    def test_script_help_runs_with_current_interpreter(self) -> None:
        result = subprocess.run(
            [sys.executable, "-B", str(SCRIPT_DIR / "ci_app_test_runner.py"), "--help"],
            check=False,
            capture_output=True,
            text=True,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Run deterministic RepoPrompt CE XCTest suites.", result.stdout)


class HostedShardTests(unittest.TestCase):
    def test_list_uses_skip_build_for_transferred_artifact(self) -> None:
        completed = subprocess.CompletedProcess([], 0, stdout='RepoPromptTests.ExampleTests/testOne\n')
        with mock.patch.object(runner.subprocess, 'run', return_value=completed) as run:
            found = runner.list_suite_methods('swift', Path('/checkout'), skip_build=True)
        self.assertEqual(found, {'RepoPromptTests.ExampleTests': ('RepoPromptTests.ExampleTests/testOne',)})
        self.assertEqual(run.call_args.args[0], ['swift', 'test', 'list', '--skip-build'])
        environment = run.call_args.kwargs['env']
        self.assertEqual(environment['HOME'], environment['CFFIXED_USER_HOME'])
        self.assertEqual(Path(environment['HOME']).parent, Path(environment['REPOPROMPT_TEST_SANDBOX_ROOT']))

    def test_discovery_never_executes_without_isolation(self) -> None:
        with mock.patch.object(runner, 'isolated_suite_environment', side_effect=OSError('fixture')), \
             mock.patch.object(runner.subprocess, 'run') as run:
            with self.assertRaises(OSError):
                runner.list_suite_methods('swift', Path('/checkout'), skip_build=True)
        run.assert_not_called()


class TransferredBuildTests(unittest.TestCase):
    def test_archive_contains_only_runnable_products_and_gate_attestations(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / 'source'
            copy = Path(temporary) / 'copy'
            app = source / 'Sources/RepoPrompt/App'
            app.mkdir(parents=True)
            (app / 'Main.swift').write_text('struct Main {}\n')
            test_source = source / 'Tests/RepoPromptTests/ExampleTests.swift'
            test_source.parent.mkdir(parents=True)
            test_source.write_text('import XCTest\n')
            metadata = source / '.build/modularization'
            metadata.mkdir(parents=True)
            digest = hashlib.sha256((app / 'Main.swift').read_bytes()).hexdigest()
            for name in ('app-source-sha256.json', 'index-check.json'):
                (metadata / name).write_text(json.dumps({'source_sha256': {'App/Main.swift': digest}}))
            (metadata / 'ci-test-list.txt').write_text('RepoPromptTests.ExampleTests/testOne\n')
            (source / 'Package.swift').write_text('// fixture manifest')
            (metadata / 'test-targets.json').write_text(json.dumps({
                'targets': ['RepoPromptTests'],
                'package_sha256': hashlib.sha256((source / 'Package.swift').read_bytes()).hexdigest(),
            }))
            (metadata / 'test-source-sha256.json').write_text(
                json.dumps({'source_sha256': {'RepoPromptTests/ExampleTests.swift':
                                             hashlib.sha256(test_source.read_bytes()).hexdigest()}}))
            products = source / '.build/out/Products/Debug'
            bundle = products / 'RepoPromptTests.xctest'
            bundle.mkdir(parents=True)
            (bundle / 'test-binary').write_bytes(b'test')
            (bundle / 'alias').symlink_to('test-binary')
            resource = products / 'Example.bundle'
            resource.mkdir()
            (resource / 'resource').write_bytes(b'data')
            (products / 'unused.o').write_bytes(b'object')
            for excluded in ('ModuleCache', 'RepoPromptApp.build', 'index/store'):
                item = products / excluded
                item.mkdir(parents=True)
                (item / 'payload').write_bytes(b'intermediate')
            checkout = source / '.build/checkouts/example'
            checkout.mkdir(parents=True)
            (checkout / 'source.swift').write_text('not transferred')
            archive = Path(temporary) / 'build.tar.gz'
            artifact.pack(source, archive)
            copy.mkdir()
            (copy / 'Package.swift').write_text('// fixture manifest')
            (copy / 'Sources/RepoPrompt/App').mkdir(parents=True)
            (copy / 'Sources/RepoPrompt/App/Main.swift').write_text('struct Main {}\n')
            copied_test = copy / 'Tests/RepoPromptTests/ExampleTests.swift'
            copied_test.parent.mkdir(parents=True)
            copied_test.write_text('import XCTest\n')
            with tarfile.open(archive, 'r:gz') as stream:
                self.assertFalse(any('ModuleCache' in member.name or
                                     'RepoPromptApp.build' in member.name or
                                     'index/store' in member.name for member in stream.getmembers()))
                stream.extractall(copy, filter='data')
            self.assertTrue((copy / '.build/out/Products/Debug/RepoPromptTests.xctest/alias').is_symlink())
            self.assertFalse((copy / '.build/out/Products/Debug/unused.o').exists())
            self.assertFalse((copy / '.build/checkouts').exists())
            self.assertIsNone(runner.verify_transferred_build(copy))
            copied_test.write_text('import Testing\n')
            self.assertIn('test sources do not match', runner.verify_transferred_build(copy))
            (copy / '.build/modularization/test-source-sha256.json').write_text(
                json.dumps({'source_sha256': {'RepoPromptTests/ExampleTests.swift':
                                             hashlib.sha256(copied_test.read_bytes()).hexdigest()}}))
            self.assertIn('cannot run Swift Testing', runner.verify_transferred_build(copy))
            copied_test.write_text('import XCTest\n')
            (copy / '.build/modularization/test-source-sha256.json').write_text(
                json.dumps({'source_sha256': {'RepoPromptTests/ExampleTests.swift':
                                             hashlib.sha256(copied_test.read_bytes()).hexdigest()}}))
            discovered = runner.discover_test_bundles('swift', copy, prebuilt_bin_path=artifact.validate(copy))
            self.assertIn('RepoPromptTests', discovered)
            (copy / 'Sources/RepoPrompt/App/Main.swift').write_text('struct Other {}\n')
            self.assertIn('do not match', runner.verify_transferred_build(copy))
            (copy / 'Sources/RepoPrompt/App/Main.swift').write_text('struct Main {}\n')
            (copy / '.build/modularization/index-check.json').unlink()
            self.assertIn('metadata missing', runner.verify_transferred_build(copy))
            (metadata / 'index-check.json').unlink()
            with self.assertRaises(ValueError):
                artifact.pack(source, archive)


class LocalExecutionTests(unittest.TestCase):
    def test_conductor_routes_root_tests_through_sandbox_runner(self) -> None:
        import conductor

        root = SCRIPT_DIR.parent
        argv, lanes, cwd, _, _ = conductor.OperationRegistry(root).prepare({
            "operation": "test",
            "args": {"filter": "WorkspaceRootRemovalTests/testCaseOnlyMissIsANoOp", "testProduct": "RepoPromptPackageTests"},
        })
        self.assertEqual(argv, [
            sys.executable, str(SCRIPT_DIR / "ci_app_test_runner.py"), "--local",
            "--test-product", "RepoPromptPackageTests",
            "--filter", "WorkspaceRootRemovalTests/testCaseOnlyMissIsANoOp",
        ])
        self.assertEqual(lanes, ["build"])
        self.assertEqual(cwd, root)

    def test_job_ticket_reaches_only_the_operation_runner(self) -> None:
        import conductor

        registry = conductor.OperationRegistry(SCRIPT_DIR.parent)
        internal = registry._internal_argv("swift_build_all", {})
        self.assertTrue(conductor.argv_is_operation_runner(internal))
        test_argv, _, _, _, _ = registry.prepare({"operation": "test", "args": {"filter": "X"}})
        self.assertFalse(conductor.argv_is_operation_runner(test_argv))
        self.assertFalse(conductor.argv_is_operation_runner(["swift", "build", "--product", "RepoPrompt"]))

        environ = {conductor.CONDUCTOR_JOB_TICKET_ENV: "ticket-1", "PATH": "/usr/bin"}
        self.assertEqual(conductor.capture_job_ticket(environ), "ticket-1")
        self.assertEqual(conductor.current_job_ticket(), "ticket-1")
        self.assertEqual(environ, {"PATH": "/usr/bin"})

    def test_local_build_then_sandboxed_execution_preserves_selection_and_exit(self) -> None:
        calls = []
        sandbox = None

        def execute(command, cwd, environment):
            nonlocal sandbox
            calls.append(tuple(command))
            self.assertEqual(cwd, SCRIPT_DIR.parent)
            if len(calls) == 1:
                self.assertEqual(dict(environment), {"PATH": "/usr/bin", "REPOPROMPT_FAST_DEV_BUILD": "0"})
                return 0
            sandbox = Path(environment["REPOPROMPT_TEST_SANDBOX_ROOT"])
            self.assertTrue((sandbox / runner.SANDBOX_MARKER_NAME).is_file())
            self.assertEqual(Path(environment["HOME"]), sandbox / "home")
            self.assertEqual(environment["CFFIXED_USER_HOME"], environment["HOME"])
            self.assertEqual(Path(environment["TMPDIR"]), sandbox / "tmp")
            self.assertEqual(environment["PATH"], "/usr/bin")
            return 17

        with mock.patch.dict(runner.os.environ, {"PATH": "/usr/bin", "REPOPROMPT_FAST_DEV_BUILD": "0"}, clear=True):
            result = runner.run_local_tests(
                swift_binary="swift", cwd=SCRIPT_DIR.parent,
                test_filter="Suite/testMethod", test_product="RepoPromptPackageTests",
                executor=execute,
            )
        self.assertEqual(result, 17)
        self.assertEqual(calls, [
            ("swift", "build", "--build-tests"),
            ("swift", "test", "--skip-build", "--test-product", "RepoPromptPackageTests", "--filter", "Suite/testMethod"),
        ])
        self.assertIsNotNone(sandbox)
        self.assertFalse(sandbox.exists())

    def test_measurement_scratch_and_build_args_reach_build_discovery_and_fallback(self) -> None:
        executor = mock.Mock(return_value=0)
        seen = {}

        def direct(**kwargs):
            seen.update(kwargs)
            return None

        scratch = Path("/r/.build/measure/x")
        runner.run_local_tests(
            swift_binary="swift", cwd=None, test_filter="S", executor=executor, direct_command=direct,
            scratch_path=scratch, build_args=("-Xlinker", "-no_deduplicate"),
        )
        swiftpm = ("--scratch-path", str(scratch), "-Xlinker", "-no_deduplicate")
        self.assertEqual(executor.call_args_list[0].args[0], ("swift", "build", "--build-tests", *swiftpm))
        self.assertEqual(seen["scratch_path"], scratch)
        self.assertEqual(executor.call_args_list[1].args[0], ("swift", "test", "--skip-build", *swiftpm, "--filter", "S"))

    def test_measurement_build_args_require_scratch_path(self) -> None:
        executor = mock.Mock(return_value=0)
        with mock.patch("sys.stdout", new_callable=io.StringIO):
            self.assertEqual(runner.run_local_tests(
                swift_binary="swift", cwd=None, executor=executor, build_args=("-Xlinker", "-x"),
            ), 2)
        executor.assert_not_called()
        with mock.patch("sys.stderr", new_callable=io.StringIO):
            for argv in (
                ["--local", "--build-arg=-Xlinker"],
                ["--local", "--module", "XTests", "--scratch-path", "/s"],
                ["--scratch-path", "/s"],
            ):
                with self.subTest(argv=argv), self.assertRaises(SystemExit):
                    runner.parse_args(argv)
        parsed = runner.parse_args(["--local", "--scratch-path", "/s", "--build-arg=-Xswiftc", "--build-arg=-v"])
        self.assertEqual(parsed.build_args, ["-Xswiftc", "-v"])

    def test_discovery_uses_the_measurement_scratch_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            completed = subprocess.CompletedProcess([], 0, stdout=f"{tmp}\n")
            with mock.patch.object(runner.subprocess, "run", return_value=completed) as run:
                runner.discover_test_bundles("swift", None, Path("/s"))
                runner.discover_test_bundles("swift", None)
        self.assertEqual(run.call_args_list[0].args[0], ["swift", "build", "--scratch-path", "/s", "--show-bin-path"])
        self.assertEqual(run.call_args_list[1].args[0], ["swift", "build", "--show-bin-path"])

    def test_local_build_failure_does_not_launch_tests(self) -> None:
        executor = mock.Mock(return_value=9)
        self.assertEqual(runner.run_local_tests(
            swift_binary="swift", cwd=None, executor=executor,
        ), 9)
        executor.assert_called_once()


class DirectXCTestExecutionTests(unittest.TestCase):
    LISTED = [
        "RepoPromptTests.AlphaTests/testOne",
        "RepoPromptTests.AlphaTests/testTwo",
        "RepoPromptTests.BetaTests/testOne",
        "RepoPromptRegexCoreTests.RegexTests/testMatch",
    ]

    def test_flatten_listed_tests_matches_swiftpm_specifiers(self) -> None:
        document = {"name": "All Tests", "tests": [{"name": "RepoPromptCEPackageTests.xctest", "tests": [
            {"name": "RepoPromptTests.AlphaTests", "tests": [{"name": "testTwo"}, {"name": "testOne"}]},
            {"name": "RepoPromptTests.EmptyTests", "tests": []},
        ]}]}
        self.assertEqual(runner.flatten_listed_tests(document), [
            "RepoPromptTests.AlphaTests/testOne", "RepoPromptTests.AlphaTests/testTwo",
        ])

    def test_flatten_ignores_bundles_containing_only_empty_suites(self) -> None:
        document = {"name": "All Tests", "tests": [{"name": "Pkg.xctest", "tests": [
            {"name": "M.EmptyA", "tests": []},
            {"name": "M.EmptyB", "tests": []},
        ]}]}
        self.assertEqual(runner.flatten_listed_tests(document), [])

    def test_select_specifiers_uses_regex_search_and_collapses_whole_suites(self) -> None:
        self.assertEqual(runner.select_xctest_specifiers(self.LISTED, "AlphaTests"), ["RepoPromptTests.AlphaTests"])
        self.assertEqual(runner.select_xctest_specifiers(self.LISTED, "testOne"), [
            "RepoPromptTests.AlphaTests/testOne", "RepoPromptTests.BetaTests",
        ])
        self.assertEqual(runner.select_xctest_specifiers(self.LISTED, "RepoPromptRegexCoreTests"), [
            "RepoPromptRegexCoreTests.RegexTests",
        ])
        self.assertEqual(runner.select_xctest_specifiers(self.LISTED, "Alpha|Regex"), [
            "RepoPromptRegexCoreTests.RegexTests", "RepoPromptTests.AlphaTests",
        ])
        self.assertEqual(runner.select_xctest_specifiers(self.LISTED, None), ["All"])
        self.assertEqual(runner.select_xctest_specifiers(self.LISTED, "Nope"), [])
        self.assertIsNone(runner.select_xctest_specifiers(self.LISTED, "(unclosed"))

    def direct(self, root: Path, **overrides):
        options = dict(
            swift_binary="swift", cwd=root, test_filter="AlphaTests", environment={"HOME": "/sandbox"},
            lister=lambda bundle, env: list(self.LISTED),
            bundle_discovery=lambda swift, cwd: {"RepoPromptCEPackageTests": Path("/b/RepoPromptCEPackageTests.xctest")},
            xctest_binary=lambda: ("/x/xctest",),
        )
        options.update(overrides)
        return runner.direct_xctest_command(**options)

    def test_direct_command_runs_bundle_with_selectors(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(self.direct(Path(tmp)), (
                "/x/xctest", "-XCTest", "RepoPromptTests.AlphaTests", "/b/RepoPromptCEPackageTests.xctest",
            ))
            self.assertEqual(self.direct(Path(tmp), test_filter="Nope"), ())

    def test_direct_command_falls_back_when_equivalence_is_not_guaranteed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.assertIsNone(self.direct(root, bundle_discovery=lambda swift, cwd: {}))
            self.assertIsNone(self.direct(root, lister=lambda bundle, env: None))
            self.assertIsNone(self.direct(root, test_filter="(bad"))
            tests = root / "Tests" / "NewTests"
            tests.mkdir(parents=True)
            (tests / "SwiftTestingTests.swift").write_text("import Testing\n@Test func works() {}\n")
            self.assertIsNone(self.direct(root))

    def test_run_local_tests_uses_direct_command_in_sandbox(self) -> None:
        calls = []

        def execute(command, cwd, environment):
            calls.append((tuple(command), environment.get("HOME")))
            return 0

        def direct(**kwargs):
            self.assertIn("rpce-local-tests-", kwargs["environment"]["HOME"])
            return ("/x/xctest", "-XCTest", "S", "/b.xctest")

        with mock.patch.dict(
            runner.os.environ,
            {"PATH": "/usr/bin", "HOME": "/real", "REPOPROMPT_FAST_DEV_BUILD": "0"},
            clear=True,
        ):
            self.assertEqual(runner.run_local_tests(
                swift_binary="swift", cwd=None, test_filter="S", executor=execute, direct_command=direct,
            ), 0)
        self.assertEqual(calls[0], (("swift", "build", "--build-tests"), "/real"))
        self.assertEqual(calls[1][0], ("/x/xctest", "-XCTest", "S", "/b.xctest"))
        self.assertIn("rpce-local-tests-", calls[1][1])

    def test_run_local_tests_reports_no_match_without_launching(self) -> None:
        executor = mock.Mock(return_value=0)
        with mock.patch("sys.stdout", new_callable=io.StringIO) as stdout:
            self.assertEqual(runner.run_local_tests(
                swift_binary="swift", cwd=None, test_filter="Nope", executor=executor,
                direct_command=lambda **kwargs: (),
            ), 0)
        executor.assert_called_once()
        self.assertIn("No matching test cases were run", stdout.getvalue())

    def test_discovery_refusal_does_not_retry_with_swiftpm(self) -> None:
        executor = mock.Mock(return_value=0)
        lister = runner.helper_bundle_lister(Path('/helper'))

        def discover(**kwargs):
            return lister(Path('/b.xctest'), kwargs['environment'])

        refusal = subprocess.CalledProcessError(78, ['/helper'], stderr='preflight refused')
        with mock.patch.object(subprocess, 'run', side_effect=refusal), contextlib.redirect_stderr(io.StringIO()) as err:
            status = runner.run_local_tests(
                swift_binary='swift', cwd=None, test_filter='S', executor=executor, direct_command=discover,
            )
        self.assertEqual(status, 78)
        executor.assert_called_once()  # Build only.
        self.assertIn('preflight refused', err.getvalue())

    def test_run_local_tests_falls_back_to_swiftpm(self) -> None:
        executor = mock.Mock(return_value=0)
        runner.run_local_tests(
            swift_binary="swift", cwd=None, test_filter="S", executor=executor,
            direct_command=lambda **kwargs: None,
        )
        self.assertEqual(executor.call_args_list[1].args[0], ("swift", "test", "--skip-build", "--filter", "S"))


class ModuleExecutionTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for module in ("RepoPromptMCPCoreTests", "XTests", "MixedTests", "OtherTests"):
            (self.root / "Tests" / module).mkdir(parents=True)
            (self.root / "Tests" / module / "A.swift").write_text("import XCTest\n")
        (self.root / "Tests" / "MixedTests" / "B.swift").write_text("@testable import Lib\nimport Testing\n")

    def run_mixed(self, *, statuses, listed=("MixedTests.XCSuite/testA",), test_filter="Suite", **overrides):
        calls = []
        results = list(statuses)

        def execute(command, cwd, environment):
            calls.append((tuple(command), dict(environment)))
            return results.pop(0)

        options = dict(
            swift_binary="swift", cwd=self.root, module="MixedTests", test_filter=test_filter, executor=execute,
            bundle_locator=lambda swift, cwd, module: Path("/b/MixedTests.xctest"),
            lister=lambda bundle, env: list(listed),
            xctest_binary=lambda: ("/x/xctest",),
            testing_helper=lambda swift: Path("/tc/swiftpm-testing-helper"),
            testing_environment=lambda env: {**env, "DYLD_FRAMEWORK_PATH": "/dev/Frameworks"},
        )
        options.update(overrides)
        with mock.patch.dict(runner.os.environ, {"PATH": "/usr/bin", "HOME": "/real"}, clear=True), \
                mock.patch("sys.stdout", new_callable=io.StringIO):
            return runner.run_module_tests(**options), calls

    def test_module_refusal_stops_before_swift_testing(self) -> None:
        status, calls = self.run_mixed(statuses=[0, 78, 0])
        self.assertEqual(status, 78)
        self.assertEqual(len(calls), 2)  # Build and XCTest only.

    def test_module_run_builds_only_its_product_and_runs_bundle(self) -> None:
        calls = []

        def execute(command, cwd, environment):
            calls.append((tuple(command), environment.get("HOME")))
            return 0

        with mock.patch.dict(
            runner.os.environ,
            {
                "PATH": "/usr/bin",
                "HOME": "/real",
                "REPOPROMPT_FAST_DEV_BUILD": "0",
                "REPOPROMPT_DEFAULT_BUILD_SYSTEM": "native",
            },
            clear=True,
        ):
            result = runner.run_module_tests(
                swift_binary="swift", cwd=self.root, module="RepoPromptMCPCoreTests", test_filter="CLIMode",
                executor=execute,
                bundle_locator=lambda swift, cwd, module: Path("/b/RepoPromptMCPCoreTests.xctest"),
                lister=lambda bundle, env: ["RepoPromptMCPCoreTests.CLIModeParsingTests/testA"],
                xctest_binary=lambda: ("/x/xctest",),
                testing_helper=lambda swift: self.fail("XCTest-only targets must not look up Swift Testing"),
            )
        self.assertEqual(result, 0)
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0], (("swift", "build", "--build-system", "swiftbuild", "--scratch-path",
                                     ".build/swiftbuild", "--product", "RepoPromptMCPCoreTests"), "/real"))
        self.assertEqual(calls[1][0], ("/x/xctest", "-XCTest", "RepoPromptMCPCoreTests.CLIModeParsingTests",
                                       "/b/RepoPromptMCPCoreTests.xctest"))
        self.assertIn("rpce-module-tests-", calls[1][1])

    def test_single_module_suite_and_method_keep_isolated_runtime_with_four_workers(self) -> None:
        suite = "RepoPromptMCPCoreTests.CLIModeParsingTests"
        for pattern, expected_selector in [
            ("CLIMode", suite),
            ("CLIModeParsingTests/testA", suite + "/testA"),
            ("CLIModeParsingTests/test(A|B)", suite + "/testA," + suite + "/testB"),
        ]:
            with self.subTest(pattern=pattern), mock.patch.dict(os.environ, {
                "PATH": "/usr/bin", "HOME": "/real", "CFFIXED_USER_HOME": "/real", "TMPDIR": "/outside",
                "REPOPROMPT_FAST_DEV_BUILD": "0", "REPOPROMPT_DEFAULT_BUILD_SYSTEM": "native",
            }, clear=True):
                calls = []

                def execute(command, cwd, env):
                    calls.append((command, env))
                    return 0

                result = runner.run_module_tests(
                    swift_binary="swift", cwd=self.root, module="RepoPromptMCPCoreTests",
                    test_filter=pattern, jobs=4, executor=execute,
                    bundle_locator=lambda *_: Path("/b/RepoPromptMCPCoreTests.xctest"),
                    lister=lambda *_: [suite + "/testA", suite + "/testB", suite + "/testC"],
                    xctest_binary=lambda: ("/x/xctest",),
                )
                self.assertEqual(result, 0)
                self.assertEqual(len(calls), 2)
                self.assertEqual(calls[0][1]["HOME"], "/real")
                command, env = calls[1]
                self.assertEqual(command[2], expected_selector)
                root = Path(env["REPOPROMPT_TEST_SANDBOX_ROOT"])
                self.assertIn("rpce-module-tests-", str(root))
                for key in ("HOME", "CFFIXED_USER_HOME", "TMPDIR", "TMP", "TEMP", "XDG_CONFIG_HOME"):
                    self.assertEqual(Path(env[key]).parent, root)
                self.assertEqual(env["SWIFT_TESTING_ENABLED"], "0")

    def test_module_only_loads_frameworks_from_its_selected_scratch(self) -> None:
        root = self.root.resolve()
        custom = root / "adhoc"
        candidates = [root / ".build", root / ".build/swiftbuild", custom]
        relative = Path("artifacts/Sentry-Dynamic.xcframework/macos-arm64/Sentry.framework")
        for directory in candidates:
            (directory / relative).mkdir(parents=True)
        for configured, actual in zip((".build", ".build/swiftbuild", str(custom)), candidates):
            with self.subTest(scratch=configured), mock.patch.dict(os.environ, {
                "REPOPROMPT_MODULE_SCRATCH_PATH": configured, "PATH": "/usr/bin",
            }, clear=True):
                product = actual / "out/Products/Debug/XTests.xctest"
                product.mkdir(parents=True)
                executor = mock.Mock(return_value=0)
                lister = mock.Mock(return_value=["XTests.Suite/testA"])
                result = runner.run_module_tests(
                    swift_binary="swift", cwd=root, module="XTests", executor=executor,
                    lister=lister, xctest_binary=lambda: ("/x/xctest",),
                )
                self.assertEqual(result, 0)
                self.assertEqual(lister.call_args.args[0], product)
                for env in (lister.call_args.args[1], executor.call_args.args[2]):
                    for key in ("DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH"):
                        self.assertEqual(env[key].split(":"), [str(product.parent), str((actual / relative).parent)])

    def test_module_runtime_environment_exposes_swiftbuild_and_xcframework_dirs(self) -> None:
        products = self.root / ".build/swiftbuild/out/Products/Debug"
        pkg_frameworks = products / "PackageFrameworks"
        pkg_frameworks.mkdir(parents=True)
        sparkle = self.root / "Vendor/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
        sparkle.mkdir(parents=True)
        sentry = self.root / ".build/swiftbuild/artifacts/sentry-cocoa/Sentry-Dynamic.xcframework/macos-arm64_x86_64/Sentry.framework"
        sentry.mkdir(parents=True)
        static_sentry = self.root / ".build/swiftbuild/artifacts/sentry-cocoa/Sentry.xcframework/macos-arm64_x86_64/Sentry.framework"
        static_sentry.mkdir(parents=True)
        (static_sentry / "Sentry").write_bytes(b"!<arch>\nstatic")
        ios_sentry = self.root / ".build/swiftbuild/artifacts/sentry-cocoa/Sentry-Dynamic.xcframework/ios-arm64/Sentry.framework"
        ios_sentry.mkdir(parents=True)
        bundle = products / "RepoPromptSentryTests.xctest"
        bundle.mkdir()

        env = runner.module_runtime_environment(
            bundle, {"DYLD_FRAMEWORK_PATH": "/existing"}, self.root, Path(".build/swiftbuild")
        )
        fw_paths = env["DYLD_FRAMEWORK_PATH"].split(":")
        self.assertEqual(fw_paths[:4], [str(products), str(pkg_frameworks), str(sparkle.parent), str(sentry.parent)])
        self.assertEqual(fw_paths[-1], "/existing")
        self.assertNotIn(str(static_sentry.parent), fw_paths)
        self.assertNotIn(str(ios_sentry.parent), fw_paths)
        self.assertEqual(env["DYLD_LIBRARY_PATH"].split(":")[:4], fw_paths[:4])

    def test_module_run_rejects_non_test_targets_and_missing_bundles(self) -> None:
        executor = mock.Mock(return_value=0)
        with mock.patch("sys.stdout", new_callable=io.StringIO):
            self.assertEqual(runner.run_module_tests(swift_binary="swift", cwd=self.root, module="RepoPromptApp",
                                                     executor=executor), 2)
            self.assertEqual(runner.run_module_tests(swift_binary="swift", cwd=self.root, module="MissingTests",
                                                     executor=executor), 2)
            executor.assert_not_called()
            self.assertEqual(runner.run_module_tests(swift_binary="swift", cwd=self.root, module="XTests",
                                                     executor=executor,
                                                     bundle_locator=lambda *a: None), 2)

    def test_module_run_executes_swift_testing_like_swiftpm(self) -> None:
        result, calls = self.run_mixed(statuses=[0, 0, 0])
        self.assertEqual(result, 0)
        self.assertEqual(calls[1][0], ("/x/xctest", "-XCTest", "MixedTests.XCSuite", "/b/MixedTests.xctest"))
        binary = "/b/MixedTests.xctest/Contents/MacOS/MixedTests"
        self.assertEqual(calls[2][0], (
            "/tc/swiftpm-testing-helper", "--test-bundle-path", binary, "--build-system", "swiftbuild",
            "--filter", "Suite", binary, "--testing-library", "swift-testing",
        ))
        self.assertIn("rpce-module-tests-", calls[2][1]["HOME"])
        self.assertEqual(calls[2][1]["DYLD_FRAMEWORK_PATH"], "/dev/Frameworks")
        self.assertEqual(calls[1][1]["SWIFT_TESTING_ENABLED"], "0", "xctest must not also host Swift Testing")
        self.assertNotIn("SWIFT_TESTING_ENABLED", calls[2][1])

    def test_module_run_swift_testing_exit_codes_match_swift_test(self) -> None:
        self.assertEqual(self.run_mixed(statuses=[0, 0, runner.SWIFT_TESTING_NO_TESTS_EXIT])[0], 0)
        self.assertEqual(self.run_mixed(statuses=[0, 0, 1])[0], 1)
        result, calls = self.run_mixed(statuses=[0, 1, 0])
        self.assertEqual(result, 1)
        self.assertEqual(len(calls), 3, "Swift Testing still runs after an XCTest failure")

    def test_module_build_command_honors_ci_no_debug_info_when_fast_dev_disabled(self) -> None:
        env = {
            "CI": "true",
            "REPOPROMPT_ENABLE_SENTRY": "1",
            "REPOPROMPT_CI_NO_DEBUG_INFO": "1",
            "REPOPROMPT_DEFAULT_BUILD_SYSTEM": "native",
        }
        cmd = runner.module_build_command("swift", "RepoPromptSentryTests", env=env)
        self.assertEqual(
            cmd,
            (
                "swift", "build", "--build-system", "swiftbuild",
                "--scratch-path", ".build/swiftbuild",
                "--product", "RepoPromptSentryTests",
                "-debug-info-format", "none",
                "--disable-dead-strip",
            ),
        )

    def test_module_run_without_xctest_matches_runs_only_swift_testing(self) -> None:
        result, calls = self.run_mixed(statuses=[0, 0], listed=("MixedTests.Other/testA",))
        self.assertEqual(result, 0)
        self.assertEqual([call[0][0] for call in calls], ["swift", "/tc/swiftpm-testing-helper"])
        result, calls = self.run_mixed(statuses=[0, 0], test_filter=None, listed=())
        self.assertEqual(calls[1][0][-5:], ("--build-system", "swiftbuild",
                                            "/b/MixedTests.xctest/Contents/MacOS/MixedTests",
                                            "--testing-library", "swift-testing"))

    def test_qualified_swift_testing_only_target_runs_failing_test(self) -> None:
        (self.root / "Tests" / "MixedTests" / "B.swift").write_text(
            "internal import Testing\n@Test func fails() { #expect(false) }\n"
        )
        for prefix in ("internal", "public", "@_exported"):
            self.assertIn('Testing', swift_imports.imported_modules(f"{prefix} import Testing\n"))
        result, calls = self.run_mixed(statuses=[0, 1], listed=(), test_filter=None)
        self.assertEqual(result, 1)
        self.assertEqual([call[0][0] for call in calls], ["swift", "/tc/swiftpm-testing-helper"])

    def test_module_run_fails_closed_when_swift_testing_cannot_run_equivalently(self) -> None:
        result, calls = self.run_mixed(statuses=[], testing_helper=lambda swift: None)
        self.assertEqual((result, calls), (2, []))
        result, calls = self.run_mixed(statuses=[0, 0], testing_environment=lambda env: None)
        self.assertEqual(result, 2)
        self.assertEqual(len(calls), 2)
        result, calls = self.run_mixed(statuses=[], test_filter=r"Suite\d")
        self.assertEqual((result, calls), (2, []))

    def test_swift_testing_detection_is_scoped_to_the_module_and_shared_with_the_aggregate_path(self) -> None:
        self.assertTrue(runner.sources_import_swift_testing(self.root / "Tests" / "MixedTests"))
        self.assertFalse(runner.sources_import_swift_testing(self.root / "Tests" / "OtherTests"))
        self.assertFalse(runner.sources_import_swift_testing(self.root / "Tests" / "MissingTests"))
        self.assertTrue(runner.package_uses_swift_testing(self.root))
        with mock.patch.object(runner, "sources_import_swift_testing", return_value=False) as shared:
            self.assertFalse(runner.package_uses_swift_testing(self.root))
        shared.assert_called_once_with(self.root / "Tests")

    def test_portable_filters(self) -> None:
        for portable in ("RepoPromptDomainRuntimeTests", "Alpha|Beta", "^Mod\\.Suite/test(One|Two)$",
                         "test[A-Z]x", "a.*b+c?", "inSuite\\(\\)"):
            self.assertTrue(runner.is_portable_filter(portable), portable)
        for unportable in ("\\d", "\\QA\\E", "(?i)abc", "(?=a)", "a{2}", "[[a]]", "[a&&b]", "[a--b]", "[]a]",
                           "[^]a]", "(unclosed", "[open", "trailing\\"):
            self.assertFalse(runner.is_portable_filter(unportable), unportable)
        self.assertIsNone(runner.select_xctest_specifiers(["M.S/testA"], "test\\w"))

    def test_developer_library_environment_prepends_platform_paths(self) -> None:
        with tempfile.TemporaryDirectory() as platform:
            (Path(platform) / "Developer").mkdir()
            completed = subprocess.CompletedProcess([], 0, stdout=f"{platform}\n")
            with mock.patch.object(runner.subprocess, "run", return_value=completed):
                environment = runner.developer_library_environment({"HOME": "/h", "DYLD_LIBRARY_PATH": "/mine"})
        developer = f"{platform}/Developer"
        self.assertEqual(environment["DYLD_FRAMEWORK_PATH"],
                         f"{developer}/Library/Frameworks:{developer}/Library/PrivateFrameworks")
        self.assertEqual(environment["DYLD_LIBRARY_PATH"], f"{developer}/usr/lib:/mine")
        self.assertEqual(environment["HOME"], "/h")
        with mock.patch.object(runner.subprocess, "run", side_effect=OSError):
            self.assertIsNone(runner.developer_library_environment({}))

    def test_conductor_forwards_module_and_skips_build_cache(self) -> None:
        import conductor

        argv, lanes, _, _, _ = conductor.OperationRegistry(SCRIPT_DIR.parent).prepare({
            "operation": "test", "args": {"module": "RepoPromptMCPCoreTests", "filter": "X"},
        })
        self.assertEqual(argv[2:], ["--local", "--module", "RepoPromptMCPCoreTests", "--filter", "X"])
        self.assertEqual(lanes, ["build"])
        selectors = {k: os.environ[k] for k in ("PATH", "DEVELOPER_DIR", "TOOLCHAINS") if k in os.environ}
        self.assertFalse(
            conductor.BuildCacheManager.eligible(
                "test",
                {"module": "RepoPromptMCPCoreTests"},
                env={**selectors, "REPOPROMPT_DEFAULT_BUILD_SYSTEM": "native"},
            )
        )
        self.assertTrue(
            conductor.BuildCacheManager.eligible(
                "test",
                {"module": "RepoPromptMCPCoreTests"},
                env={**selectors, "REPOPROMPT_DEFAULT_BUILD_SYSTEM": "swiftbuild"},
            )
        )
        self.assertTrue(conductor.BuildCacheManager.eligible("test", {}))

    def test_conductor_measurement_builds_use_a_separate_scratch_path(self) -> None:
        import conductor

        root = SCRIPT_DIR.parent
        registry = conductor.OperationRegistry(root)
        scratch = str(root / ".build" / "measure" / "p05")
        argv, lanes, _, _, _ = registry.prepare({"operation": "swift-build", "args": {
            "product": "RepoPrompt", "scratch": "p05",
            "swiftcFlags": ["-Xfrontend", "-warn-long-function-bodies=200"], "linkerFlags": ["-no_deduplicate"],
        }})
        self.assertEqual(argv, [
            "swift", "build", "--product", "RepoPrompt", "--scratch-path", scratch,
            "-Xswiftc", "-Xfrontend", "-Xswiftc", "-warn-long-function-bodies=200", "-Xlinker", "-no_deduplicate",
        ])
        self.assertEqual(lanes, ["build"])
        argv, _, _, _, _ = registry.prepare({"operation": "test", "args": {
            "filter": "X", "scratch": "p05", "linkerFlags": ["-no_deduplicate"],
        }})
        self.assertEqual(argv[2:], [
            "--local", "--scratch-path", scratch, "--build-arg=-Xlinker", "--build-arg=-no_deduplicate", "--filter", "X",
        ])
        plain, _, _, _, _ = registry.prepare({
            "operation": "swift-build",
            "args": {"product": "RepoPrompt"},
            "env": {"REPOPROMPT_FAST_DEV_BUILD": "0"},
        })
        self.assertEqual(plain, ["swift", "build", "--product", "RepoPrompt"])
        fast_plain, _, _, _, _ = registry.prepare({
            "operation": "swift-build",
            "args": {"product": "RepoPrompt"},
            "env": {"REPOPROMPT_SWIFT_BUILD_JOBS": "4"},
        })
        self.assertEqual(fast_plain[:4], ["swift", "build", "--product", "RepoPrompt"])
        self.assertIn("--disable-index-store", fast_plain)
        self.assertIn("-debug-info-format", fast_plain)
        self.assertIn("none", fast_plain)
        self.assertEqual(fast_plain[-2:], ["-j", "4"])
        self.assertFalse(conductor.BuildCacheManager.eligible("swift-build", {"product": "RepoPrompt", "scratch": "p05"}))
        self.assertFalse(conductor.BuildCacheManager.eligible("test", {"scratch": "p05"}))

    def test_conductor_rejects_unsafe_measurement_requests(self) -> None:
        import conductor

        registry = conductor.OperationRegistry(SCRIPT_DIR.parent)
        rejected = (
            ("swift-build", {"product": "RepoPrompt", "swiftcFlags": ["-v"]}),
            ("test", {"linkerFlags": ["-no_deduplicate"]}),
            ("swift-build", {"product": "all", "scratch": "p05"}),
            ("test", {"module": "RepoPromptMCPCoreTests", "scratch": "p05"}),
            ("swift-build", {"product": "RepoPrompt", "scratch": "../escape"}),
            ("swift-build", {"product": "RepoPrompt", "scratch": "a/b"}),
        )
        for operation, args in rejected:
            with self.subTest(operation=operation, args=args), self.assertRaises(conductor.ConductorError):
                registry.prepare({"operation": operation, "args": args})

    def test_seed_sanitizing_drops_measurement_scratch(self) -> None:
        import conductor

        with tempfile.TemporaryDirectory() as tmp:
            build = Path(tmp) / ".build"
            (build / "measure" / "p05").mkdir(parents=True)
            (build / "measure" / "p05" / "build.db").write_text("x")
            (build / "debug").mkdir()
            conductor.BuildCacheManager._sanitize_seed(build)
            self.assertFalse((build / "measure").exists())
            self.assertTrue((build / "debug").is_dir())

    def test_seed_sanitizing_drops_module_test_scratch(self) -> None:
        import conductor

        with tempfile.TemporaryDirectory() as tmp:
            build = Path(tmp) / ".build"
            (build / "swiftbuild" / "arm64-apple-macosx").mkdir(parents=True)
            (build / "swiftbuild" / "arm64-apple-macosx" / "build.db").write_text("x")
            (build / "debug").mkdir()
            conductor.BuildCacheManager._sanitize_seed(build)
            self.assertFalse((build / "swiftbuild").exists())
            self.assertTrue((build / "debug").is_dir())


class TestDiscoveryTests(unittest.TestCase):
    def test_parse_suite_methods_deduplicates_and_sorts(self) -> None:
        output = "\n".join(
            [
                "RepoPromptTests.SecondTests/testB",
                "noise",
                "RepoPromptTests.FirstTests/testZ",
                "RepoPromptTests.FirstTests/testA",
                "RepoPromptTests.FirstTests/testA",
            ]
        )

        self.assertEqual(
            runner.parse_suite_methods(output),
            {
                "RepoPromptTests.FirstTests": (
                    "RepoPromptTests.FirstTests/testA",
                    "RepoPromptTests.FirstTests/testZ",
                ),
                "RepoPromptTests.SecondTests": (
                    "RepoPromptTests.SecondTests/testB",
                ),
            },
        )

    def test_invalid_shard_arguments_are_rejected(self) -> None:
        invalid_arguments = ((0, 1), (2, 0), (2, 3))
        for shard_count, shard_index in invalid_arguments:
            with self.subTest(
                shard_count=shard_count,
                shard_index=shard_index,
            ):
                with self.assertRaises(ValueError):
                    runner.validate_shard_args(shard_count, shard_index)

        with self.assertRaisesRegex(ValueError, "greater than zero"):
            runner.assign_suites_to_shards({}, 0)

    def test_lpt_sharding_is_deterministic_balanced_and_exhaustive(self) -> None:
        counts = {
            "RepoPromptTests.A": 8,
            "RepoPromptTests.B": 7,
            "RepoPromptTests.C": 4,
            "RepoPromptTests.D": 3,
            "RepoPromptTests.E": 2,
        }

        shards, loads = runner.assign_suites_to_shards(counts, 2)

        self.assertEqual(loads, (13, 11))
        self.assertLessEqual(max(loads) - min(loads), 2)
        self.assertEqual(set(shards[0] + shards[1]), set(counts))
        self.assertEqual(
            runner.assign_suites_to_shards(dict(reversed(counts.items())), 2),
            (shards, loads),
        )

class SuiteCostPlannerTests(unittest.TestCase):
    def test_sparse_costs_spread_slow_low_count_owners_without_changing_coverage(self):
        heavy = ['RepoPromptTests.' + name for name in (
            'AgentSidebarRowInvalidationTests', 'AgentWorktreeBindingAdmissionTests',
            'SessionAdminInventoryReadTests', 'SessionAdminWorktreeRecoveryTests')]
        self.assertTrue(set(heavy) <= runner._validated_suite_estimates().keys())
        counts = {**{suite: 1 for suite in heavy},
                  **{f'NewTarget.Cheap{i}': 100 for i in range(8)}}
        shards, loads = runner.assign_suites_to_shards(counts, 4)
        self.assertEqual([len(set(row) & set(heavy)) for row in shards], [1] * 4)
        self.assertEqual(sorted(suite for row in shards for suite in row), sorted(counts))
        self.assertEqual(loads, tuple(sum(counts[s] for s in row) for row in shards))
        self.assertEqual(sum(loads), 804)  # Returned loads remain METHOD counts.
        self.assertEqual(runner.assign_suites_to_shards(dict(reversed(counts.items())), 4),
                         (shards, loads))
        for index, row in enumerate(shards, 1):
            self.assertEqual(runner.select_shard(counts, shard_count=4, shard_index=index),
                             runner.ShardSelection(row, loads))

    def test_weight_scaling_unknown_renamed_and_cross_target_symbols(self):
        estimates = {'Target.Same.Nested': (1001, 3), 'Removed.Old': (99999, 1)}
        weight = lambda suite, count: runner._suite_weight_ms(suite, count, estimates)
        self.assertEqual(weight('Target.Same.Nested', 3), 1001)
        self.assertEqual(weight('Target.Same.Nested', 4), 1335)  # Integer ceil.
        self.assertEqual(weight('Target.Same.Nested', 1), 1001)  # No removal discount.
        for suite in ('OtherTarget.Same.Nested', 'Target.Renamed', 'New.Suite'):
            self.assertEqual(weight(suite, 1), 250)
            self.assertEqual(weight(suite, 4), 1000)
        # An obsolete row cannot add a suite; keys include target and nested class.
        with mock.patch.object(runner, 'SLOW_SUITE_ESTIMATES', tuple(
                (suite, ms, count) for suite, (ms, count) in estimates.items())):
            shards, loads = runner.assign_suites_to_shards({'OtherTarget.Same.Nested': 1}, 2)
        self.assertEqual(shards, (('OtherTarget.Same.Nested',), ()))
        self.assertEqual(loads, (1, 0))

    def test_integer_weight_count_lexical_and_shard_load_ties(self):
        rows = (('T.A', 1000, 1), ('T.B', 1000, 4), ('T.C', 500, 2), ('T.D', 500, 1))
        with mock.patch.object(runner, 'SLOW_SUITE_ESTIMATES', rows):
            self.assertEqual(runner.assign_suites_to_shards(
                {'T.D': 1, 'T.C': 2, 'T.A': 1, 'T.B': 4}, 2),
                ((('T.B', 'T.D'), ('T.A', 'T.C')), (5, 3)))
        # Equal cost/count: full lexical key first; equal shard loads: index first.
        self.assertEqual(runner.assign_suites_to_shards({'Z.Same': 1, 'A.Same': 1}, 3),
                         ((('A.Same',), ('Z.Same',), ()), (1, 1, 0)))
        self.assertEqual(runner.assign_suites_to_shards({}, 4), (((), (), (), ()), (0, 0, 0, 0)))

    def test_source_estimates_fail_closed_on_bad_or_duplicate_rows(self):
        valid = ('Target.Suite', 1000, 2)
        variants = [(valid, valid), (('Unqualified', 1000, 2),),
                    (('Target..Suite', 1000, 2),), ((None, 1000, 2),),
                    (('Target.Suite', 1000),), (None,)]
        for value in (True, False, 0, -1, 1.5, '1000', None):
            variants.extend([(('Target.Suite', value, 2),),
                             (('Target.Suite', 1000, value),)])
        for rows in variants:
            with self.subTest(rows=rows), mock.patch.object(runner, 'SLOW_SUITE_ESTIMATES', rows), \
                    self.assertRaises(ValueError):
                runner.assign_suites_to_shards({}, 4)  # Even unused bad rows are rejected.
        self.assertEqual(len(runner._validated_suite_estimates()), 32)
        for count in (True, False, 0, -1, 1.5, '1'):
            with self.subTest(count=count), self.assertRaises(ValueError):
                runner.assign_suites_to_shards({'Target.Suite': count}, 4)

    def test_parallel_shard_schedules_slow_weighted_suites_before_fast_high_count_suites(self):
        # A 2-method suite estimated at 200s must be scheduled before a 50-method
        # unestimated suite (50 * 250ms = 12.5s) so it never tail-straggles.
        started: list[str] = []

        def fake_execute_logged(cmd, cwd, env, log_path, **kwargs):
            suite = cmd[-2]
            started.append(suite)
            methods = suite_methods[suite]
            lines = [
                f"Test Case '-[{suite} {m.split('/', 1)[1]}]' passed (0.001 seconds)."
                for m in methods
            ]
            lines.append(
                f"Test Suite 'Selected tests' passed at 2027-01-01 00:00:00.000.\n"
                f"\t Executed {len(methods)} tests, with 0 failures (0 unexpected) in 0.001 (0.001) seconds"
            )
            return 0, "\n".join(lines) + "\n"

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            receipt = root / "shard.json"
            bundle = root / "T.xctest"
            bundle.mkdir()
            suite_methods = {
                "T.FastMany": [f"T.FastMany/test{i}" for i in range(1, 51)],
                "T.SlowLowCount": ["T.SlowLowCount/testA", "T.SlowLowCount/testB"],
            }
            with mock.patch.object(runner, "SLOW_SUITE_ESTIMATES", (("T.SlowLowCount", 200000, 2),)), \
                 mock.patch.object(runner, "compile_userdefaults_sandbox_dylib", return_value=None), \
                 mock.patch.object(runner, "execute_logged", side_effect=fake_execute_logged), \
                 mock.patch("sys.stdout", new_callable=io.StringIO):
                # Use jobs=2; verify submission order by patching ThreadPoolExecutor.submit.
                submitted: list[str] = []
                orig_submit = runner.ThreadPoolExecutor.submit

                def spy_submit(pool_self, fn, *args, **kwargs):
                    if args:
                        submitted.append(args[0])
                    return orig_submit(pool_self, fn, *args, **kwargs)

                with mock.patch.object(runner.ThreadPoolExecutor, "submit", spy_submit):
                    rc = runner.run_selected_suites(
                        ["T.FastMany", "T.SlowLowCount"],
                        swift_binary="swift",
                        cwd=root,
                        bundle_selection=runner.BundleSelection(bundle, {}, ("/x/xctest",)),
                        sandbox_root=root / "sb",
                        suite_methods=suite_methods,
                        receipt_path=receipt,
                        jobs=2,
                    )
            self.assertEqual(rc, 0)
            self.assertEqual(submitted, ["T.SlowLowCount", "T.FastMany"])
            self.assertCountEqual(started, submitted)


class TestBundleResolutionTests(unittest.TestCase):
    def test_discover_test_bundles_parses_show_bin_path(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            bin_path = Path(directory)
            first = bin_path / "RepoPromptTests.xctest"
            second = bin_path / "RepoPromptCodeMapCoreTests.xctest"
            first.mkdir()
            second.mkdir()
            completed = subprocess.CompletedProcess(
                args=["swift", "build", "--show-bin-path"],
                returncode=0,
                stdout=f"{bin_path}\n",
                stderr="",
            )
            with mock.patch.object(runner.subprocess, "run", return_value=completed):
                discovered = runner.discover_test_bundles("swift", None)

        self.assertEqual(
            discovered,
            {
                "RepoPromptCodeMapCoreTests": second,
                "RepoPromptTests": first,
            },
        )

    def test_unique_package_bundle_is_preferred(self) -> None:
        package_bundle = Path("/tmp/RepoPromptPackageTests.xctest")
        discovered = {
            "RepoPromptPackageTests": package_bundle,
            "RepoPromptTests": Path("/tmp/RepoPromptTests.xctest"),
        }
        with mock.patch.object(
            runner,
            "discover_test_bundles",
            return_value=discovered,
        ), mock.patch.object(
            runner,
            "xctest_binary_path",
            return_value=("/usr/bin/xctest",),
        ):
            selection = runner.resolve_bundle_selection(
                swift_binary="swift",
                cwd=None,
                suites=("RepoPromptTests.ParserTests",),
            )

        self.assertEqual(selection.package_bundle, package_bundle)
        self.assertEqual(selection.target_bundles, {})

    def test_target_bundle_resolution_and_missing_target_diagnostic(self) -> None:
        root_bundle = Path("/tmp/RepoPromptTests.xctest")
        discovered = {
            "RepoPromptTests": root_bundle,
            "RepoPromptCodeMapCoreTests": Path(
                "/tmp/RepoPromptCodeMapCoreTests.xctest"
            ),
        }
        with mock.patch.object(
            runner,
            "discover_test_bundles",
            return_value=discovered,
        ), mock.patch.object(
            runner,
            "xctest_binary_path",
            return_value=("/usr/bin/xctest",),
        ):
            selection = runner.resolve_bundle_selection(
                swift_binary="swift",
                cwd=None,
                suites=("RepoPromptTests.ParserTests",),
            )
            with self.assertRaisesRegex(
                ValueError,
                r"missing XCTest bundles for selected targets: \['MissingTests'\]",
            ):
                runner.resolve_bundle_selection(
                    swift_binary="swift",
                    cwd=None,
                    suites=("MissingTests.ParserTests",),
                )

        self.assertEqual(
            selection.target_bundles,
            {"RepoPromptTests": root_bundle},
        )

    def test_command_construction_uses_xctest_or_swift_fallback(self) -> None:
        xctest_selection = runner.BundleSelection(
            None,
            {"RepoPromptTests": Path("/tmp/RepoPromptTests.xctest")},
            ("/usr/bin/xctest",),
        )
        self.assertEqual(
            runner.command_for_suite(
                "RepoPromptTests.ParserContractTests",
                swift_binary="swift",
                bundle_selection=xctest_selection,
            ),
            (
                "/usr/bin/xctest",
                "-XCTest",
                "RepoPromptTests.ParserContractTests",
                "/tmp/RepoPromptTests.xctest",
            ),
        )

        self.assertEqual(
            runner.command_for_suite(
                "RepoPromptTests.ParserContractTests",
                swift_binary="custom-swift",
                bundle_selection=runner.BundleSelection(None, {}, None),
            ),
            (
                "custom-swift",
                "test",
                "--skip-build",
                "--filter",
                "RepoPromptTests.ParserContractTests",
            ),
        )


class TestExecutionTests(unittest.TestCase):
    def empty_bundle_selection(self) -> runner.BundleSelection:
        return runner.BundleSelection(None, {}, None)

    def test_suite_environment_preserves_inherited_values_and_replaces_state(self) -> None:
        inherited = {
            "PATH": "/usr/bin",
            "CUSTOM_TOKEN": "preserved",
            "HOME": "/old/home",
            "CFFIXED_USER_HOME": "/old/fixed-home",
            "TMPDIR": "/old/tmpdir",
            "TMP": "/old/tmp",
            "TEMP": "/old/temp",
            "XDG_CONFIG_HOME": "/old/config",
            "XDG_CACHE_HOME": "/old/cache",
            "XDG_DATA_HOME": "/old/data",
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            first = runner.isolated_suite_environment(
                root,
                "RepoPromptTests.FirstTests",
                inherited,
            )
            second = runner.isolated_suite_environment(
                root,
                "RepoPromptTests.SecondTests",
                inherited,
            )

            self.assertNotEqual(first["HOME"], second["HOME"])
            self.assertEqual(first["HOME"], first["CFFIXED_USER_HOME"])
            self.assertEqual(first["TMPDIR"], first["TMP"])
            self.assertEqual(first["TMPDIR"], first["TEMP"])
            self.assertEqual(first["PATH"], "/usr/bin")
            self.assertEqual(first["CUSTOM_TOKEN"], "preserved")
            sandbox = Path(first["REPOPROMPT_TEST_SANDBOX_ROOT"])
            self.assertTrue((sandbox / runner.SANDBOX_MARKER_NAME).is_file())
            self.assertEqual(Path(first["HOME"]), sandbox / "home")
            self.assertEqual(Path(first["TMPDIR"]), sandbox / "tmp")
            self.assertEqual(Path(first["TMP"]), sandbox / "tmp")
            self.assertEqual(Path(first["TEMP"]), sandbox / "tmp")
            for key in (
                "HOME",
                "TMPDIR",
                "XDG_CONFIG_HOME",
                "XDG_CACHE_HOME",
                "XDG_DATA_HOME",
            ):
                self.assertTrue(Path(first[key]).is_dir(), key)
                self.assertNotEqual(first[key], inherited[key])

    def test_runner_attempts_each_isolated_suite_once_and_preserves_first_failure(self) -> None:
        calls: list[tuple[str, ...]] = []
        statuses = iter([9, 3, 0])

        def executor(command, _cwd, _environment) -> int:
            calls.append(tuple(command))
            return next(statuses)

        output = io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            result = runner.run_selected_suites(
                ("RepoPromptTests.FirstTests", "RepoPromptTests.SecondTests", "RepoPromptTests.ThirdTests"),
                swift_binary="swift",
                cwd=None,
                bundle_selection=self.empty_bundle_selection(),
                sandbox_root=Path(directory),
                executor=executor,
                output=output,
            )

        self.assertEqual(result, 9)
        self.assertEqual([call[-1] for call in calls], [
            "RepoPromptTests.FirstTests", "RepoPromptTests.SecondTests", "RepoPromptTests.ThirdTests",
        ])
        self.assertIn('2 of 3 suites failed', output.getvalue())
        self.assertEqual(output.getvalue().count('::endgroup::'), 3)

    def test_parallel_shard_jobs_emit_verified_receipt_and_isolated_sandboxes(self) -> None:
        import json
        import threading

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fake_xctest = root / "fake-xctest"
            fake_xctest.write_text(
                "#!/usr/bin/env python3\n"
                "import sys, time\n"
                "suite = sys.argv[2]\n"
                "target, cls = suite.split('.', 1)\n"
                "time.sleep(0.05)\n"
                "print(f\"Test Suite 'Selected tests' started at 2026-12-06 00:00:00.000.\")\n"
                "print(f\"Test Suite '{cls}' started at 2026-12-06 00:00:00.000.\")\n"
                "print(f\"Test Case '-[{target}.{cls} testOne]' started.\")\n"
                "print(f\"Test Case '-[{target}.{cls} testOne]' passed (0.010 seconds).\")\n"
                "print(f\"Test Suite '{cls}' passed at 2026-12-06 00:00:00.010.\")\n"
                "print(f\"\t Executed 1 test, with 0 failures (0 unexpected) in 0.010 (0.010) seconds\")\n"
                "print(f\"Test Suite 'Selected tests' passed at 2026-12-06 00:00:00.010.\")\n"
                "print(f\"\t Executed 1 test, with 0 failures (0 unexpected) in 0.010 (0.010) seconds\")\n",
                encoding="utf-8",
            )
            fake_xctest.chmod(0o755)
            bundle = root / "RepoPromptCEPackageTests.xctest"
            bundle.mkdir()
            selection = runner.BundleSelection(package_bundle=bundle, target_bundles={}, xctest_binary=(str(fake_xctest),))
            suite_methods = {
                "CoreTests.AlphaTests": ("CoreTests.AlphaTests/testOne",),
                "CoreTests.BetaTests": ("CoreTests.BetaTests/testOne",),
                "CoreTests.GammaTests": ("CoreTests.GammaTests/testOne",),
            }
            receipt = root / "results" / "shard-1.json"
            output = io.StringIO()
            status = runner.run_selected_suites(
                tuple(suite_methods),
                swift_binary="swift",
                cwd=root,
                bundle_selection=selection,
                sandbox_root=root / "sandboxes",
                output=output,
                suite_methods=suite_methods,
                receipt_path=receipt,
                shard_count=1,
                shard_index=1,
                jobs=3,
            )
            self.assertEqual(status, 0, output.getvalue())
            data = json.loads(receipt.read_text(encoding="utf-8"))
            self.assertEqual(data["assigned"], sorted(m for ms in suite_methods.values() for m in ms))
            self.assertEqual(data["executed"], data["assigned"])
            self.assertEqual(data["skipped"], [])
            combined_log = receipt.with_suffix(".log").read_text(encoding="utf-8")
            for suite in suite_methods:
                self.assertIn(suite, combined_log)
            self.assertEqual(runner.parse_args(["--skip-build", "--jobs", "3"]).jobs, 3)
            with self.assertRaises(SystemExit):
                runner.parse_args(["--skip-build", "--jobs", "0"])
            self.assertEqual(runner.parse_args(["--local", "--jobs", "2"]).jobs, 2)
            with self.assertRaises(SystemExit):
                runner.parse_args(["--local", "--shard-count", "2"])

    def test_parallel_shard_prints_failing_suite_transcript_inline(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fake_xctest = root / "fake-xctest-fail"
            fake_xctest.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\n"
                "suite = sys.argv[2]\n"
                "target, cls = suite.split('.', 1)\n"
                "print(f\"Test Suite 'Selected tests' started at 2026-12-06 00:00:00.000.\")\n"
                "print(f\"Test Suite '{cls}' started at 2026-12-06 00:00:00.000.\")\n"
                "print(f\"Test Case '-[{target}.{cls} testOne]' started.\")\n"
                "if cls == 'FailTests':\n"
                "    print(f\"/repo/FailTests.swift:42: error: -[{target}.{cls} testOne] : XCTAssertEqual failed\")\n"
                "    print(f\"Test Case '-[{target}.{cls} testOne]' failed (0.010 seconds).\")\n"
                "    sys.exit(1)\n"
                "print(f\"Test Case '-[{target}.{cls} testOne]' passed (0.010 seconds).\")\n"
                "print(f\"Test Suite '{cls}' passed at 2026-12-06 00:00:00.010.\")\n"
                "print(f\"\\t Executed 1 test, with 0 failures (0 unexpected) in 0.010 (0.010) seconds\")\n"
                "print(f\"Test Suite 'Selected tests' passed at 2026-12-06 00:00:00.010.\")\n"
                "print(f\"\\t Executed 1 test, with 0 failures (0 unexpected) in 0.010 (0.010) seconds\")\n",
                encoding="utf-8",
            )
            fake_xctest.chmod(0o755)
            bundle = root / "RepoPromptCEPackageTests.xctest"
            bundle.mkdir()
            selection = runner.BundleSelection(package_bundle=bundle, target_bundles={}, xctest_binary=(str(fake_xctest),))
            suite_methods = {
                "CoreTests.PassTests": ("CoreTests.PassTests/testOne",),
                "CoreTests.FailTests": ("CoreTests.FailTests/testOne",),
            }
            receipt = root / "results" / "shard-1.json"
            output = io.StringIO()
            status = runner.run_selected_suites(
                tuple(suite_methods),
                swift_binary="swift",
                cwd=root,
                bundle_selection=selection,
                sandbox_root=root / "sandboxes",
                output=output,
                suite_methods=suite_methods,
                receipt_path=receipt,
                shard_count=1,
                shard_index=1,
                jobs=2,
            )
            self.assertEqual(status, 1)
            rendered = output.getvalue()
            self.assertIn("FailTests.swift:42: error:", rendered)
            self.assertIn("XCTAssertEqual failed", rendered)
            self.assertNotIn("CoreTests.PassTests testOne] passed", rendered)
            self.assertFalse(receipt.exists())

    @unittest.skipUnless(sys.platform == "darwin", "macOS cfprefsd isolation shim test")
    def test_userdefaults_sandbox_dylib_isolates_concurrent_processes(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            dylib = runner.compile_userdefaults_sandbox_dylib(root)
            self.assertIsNotNone(dylib)
            assert dylib is not None and dylib.is_file()

            probe_m = root / "probe.m"
            probe_bin = root / "probe"
            probe_m.write_text(
                "#import <Foundation/Foundation.h>\n"
                "#include <stdlib.h>\n"
                "#include <unistd.h>\n"
                "#ifdef WITH_TEST_BUNDLE\n"
                "#include \"RepoPromptTestSandboxPreflight.h\"\n"
                "#endif\n"
                "int main(int argc, const char *argv[]) {\n"
                "  @autoreleasepool {\n"
                "    const char *mine = getenv(\"PROBE_VALUE\");\n"
                "    NSString *expected = [NSString stringWithUTF8String:mine];\n"
                "    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];\n"
                "#ifdef WITH_TEST_BUNDLE\n"
                "    if (!rp_test_sandbox_preflight_passed() || !rp_test_is_isolated_defaults((__bridge const void *)ud)) return 13;\n"
                "#endif\n"
                "    NSString *suite = [NSString stringWithUTF8String:getenv(\"PROBE_SUITE\")];\n"
                "    [ud setObject:expected forKey:@\"GlobalCustomStorageURL\"];\n"
                "    if (![[[ud persistentDomainForName:suite] objectForKey:@\"GlobalCustomStorageURL\"] isEqual:expected]) return 14;\n"
                "    usleep(150000);\n"
                "    NSString *actual = [ud stringForKey:@\"GlobalCustomStorageURL\"];\n"
                "    NSString *xctestArg = [ud stringForKey:@\"XCTest\"];\n"
                "    const char *dyld = getenv(\"DYLD_INSERT_LIBRARIES\");\n"
                "    if (![actual isEqualToString:expected]) return 10;\n"
                "    if (![xctestArg isEqualToString:expected]) return 11;\n"
                "    if (dyld != NULL && *dyld != '\\0') return 12;\n"
                "    return 0;\n"
                "  }\n"
                "}\n",
                encoding="utf-8",
            )
            subprocess.run(
                ["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation", "-o", str(probe_bin), str(probe_m)],
                check=True,
                capture_output=True,
            )
            # Exercise the same probe once with the shim alone and once with
            # the actual linked constructor. Both must use the suite the runner owns.
            preflight = SCRIPT_DIR.parent / "Tests" / "RepoPromptTestSandboxPreflight"
            mixed = root / "mixed"
            subprocess.run(
                ["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation", "-DWITH_TEST_BUNDLE",
                 "-I", str(preflight / "include"), "-o", str(mixed), str(probe_m),
                 str(preflight / "RepoPromptTestSandboxPreflight.c"), str(preflight / "RepoPromptTestDefaults.m")],
                check=True,
            )
            self.assertTrue(runner._is_macho_binary(str(probe_bin)))
            self.assertFalse(runner._is_macho_binary(str(probe_m)))
            xctest_cmd = runner.xctest_binary_path()
            if xctest_cmd and xctest_cmd[0] != "xcrun":
                self.assertTrue(runner._is_macho_binary(xctest_cmd[0]))
            env_a = runner.isolated_suite_environment(
                root / "sb", "CoreTests.SuiteA", base_environment=os.environ,
                inherited_storage_preference=lambda: None,
                userdefaults_dylib=dylib,
            )
            env_b = runner.isolated_suite_environment(
                root / "sb", "CoreTests.SuiteB", base_environment=os.environ,
                inherited_storage_preference=lambda: None,
                userdefaults_dylib=dylib,
            )
            env_a["PROBE_VALUE"] = "SuiteA-Value"
            env_b["PROBE_VALUE"] = "SuiteB-Value"
            for env in (env_a, env_b):
                env["PROBE_SUITE"] = env[runner.USERDEFAULTS_SUITE_ENV]
            p_a = subprocess.Popen([str(probe_bin), "-XCTest", "SuiteA-Value"], env=env_a)
            p_b = subprocess.Popen([str(mixed), "-XCTest", "SuiteB-Value"], env=env_b)
            try:
                self.assertEqual(p_a.wait(timeout=15), 0)
                self.assertEqual(p_b.wait(timeout=15), 0)
            finally:
                runner.cleanup_userdefaults_suite(env_a.get(runner.USERDEFAULTS_SUITE_ENV))
                runner.cleanup_userdefaults_suite(env_b.get(runner.USERDEFAULTS_SUITE_ENV))

if __name__ == "__main__":
    unittest.main()
