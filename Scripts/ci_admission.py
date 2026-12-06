#!/usr/bin/env python3
"""Immutable identity/policy for the existing CI DAG, not a success registry."""
from __future__ import annotations

import argparse
import json
import os
import platform
from pathlib import Path
import re
import subprocess

# v3 separates the immutable event from the attempt that produced its build.
# A partial rerun may consume a successful ancestor, never a different build.
PROFILE = 'integration-v3'
# The enforcing wall-clock ratchet is measured on native ARM, not interchangeable
# runner pools. A platform change needs an explicit policy/evidence review.
ROOT_ARCHITECTURE = 'arm64'
METADATA = Path('.build/modularization/admission.json')
SHA = re.compile(r'^[0-9a-f]{40}$')
POSITIVE = re.compile(r'^[1-9][0-9]*$')
RECOVERY = 'Re-run Build and Static Gates (and dependents), or Re-run all jobs; do not bypass Style.'
DOCS_ONLY_ROOT_FILES = frozenset({'README.md', 'CHANGELOG.md', 'CONTRIBUTING.md', 'SECURITY.md', 'LICENSE', 'NOTICE'})
DOCS_ONLY_EXTENSIONS = frozenset({'.md', '.txt', '.png', '.jpg', '.jpeg', '.gif', '.svg', '.webp'})
DOCS_ONLY_EXCLUDED_PATHS = frozenset({'docs/architecture/xcode-workspace.md'})


def is_docs_only_path(path: str) -> bool:
    """Fail-closed allowlist for non-executable documentation files."""
    if not path or '\n' in path or path in DOCS_ONLY_EXCLUDED_PATHS:
        return False
    if path in DOCS_ONLY_ROOT_FILES:
        return True
    return path.startswith('docs/') and Path(path).suffix.lower() in DOCS_ONLY_EXTENSIONS


def is_docs_only_change(event_name: str, changed_paths: list[str]) -> bool:
    """Only pull requests whose changed paths are exclusively non-executable docs qualify."""
    return event_name == 'pull_request' and bool(changed_paths) and all(is_docs_only_path(p) for p in changed_paths)


class CandidateMismatch(ValueError):
    """A deterministic identity/policy failure, not a reason to retry builds."""


def positive(value: str) -> int:
    if not isinstance(value, str) or not POSITIVE.fullmatch(value):
        raise ValueError('invalid run/attempt identity')
    return int(value)


def git(root: Path, *args: str) -> str:
    return subprocess.check_output(['git', *args], cwd=root, text=True).strip()


def changed_paths(root: Path, base: str, head: str) -> list[str]:
    # Keep both endpoints of renames and preserve path bytes without Git's quoting.
    paths = subprocess.check_output(
        ['git', 'diff', '--no-renames', '--name-only', '-z', f'{base}..{head}', '--'],
        cwd=root,
    )
    return [os.fsdecode(path) for path in paths.split(b'\0') if path]


def pull_request_base(pull: dict, ref: str) -> str:
    if not re.fullmatch(r'refs/pull/[0-9]+/merge', ref):
        raise ValueError('PR admission requires a synthetic merge ref')
    direct_base = pull['base']
    stack = pull.get('stack')
    if stack is None:
        if direct_base['ref'] != 'main':
            raise ValueError('PR admission requires the synthetic merge into main')
        return direct_base['sha']

    trunk = stack.get('base') if isinstance(stack, dict) else None
    if not isinstance(trunk, dict) or trunk.get('ref') != 'main':
        raise ValueError('stacked PR admission requires a stack rooted on main')
    number = pull.get('number')
    if type(number) is not int or number <= 0 or ref != f'refs/pull/{number}/merge':
        raise ValueError('stacked PR number does not match the synthetic merge ref')
    return trunk.get('sha')


def verify_stacked_merge(pull: dict, trunk: str, root: Path) -> None:
    direct_base = pull['base']['sha']
    topic = pull['head']['sha']
    parents = git(root, 'show', '-s', '--format=%P', 'HEAD').split()
    if len(parents) != 2 or parents[1] != topic or not isinstance(direct_base, str) or not SHA.fullmatch(direct_base):
        raise CandidateMismatch('stacked PR synthetic merge parents do not match its PR event')
    preview_base = parents[0]
    if preview_base != direct_base:
        # GitHub can merge each layer into the previous layer's preview. The
        # previous preview must name the raw base branch as its second parent.
        lower_parents = git(root, 'show', '-s', '--format=%P', preview_base).split()
        if len(lower_parents) != 2 or lower_parents[1] != direct_base:
            raise CandidateMismatch('stacked PR synthetic merge parents do not match its PR event')
        cursor = lower_parents[0]
        while cursor != trunk:
            lower_parents = git(root, 'show', '-s', '--format=%P', cursor).split()
            if len(lower_parents) != 2:
                raise CandidateMismatch('stacked PR synthetic merge chain is not rooted at the pinned main trunk')
            cursor = lower_parents[0]
    # A retry cannot add a missing trunk to this immutable candidate.
    ancestry = subprocess.run(['git', 'merge-base', '--is-ancestor', trunk, direct_base], cwd=root)
    if ancestry.returncode != 0:
        raise CandidateMismatch('stacked PR direct parent does not contain the pinned main trunk; update the stack')


def candidate(event_name: str, event: dict, sha: str, ref: str,
              run_id: str, attempt: str, tree: str, *, fast_path: str = 'none') -> dict:
    if not all(SHA.fullmatch(value) and value != '0' * 40 for value in (sha, tree)):
        raise ValueError('candidate commit/tree must be full nonzero object IDs')
    if fast_path not in ('none', 'docs-only'):
        raise ValueError('unknown admission fast_path')
    if fast_path == 'docs-only' and event_name != 'pull_request':
        raise ValueError('docs-only fast path is restricted to pull_request events')
    positive(run_id)
    positive(attempt)
    if event_name == 'pull_request':
        base = pull_request_base(event['pull_request'], ref)
    elif event_name == 'merge_group':
        group = event['merge_group']
        if (event['action'] != 'checks_requested' or group['base_ref'] != 'refs/heads/main'
                or group['head_sha'] != sha or group['head_ref'] != ref):
            raise ValueError('merge-group candidate/ref does not match the requested main integration')
        base = group['base_sha']
    elif event_name == 'push' and ref == 'refs/heads/main':
        if event['after'] != sha or event['ref'] != ref:
            raise ValueError('push candidate/ref mismatch')
        base = event['before']
    else:
        raise ValueError('unsupported admission event/target')
    if not isinstance(base, str) or not SHA.fullmatch(base) or base == '0' * 40:
        raise ValueError('admission requires a real base commit; no unbounded scan fallback')
    timing_policy = 'pr-incremental-or-clean' if event_name == 'pull_request' else 'clean-enforcing'
    return {'schema': 2, 'profile': PROFILE, 'event': event_name, 'head': sha, 'base': base,
            'ref': ref, 'tree': tree, 'run_id': run_id,
            'timing_policy': timing_policy, 'root_architecture': ROOT_ARCHITECTURE,
            'products': 'sentry-privacy', 'fast_path': fast_path}


def verify(context: dict, root: Path, run_id: str, attempt: str) -> None:
    positive(run_id)
    positive(attempt)
    if not isinstance(context, dict) or context.get('schema') != 2 or context.get('profile') != PROFILE:
        raise CandidateMismatch('unknown admission profile')
    if context.get('run_id') != run_id or 'attempt' in context:
        raise CandidateMismatch('candidate run identity mismatch')
    expected_timing = 'pr-incremental-or-clean' if context.get('event') == 'pull_request' else 'clean-enforcing'
    if (context.get('timing_policy') != expected_timing or context.get('products') != 'sentry-privacy'
            or context.get('root_architecture') != ROOT_ARCHITECTURE):
        raise CandidateMismatch('incomplete admission policy or wrong root measurement architecture')
    fast_path = context.get('fast_path', 'none')
    if fast_path not in ('none', 'docs-only') or (fast_path == 'docs-only' and context.get('event') != 'pull_request'):
        raise CandidateMismatch('invalid admission fast_path for event')
    if git(root, 'rev-parse', 'HEAD') != context['head'] or git(root, 'rev-parse', 'HEAD^{tree}') != context['tree']:
        raise CandidateMismatch('admission candidate commit/tree does not match checkout')


def toolchain(root: Path) -> dict:
    try:
        versions = {name: subprocess.check_output(command, cwd=root, text=True).strip()
                    for name, command in (('swift', ['swift', '--version']), ('xcode', ['xcodebuild', '-version']))}
    except (OSError, subprocess.CalledProcessError) as error:
        selected = os.environ.get('DEVELOPER_DIR', '<system default>')
        raise CandidateMismatch(
            f'cannot inspect the selected Swift/Xcode toolchain (DEVELOPER_DIR={selected!r}). '
            'Check the installed reviewed pin and runner image; do not rerun unchanged configuration') from error
    return {**versions, 'architecture': platform.machine()}


def producer_context(context: dict, attempt: str, versions: dict) -> dict:
    positive(attempt)
    result = {'candidate': context, 'attempt': attempt, 'toolchain': versions}
    verify_producer(result, context, attempt)
    return result


def verify_producer(producer: dict, context: dict, current_attempt: str) -> None:
    if not isinstance(producer, dict) or producer.get('candidate') != context:
        raise ValueError('root producer candidate mismatch or missing output')
    if positive(producer.get('attempt')) > positive(current_attempt):
        raise ValueError('root producer is from a future attempt')
    versions = producer.get('toolchain')
    if (not isinstance(versions, dict) or set(versions) != {'swift', 'xcode', 'architecture'}
            or any(not isinstance(v, str) or not v.strip() for v in versions.values())):
        raise ValueError('missing root producer toolchain')
    if (context.get('root_architecture') != ROOT_ARCHITECTURE
            or versions['architecture'] != ROOT_ARCHITECTURE):
        raise CandidateMismatch(
            f'root build requires the {ROOT_ARCHITECTURE} measurement platform; '
            f'observed {versions["architecture"]!r}. Restore the intended runner; do not raise timing budgets')


def artifact_names(producer: dict) -> dict:
    suffix = producer['candidate']['run_id'] + '-' + producer['attempt']
    return {'build_artifact': 'root-build-' + suffix, 'coverage_artifact': 'expected-coverage-' + suffix}


def select_receipt_artifacts(outputs: dict, run_id: str, attempt: str, build_attempt: str) -> dict:
    """Require one explicit successful-worker output per shard, never newest-by-name."""
    if not isinstance(outputs, dict):
        raise ValueError('missing shard job outputs')
    selected = {}
    for shard in range(1, 5):
        key = f'receipt_artifact_{shard}'
        name = outputs.get(key, '')
        match = re.fullmatch(rf'shard-execution-{shard}-([1-9][0-9]*)-([1-9][0-9]*)', name)
        if not match or match[1] != run_id or not positive(build_attempt) <= positive(match[2]) <= positive(attempt):
            raise ValueError(f'missing or wrong shard/run/attempt artifact output for shard {shard}')
        selected[key] = name
    return selected


def write_outputs(path: Path, values: dict) -> None:
    if path is None:
        raise ValueError('command requires --output (GitHub job outputs)')
    with path.open('a') as output:
        for key, value in values.items():
            output.write(key + '=' + (json.dumps(value, sort_keys=True) if isinstance(value, dict) else value) + '\n')


def invalidate_build_identity(root: Path) -> None:
    # A cache is acceleration, never evidence. Even a failed clean/rebuild must
    # not leave the previous candidate's binding available to a local runner.
    (root / METADATA).unlink(missing_ok=True)
    # An early producer failure must not upload a cached sample as this attempt.
    (root / METADATA).with_name('typecheck-timing.json').unlink(missing_ok=True)


def build_identity(root: Path) -> dict | None:
    path = root / METADATA
    if not path.exists():
        return None  # Non-hosted/local runners do not claim hosted admission.
    identity = json.loads(path.read_text())
    if identity['producer'] != 'build-test-bundles':
        raise ValueError('unexpected root build producer')
    producer = identity['context']
    context = producer['candidate']
    # Structural/local checkout check only. Hosted consumers also compare this
    # exact identity with the successful producer's needs output, not itself.
    verify(context, root, context['run_id'], producer['attempt'])
    verify_producer(producer, context, producer['attempt'])
    return identity


def verify_build_identity(identity: dict, context: dict) -> None:
    if identity != {'producer': 'build-test-bundles', 'context': context}:
        raise ValueError('root build admission identity mismatch')


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('prepare', 'verify', 'produce', 'select', 'bind', 'invalidate'))
    parser.add_argument('--root', type=Path, default=Path.cwd())
    parser.add_argument('--context', help='explicit immutable candidate JSON; never read GITHUB_* inside conductor')
    parser.add_argument('--producer-context', help='successful root producer job output')
    parser.add_argument('--shard-outputs', help='all successful matrix job outputs as JSON (required by the final gate)')
    parser.add_argument('--check-toolchain', action='store_true')
    parser.add_argument('--event-path', type=Path)
    parser.add_argument('--event-name')
    parser.add_argument('--sha')
    parser.add_argument('--ref')
    parser.add_argument('--run-id', required=True)
    parser.add_argument('--attempt', required=True)
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    try:
        if args.command == 'prepare':
            event = json.loads(args.event_path.read_text())
            context = candidate(args.event_name, event, args.sha, args.ref, args.run_id,
                                args.attempt, git(args.root, 'rev-parse', 'HEAD^{tree}'))
            verify(context, args.root, args.run_id, args.attempt)
            pull = event['pull_request'] if args.event_name == 'pull_request' else None
            if pull is not None and pull.get('stack') is not None:
                verify_stacked_merge(pull, context['base'], args.root)
            else:
                # Fail on incomplete history or an unrelated base instead of scanning a different range.
                subprocess.run(['git', 'merge-base', '--is-ancestor', context['base'], context['head']],
                               cwd=args.root, check=True)
            docs_only = is_docs_only_change(
                args.event_name, changed_paths(args.root, context['base'], context['head'])
            )
            if docs_only:
                context = candidate(args.event_name, event, args.sha, args.ref, args.run_id,
                                    args.attempt, context['tree'], fast_path='docs-only')
                verify(context, args.root, args.run_id, args.attempt)
            write_outputs(args.output, {
                'context': context,
                'range': context['base'] + '..' + context['head'],
                'docs_only': 'true' if docs_only else 'false',
            })
            print(json.dumps(context, sort_keys=True))
        else:
            context = json.loads(args.context)
            verify(context, args.root, args.run_id, args.attempt)
            if args.command == 'invalidate':
                invalidate_build_identity(args.root)
            if args.command == 'produce':
                installed = toolchain(args.root)
                print(json.dumps({'root_measurement_toolchain': installed}, sort_keys=True))
                producer = producer_context(context, args.attempt, installed)
                write_outputs(args.output, {'context': producer, **artifact_names(producer)})
            if args.command in ('bind', 'select'):
                producer = json.loads(args.producer_context)
                verify_producer(producer, context, args.attempt)
                if args.check_toolchain:
                    installed = toolchain(args.root)
                    if installed['architecture'] != ROOT_ARCHITECTURE:
                        raise CandidateMismatch(
                            f'worker architecture {installed["architecture"]!r} violates the declared '
                            f'{ROOT_ARCHITECTURE} platform; restore the intended runner, not the root build')
                    if producer['toolchain'] != installed:
                        raise ValueError('toolchain-drift: worker Swift/Xcode differs from the root build')
                if args.command == 'bind':
                    if producer['attempt'] != args.attempt:
                        raise ValueError('cannot bind an earlier producer as a new build')
                    path = args.root / METADATA
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text(json.dumps({'producer': 'build-test-bundles', 'context': producer}, sort_keys=True) + '\n')
                else:
                    outputs = artifact_names(producer)
                    if args.shard_outputs is not None:
                        outputs.update(select_receipt_artifacts(json.loads(args.shard_outputs), args.run_id,
                                                                args.attempt, producer['attempt']))
                    write_outputs(args.output, outputs)
                    print(f"Selected root build attempt {producer['attempt']} for consumer attempt {args.attempt}; exact candidate/run and producer-bound receipts required.")
    except CandidateMismatch as error:
        parser.exit(1, f'Admission failed: {error}. Inspect the original event/profile and update the PR for the intended candidate; rerunning cannot change its SHA/base.\n')
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'Admission failed: {error}. {RECOVERY}\n')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
