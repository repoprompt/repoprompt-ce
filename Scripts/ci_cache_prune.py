#!/usr/bin/env python3
"""Prune superseded main-branch GitHub Actions CI compiled build caches.

Keep the newest seed for each build compatibility key and GitHub cache version.
Dependency, legacy, release, pull request, and unknown caches follow GitHub's
normal eviction policy.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys
from typing import Any, Callable, Mapping, Sequence
import urllib.error
import urllib.parse
import urllib.request


MAIN_REF = "refs/heads/main"
COMPILED_CACHE_KEY = re.compile(
    r"((?:root-debug-build|sentry-swiftbuild)-v1-swiftpm-(?:release-v2|ci-debug-v1)-[0-9a-f]{64})-[0-9a-f]{40}"
)


def plan_pruning(
    caches: Sequence[Mapping[str, Any]],
) -> tuple[list[Mapping[str, Any]], list[Mapping[str, Any]]]:
    """Return the newest seed and strictly older duplicates for each restore prefix/version."""
    scoped = [entry for entry in caches if entry.get("ref") == MAIN_REF]
    newest_first = sorted(
        scoped,
        key=lambda entry: (str(entry.get("created_at", "")), int(entry.get("id", 0))),
        reverse=True,
    )
    kept: list[Mapping[str, Any]] = []
    deletions: list[Mapping[str, Any]] = []
    seen_cache_ids: set[int] = set()
    seen_compatibility_keys: set[tuple[str, str]] = set()
    for entry in newest_first:
        match = COMPILED_CACHE_KEY.fullmatch(str(entry.get("key", "")))
        version = entry.get("version")
        if not match or not isinstance(version, str) or not version:
            continue
        cache_id = int(entry["id"])
        # Concurrent saves or restores can reorder pages and expose one cache twice.
        if cache_id in seen_cache_ids:
            continue
        seen_cache_ids.add(cache_id)
        compatibility_key = (match[1], version)
        if compatibility_key in seen_compatibility_keys:
            deletions.append(entry)
        else:
            seen_compatibility_keys.add(compatibility_key)
            kept.append(entry)
    return kept, deletions


def _github_request(
    method: str,
    url: str,
    token: str,
) -> tuple[int, Any]:
    request = urllib.request.Request(
        url,
        method=method,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "repoprompt-ce-ci-cache-prune",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            body = response.read()
            payload = json.loads(body.decode("utf-8")) if body else None
            return response.status, payload
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return 404, None
        details = error.read().decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"GitHub API {method} {url} failed ({error.code}): {details}") from error


def list_caches(
    repository: str,
    token: str,
    *,
    api_base: str = "https://api.github.com",
    requester: Callable[[str, str, str], tuple[int, Any]] = _github_request,
) -> list[dict[str, Any]]:
    all_caches: list[dict[str, Any]] = []
    page = 1
    while True:
        query = urllib.parse.urlencode({"ref": MAIN_REF, "per_page": 100, "page": page})
        url = f"{api_base}/repos/{repository}/actions/caches?{query}"
        _, payload = requester("GET", url, token)
        batch = list((payload or {}).get("actions_caches", []))
        all_caches.extend(batch)
        if len(batch) < 100:
            break
        page += 1
    return all_caches


def delete_cache(
    repository: str,
    cache_id: int,
    token: str,
    *,
    api_base: str = "https://api.github.com",
    requester: Callable[[str, str, str], tuple[int, Any]] = _github_request,
) -> bool:
    url = f"{api_base}/repos/{repository}/actions/caches/{cache_id}"
    status, _ = requester("DELETE", url, token)
    return status != 404


def format_mib(num_bytes: int) -> str:
    return f"{num_bytes / (1024 * 1024):.1f} MiB"


def render_summary(
    kept: Sequence[Mapping[str, Any]],
    deleted: Sequence[Mapping[str, Any]],
    *,
    executed: bool,
) -> str:
    reclaimed = sum(int(entry.get("size_in_bytes", 0)) for entry in deleted)
    retained = sum(int(entry.get("size_in_bytes", 0)) for entry in kept)
    verb = "Deleted" if executed else "Planned to delete (dry-run)"
    lines = [
        "## CI Build Cache Pruning",
        "",
        f"- Kept **{len(kept)}** active `main` cache(s) ({format_mib(retained)})",
        f"- {verb} **{len(deleted)}** superseded cache(s) ({format_mib(reclaimed)})",
    ]
    if deleted:
        lines.append("")
        for entry in deleted:
            size = format_mib(int(entry.get("size_in_bytes", 0)))
            lines.append(f"  - `{entry.get('key', '')}` ({size}, created `{entry.get('created_at', '')}`)")
    return "\n".join(lines) + "\n"


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", required=True, help="owner/repo")
    parser.add_argument("--summary", type=Path, help="Optional GITHUB_STEP_SUMMARY path")
    parser.add_argument("--execute", action="store_true", help="Delete superseded caches (otherwise dry-run)")
    args = parser.parse_args(argv)

    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or ""
    if not token:
        print("::error::GITHUB_TOKEN is required to prune Actions caches", file=sys.stderr)
        return 2

    caches = list_caches(args.repository, token)
    kept, to_delete = plan_pruning(caches)
    actually_deleted: list[Mapping[str, Any]] = []
    if args.execute:
        for entry in to_delete:
            if delete_cache(args.repository, int(entry["id"]), token):
                actually_deleted.append(entry)
    else:
        actually_deleted = list(to_delete)

    summary = render_summary(kept, actually_deleted, executed=args.execute)
    print(summary, end="")
    if args.summary:
        args.summary.parent.mkdir(parents=True, exist_ok=True)
        with args.summary.open("a", encoding="utf-8") as handle:
            handle.write(summary)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
