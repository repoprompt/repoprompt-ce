#!/usr/bin/env python3
"""Prune superseded main-branch GitHub Actions CI build/dependency caches.

Only manages explicitly allowlisted CI acceleration cache families on
`refs/heads/main`, keeping the newest seed in each family and deleting strictly
older duplicates (plus legacy-version entries only once a replacement version
is already present). Never touches release, PR, or unknown caches.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import sys
from typing import Any, Callable, Mapping, Sequence
import urllib.error
import urllib.request


@dataclass(frozen=True)
class CacheFamily:
    name: str
    current_pattern: re.Pattern[str]
    legacy_patterns: tuple[re.Pattern[str], ...] = ()
    keep_newest: int = 1


MANAGED_FAMILIES: tuple[CacheFamily, ...] = (
    CacheFamily(
        name="root-debug-build",
        current_pattern=re.compile(r"^root-debug-build-v1-"),
    ),
    CacheFamily(
        name="sentry-swiftbuild",
        current_pattern=re.compile(r"^sentry-swiftbuild-v1-"),
    ),
    CacheFamily(
        name="support-repositories",
        current_pattern=re.compile(r"^[^-]+-[^-]+-support-repositories-v2-"),
        legacy_patterns=(re.compile(r"^support-repositories-v1-"),),
    ),
    CacheFamily(
        name="swiftpm-binaries",
        current_pattern=re.compile(r"^[^-]+-[^-]+-swiftpm-binaries-v3-"),
        legacy_patterns=(re.compile(r"^[^-]+-[^-]+-swiftpm-binaries-v2-"),),
    ),
)


def _sort_newest_first(entries: Sequence[Mapping[str, Any]]) -> list[Mapping[str, Any]]:
    return sorted(
        entries,
        key=lambda item: (str(item.get("created_at", "")), int(item.get("id", 0))),
        reverse=True,
    )


def plan_pruning(
    caches: Sequence[Mapping[str, Any]],
    *,
    ref: str = "refs/heads/main",
    families: Sequence[CacheFamily] = MANAGED_FAMILIES,
) -> tuple[list[Mapping[str, Any]], list[Mapping[str, Any]]]:
    """Return `(to_keep, to_delete)` among managed cache families on `ref`."""
    scoped = [entry for entry in caches if entry.get("ref") == ref]
    kept: list[Mapping[str, Any]] = []
    deletions: list[Mapping[str, Any]] = []
    seen_delete_ids: set[int] = set()

    for family in families:
        current = _sort_newest_first(
            [e for e in scoped if family.current_pattern.match(str(e.get("key", "")))]
        )
        legacy = _sort_newest_first(
            [
                e for e in scoped
                if any(pattern.match(str(e.get("key", ""))) for pattern in family.legacy_patterns)
            ]
        )
        kept.extend(current[: family.keep_newest])
        for candidate in current[family.keep_newest :]:
            cid = int(candidate["id"])
            if cid not in seen_delete_ids:
                seen_delete_ids.add(cid)
                deletions.append(candidate)
        if len(current) >= family.keep_newest:
            for candidate in legacy:
                cid = int(candidate["id"])
                if cid not in seen_delete_ids:
                    seen_delete_ids.add(cid)
                    deletions.append(candidate)
        else:
            kept.extend(legacy)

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
        url = f"{api_base}/repos/{repository}/actions/caches?per_page=100&page={page}"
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
    parser.add_argument("--ref", default="refs/heads/main", help="Git ref to prune")
    parser.add_argument("--summary", type=Path, help="Optional GITHUB_STEP_SUMMARY path")
    parser.add_argument("--execute", action="store_true", help="Delete superseded caches (otherwise dry-run)")
    args = parser.parse_args(argv)

    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or ""
    if not token:
        print("::error::GITHUB_TOKEN is required to prune Actions caches", file=sys.stderr)
        return 2

    caches = list_caches(args.repository, token)
    kept, to_delete = plan_pruning(caches, ref=args.ref)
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
