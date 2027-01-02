#!/usr/bin/env python3
"""Catalog, placement, test routing, affected-target, and CI-gate unit tests."""

from __future__ import annotations

import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import modularization_affected_tests as affected  # noqa: E402
import modularization_ci_build as ci_build  # noqa: E402
import modularization_ci_artifact as artifact  # noqa: E402
import modularization_modules as modules  # noqa: E402
import modularization_test_target as target  # noqa: E402
import generate_xcode_workspace as xcode_workspace  # noqa: E402
import swift_imports  # noqa: E402
import conductor  # noqa: E402


def fixture(root: Path) -> tuple[dict, dict]:
    rows = {
        'RepoPromptApp': {'source_root': 'Sources/RepoPrompt', 'allowed_dependencies': ['Core'],
                          'test_target': 'RepoPromptTests'},
        'Core': {'source_root': 'Sources/Core', 'allowed_dependencies': [],
                 'test_target': 'CoreTests', 'app_free_tests': True},
        'CoreTests': {'source_root': 'Tests/CoreTests', 'allowed_dependencies': ['Core']},
        'RepoPromptTests': {'source_root': 'Tests/RepoPromptTests', 'allowed_dependencies': ['RepoPromptApp']},
    }
    catalog = {'modules': rows, 'moved_families': {'Core': {
        'owner': 'Core', 'former_app_roots': ['Sources/RepoPrompt/Infrastructure/Core'],
        'former_app_files': ['Sources/RepoPrompt/Infrastructure/OldCore.swift'],
    }}}
    package = {'targets': [{'name': name, 'path': row['source_root'],
                            'dependencies': [{'byName': [dependency]} for dependency in row['allowed_dependencies']]}
                           for name, row in rows.items()]}
    for row in rows.values():
        (root / row['source_root']).mkdir(parents=True, exist_ok=True)
    (root / 'Scripts/modularization').mkdir(parents=True, exist_ok=True)
    (root / 'Scripts/modularization/modules.json').write_text(json.dumps(catalog))
    return package, catalog


class CatalogTests(unittest.TestCase):
    def test_allowed_edges_imports_and_new_file_placement(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            package, catalog = fixture(root)
            (root / 'Sources/Core/Core.swift').write_text('import Foundation\n')
            with mock.patch.object(modules, 'added_swift_paths', return_value=set()):
                self.assertEqual(modules.check(root, package, catalog), [])
                (root / 'Sources/Core/Core.swift').write_text('import RepoPromptApp\n')
                self.assertTrue(any('undeclared first-party import' in error
                                    for error in modules.check(root, package, catalog)))
            with mock.patch.object(modules, 'added_swift_paths', return_value={
                'Sources/RepoPrompt/Infrastructure/Core/New.swift'
            }):
                self.assertTrue(any('new Swift source belongs in Core' in error
                                    for error in modules.check(root, package, catalog)))
            (root / 'Sources/Core/Core.swift').write_text('import Foundation\n')
            catalog['frozen_app_directories'] = {
                'Sources/RepoPrompt/Infrastructure/LegacyBridge': {'owner': 'Core'}
            }
            with mock.patch.object(modules, 'added_swift_paths', return_value={
                'Sources/RepoPrompt/Infrastructure/LegacyBridge/MoreBridge.swift'
            }):
                self.assertTrue(any(
                    'frozen_app_directory[Sources/RepoPrompt/Infrastructure/LegacyBridge]' in error
                    and 'belongs in Core' in error
                    for error in modules.check(root, package, catalog)
                ))
            with mock.patch.object(modules, 'added_swift_paths', return_value={
                'Sources/RepoPrompt/Features/UI/AllowedView.swift'
            }):
                self.assertEqual(modules.check(root, package, catalog), [])

    def test_frozen_directories_include_quoted_renames_and_untracked_paths(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def git(*args: str) -> None:
                subprocess.run(["git", *args], cwd=root, check=True, capture_output=True)

            git("init", "-q")
            (root / "Old.swift").write_text("struct Old {}\n")
            git("add", "Old.swift")
            git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                "-c", "commit.gpgsign=false", "commit", "-m", "Fixture")
            git("update-ref", "refs/remotes/origin/main", "HEAD")
            directory = "Sources/RepoPrompt/Infrastructure/LegacyBridge"
            (root / directory).mkdir(parents=True)
            git("mv", "Old.swift", directory + "/移動.swift")
            (root / directory / "追加.swift").write_text("struct New {}\n")
            self.assertEqual(modules.added_swift_paths(root),
                             {directory + "/移動.swift", directory + "/追加.swift"})

    def test_explicit_target_edges_and_actual_app_free_closure(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            package, catalog = fixture(root)
            targets = {entry['name']: entry for entry in package['targets']}
            targets['CoreTests']['dependencies'].append({'target': ['RepoPromptApp', None]})
            with mock.patch.object(modules, 'added_swift_paths', return_value=set()):
                errors = modules.check(root, package, catalog)
            self.assertTrue(any('CoreTests: direct edges' in error for error in errors), errors)
            self.assertTrue(any('transitively build RepoPromptApp' in error for error in errors), errors)

    def test_conditional_explicit_target_edge_is_not_ignored(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            package, catalog = fixture(root)
            targets = {entry['name']: entry for entry in package['targets']}
            targets['Core']['dependencies'].append({'target': ['RepoPromptApp', {'platforms': ['macos']}]})
            with mock.patch.object(modules, 'added_swift_paths', return_value=set()):
                errors = modules.check(root, package, catalog)
            self.assertTrue(any('Core: direct edges' in error for error in errors), errors)

    def test_unknown_dependency_form_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            package, catalog = fixture(root)
            package['targets'][0]['dependencies'].append({'futureKind': ['Core', None]})
            with mock.patch.object(modules, 'added_swift_paths', return_value=set()):
                errors = modules.check(root, package, catalog)
            self.assertTrue(any('unrecognized dependency' in error for error in errors), errors)

    def test_owning_test_closure_must_exclude_app(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            package, catalog = fixture(root)
            catalog['modules']['CoreTests']['allowed_dependencies'].append('RepoPromptApp')
            next(row for row in package['targets'] if row['name'] == 'CoreTests')['dependencies'].append(
                {'byName': ['RepoPromptApp', None]})
            with mock.patch.object(modules, 'added_swift_paths', return_value=set()):
                self.assertTrue(any('transitively build RepoPromptApp' in error
                                    for error in modules.check(root, package, catalog)))

    def test_xcode_test_dependencies_follow_catalog(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            package, catalog = fixture(root)
            catalog['modules']['RepoPromptTests']['allowed_dependencies'].append('Core')
            (root / 'Scripts/modularization/modules.json').write_text(json.dumps(catalog))
            target_row = next(row for row in package['targets'] if row['name'] == 'RepoPromptTests')
            with self.assertRaisesRegex(xcode_workspace.GeneratorError, 'missing.*Core'):
                xcode_workspace.validate_repo_prompt_test_dependencies(target_row, root)
            target_row['dependencies'].append({'byName': ['Core', None]})
            xcode_workspace.validate_repo_prompt_test_dependencies(target_row, root)
            target_row['dependencies'][-1] = {'target': ['Core', None]}
            xcode_workspace.validate_repo_prompt_test_dependencies(target_row, root)

    def test_import_scanner_covers_swift_attributes_and_access(self) -> None:
        source = ('@preconcurrency import AppKit\n'
                  'public import SwiftUI\n'
                  '@_spi(Private) package import RepoPromptApp\n'
                  '@testable import Core\n'
                  'import class AppKit.NSView\n')
        self.assertEqual(swift_imports.imported_modules(source),
                         ['AppKit', 'SwiftUI', 'RepoPromptApp', 'Core', 'AppKit'])
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'Attributed.swift').write_text(source)
            violations = swift_imports.forbidden_ui_imports([root])
            self.assertEqual(len(violations), 3, violations)

    def test_comment_separated_attributed_ui_imports_fail_cli_gate(self) -> None:
        source = ('@preconcurrency /* imported for legacy declarations */ import AppKit\n'
                  '@_spi(Private) /* outer /* nested */ comment */ public import SwiftUI\n'
                  'package import class AppKit.NSView\n'
                  'import Foundation; @preconcurrency /* sibling */ import AppKit\n')
        self.assertEqual(swift_imports.imported_modules(source),
                         ['AppKit', 'SwiftUI', 'AppKit', 'Foundation', 'AppKit'])
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'ImportComment.swift').write_text(source)
            result = subprocess.run(
                [sys.executable, str(SCRIPT_DIR / 'swift_imports.py'), '--forbid-ui', str(root)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn('ImportComment.swift:1:', result.stdout)
            self.assertIn('ImportComment.swift:2:', result.stdout)
            self.assertIn('ImportComment.swift:3:', result.stdout)
            self.assertIn('ImportComment.swift:4:', result.stdout)

    def test_multiline_comment_between_attribute_and_import(self) -> None:
        source = '@preconcurrency /* legacy\n declarations */ import AppKit\n'
        self.assertEqual(swift_imports.imported_modules(source), ['AppKit'])

    def test_comment_and_string_lookalikes_are_not_imports(self) -> None:
        source = ('// @preconcurrency /* comment */ import AppKit\n'
                  '/* @preconcurrency import SwiftUI */\n'
                  'let example = """\n'
                  '@preconcurrency /* text */ import AppKit\n'
                  '"""\n'
                  'let raw = #"import SwiftUI"#\n'
                  'import Foundation\n')
        self.assertEqual(swift_imports.imported_modules(source), ['Foundation'])

    def test_unterminated_comment_or_string_fails_closed(self) -> None:
        for source in ('@preconcurrency /* unfinished import AppKit',
                       'let value = "unfinished\nimport AppKit'):
            with self.subTest(source=source):
                with self.assertRaises(swift_imports.SwiftImportScanError):
                    swift_imports.imported_modules(source)
                with tempfile.TemporaryDirectory() as temporary:
                    root = Path(temporary)
                    (root / 'Broken.swift').write_text(source)
                    result = subprocess.run(
                        [sys.executable, str(SCRIPT_DIR / 'swift_imports.py'), '--forbid-ui', str(root)],
                        capture_output=True, text=True, check=False,
                    )
                    self.assertEqual(result.returncode, 2, result.stdout)
                    self.assertIn('failed closed', result.stderr)

    def test_filter_resolves_only_exact_app_free_suite(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            _, catalog = fixture(root)
            (root / 'Tests/CoreTests/FeatureTests.swift').write_text('final class FeatureTests {}\n')
            (root / 'Tests/RepoPromptTests/AppTests.swift').write_text('final class AppTests {}\n')
            self.assertEqual(target.resolve(root, 'FeatureTests/testOne'), 'CoreTests')
            self.assertIsNone(target.resolve(root, 'FeatureTests/.*|OtherTests/.*'))
            self.assertIsNone(target.resolve(root, 'FeatureTests/test.*'))
            self.assertIsNone(target.resolve(root, 'AppTests'))
            self.assertIsNone(target.resolve(root, 'Feature.*'))
            self.assertEqual(affected.select(root, ['Sources/Core/Core.swift'], catalog), ['CoreTests'])
            self.assertEqual(affected.select(root, ['Package.swift'], catalog), ['CoreTests'])

    def test_conductor_passes_timing_policy_and_pinned_toolchain_to_ci_children(self) -> None:
        registry = conductor.OperationRegistry(SCRIPT_DIR.parent)
        pin = '/Applications/Xcode_26.6.app/Contents/Developer'
        with mock.patch.dict('os.environ', {'TYPECHECK_RATCHET_ENFORCE': '0', 'DEVELOPER_DIR': pin}):
            snapshot = registry.client_env_snapshot()
        self.assertEqual(snapshot['TYPECHECK_RATCHET_ENFORCE'], '0')
        self.assertEqual(snapshot['DEVELOPER_DIR'], pin)
        for operation, args in (('ci-build-tests', {}), ('ci-shard', {'shardCount': 4, 'shardIndex': 1}),
                                ('swift-build', {'product': 'RepoPrompt'}), ('test', {}), ('provider-test', {})):
            with self.subTest(operation=operation):
                argv, _, _, env, _ = registry.prepare({
                    'operation': operation, 'args': args, 'env': snapshot,
                })
                if operation == 'ci-build-tests':
                    self.assertEqual(Path(argv[1]).name, 'modularization_ci_build.py')
                self.assertEqual(env['TYPECHECK_RATCHET_ENFORCE'], '0')
                self.assertEqual(env['DEVELOPER_DIR'], pin)

    def test_conductor_transports_execution_location_ui_smoke_env(self) -> None:
        registry = conductor.OperationRegistry(SCRIPT_DIR.parent)
        values = {
            'REPOPROMPT_EXECUTION_LOCATION_UI_SMOKE_WAIT': '0.5',
            'REPOPROMPT_EXECUTION_LOCATION_UI_SMOKE_CYCLES': '2',
        }
        extra_key = 'REPOPROMPT_EXECUTION_LOCATION_UI_SMOKE_EXTRA'
        cases = (
            ('client overrides', values, None, values, 181.0),
            ('unset defaults', {}, None, {}, 249.0),
            ('direct request', {}, {**values, extra_key: 'ignored'}, values, 181.0),
        )
        for name, ambient, direct_env, expected_env, expected_timeout in cases:
            with mock.patch.dict('os.environ', ambient, clear=True):
                snapshot = registry.client_env_snapshot()
                _, _, _, env, _ = registry.prepare({
                    'operation': 'smoke', 'args': {'executionLocationUI': True},
                    'env': snapshot if direct_env is None else direct_env,
                })
            with self.subTest(case=name, stage='snapshot'):
                self.assertEqual(snapshot, ambient)
            with self.subTest(case=name, stage='prepared env'):
                self.assertNotIn(extra_key, env)
                self.assertEqual(env, expected_env)
            with self.subTest(case=name, stage='timeout'):
                self.assertEqual(conductor.execution_location_ui_smoke_timeout(env),
                                 expected_timeout)

    def test_enforced_ratchet_cleans_before_build(self) -> None:
        class BuildProcess:
            stdout = iter(['Build complete! (0.1s)\n'])

            def wait(self) -> int:
                return 0

        listing = subprocess.CompletedProcess([], 0, stdout='RepoPromptTests.Example/testOne\n')
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'Package.swift').write_text('// fixture manifest')
            baseline = root / 'baseline.json'
            baseline.write_text(json.dumps({'typecheck': {'function_bodies_1000ms': 0,
                                                          'expressions_500ms': 0},
                                            'warnings': {'first_party_unique': 0}}))
            with mock.patch.object(ci_build, 'ROOT', root), mock.patch.object(ci_build, 'BASELINE', baseline), \
                    mock.patch.object(ci_build.subprocess, 'run', side_effect=[subprocess.CompletedProcess([], 0), listing, subprocess.CompletedProcess([], 0, stdout=json.dumps({'targets': [{'type': 'test', 'name': 'RepoPromptTests'}]}))]) as run, \
                    mock.patch.object(ci_build.subprocess, 'Popen', return_value=BuildProcess()), \
                    mock.patch.object(ci_build, 'sources_import_module', return_value=False), \
                    mock.patch.dict('os.environ', {'TYPECHECK_RATCHET_ENFORCE': '1'}):
                self.assertEqual(ci_build.main(), 0)
                self.assertEqual(run.call_args_list[0].args[0], ['swift', 'package', 'clean'])

    def test_report_only_ratchet_keeps_regressed_diagnostic_visible(self) -> None:
        class BuildProcess:
            stdout = iter(['/checkout/Sources/RepoPrompt/App/X.swift:3:4: warning: expression took 502ms to type-check\n'])

            def wait(self) -> int:
                return 0

        listing = subprocess.CompletedProcess([], 0, stdout='RepoPromptTests.Example/testOne\n')
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'Package.swift').write_text('// fixture manifest')
            baseline = root / 'baseline.json'
            baseline.write_text(json.dumps({'typecheck': {'function_bodies_1000ms': 0,
                                                          'expressions_500ms': 0},
                                            'warnings': {'first_party_unique': 0}}))
            with mock.patch.object(ci_build, 'ROOT', root), mock.patch.object(ci_build, 'BASELINE', baseline), \
                    mock.patch.object(ci_build.subprocess, 'run', side_effect=[listing, subprocess.CompletedProcess([], 0, stdout=json.dumps({'targets': [{'type': 'test', 'name': 'RepoPromptTests'}]}))]) as run, \
                    mock.patch.object(ci_build.subprocess, 'Popen', return_value=BuildProcess()), \
                    mock.patch.object(ci_build, 'sources_import_module', return_value=False), \
                    mock.patch.dict('os.environ', {'TYPECHECK_RATCHET_ENFORCE': '0'}):
                self.assertEqual(ci_build.main(), 0)
                self.assertEqual(run.call_count, 2)

    def test_enforced_warning_ratchet_fails_a_new_first_party_warning(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            lines = [f'{root}/Sources/RepoPromptShared/X.swift:1:2: warning: new warning\n'] * 3
            lines.append(f'{root}/.build/checkouts/dep/Sources/D/D.swift:1:2: warning: dependency\n')

            class BuildProcess:
                stdout = iter(lines)

                def wait(self) -> int:
                    return 0

            (root / 'Package.swift').write_text('// fixture manifest')
            baseline = root / 'baseline.json'
            baseline.write_text(json.dumps({'typecheck': {'function_bodies_1000ms': 0, 'expressions_500ms': 0},
                                            'warnings': {'first_party_unique': 0}}))
            with mock.patch.object(ci_build, 'ROOT', root), mock.patch.object(ci_build, 'BASELINE', baseline), \
                    mock.patch.object(ci_build.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)), \
                    mock.patch.object(ci_build.subprocess, 'Popen', return_value=BuildProcess()), \
                    mock.patch.dict('os.environ', {'TYPECHECK_RATCHET_ENFORCE': '1'}), \
                    mock.patch('builtins.print'):
                self.assertEqual(ci_build.main(), 1)
            report = json.loads((root / '.build/modularization/typecheck-timing.json').read_text())
            self.assertEqual(report['first_party_warnings']['unique'], 1)
            self.assertEqual(report['first_party_warnings']['locations'][0]['path'], 'Sources/RepoPromptShared/X.swift')

    def test_import_scanner_handles_backticks_multiline_attributes_and_testing(self) -> None:
        source = ('import `AppKit`\n@_spi(\n Private\n) import `Testing`\n'
                  'internal import /* module */ Testing\n'
                  'let fake = "import Testing"\n// import Testing\n')
        self.assertEqual(swift_imports.imported_modules(source), ['AppKit', 'Testing', 'Testing'])
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'Tests').mkdir()
            (root / 'Tests/Imports.swift').write_text(source)
            self.assertTrue(swift_imports.sources_import_module(root / 'Tests', 'Testing'))
            self.assertTrue(artifact.sources_import_module(root / 'Tests', 'Testing'))
            self.assertTrue(swift_imports.forbidden_ui_imports([root / 'Tests']))
            for import_line in ('@preconcurrency import Testing', 'internal import Testing',
                                'import /* module */ Testing', 'import `Testing`'):
                (root / 'Tests/Imports.swift').write_text(import_line + '\n')
                self.assertTrue(swift_imports.sources_import_module(root / 'Tests', 'Testing'))
            (root / 'Tests/Imports.swift').write_text('/* unterminated')
            self.assertTrue(swift_imports.sources_import_module(root / 'Tests', 'Testing'))

    def test_import_scanner_sees_imports_after_utf8_bom(self) -> None:
        self.assertEqual(swift_imports.imported_modules('\ufeffimport AppKit\n'), ['AppKit'])
        self.assertEqual(swift_imports.imported_modules('\ufeff@testable import Testing\n'), ['Testing'])
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'Tests').mkdir()
            (root / 'Tests/Bom.swift').write_text('\ufeffimport Testing\n', encoding='utf-8')
            self.assertTrue(swift_imports.sources_import_module(root / 'Tests', 'Testing'))
            self.assertTrue(artifact.sources_import_module(root / 'Tests', 'Testing'))
            (root / 'Tests/Bom.swift').write_text('\ufeffimport AppKit\n', encoding='utf-8')
            self.assertTrue(swift_imports.forbidden_ui_imports([root / 'Tests']))

    def test_all_module_selection_is_independent_of_incremental_base(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            _, catalog = fixture(root)
            self.assertEqual(affected.select(root, ['Package.swift'], catalog), ['CoreTests'])
            result = subprocess.run([sys.executable, str(SCRIPT_DIR / 'modularization_affected_tests.py'),
                                     '--all', '--root', str(root)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout), {'include': [{'module': 'CoreTests'}]})

    def test_workflow_uses_single_root_build_and_supported_cache_inputs(self) -> None:
        workflows = SCRIPT_DIR.parent / '.github/workflows'
        self.assertFalse((workflows / 'ci-main.yml').exists())
        self.assertFalse((workflows / 'pr-gate.yml').exists())
        ci = (workflows / 'ci.yml').read_text()
        self.assertNotIn('modularization_affected_tests.py --all', ci)
        self.assertIn('name: Style', ci)
        cache_save = ci.split('uses: actions/cache/save@v6', 1)[1].split('\n      - name:', 1)[0]
        self.assertNotIn('compression-level:', cache_save)
        self.assertNotIn('if-no-files-found:', cache_save)

    def test_workflows_cache_binary_artifacts_independently_of_root_workspace_state(self) -> None:
        workflows = SCRIPT_DIR.parent / '.github/workflows'
        binary_keys = []
        binary_paths = []
        for filename in ('ci.yml', 'ci-integration-products.yml'):
            with self.subTest(workflow=filename):
                workflow = (workflows / filename).read_text()
                self.assertNotIn('.build/workspace-state.json', workflow)
                self.assertNotIn('            .build\n', workflow)
                restore, = (step for step in workflow.split('\n      - name: ')
                            if 'swiftpm-binaries-' in step)
                paths, key = restore.split('          path: |\n', 1)[1].split('          key: ', 1)
                self.assertIn("'Package.resolved'", key)
                self.assertNotIn("'Package.swift'", key)
                binary_paths.append(paths)
                binary_keys.append(key.splitlines()[0])
                if filename == 'ci.yml':
                    save = workflow.split('      - name: Save checksum-verified SwiftPM binary artifacts', 1)[1]
                    saved_paths, saved_key = save.split('          path: |\n', 1)[1].split('          key: ', 1)
                    binary_paths.append(saved_paths)
                    self.assertEqual(saved_key.splitlines()[0], '${{ steps.binaries-cache.outputs.cache-primary-key }}')
        self.assertEqual(len(set(binary_keys)), 1)
        self.assertEqual(len(set(binary_paths)), 1)

    def test_required_style_retains_core_and_sentry_without_release_builds(self) -> None:
        ci = (SCRIPT_DIR.parent / '.github/workflows/ci.yml').read_text()
        final = ci.split('  style:', 1)[1].split('  secret-scan:', 1)[0]
        self.assertIn('name: Style', final)
        self.assertIn('needs: [candidate, workflow-contracts, build-test-bundles, build-and-test, secret-scan, integration-products]', final)
        self.assertIn('if: always()', final)
        self.assertIn('ci_test_coverage.py', final)
        self.assertEqual(ci.count('runs-on: macos-26\n'), 2)  # shared root build + four-worker matrix template
        integration = ci.split('\n  integration-products:\n', 1)[1].split('\n  build-test-bundles:\n', 1)[0]
        self.assertIn('needs: [candidate, build-test-bundles, secret-scan]', integration)
        self.assertNotIn('build-and-test', integration)
        products = (SCRIPT_DIR.parent / '.github/workflows/ci-integration-products.yml').read_text()
        self.assertEqual(products.count('runs-on: macos-26\n'), 1)  # Sentry/privacy only
        self.assertIn('RepoPromptSentryTests', products)
        self.assertIn('support-repositories-v2-', products)
        self.assertIn("if: github.event_name != 'workflow_dispatch'", products)
        self.assertNotIn("github.event_name == 'workflow_call'", products)
        verify_sentry = products.split('id: verify-immutable-candidate', 1)[1].split('      - name:', 1)[0]
        self.assertIn("if: github.event_name != 'workflow_dispatch'", verify_sentry)
        self.assertIn('ci_admission.py verify', verify_sentry)
        style_script = (SCRIPT_DIR / 'swift_style.sh').read_text()
        swiftlint_config = (SCRIPT_DIR.parent / '.swiftlint.yml').read_text()
        self.assertIn('Tests/RepoPromptSentryTests', style_script)
        self.assertIn('Tests/RepoPromptSentryTests', swiftlint_config)
        self.assertNotIn('release artifact', products)
        self.assertNotIn('macos-compatibility.yml', products)
        self.assertNotIn('continue-on-error', products)
        worker = ci.split('\n  build-and-test:\n', 1)[1].split('\n  style:\n', 1)[0]
        self.assertIn('shard: [1, 2, 3, 4]', worker)
        self.assertIn('fail-fast: false', worker)
        self.assertIn('--shard-count 4 --shard-index ${{ matrix.shard }} --jobs 2 --timeout 1800', worker)
        self.assertIn('root-debug-build-v1-', ci)
        self.assertIn('ci_build_cache_mtimes.py', ci)
        self.assertIn('--changed-range "$ADMISSION_RANGE"', ci)
        self.assertIn('sentry-swiftbuild-v1-', products)
        self.assertIn('ci_build_cache_mtimes.py', products)
        self.assertNotIn('continue-on-error', ci)
        for line in ci.splitlines():
            if line.startswith('    name:') and line != '    name: Test Root Shard (No Build) (${{ matrix.shard }})':
                self.assertNotIn('${{', line)

    def test_only_pull_requests_scope_style_to_the_admission_range(self) -> None:
        ci = (SCRIPT_DIR.parent / '.github/workflows/ci.yml').read_text()
        step = ci.split('id: run-swift-style-lint\n', 1)[1].split('      - name:', 1)[0]
        command = step.split('run: |\n', 1)[1]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'Scripts').mkdir()
            for name in ('make', 'Scripts/swift_style.sh'):
                program = root / name
                program.write_text('#!/bin/sh\necho "$*"\n')
                program.chmod(0o755)
            # All three events have nonempty ranges, including coalesced pushes.
            for event in ('pull_request', 'push', 'merge_group'):
                with self.subTest(event=event):
                    result = subprocess.check_output(
                        ['/bin/bash', '-ec', command], cwd=root, text=True,
                        env={'GITHUB_EVENT_NAME': event, 'ADMISSION_RANGE': 'old..new', 'PATH': directory},
                    )
                    expected = 'lint --changed-range old..new' if event == 'pull_request' else 'lint'
                    self.assertEqual(result.strip(), expected)

    def test_partial_reruns_select_successful_producer_outputs_after_prerequisite_report(self) -> None:
        root = SCRIPT_DIR.parent / '.github/workflows'
        ci = (root / 'ci.yml').read_text()
        products = (root / 'ci-integration-products.yml').read_text()
        self.assertNotIn('fromJSON(', ci)
        self.assertNotIn('fromJSON(', products)
        worker = ci.split('\n  build-and-test:\n', 1)[1].split('\n  style:\n', 1)[0]
        self.assertIn('needs.build-test-bundles.outputs.context', worker)
        self.assertIn('steps.selected.outputs.build_artifact', worker)
        self.assertIn('--check-toolchain', worker)
        final = ci.split('\n  style:\n', 1)[1].split('\n  secret-scan:\n', 1)[0]
        self.assertLess(final.index('ci_job_diagnostics.py prerequisites'), final.index('ci_admission.py select'))
        self.assertIn('steps.selected.outputs.coverage_artifact', final)
        self.assertIn('toJSON(needs.build-and-test.outputs)', final)
        for shard in range(1, 5):
            self.assertIn(f'steps.selected.outputs.receipt_artifact_{shard}', final)
        self.assertNotIn('pattern:', final)
        contracts = ci.split('\n  workflow-contracts:\n', 1)[1].split('\n  integration-products:\n', 1)[0]
        self.assertIn('make ci-portable-selftest', contracts)
        self.assertIn('Scripts/test_modularization_tooling.py', (SCRIPT_DIR.parent / 'Makefile').read_text().split('ci-workflow-selftest:', 1)[1].split('\n\n', 1)[0])

    def test_contract_failure_never_suppresses_the_main_commit_range_secret_scan(self) -> None:
        ci = (SCRIPT_DIR.parent / '.github/workflows/ci.yml').read_text()
        candidate = ci.split('\n  candidate:\n', 1)[1].split('\n  workflow-contracts:\n', 1)[0]
        self.assertNotIn('make ci-workflow-selftest', candidate)
        secret = ci.split('\n  secret-scan:\n', 1)[1].split('    steps:', 1)[0]
        self.assertIn('    needs: candidate\n', secret)
        self.assertNotIn('workflow-contracts', secret)
        build = ci.split('\n  build-test-bundles:\n', 1)[1].split('    steps:', 1)[0]
        self.assertIn('    needs: [candidate, workflow-contracts, secret-scan]\n', build)

    def test_main_coalescing_preserves_scans_and_running_work(self) -> None:
        ci = (SCRIPT_DIR.parent / '.github/workflows/ci.yml').read_text()
        for name in ('candidate', 'workflow-contracts', 'secret-scan', 'style'):
            job = re.split(r'\n  [a-z][\w-]*:\n', ci.split(f'\n  {name}:\n', 1)[1], maxsplit=1)[0]
            self.assertNotIn('concurrency:', job, name)
        for name, group in (('build-test-bundles', 'build'), ('build-and-test', 'tests'),
                            ('integration-products', 'sentry')):
            job = re.split(r'\n  [a-z][\w-]*:\n', ci.split(f'\n  {name}:\n', 1)[1], maxsplit=1)[0]
            self.assertIn(f'group: ci-{group}-', job)
            self.assertIn("github.event_name == 'push'", job)
            self.assertIn("github.ref == 'refs/heads/main'", job)
            self.assertIn("github.run_attempt == '1'", job)
            self.assertIn("'main' || github.run_id", job)
            self.assertIn('cancel-in-progress: false', job)

    def test_portable_checks_run_before_mac_allocation_without_duplicate_suites(self) -> None:
        ci = (SCRIPT_DIR.parent / '.github/workflows/ci.yml').read_text()
        contracts = ci.split('\n  workflow-contracts:\n', 1)[1].split('\n  integration-products:\n', 1)[0]
        build = ci.split('\n  build-test-bundles:\n', 1)[1].split('\n  build-and-test:\n', 1)[0]
        self.assertIn('make guardrails', build)
        self.assertLess(build.index('make guardrails'), build.index('Resolve dependency downloads'))
        self.assertIn('make codex-schema-check', contracts)
        self.assertNotIn('make conductor-selftest', build)
        self.assertNotIn('make release-selftest', build)
        self.assertIn('make ci-macos-selftest', build)
        commands = subprocess.run(['make', '--no-print-directory', '-n', 'ci-portable-selftest'],
                                  cwd=SCRIPT_DIR.parent, capture_output=True, text=True, check=True).stdout.splitlines()
        tests = [line.strip() for line in commands if line.startswith(('python3 ', './Scripts/test_'))]
        self.assertEqual(len(tests), len(set(tests)), 'portable suites must not run twice through nested Make targets')
        for script in ('test_ci_admission.py', 'test_ci_job_diagnostics.py', 'test_ci_app_test_runner.py',
                       'test_ci_test_coverage.py', 'test_ci_resolve_packages.py', 'test_modularization_tooling.py',
                       'test_conductor_heavy_admission.py', 'test_release_tooling.py'):
            self.assertTrue(any(script in line for line in tests), script)
        self.assertFalse(any('test_local_production_installer.py' in line or 'Scripts/test_tip_history.py' in line
                             for line in tests), 'Apple plutil/ICU checks must stay on macOS')
        native = subprocess.run(['make', '--no-print-directory', '-n', 'ci-macos-selftest'],
                                cwd=SCRIPT_DIR.parent, capture_output=True, text=True, check=True).stdout
        self.assertIn('Scripts/test_local_production_installer.py', native)
        self.assertIn('Scripts/test_tip_history.py', native)
        self.assertIn('ArchiveTests.test_real_ditto_and_codesign_reject_unsigned_fixture_without_running_it', native)
        self.assertIn('Scripts/test_modularization_index_graph.py LibraryBindingTests', native)

    def test_supplemental_product_workflows_are_manual_only(self) -> None:
        # Sentry is already blocking (with optional manual dispatch); universal
        # qualification belongs to publication or an explicit diagnostic, not
        # another automatic copy per push.
        for name in ('release-candidate.yml',):
            with self.subTest(workflow=name):
                workflow = (SCRIPT_DIR.parent / '.github/workflows' / name).read_text()
                events = workflow.split('\non:\n', 1)[1].split('\n\n', 1)[0]
                self.assertEqual(events.strip(), 'workflow_dispatch:')

    def test_package_deadlines_outlive_the_conductor_artifact_budget(self) -> None:
        # The old 120-minute job killed a valid four-hour operation on main.
        # Compare the independent owners rather than pinning another timeout copy.
        root = SCRIPT_DIR.parent
        products = (root / '.github/workflows/release-candidate.yml').read_text()
        package = products.split('\n  artifact:\n', 1)[1]
        job_seconds = int(package.split('    timeout-minutes:', 1)[1].splitlines()[0]) * 60
        step = package.split('      - name: Package secret-free universal ad-hoc release candidate\n', 1)[1]
        step = step.split('\n      - name:', 1)[0]
        step_seconds = int(step.split('        timeout-minutes:', 1)[1].splitlines()[0]) * 60
        operation_seconds = conductor.OperationRegistry(root)._default_timeout('release', {'subcommand': 'artifact'})
        self.assertGreaterEqual(step_seconds, operation_seconds + 5 * 60,
                                'Conductor must report its own deadline before GitHub cancels the step')
        self.assertGreaterEqual(job_seconds, step_seconds + 15 * 60,
                                'Preflight, smoke, and diagnostic upload need time outside the package step')

    def test_style_command_rejects_each_failed_cancelled_or_skipped_obligation(self) -> None:
        import os
        import textwrap
        import ci_job_diagnostics
        ci = (SCRIPT_DIR.parent / '.github/workflows/ci.yml').read_text()
        gate = ci.split('      - name: Report prerequisites and release eligibility', 1)[1]
        command = textwrap.dedent(gate.split('        run: |\n', 1)[1].split('\n      - name:', 1)[0])
        needs = {key: {'result': 'success', 'outputs': {}} for key in ci_job_diagnostics.JOBS}
        with tempfile.TemporaryDirectory() as directory:
            env = {**{k: v for k, v in os.environ.items() if not k.startswith('GITHUB_')}, 'HOME': directory, 'NEEDS_CONTEXT': json.dumps(needs), 'GITHUB_STEP_SUMMARY': directory + '/summary',
                   'GITHUB_SERVER_URL': 'https://github.com', 'GITHUB_REPOSITORY': 'example/repo',
                   'GITHUB_RUN_ID': '42', 'GITHUB_RUN_ATTEMPT': '2', 'GITHUB_EVENT_NAME': 'push'}
            self.assertEqual(subprocess.run(['bash', '-c', command], cwd=SCRIPT_DIR.parent,
                                           env=env, capture_output=True).returncode, 0)
            for key in needs:
                for result in ('failure', 'cancelled', 'skipped'):
                    with self.subTest(obligation=key, result=result):
                        changed = {**needs, key: {'result': result}}
                        run = subprocess.run(['bash', '-c', command], cwd=SCRIPT_DIR.parent,
                                             env={**env, 'NEEDS_CONTEXT': json.dumps(changed)}, capture_output=True)
                        self.assertNotEqual(run.returncode, 0)
                        self.assertIn(b'Style is the aggregate', run.stdout)

    def test_ci_typecheck_warning_classification(self) -> None:
        warning = '/checkout/Sources/RepoPrompt/App/X.swift:3:4: warning: expression took 502ms to type-check'
        self.assertEqual(ci_build.classify_warning(warning), (
            'expression', 502,
            ('Sources/RepoPrompt/App/X.swift', '3', '4', 'expression'),
        ))
        self.assertIsNone(ci_build.classify_warning(warning.replace('Sources/RepoPrompt/', 'Sources/Core/')))
        colored = warning.replace('warning:', '\x1b[1;33mwarning: \x1b[1;39m')
        self.assertEqual(ci_build.classify_warning(colored), ci_build.classify_warning(warning))

    def test_ci_typecheck_ratchet_deduplicates_reemitted_diagnostics(self) -> None:
        expression = '/checkout/Sources/RepoPrompt/App/X.swift:3:4: warning: expression took 502ms to type-check'
        function = '/checkout/Sources/RepoPrompt/App/X.swift:1:1: warning: getter took 1200ms to type-check'
        durations: dict[tuple[str, str, str, str], int] = {}
        for _ in range(25):
            ci_build.record_warning(expression, durations)
            ci_build.record_warning(function, durations)
        ci_build.record_warning(expression.replace('502ms', '505ms'), durations)
        ci_build.record_warning(expression.replace('502ms', '499ms'), durations)
        ci_build.record_warning(expression.replace('Sources/RepoPrompt/', 'Sources/Core/'), durations)
        self.assertEqual(ci_build.timing_counts(durations), {'function_body': 1, 'expression': 1})
        self.assertEqual(durations[('Sources/RepoPrompt/App/X.swift', '3', '4', 'expression')], 505)

        ci_build.record_warning(expression.replace(':3:4:', ':3:5:'), durations)
        ci_build.record_warning(function.replace(':1:1:', ':2:1:'), durations)
        self.assertEqual(ci_build.timing_counts(durations), {'function_body': 2, 'expression': 2})

    def test_first_party_warning_identity_excludes_dependencies_and_timing(self) -> None:
        root = Path('/checkout')
        warning = "/checkout/Sources/RepoPromptShared/X.swift:7:9: warning: var 'x' was never mutated"
        self.assertEqual(ci_build.first_party_warning(warning, root), (
            'Sources/RepoPromptShared/X.swift', '7', '9', "var 'x' was never mutated",
        ))
        colored = warning.replace('warning:', '\x1b[1;35mwarning: \x1b[0m\x1b[1m')
        self.assertEqual(ci_build.first_party_warning(colored, root), ci_build.first_party_warning(warning, root))
        linked = ("/checkout/Sources/X.swift:1:2: warning: 'f' is deprecated [#\x1b]8;;"
                  "https://docs.swift.org/compiler/documentation/diagnostics/deprecated-declaration\x1b\\"
                  "DeprecatedDeclaration\x1b]8;;\x1b\\]")
        self.assertEqual(ci_build.first_party_warning(linked, root), (
            'Sources/X.swift', '1', '2', "'f' is deprecated [#DeprecatedDeclaration]",
        ))
        for owned in ('/checkout/Tests/RepoPromptTests/T.swift', '/checkout/Packages/P/Sources/P/P.swift',
                      '/checkout/Sources/TreeSitterScannerSupport/src/scanner.c'):
            with self.subTest(owned=owned):
                self.assertIsNotNone(ci_build.first_party_warning(f'{owned}:1:2: warning: w', root))
        for foreign in (
            '/checkout/.build/checkouts/swift-nio/Sources/NIO/N.swift:1:2: warning: w',
            '/checkout/Packages/P/.build/checkouts/dep/Sources/D/D.swift:1:2: warning: w',
            '/checkout/Vendor/UniversalCharsetDetection/Sources/U/U.swift:1:2: warning: w',
            '/elsewhere/Sources/RepoPrompt/X.swift:1:2: warning: w',
            '/checkout/Sources/RepoPrompt/App/X.swift:3:4: warning: expression took 502ms to type-check',
            '/checkout/Sources/RepoPrompt/App/X.swift:3:4: error: e',
            'warning: unhandled resource in target RepoPrompt',
            'ld: warning: object file built for newer macOS',
        ):
            with self.subTest(foreign=foreign):
                self.assertIsNone(ci_build.first_party_warning(foreign, root))

    def test_warning_ratchet_counts_unique_diagnostics_not_emissions(self) -> None:
        root = Path('/checkout')
        warnings: set[tuple[str, str, str, str]] = set()
        line = '/checkout/Sources/RepoPrompt/App/X.swift:3:4: warning: capture of non-Sendable value'
        for _ in range(25):  # one diagnostic re-emitted by many frontend jobs (#519)
            warnings.add(ci_build.first_party_warning(line, root))
        warnings.add(ci_build.first_party_warning(line.replace('non-Sendable', 'mutable'), root))
        warnings.add(ci_build.first_party_warning(line.replace(':3:4:', ':5:4:'), root))
        self.assertEqual(len(warnings), 3)
        with mock.patch('builtins.print'):
            self.assertFalse(ci_build.report_warning_ratchet(warnings, {'first_party_unique': 3}))
            self.assertTrue(ci_build.report_warning_ratchet(warnings, {'first_party_unique': 2}))
        self.assertEqual(ci_build.warning_summary(warnings), ['     3  Sources/RepoPrompt/App/X.swift'])

    def test_warning_ratchet_budget_is_committed(self) -> None:
        ratchets = json.loads(ci_build.BASELINE.read_text(encoding='utf-8'))
        ceiling = ratchets['warnings']['first_party_unique']
        self.assertIsInstance(ceiling, int)
        self.assertGreaterEqual(ceiling, 0)


if __name__ == '__main__':
    unittest.main()
