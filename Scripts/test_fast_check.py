#!/usr/bin/env python3
"""The local iteration command is bounded, serial, and fails before later work."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
STEPS = ['git diff --check', 'git diff --cached --check', 'guardrails',
         'python3 Scripts/test_ci_admission.py', 'python3 Scripts/test_ci_build_cache_mtimes.py',
         'python3 Scripts/test_ci_cache_prune.py', 'python3 Scripts/test_ci_recovery.py',
         'python3 Scripts/test_ci_job_diagnostics.py', 'python3 Scripts/test_modularization_tooling.py',
         'python3 Scripts/test_fast_check.py', 'python3 Scripts/test_ci_app_test_runner.py',
         'python3 Scripts/test_ci_test_coverage.py', 'python3 Scripts/test_ci_resolve_packages.py']


class FastCheckTests(unittest.TestCase):
    def run_check(self, fail=''):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'Makefile').write_text((ROOT / 'Makefile').read_text())
            (root / 'Scripts').mkdir()
            (root / 'bin').mkdir()
            for path, command in [('bin/git', 'git $*'), ('bin/python3', 'python3 $*'),
                                  ('Scripts/guardrails.sh', 'guardrails')]:
                stub = root / path
                stub.write_text('#!/bin/sh\nstep="' + command + '"\n'
                                'printf "%s\\n" "$step" >> "$TRACE"\n'
                                '[ "$step" != "$FAIL_STEP" ] || exit 7\n')
                stub.chmod(0o755)
            trace = root / 'trace'
            env = {**os.environ, 'PATH': str(root / 'bin') + os.pathsep + os.environ['PATH'],
                   'TRACE': str(trace), 'FAIL_STEP': fail}
            # Prove -j cannot run later phases before an earlier failure.
            result = subprocess.run(['make', '--no-print-directory', '-j4', 'check-fast'],
                                    cwd=root, env=env, capture_output=True, text=True)
            return result, trace.read_text().splitlines()

    def test_only_declared_lightweight_checks_execute_in_order(self):
        result, trace = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(trace, STEPS)
        self.assertEqual(result.stdout.splitlines()[-1],
                         'Fast checks passed. Swift lint/tests/builds, secret scans and release qualification were NOT run.')
        self.assertTrue(result.stdout.endswith('\n'))

    def test_each_failure_stops_later_phases_and_never_claims_success(self):
        for index, step in enumerate(STEPS):
            with self.subTest(step=step):
                result, trace = self.run_check(fail=step)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(trace, STEPS[:index + 1])
                self.assertNotIn('Fast checks passed', result.stdout)


class GuardrailDispatchTests(unittest.TestCase):
    checks = (
        'source_layout_guardrails.sh', 'contributor_allowlist_guardrails.sh',
        'swiftpm_notice_guardrails.sh', 'codex_vendor_guardrails.sh',
        'headless_runtime_guardrails.sh', 'overseer_authorization_guardrails.py',
        'xcframework_declared_paths_guardrails.sh', 'modularization_metrics.py',
        'test_modularization_metrics.py', 'core_module_purity_guardrails.py',
        'test_core_module_purity_guardrails.py', 'app_shell_reactivity_guardrails.py',
        'test_app_shell_reactivity_guardrails.py', 'modularization_modules.py',
    )

    def run_guardrails(self, mode='ok'):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / 'Scripts'
            scripts.mkdir()
            entry = scripts / 'guardrails.sh'
            entry.write_bytes((ROOT / 'Scripts/guardrails.sh').read_bytes())
            for name in ('swift', *self.checks):
                if mode == 'missing' and name == self.checks[0]:
                    continue
                stub = scripts / name
                stub.write_text(r'''#!/usr/bin/env python3
import os, sys
from pathlib import Path
mode = os.environ['MODE']
name = Path(__file__).name
if name == 'swift':
    assert sys.argv[1:] == ['package', 'dump-package']
    with Path('calls').open('a') as trace:
        trace.write('dump\n')
    print('manifest diagnostic', file=sys.stderr)
    if mode == 'failure':
        sys.exit(41)
    print('bad' if mode == 'corrupt' else '{"targets": []}')
    sys.exit()
if name in ('source_layout_guardrails.sh', 'modularization_modules.py'):
    assert sys.argv[1] == '--package-dump' and Path(sys.argv[2]).read_text().strip() == '{"targets": []}'
else:
    expected = ['check'] if name in ('modularization_metrics.py', 'core_module_purity_guardrails.py',
                                      'app_shell_reactivity_guardrails.py') else []
    assert sys.argv[1:] == expected
print(name)
if mode == 'multiple':
    sys.exit({'contributor_allowlist_guardrails.sh': 31, 'modularization_modules.py': 32}.get(name, 0))
''')
                stub.chmod(0o755)
            stale = root / 'old.json'
            stale.write_text('{"targets": [{"name": "stale"}]}')
            env = {**os.environ, 'PATH': str(scripts) + os.pathsep + os.environ['PATH'], 'MODE': mode,
                   'RPCE_DUMP_PACKAGE_ROOT': str(root), 'RPCE_DUMP_PACKAGE_JSON': str(stale)}
            result = subprocess.run(['bash', str(entry)], cwd=root, capture_output=True, text=True, env=env)
            self.assertEqual((root / 'calls').read_text().splitlines(), ['dump'])
            self.assertIn('manifest diagnostic', result.stderr)
            return result

    def test_all_checks_share_one_dump_and_report_in_order(self):
        for mode, status in (('ok', 0), ('multiple', 31)):
            with self.subTest(mode=mode):
                result = self.run_guardrails(mode)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(result.stdout.splitlines(), list(self.checks))

    def test_failed_dump_cannot_use_an_ambient_copy_or_hide_other_checks(self):
        for mode in ('failure', 'corrupt'):
            with self.subTest(mode=mode):
                result = self.run_guardrails(mode)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout.splitlines(), list(self.checks[1:-1]))

    def test_missing_check_reports_the_name_and_remaining_results(self):
        result = self.run_guardrails('missing')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(self.checks[0], result.stderr)
        self.assertEqual(result.stdout.splitlines(), list(self.checks[1:]))


if __name__ == '__main__':
    unittest.main()
