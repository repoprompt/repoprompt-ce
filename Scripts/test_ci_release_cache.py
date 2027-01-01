#!/usr/bin/env python3
"""Release cache compatibility and workflow trust boundaries."""
import tempfile
from pathlib import Path
import unittest

import ci_release_cache as cache


class ReleaseCacheTests(unittest.TestCase):
    def test_ci_reuses_the_same_git_only_support_cache(self):
        workflows = Path(__file__).resolve().parent.parent / '.github/workflows'
        ci = (workflows / 'ci.yml').read_text()
        sentry = (workflows / 'ci-integration-products.yml').read_text()
        git_paths = (
            '.build/checkouts',
            '.build/repositories',
            'Packages/RepoPromptAgentProviders/.build/checkouts',
            'Packages/RepoPromptAgentProviders/.build/repositories',
        )
        restore_keys = []
        for workflow, marker, is_save in (
            (ci, 'Restore SwiftPM dependencies and provider support cache', False),
            (ci, 'Save SwiftPM dependencies and provider support cache (main only)', True),
            (sentry, 'Restore SwiftPM dependency repositories', False),
        ):
            with self.subTest(step=marker):
                step = workflow.split('      - name: ' + marker, 1)[1].split('\n      - name:', 1)[0]
                path_block = step.split('          path: |\n', 1)[1].split('          key: ', 1)[0]
                paths = tuple(line.strip() for line in path_block.splitlines() if line.startswith('            '))
                self.assertEqual(paths, git_paths)
                self.assertNotIn('github.sha', step)
                if is_save:
                    self.assertNotIn('restore-keys:', step)
                    self.assertIn('steps.rootbundles-cache.outputs.cache-primary-key', step)
                else:
                    key_line = step.split('          key: ', 1)[1].splitlines()[0]
                    self.assertIn('support-repositories-v2-', key_line)
                    self.assertIn("'Package.resolved'", key_line)
                    self.assertNotIn("'Package.swift'", key_line)
                    self.assertIn('restore-keys:', step)
                    restore_keys.append(key_line)
        self.assertEqual(len(set(restore_keys)), 1)

    def test_cache_key_failures_are_not_masked_and_signed_releases_stay_clean(self):
        workflows = Path(__file__).resolve().parent.parent / '.github/workflows'
        for name, expected_regex in (
            ('ci.yml', '[[ "$key" =~ ^swiftpm-ci-debug-v1-[0-9a-f]{64}$ ]]'),
            ('ci-integration-products.yml', '[[ "$key" =~ ^swiftpm-ci-debug-v1-[0-9a-f]{64}$ ]]'),
            ('release-candidate.yml', '[[ "$key" =~ ^swiftpm-release-v2-[0-9a-f]{64}$ ]]'),
        ):
            workflow = (workflows / name).read_text()
            self.assertNotIn('echo "key=$(', workflow)
            self.assertIn(expected_regex, workflow)
        for name in ('main-tip.yml', 'release.yml'):
            workflow = (workflows / name).read_text()
            self.assertNotIn('actions/cache/', workflow)
            self.assertNotIn('REPOPROMPT_CLEAN_PUBLIC_SWIFTPM_BUILDS: "0"', workflow)
        validate = (workflows / 'release.yml').read_text().split('\n  validate-ref:\n', 1)[1].split('\n  stage:\n', 1)[0]
        self.assertIn('runs-on: ubuntu-latest', validate)

    def test_manual_main_only_seed_follows_fresh_package_and_smoke(self):
        workflow = (Path(__file__).resolve().parent.parent / '.github/workflows/release-candidate.yml').read_text()
        save = workflow.split('      - name: Seed universal release build cache', 1)[1].split('\n      - name:', 1)[0]
        self.assertIn("github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main'", save)
        self.assertNotIn('always()', save)
        self.assertNotIn('restore-keys:', workflow)
        self.assertIn('path: .build/public-release-swiftpm', save)
        self.assertLess(workflow.index('run: ./conductor release artifact'),
                        workflow.index('name: Smoke exact release-mode packaged MCP helper'))
        self.assertLess(workflow.index('name: Smoke exact release-mode packaged MCP helper'),
                        workflow.index('name: Seed universal release build cache'))
        self.assertLess(workflow.index('name: Transfer the same candidate'),
                        workflow.index('name: Seed universal release build cache'))
        self.assertNotIn('secrets: inherit', workflow)
        self.assertNotIn('contents: write', workflow)

    def test_only_compatible_intermediates_share_a_key(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ('Package.swift', 'Package.resolved', *cache.POLICY_FILES,
                         'Vendor/Local/Package.swift', 'Packages/Provider/Package.swift', 'Packages/Provider/Package.resolved',
                         'Scripts/patches/dependency.patch'):
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(name)
            toolchain = {'architecture': 'arm64', 'xcode': '26', 'swift': '6.2',
                         'sdk_path': '/sdk', 'sdk_version': '26', 'image_version': '1'}
            original = cache.key(root, root, False, toolchain)
            self.assertEqual(original, cache.key(root, root, False, dict(reversed(list(toolchain.items())))))
            self.assertNotEqual(original, cache.key(root, root, True, toolchain))
            for field in toolchain:
                with self.subTest(field=field):
                    self.assertNotEqual(original, cache.key(root, root, False, {**toolchain, field: 'changed'}))
            for path in [p for p in root.rglob('*') if p.is_file()]:
                previous = path.read_text()
                path.write_text(previous + 'changed')
                with self.subTest(path=path.relative_to(root)):
                    self.assertNotEqual(original, cache.key(root, root, False, toolchain))
                path.write_text(previous)
            # Current first-party sources must still be built; the compatibility
            # key deliberately does not create an immutable cache for every commit.
            for name in ('Sources/App.swift', '.build/admission.json',
                         'Packages/Provider/.build/checkouts/Other/Package.swift'):
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('not cache compatibility policy')
            self.assertEqual(original, cache.key(root, root, False, toolchain))
            moved = root.with_name(root.name + '-moved')
            root.rename(moved)
            try:
                self.assertNotEqual(original, cache.key(moved, moved, False, toolchain))
            finally:
                moved.rename(root)
            (root / 'Package.resolved').unlink()
            with self.assertRaises(FileNotFoundError):
                cache.key(root, root, False, toolchain)

    def test_ci_debug_scope_ignores_non_compiler_tooling_and_tracks_build_policy(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ('Package.swift', 'Package.resolved', *cache.POLICY_FILES, *cache.CI_DEBUG_POLICY_FILES,
                         'Vendor/Local/Package.swift', 'Packages/Provider/Package.swift',
                         'Packages/Provider/Package.resolved', 'Scripts/patches/dependency.patch'):
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(name)
            toolchain = {'architecture': 'arm64', 'xcode': '26', 'swift': '6.2',
                         'sdk_path': '/sdk', 'sdk_version': '26', 'image_version': '1'}
            debug_key = cache.key(root, root, False, toolchain, scope='ci-debug')
            release_key = cache.key(root, root, False, toolchain, scope='release')
            self.assertTrue(debug_key.startswith('swiftpm-ci-debug-v1-'))
            self.assertTrue(release_key.startswith('swiftpm-release-v2-'))
            self.assertNotEqual(debug_key, release_key)

            # Edits to conductor/release scripts or workflow YAML must not bust the CI debug build cache.
            for non_compiler_file in ('Scripts/conductor.py', 'Scripts/release.sh', '.github/workflows/ci.yml'):
                path = root / non_compiler_file
                previous = path.read_text()
                path.write_text(previous + '\n# edit\n')
                with self.subTest(unchanged_for=non_compiler_file):
                    self.assertEqual(debug_key, cache.key(root, root, False, toolchain, scope='ci-debug'))
                path.write_text(previous)

            # Changes to build inputs or timestamp policy must invalidate the CI debug key.
            for compiler_file in ('Package.swift', 'Package.resolved', 'Scripts/modularization_ci_build.py',
                                  'Scripts/ci_build_cache_mtimes.py', 'Vendor/Sparkle/SHA256SUMS'):
                path = root / compiler_file
                previous = path.read_text()
                path.write_text(previous + '\n# edit\n')
                with self.subTest(changed_for=compiler_file):
                    self.assertNotEqual(debug_key, cache.key(root, root, False, toolchain, scope='ci-debug'))
                path.write_text(previous)


if __name__ == '__main__':
    unittest.main()
