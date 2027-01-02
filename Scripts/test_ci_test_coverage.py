#!/usr/bin/env python3
"""Coverage assertions must reject green zero/partial/crashed/wrong-target runs."""
import copy
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import ci_test_coverage as coverage
import ci_app_test_runner as runner

FIXTURES = Path(__file__).parent / 'Fixtures/ci-test-coverage'
TESTS = ['CoreTests.ExampleTests/testOne', 'CoreTests.ExampleTests/testTwo']


class ExecutionTests(unittest.TestCase):
    def test_pass_and_skip_are_accounted_separately(self):
        receipt = coverage.verify_execution(TESTS, (FIXTURES / 'pass.txt').read_text(), 0)
        self.assertEqual(receipt['executed'], TESTS)
        self.assertEqual(receipt['skipped'], [TESTS[1]])

    def test_zero_fewer_crash_and_missing_terminal_fail_even_with_exit_zero(self):
        for name in ['zero', 'fewer', 'crash']:
            with self.subTest(name=name), self.assertRaises(ValueError):
                coverage.verify_execution(TESTS, (FIXTURES / f'{name}.txt').read_text(), 0)

    def test_signal_failure_is_not_ignored_even_with_complete_output(self):
        with self.assertRaisesRegex(ValueError, 'failed/crashed'):
            coverage.verify_execution(TESTS, (FIXTURES / 'pass.txt').read_text(), -6)

    def test_equal_count_wrong_method_or_duplicate_cannot_pass(self):
        text = (FIXTURES / 'pass.txt').read_text()
        for method in ['testThree', 'testOne']:
            with self.subTest(method=method), self.assertRaisesRegex(ValueError, 'identities'):
                coverage.verify_execution(TESTS, text.replace('testTwo', method), 0)

    def test_failure_with_forged_zero_exit_and_count_fails(self):
        text = (FIXTURES / 'pass.txt').read_text().replace('skipped (', 'failed (')
        with self.assertRaises(ValueError):
            coverage.verify_execution(TESTS, text, 0)

    def test_strict_listing_rejects_empty_malformed_and_duplicates(self):
        for text in ['', 'noise/a', TESTS[0] + '\n' + TESTS[0]]:
            with self.subTest(text=text), self.assertRaises(ValueError):
                coverage.listed_tests(text)

    def test_ci_local_no_match_is_failure_not_silent_success(self):
        with mock.patch.dict('os.environ', {'CI': 'true'}), \
                mock.patch.object(runner.subprocess, 'run', return_value=mock.Mock(returncode=0)):
            self.assertNotEqual(runner.run_local_tests(swift_binary='swift', cwd=None,
                               test_filter='RenamedTests', direct_command=lambda **_: ()), 0)

    def test_missing_test_target_fails_even_with_package_bundle(self):
        with self.assertRaisesRegex(ValueError, 'target coverage'):
            coverage.validate_targets(TESTS, ['CoreTests', 'MissingTests'])

    def test_runner_failure_removes_stale_receipt_and_never_publishes_success(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            receipt = root / 'shard-1.json'
            receipt.write_text('{}')
            with mock.patch.object(runner, 'execute_logged', return_value=(0, (FIXTURES / 'zero.txt').read_text())):
                status = runner.run_selected_suites(
                    ['CoreTests.ExampleTests'], swift_binary='swift', cwd=root,
                    bundle_selection=runner.BundleSelection(root / 'PackageTests.xctest', {}, ('xctest',)),
                    sandbox_root=root / 'sandbox', suite_methods={'CoreTests.ExampleTests': TESTS},
                    receipt_path=receipt, output=io.StringIO())
            self.assertNotEqual(status, 0)
            self.assertFalse(receipt.exists())

    def test_runner_publishes_receipt_only_after_verified_execution(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            receipt = root / 'shard-1.json'
            with mock.patch.object(runner, 'execute_logged', return_value=(0, (FIXTURES / 'pass.txt').read_text())):
                status = runner.run_selected_suites(
                    ['CoreTests.ExampleTests'], swift_binary='swift', cwd=root,
                    bundle_selection=runner.BundleSelection(root / 'PackageTests.xctest', {}, ('xctest',)),
                    sandbox_root=root / 'sandbox', suite_methods={'CoreTests.ExampleTests': TESTS},
                    receipt_path=receipt, output=io.StringIO())
            self.assertEqual(status, 0)
            coverage.verify_shards(TESTS, ['CoreTests'], [json.loads(receipt.read_text())], 1)
            identity = {'context': {'head': 'candidate', 'run_id': '42', 'attempt': '2'}}
            with mock.patch.object(runner, 'build_identity', return_value=identity), \
                    mock.patch.object(runner, 'execute_logged', return_value=(0, (FIXTURES / 'pass.txt').read_text())):
                status = runner.run_selected_suites(
                    ['CoreTests.ExampleTests'], swift_binary='swift', cwd=root,
                    bundle_selection=runner.BundleSelection(root / 'PackageTests.xctest', {}, ('xctest',)),
                    sandbox_root=root / 'sandbox', suite_methods={'CoreTests.ExampleTests': TESTS},
                    receipt_path=receipt, output=io.StringIO())
            self.assertEqual(status, 0)
            coverage.verify_shards(TESTS, ['CoreTests'], [json.loads(receipt.read_text())], 1, identity['context'])

    def test_sequential_shards_preserve_prior_receipts_after_failure_and_timeout(self):
        # One worker reuses the checkout, but never reuses a failed shard's receipt.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            identity = {'context': {'head': 'candidate', 'run_id': '42', 'attempt': '1'}}
            statuses = []
            pass_log = (FIXTURES / 'pass.txt').read_text()
            with mock.patch.object(runner, 'build_identity', return_value=identity), \
                    mock.patch.object(runner, 'execute_logged', side_effect=[
                        (0, pass_log), (1, ''), (124, ''), (0, pass_log)]) as execute:
                for index in range(1, 5):
                    receipt = root / f'shard-{index}.json'
                    receipt.write_text('stale receipt')
                    statuses.append(runner.run_selected_suites(
                        ['CoreTests.ExampleTests'], swift_binary='swift', cwd=root,
                        bundle_selection=runner.BundleSelection(root / 'PackageTests.xctest', {}, ('xctest',)),
                        sandbox_root=root / f'sandbox-{index}', suite_methods={'CoreTests.ExampleTests': TESTS},
                        receipt_path=receipt, shard_count=4, shard_index=index, output=io.StringIO()))
            self.assertEqual(statuses, [0, 1, 124, 0])
            self.assertEqual(execute.call_count, 4)
            self.assertEqual(sorted(p.name for p in root.glob('shard-*.json')), ['shard-1.json', 'shard-4.json'])
            receipts = [json.loads(p.read_text()) for p in sorted(root.glob('shard-*.json'))]
            self.assertEqual([r['producer'] for r in receipts], ['build-and-test-1', 'build-and-test-4'])
            self.assertTrue(all(r['admission'] == identity['context'] for r in receipts))
            with self.assertRaises(ValueError):
                coverage.verify_shards(TESTS, ['CoreTests'], receipts, 4, identity['context'])

    def test_runner_checks_later_suites_after_zero_execution_without_publishing_receipt(self):
        methods = {
            'CoreTests.EmptyTests': ['CoreTests.EmptyTests/testOne'],
            'CoreTests.ExampleTests': TESTS,
        }
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            receipt = root / 'shard-1.json'
            receipt.write_text('{}')
            output = io.StringIO()
            with mock.patch.object(runner, 'execute_logged', side_effect=[
                (0, (FIXTURES / 'zero.txt').read_text()),
                (0, (FIXTURES / 'pass.txt').read_text()),
            ]) as execute:
                status = runner.run_selected_suites(
                    list(methods), swift_binary='swift', cwd=root,
                    bundle_selection=runner.BundleSelection(root / 'PackageTests.xctest', {}, ('xctest',)),
                    sandbox_root=root / 'sandbox', suite_methods=methods,
                    receipt_path=receipt, output=output)
            self.assertEqual(status, 1)
            self.assertEqual(execute.call_count, 2)
            self.assertEqual([call.args[0][2] for call in execute.call_args_list], list(methods))
            self.assertFalse(receipt.exists())
            self.assertEqual(output.getvalue().count('::endgroup::'), 2)
            self.assertIn('1 of 2 suites failed', output.getvalue())


class UnionTests(unittest.TestCase):
    def setUp(self):
        self.tests = sorted(TESTS + ['OtherTests.ExampleTests/testOne'])
        self.targets = ['CoreTests', 'OtherTests']
        self.receipts = [
            {'schema': 1, 'shard_index': index, 'shard_count': 2,
             'listing_sha256': coverage.listing_digest(self.tests),
             'assigned': assigned, 'executed': assigned[:], 'skipped': []}
            for index, assigned in [(1, TESTS), (2, [self.tests[-1]])]
        ]

    def test_complete_partition_passes(self):
        coverage.verify_shards(self.tests, self.targets, self.receipts, 2)

    def test_cost_plan_executor_receipts_and_verifier_agree_and_reject_legacy_partition(self):
        heavy = ['RepoPromptTests.' + name for name in (
            'AgentSidebarRowInvalidationTests', 'AgentWorktreeBindingAdmissionTests',
            'SessionAdminInventoryReadTests', 'SessionAdminWorktreeRecoveryTests')]
        self.assertTrue(set(heavy) <= runner._validated_suite_estimates().keys())
        cheap = [f'NewTarget.Cheap{i}' for i in range(4)]
        suites = {s: tuple(f'{s}/test{i}' for i in range(1 if s in heavy else 3))
                  for s in heavy + cheap}
        tests = sorted(test for methods in suites.values() for test in methods)
        targets = ['NewTarget', 'RepoPromptTests']
        counts = {s: len(methods) for s, methods in suites.items()}
        context = {'head': 'candidate', 'tree': 'tree', 'base': 'base', 'run_id': '42', 'attempt': '2'}
        visited = []

        def execute(command, *_):
            suite = command[command.index('-XCTest') + 1]
            visited.append(suite)
            text = '\n'.join(f"Test Case '-[{suite} {test.split('/')[1]}]' passed (0.001 seconds)."
                             for test in suites[suite])
            return 0, text + (f"\nTest Suite 'Selected tests' passed at now.\n"
                              f"Executed {len(suites[suite])} tests, with 0 failures\n")

        receipts = []
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for index in range(1, 5):
                selection = runner.select_shard(counts, shard_count=4, shard_index=index)
                receipt = root / f'shard-{index}.json'
                with mock.patch.object(runner, 'execute_logged', side_effect=execute), \
                        mock.patch.object(runner, 'build_identity', return_value={'context': context}):
                    status = runner.run_selected_suites(
                        selection.suites, swift_binary='swift', cwd=root,
                        bundle_selection=runner.BundleSelection(root / 'PackageTests.xctest', {}, ('xctest',)),
                        sandbox_root=root / f'sandbox-{index}', suite_methods=suites,
                        receipt_path=receipt, shard_count=4, shard_index=index, output=io.StringIO())
                self.assertEqual(status, 0)
                receipts.append(json.loads(receipt.read_text()))
        self.assertEqual(sorted(visited), sorted(suites))
        coverage.verify_shards(tests, targets, receipts, 4, context)
        # Count-LPT would put each cheap 3-method suite, then each heavy 1-method
        # suite, on the next shard. Its exact union still MUST NOT be accepted.
        legacy = copy.deepcopy(receipts)
        for receipt, low, high in zip(legacy, cheap, heavy):
            assigned = sorted(suites[low] + suites[high])
            receipt['assigned'] = receipt['executed'] = assigned
        self.assertEqual(sorted(t for r in legacy for t in r['assigned']), tests)
        self.assertNotEqual([r['assigned'] for r in legacy], [r['assigned'] for r in receipts])
        with self.assertRaisesRegex(ValueError, 'deterministic assignment'):
            coverage.verify_shards(tests, targets, legacy, 4, context)

    def test_hosted_cli_never_downgrades_null_context_to_local_mode(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'ci-test-list.txt').write_text('\n'.join(self.tests) + '\n')
            (root / 'test-targets.json').write_text(json.dumps({'targets': self.targets}))
            for receipt in self.receipts:
                (root / f'shard-{receipt["shard_index"]}.json').write_text(json.dumps(receipt))
            for context in ('null', '[]', '""', ''):
                args = ['coverage', '--metadata', str(root), '--receipts', str(root),
                        '--shard-count', '2', '--admission-context', context]
                with self.subTest(context=context), mock.patch('sys.argv', args), \
                        mock.patch('sys.stderr', io.StringIO()), self.assertRaises(SystemExit) as error:
                    coverage.main()
                self.assertEqual(error.exception.code, 1)

    def test_hosted_identity_rejects_other_candidate_run_attempt_or_producer(self):
        context = {'head': 'candidate', 'tree': 'tree', 'base': 'base', 'run_id': '42', 'attempt': '2'}
        receipts = copy.deepcopy(self.receipts)
        for receipt in receipts:
            receipt['admission'] = context.copy()
            receipt['producer'] = f'build-and-test-{receipt["shard_index"]}'
        coverage.verify_shards(self.tests, self.targets, receipts, 2, context)
        for field in ('head', 'tree', 'base', 'run_id', 'attempt'):
            changed = copy.deepcopy(receipts)
            changed[0]['admission'][field] = 'other'
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, 'identity mismatch'):
                coverage.verify_shards(self.tests, self.targets, changed, 2, context)
        for field in ('producer', 'admission'):
            changed = copy.deepcopy(receipts)
            del changed[0][field]
            with self.subTest(missing=field), self.assertRaisesRegex(ValueError, 'identity mismatch'):
                coverage.verify_shards(self.tests, self.targets, changed, 2, context)
        receipts[0]['producer'] = 'build-and-test-2'
        with self.assertRaisesRegex(ValueError, 'identity mismatch'):
            coverage.verify_shards(self.tests, self.targets, receipts, 2, context)

    def test_missing_duplicate_stale_partial_overlap_and_wrong_assignment_fail(self):
        variants = [self.receipts[:1], [self.receipts[0], self.receipts[0]]]
        for key, value in [('listing_sha256', 'stale'), ('executed', []),
                           ('assigned', [TESTS[0]]), ('shard_count', 3), ('schema', 2)]:
            mutated = copy.deepcopy(self.receipts)
            mutated[0][key] = value
            variants.append(mutated)
        overlap = copy.deepcopy(self.receipts)
        overlap[1]['assigned'] = overlap[1]['executed'] = TESTS
        variants.append(overlap)
        for receipts in variants:
            with self.subTest(receipts=receipts), self.assertRaises(ValueError):
                coverage.verify_shards(self.tests, self.targets, receipts, 2)


if __name__ == '__main__':
    unittest.main()
