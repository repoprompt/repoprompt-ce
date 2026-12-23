#!/usr/bin/env python3
"""Run one coordinated scratch build, or summarize an append-only JSONL ledger.

Fixture edits, scratch cleanup and scheduling are deliberately external. Run one
collector at a time per worktree; no compiler flags or daemon defaults are changed.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import sqlite3
import statistics
import subprocess
import sys
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parent.parent
GIB = 1024 ** 3
TERMINAL = {"completed", "failed", "canceled"}
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
WARNING = re.compile(r"(?:^|: )(?:warning|error|note): ")
COMPLETION = re.compile(r"^Build(?: of product '[^']+')? complete!(?:\s*\([\d.]+(?:s| sec)\))?$")
COMPILE = re.compile(r"^\[\d+\s*/\s*\d+\]\s+Compiling (\S+) (.+\.swift)$")
PHASES = {"swift-frontend": "swiftFrontend", "clang": "clang", "clang++": "clang",
          "ld": "link", "ld-classic": "link", "dsymutil": "dsymutil"}
OTHER_COMPILERS = {*PHASES, "swiftc", "swift-build", "SWBBuildService", "XCBBuildService"}


def command(*args, timeout=10):
    return subprocess.run(args, cwd=ROOT, text=True, capture_output=True, timeout=timeout)


def conductor(*args):
    result = command("./conductor", *args, "--json", timeout=35)
    # `job wait` returns the job's code, not an RPC error, when its JSON is present.
    try:
        return json.loads(result.stdout)
    except ValueError as exc:
        raise RuntimeError(result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}") from exc


def resources():
    try:
        raw = command("/usr/sbin/sysctl", "-n", "vm.swapusage", timeout=2).stdout
    except (OSError, subprocess.TimeoutExpired):
        raw = ""
    used = re.search(r"\bused\s*=\s*([\d.]+)([KMG])", raw)
    return {"at": time.time(), "load": os.getloadavg(), "freeBytes": shutil.disk_usage(ROOT).free,
            "swapUsedBytes": (round(float(used[1]) * 1024 ** " KMG".index(used[2])) if used else None)}


def process_snapshot(pid, pgid):
    """Use the ticket's process identity and descendants, including child groups."""
    result = command("/bin/ps", "-axww", "-o", "pid=", "-o", "ppid=", "-o", "pgid=", "-o", "stat=", "-o", "comm=")
    if result.returncode != 0:
        return None, None
    table = {}
    for line in result.stdout.splitlines():
        fields = line.split(None, 4)
        if len(fields) == 5 and all(field.isdigit() for field in fields[:3]) and not fields[3].startswith("Z"):
            child, parent, group = map(int, fields[:3])
            table[child] = parent, group, Path(fields[4].strip("()")).name
    if pid not in table or table[pid][1] != pgid:
        return None, None
    owned = {p for p, (_, group, _) in table.items() if group == pgid}
    while True:
        added = {p for p, (parent, _, _) in table.items() if parent in owned} - owned
        if not added:
            break
        owned.update(added)
    phases = {PHASES[name] for p, (_, _, name) in table.items() if p in owned and name in PHASES}
    external = any(p not in owned and name in OTHER_COMPILERS for p, (_, _, name) in table.items())
    return phases, external


def log_lines(path, offset):
    # Leave a partial line for the next batch; always bound the live-read allocation.
    try:
        with path.open("rb") as stream:
            stream.seek(offset)
            raw = stream.read(1024 * 1024)
    except FileNotFoundError:
        return offset, []
    end = raw.rfind(b"\n") + 1
    return offset + end, ANSI.sub("", raw[:end].decode(errors="replace")).splitlines()


def log_evidence(path):
    files = {}
    with path.open(errors="replace") as stream:
        for line in stream:
            match = COMPILE.match(ANSI.sub("", line).strip())
            if match:
                files.setdefault(match[1], set()).add(match[2])
    return {target: len(names) for target, names in sorted(files.items())} or None


def app_objects(scratch):
    """Snapshot per-source RepoPromptApp objects, not module-wrapper objects."""
    result = {}
    for output_map in (scratch / "out" / "Intermediates.noindex").glob("**/RepoPromptApp-OutputFileMap.json"):
        for source, outputs in json.loads(output_map.read_text()).items():
            obj = Path(outputs.get("object", ""))
            if source.endswith(".swift") and obj.parent == output_map.parent and obj.is_file():
                st = obj.stat()
                result[obj.relative_to(scratch)] = (st.st_ino, st.st_mtime_ns, st.st_size)
    return result


def engine_trace(db_path, marks, clock_offset=None):
    """Read installed Swift Build rule intervals; never mutate its database."""
    if not db_path.is_file() or not {"processStarted", "processFinished"} <= marks.keys():
        return None
    offset = time.time() - time.monotonic() if clock_offset is None else clock_offset
    begin, end = (marks[k] - offset for k in ("processStarted", "processFinished"))
    intervals = {k: [] for k in ("swiftDriver", "compileC", "link", "dsymutil", "productLink")}
    query = """SELECT CAST(key AS BLOB), start, end FROM rule_results JOIN key_names ON key_id=id
               WHERE start >= ? AND end <= ? AND end > start"""
    with sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True, timeout=1) as db:
        for key, first, last in db.execute(query, (begin, end)):
            # Inspect task markers only; do not retain encoded argv or environment.
            if key.startswith(b"X") and b"swift-driver-job-execution" in key:
                intervals["swiftDriver"].append((first, last))
            if key.startswith(b"CP"):
                for marker, name in ((b":CompileC ", "compileC"), (b":Ld ", "link"),
                                     (b":GenerateDSYMFile ", "dsymutil")):
                    if marker in key:
                        intervals[name].append((first, last))
                        if name == "link" and b":target-RepoPrompt-product-" in key:
                            intervals["productLink"].append((first, last))
    result = {}
    for phase, activity in intervals.items():
        covered, until = 0., begin
        for first, last in sorted(activity):
            covered += max(0., last - max(until, first))
            until = max(until, last)
        result[phase] = {"unionSeconds": round(covered, 3) if activity else None, "tasks": len(activity)}
    return result


def receipt(job, operation):
    ticket = job["ticket"]
    path = Path(job["logPath"])
    if path.name != f"{ticket}.log":
        raise RuntimeError("log path does not match ticket")
    timing = path.with_suffix(".timing.json")
    deadline = time.monotonic() + 10
    while True:
        try:
            data = json.loads(timing.read_text())
            break
        except FileNotFoundError:
            if time.monotonic() >= deadline:
                raise RuntimeError(f"missing timing record: {timing}")
            time.sleep(0.2)
    if (data.get("ticket"), data.get("operation"), data.get("state"), data.get("exitCode")) != (
        ticket, operation, job["state"], job.get("exitCode")
    ):
        raise RuntimeError("timing record does not match terminal job")
    return data


def headline(segments):
    keys = "totalSeconds", "queueSeconds", "heavySlotWaitSeconds"
    if not all(isinstance(segments.get(k), (float, int)) and segments[k] >= 0 for k in keys):
        return None
    total, queue, heavy = (segments[k] for k in keys)
    return round(total - queue - heavy, 3) if total >= queue + heavy else None


def phase_evidence(samples, diagnostic_batches, marks, truncated):
    estimates = {}
    for name in sorted(set(PHASES.values())):
        # Midpoint estimate: credit half an interval per active endpoint. Drop
        # gaps, and never infer a zero from failure to see a short-lived process.
        seconds, coverage, hits = 0., 0., 0
        for (start, a), (end, b) in zip(samples, samples[1:]):
            dt = end - start
            if a is not None and b is not None and 0 < dt <= 2.5:
                coverage += dt
                hits += (name in a) + (name in b)
                seconds += dt * ((name in a) + (name in b)) / 2
        estimates[name] = {"seconds": round(seconds, 3) if hits else None,
                           "source": "sampled" if hits else "unknown", "coveredSeconds": round(coverage, 3),
                           "sightings": sum(name in phases for _, phases in samples if phases is not None)}
    done, finished = marks.get("buildCompleted"), marks.get("processFinished")
    # Ordered after the completion line in the same log. The upper endpoint
    # is a collector read timestamp, not the engine's emission timestamp.
    late = [b for b in diagnostic_batches if done is not None and b >= done]
    estimates["postCompletionDiagnostics"] = {
        "seconds": round(late[-1] - done, 3) if late and not truncated else None,
        "source": "collector read lag (upper bound, not drain CPU time)" if late and not truncated else "unknown",
    }
    for name, start, end in [("completionToProcessExit", done, finished),
                             ("completionToFirstTest", done, marks.get("firstTestStarted")),
                             ("conductorAfterProcess", finished, marks.get("finished"))]:
        known = start is not None and end is not None and end >= start
        estimates[name] = {"seconds": round(end - start, 3) if known else None,
                           "source": "receipt" if known else "unknown"}
    return estimates


def verify_job(job, row):
    if job.get("requestKey") != row["requestKey"] or (
        row.get("ticket") is not None and job.get("ticket") != row["ticket"]
    ):
        raise RuntimeError("job response does not match submitted ticket and request key")
    return job


def cancel_owned(row):
    target = [row["ticket"]] if row.get("ticket") else ["--request-key", row["requestKey"]]
    verify_job(conductor("job", "cancel", *target), row)
    job = verify_job(conductor("job", "wait", *target, "--timeout", "25"), row)
    if job.get("state") not in TERMINAL:
        raise RuntimeError("cancellation not settled; leave scratch in place")
    return job


def run(args):
    scratch = ROOT / ".build" / "measure" / args.scratch
    if (scratch.resolve() != scratch or ".." in args.scratch
            or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}", args.scratch)):
        raise ValueError("scratch must be a simple, non-symlink label under .build/measure")
    # Fail before enqueue if this invocation cannot open its evidence ledger.
    with args.results.open("a"):
        pass
    operation = "test" if args.filter else "swift-build"
    flags = ["--filter", args.filter] if args.filter else ["--product", "RepoPrompt"]
    key = f"benchmark-{uuid.uuid4()}"
    argv = [operation, *flags, "--scratch", args.scratch, "--request-key", key, "--async", "--json"]
    row = {"schemaVersion": 1, "scenario": args.scenario, "scratch": args.scratch, "requestKey": key,
           "worktree": str(ROOT), "head": command("git", "rev-parse", "HEAD").stdout.strip(),
           "argv": ["./conductor", *argv], "before": resources(), "exitCode": None, "seconds": None,
           "fixture": args.fixture, "ticket": None, "externalCompiler": None}
    threshold = 18 if args.cold or not scratch.exists() else 12
    min_free = row["before"]["freeBytes"]
    peak_load = row["before"]["load"][0]
    samples, diagnostic_batches = [], []
    starting_objects = None
    job, submitted, log = {}, False, None
    offset, completion_seen = 0, False
    stopped = threading.Event()
    disk_watch = {"minimum": min_free}

    def watch_disk():
        while not stopped.is_set():
            disk_watch["minimum"] = min(disk_watch["minimum"], shutil.disk_usage(ROOT).free)
            if disk_watch["minimum"] < 12 * GIB and row["ticket"]:
                try:
                    conductor("job", "cancel", row["ticket"])
                except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
                    pass  # main thread still owns settlement and evidence
                return
            stopped.wait(0.5)

    watcher = threading.Thread(target=watch_disk, daemon=True)
    previous_handler = signal.signal(signal.SIGTERM, lambda *_: signal.raise_signal(signal.SIGINT))
    try:
        if args.cold and scratch.exists():
            raise RuntimeError("cold scratch already exists")
        if min_free < threshold * GIB:
            raise RuntimeError(f"disk admission: less than {threshold} GiB free")
        starting_objects = app_objects(scratch)
        submitted = True  # response can be lost after enqueue
        watcher.start()
        job = verify_job(conductor(*argv[:-1]), row)
        row["ticket"] = job["ticket"]
        log = Path(job["logPath"])
        print(shlex.join(row["argv"]), f"=> {row['ticket']}", flush=True)
        while job.get("state") not in TERMINAL:
            started = time.monotonic()
            job = verify_job(conductor("job", "status", row["ticket"]), row)
            if job.get("state") in TERMINAL:
                break
            disk = shutil.disk_usage(ROOT).free
            min_free = min(min_free, disk)
            if min(disk, disk_watch["minimum"]) < 12 * GIB:
                raise RuntimeError("disk fell below 12 GiB")
            peak_load = max(peak_load, os.getloadavg()[0])
            pgid = job.get("processPGID")
            if pgid:
                stamp = time.time()
                phases, external = process_snapshot(job.get("processPID"), pgid)
                if external is not None:
                    row["externalCompiler"] = bool(row["externalCompiler"] or external)
                samples.append((stamp, phases))
                offset, lines = log_lines(log, offset)
                read_at = time.time()
                for line in lines:
                    if COMPLETION.fullmatch(line.strip()):
                        completion_seen = True
                        diagnostic_batches.clear()
                    elif completion_seen and WARNING.search(line):
                        if not diagnostic_batches or diagnostic_batches[-1] != read_at:
                            diagnostic_batches.append(read_at)
            if args.max_seconds and job.get("processStartedAt") and (
                time.time() - job["processStartedAt"] >= args.max_seconds
            ):
                raise RuntimeError(f"process exceeded {args.max_seconds} seconds")
            time.sleep(max(0, 1 - (time.monotonic() - started)))
    except (KeyboardInterrupt, OSError, ValueError, RuntimeError, subprocess.SubprocessError, KeyError) as exc:
        row["error"] = str(exc) or type(exc).__name__
        if submitted and job.get("state") not in TERMINAL:
            try:
                job = cancel_owned(row)
                row["ticket"] = job["ticket"]
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError, KeyError) as cancel_error:
                row["settlementUnknown"] = str(cancel_error)
    finally:
        stopped.set()
        signal.signal(signal.SIGTERM, previous_handler)
        row["after"] = resources()
        row["peakLoad1"] = max(peak_load, row["after"]["load"][0])
        row["minFreeBytes"] = min(min_free, disk_watch["minimum"], row["after"]["freeBytes"])
        if submitted and row["minFreeBytes"] < 12 * GIB:
            row.setdefault("error", "disk below 12 GiB at endpoint")
        row["contended"] = row["peakLoad1"] > 16 or row["externalCompiler"] is True
        row.update(state=job.get("state"), exitCode=job.get("exitCode"), logPath=job.get("logPath"),
                   measurementInvalid=job.get("measurementInvalid", False))
        if job.get("state") in TERMINAL:
            row["logTruncated"] = truncated = job.get("logTruncated", False)
            try:
                row["timing"] = receipt(job, operation)
                timing = row["timing"]["phaseTimings"]
                row["seconds"] = headline(timing["segments"])
                row["phases"] = phase_evidence(samples, diagnostic_batches, timing["marks"], truncated)
                try:
                    row["swiftBuildRules"] = engine_trace(
                        scratch / "out/Intermediates.noindex/XCBuildData/build.db", timing["marks"])
                except (OSError, sqlite3.Error) as exc:
                    row["swiftBuildRulesError"] = str(exc)
                row["loggedSwiftFilesByTarget"] = log_evidence(Path(job["logPath"])) if not truncated else None
                if starting_objects is not None:
                    objects = app_objects(scratch)
                    row["repoPromptAppObjectEvidence"] = {
                        "matchedBefore": len(starting_objects), "matchedAfter": len(objects),
                        "changed": (sum(starting_objects.get(p) != v for p, v in objects.items()) if objects else None),
                    }
            except (OSError, ValueError, RuntimeError, KeyError) as exc:
                row["evidenceError"] = str(exc)
        with args.results.open("a") as stream:
            stream.write(json.dumps(row, sort_keys=True) + "\n")
    print(json.dumps({k: row.get(k) for k in ["scenario", "state", "exitCode", "seconds", "contended", "error",
                                                 "settlementUnknown", "evidenceError"]}), flush=True)
    return 0 if scoreable(row) else 1


def scoreable(row):
    return (row.get("state") == "completed" and row.get("exitCode") == 0 and row.get("seconds") is not None
            and not row.get("error") and not row.get("evidenceError") and not row.get("measurementInvalid"))


def report(path):
    rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
    print("| Scenario | Successful / attempted | Contended successes | Median s | MAD s | Range s |")
    print("|---|---:|---:|---:|---:|---:|")
    for scenario in sorted({r["scenario"] for r in rows}):
        group = [r for r in rows if r["scenario"] == scenario]
        kept = [r for r in group if scoreable(r)]
        values = [r["seconds"] for r in kept]
        median = statistics.median(values) if values else None
        spread = (f"{median:.3f} | {statistics.median(abs(v - median) for v in values):.3f} | "
                  f"{min(values):.3f}–{max(values):.3f}" if values else "— | — | —")
        print(f"| {scenario} | {len(kept)} / {len(group)} | {sum(r['contended'] for r in kept)} | {spread} |")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    run_parser = sub.add_parser("run")
    run_parser.add_argument("scenario", help="ledger group (S1–S5 or a restore/warmup label)")
    run_parser.add_argument("--scratch", required=True)
    run_parser.add_argument("--cold", action="store_true", help="require absent scratch and 18 GiB free")
    run_parser.add_argument("--filter", help="run conductor aggregate test instead of product build")
    run_parser.add_argument("--max-seconds", type=int, help="cancel this ticket after this much process time")
    run_parser.add_argument("--fixture", help="optional fixture identity/digest recorded verbatim")
    for subparser in (run_parser, sub.add_parser("report")):
        subparser.add_argument("--results", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "run":
        return run(args)
    report(args.results)
    return 0


if __name__ == "__main__":
    sys.exit(main())
