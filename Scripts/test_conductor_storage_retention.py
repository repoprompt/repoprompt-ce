#!/usr/bin/env python3
"""Fixture-only tests for conductor's storage ownership and retention fences."""
from __future__ import annotations

import hashlib
import json
import os
import subprocess
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

import conductor


def digest(path: Path) -> str:
    return hashlib.sha256(str(path).encode()).hexdigest()


class StorageFixture(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.store = self.root / "Conductor"
        self.store.mkdir(mode=0o700)
        self.repo = self.root / "current"
        self.repo.mkdir()
        for patch in (
            mock.patch.dict(os.environ, {}, clear=True),
            mock.patch.object(conductor, "default_conductor_root", return_value=self.store),
            mock.patch.object(conductor, "registered_checkout_hashes", return_value={digest(self.repo)}),
        ):
            patch.start()
            self.addCleanup(patch.stop)
        self.paths = conductor.compute_paths(self.repo)
        self.stale = conductor.now() - 2 * conductor.TERMINAL_RETENTION_SECONDS
        self.ticket = "f6982300-fedd-4126-b149-1425a1afc48e"

    def bucket(self, name: str, *, record_identity: bool = False, live_checkout: bool = False) -> Path:
        checkout = self.root / name
        if live_checkout:
            checkout.mkdir()
        bucket = self.store / digest(checkout)
        (bucket / "jobs").mkdir(mode=0o700, parents=True)
        bucket.chmod(0o700)
        (bucket / "daemon.start.lock").touch()
        if record_identity:
            conductor._atomic_write_json(bucket / "checkout.json", {"schemaVersion": 1, "checkoutPath": str(checkout)})
        return bucket

    def artifact(self, bucket: Path, kind: str, *, fresh: bool = False, receipt: bool = False) -> Path:
        path = bucket / "jobs" / f"{self.ticket}.{kind}"
        value = {"schemaVersion": 1, "ticket": self.ticket, "state": "completed"} if receipt else {}
        path.write_text(json.dumps(value))
        if not fresh:
            os.utime(path, (self.stale, self.stale))
        return path

    def test_only_owned_old_files_in_stopped_buckets_are_reclaimed(self) -> None:
        orphan = self.bucket("retired", record_identity=True)
        orphan_log = self.artifact(orphan, "log")
        sidecar = self.artifact(orphan, "cache-attempt.json")
        outcome = self.artifact(orphan, "cache-outcome.json")
        unknown = orphan / "jobs" / "third-party.log"
        unknown.write_text("unknown")
        legacy = self.bucket("legacy")
        legacy_log = self.artifact(legacy, "log")
        receipt = self.artifact(legacy, "timing.json", receipt=True)
        malformed = self.bucket("malformed")
        malformed_log = self.artifact(malformed, "log")
        malformed_receipt = self.artifact(malformed, "timing.json", receipt=True)
        malformed_receipt.write_text(json.dumps({"schemaVersion": 1, "ticket": self.ticket, "state": []}))
        os.utime(malformed_receipt, (self.stale, self.stale))
        no_receipt = self.artifact(self.bucket("unproved"), "log")
        extant = self.artifact(self.bucket("extant", record_identity=True, live_checkout=True), "log")
        active_bucket = self.bucket("active", record_identity=True)
        active = self.artifact(active_bucket, "log")
        (active_bucket / "daemon.pid").write_text(str(os.getpid()))
        busy_bucket = self.bucket("startup", record_identity=True)
        busy = self.artifact(busy_bucket, "log")
        recent_bucket = self.bucket("recent", record_identity=True)
        recent = self.artifact(recent_bucket, "log", fresh=True)
        recent_receipt = self.artifact(recent_bucket, "timing.json", receipt=True)
        symlink_bucket = self.bucket("symlink", record_identity=True)
        symlink = symlink_bucket / "jobs" / f"{self.ticket}.log"
        symlink.symlink_to(unknown)
        linked_receipt = self.artifact(symlink_bucket, "timing.json", receipt=True)
        with conductor.existing_storage_lock(busy_bucket / "daemon.start.lock"):
            report = conductor.sweep_sibling_storage(self.paths, dry_run=True)
            self.assertEqual(report["files"], 5)
            self.assertTrue(all(path.exists() for path in (orphan_log, sidecar, outcome, legacy_log, receipt)))
            result = conductor.sweep_sibling_storage(self.paths, dry_run=False)
        self.assertEqual(result, report)
        self.assertTrue(all(not path.exists() for path in (orphan_log, sidecar, outcome, legacy_log, receipt)))
        self.assertTrue(all(path.exists() for path in (
            no_receipt, extant, active, busy, recent, recent_receipt, symlink, unknown, linked_receipt,
            malformed_log, malformed_receipt, orphan / "daemon.start.lock", orphan / "checkout.json",
        )))

    def test_state_override_does_not_discover_sibling_buckets(self) -> None:
        other = self.artifact(self.bucket("other", record_identity=True), "log")
        with mock.patch.dict(os.environ, {"REPOPROMPT_DEV_DAEMON_STATE_DIR": str(self.root / "override")}):
            result = conductor.sweep_sibling_storage(conductor.compute_paths(self.repo), dry_run=False)
        self.assertEqual(result["files"], 0)
        self.assertTrue(other.exists())

    def test_new_startup_preserves_scratch_held_by_legacy_restore(self) -> None:
        cache_root = self.store / "BuildCache"
        legacy_locks = cache_root / "locks"
        conductor.ensure_private_dir(cache_root)
        conductor.ensure_private_dir(legacy_locks)
        legacy_repo_lock = legacy_locks / f"repo-{digest(self.repo)}.lock"
        legacy_repo_lock.touch(mode=0o600)
        scratch = self.repo / (".build.seed-tmp-" + "a" * 32)
        scratch.mkdir()

        with conductor.existing_storage_lock(legacy_repo_lock):
            cache = conductor.BuildCacheManager(self.repo, store_root=cache_root)
            self.assertTrue(scratch.is_dir())
        self.assertEqual(cache._sweep_repo_build_temporaries(nonblocking=True), 1)
        self.assertFalse(scratch.exists())

    def create_seed(self, namespace: Path, key: str, generation: int) -> Path:
        locks = namespace / "locks"
        conductor.ensure_private_dir(namespace)
        conductor.ensure_private_dir(locks)
        (locks / f"{key}.lock").touch(mode=0o600)
        key_dir = namespace / key
        conductor.ensure_private_dir(key_dir)
        seed = key_dir / "seed"
        conductor.ensure_private_dir(seed)
        (seed / ".build").mkdir(exist_ok=True)
        conductor._atomic_write_json(seed / ".generation.json", {"key": key, "generation": generation})
        conductor._atomic_write_json(key_dir / "meta.json", {
            "schemaVersion": 1, "key": key, "generation": generation, "sizeBytes": 10,
            "lastUsedAt": conductor.now(), "suspectCount": 0,
        })
        return seed

    def test_cold_retry_counts_only_the_originating_namespace_and_generation(self) -> None:
        cache_root = self.store / "BuildCache"
        key = "a" * 64
        legacy_seed = self.create_seed(cache_root, key, 1)
        current_seed = self.create_seed(cache_root / "checkout-v2", key, 1)
        outcome_path = self.root / "outcome.json"
        args = {
            "argv": ["fixture"], "key": key, "ticket": self.ticket, "outcomePath": str(outcome_path),
            "attemptRecordPath": str(self.root / f"{self.ticket}.cache-attempt.json"),
        }

        def retry(seed_path: Path, generation: int) -> dict:
            build = self.repo / ".build"
            build.mkdir(exist_ok=True)
            conductor._atomic_write_json(build / ".conductor-cache-provenance.json", {
                "schemaVersion": 1, "key": key, "generation": generation, "seedPath": str(seed_path),
            })
            with mock.patch.object(conductor, "_run_cache_attempt", side_effect=[(1, False), (0, False)]), \
                    mock.patch.object(conductor, "_remove_cache_build_for_retry", return_value=True):
                self.assertEqual(conductor.operation_cache_retry(self.repo, args), 0)
            return json.loads(outcome_path.read_text())

        self.assertEqual(retry(legacy_seed, 1)["suspectCount"], 1)
        self.assertEqual(conductor.read_storage_record(legacy_seed.parent / "meta.json")["suspectCount"], 1)
        self.assertEqual(conductor.read_storage_record(current_seed.parent / "meta.json")["suspectCount"], 0)
        self.create_seed(cache_root, key, 2)
        self.assertIn("suspectBookkeepingSkipped", retry(legacy_seed, 1))
        self.assertIn("suspectBookkeepingSkipped", retry(self.root / key / "seed", 1))
        self.assertEqual(conductor.read_storage_record(legacy_seed.parent / "meta.json")["suspectCount"], 0)
        self.assertTrue(legacy_seed.is_dir())
        self.assertEqual(retry(current_seed, 1)["suspectCount"], 1)
        self.assertEqual(conductor.read_storage_record(current_seed.parent / "meta.json")["suspectCount"], 1)
        self.assertEqual(conductor.read_storage_record(legacy_seed.parent / "meta.json")["suspectCount"], 0)

    def test_bad_generation_marker_does_not_stop_cache_retention(self) -> None:
        cache_root = self.store / "BuildCache"
        unreadable = self.create_seed(cache_root, "a" * 64, 1)
        readable = self.create_seed(cache_root, "b" * 64, 1)
        (unreadable / ".generation.json").write_bytes(b"\xff")

        cache = conductor.BuildCacheManager(self.repo, startup_hygiene=False)
        report = cache.enforce_retention()
        self.assertEqual(report["skippedKeys"], 1)
        self.assertTrue(unreadable.is_dir())
        self.assertFalse(readable.exists())

    def test_cache_limits_keep_current_checkout_preferred_and_lock_safe(self) -> None:
        root = self.store / "BuildCache"
        cache = conductor.BuildCacheManager(self.repo, store_root=root, env={
            "REPOPROMPT_DEV_BUILD_CACHE_LIMIT_BYTES": "20",
        }, startup_hygiene=False)
        cache._ensure_store_dirs()

        def seed(key: str, *, age: int = 0, checkout: str | None = None) -> Path:
            namespace = cache.store_root if checkout else root
            conductor.ensure_private_dir(namespace / "locks")
            (namespace / "locks" / f"{key}.lock").touch()
            with conductor.existing_storage_lock(namespace / "locks" / f"{key}.lock"):
                path = namespace / key / "seed"
                conductor.ensure_private_dir(path.parent)
                conductor.ensure_private_dir(path)
                (path / ".build").mkdir()
                conductor._atomic_write_json(path / ".generation.json", {"key": key, "generation": 1})
                conductor._atomic_write_json(path.parent / "meta.json", {
                    "schemaVersion": 1, "key": key, "generation": 1, "sizeBytes": 10,
                    "lastUsedAt": conductor.now() - age, "compatibility": {"checkoutPath": checkout},
                })
                return path

        legacy = seed("a" * 64)
        stale = seed("b" * 64, age=conductor.BUILD_CACHE_RETENTION_SECONDS + 10, checkout=str(self.repo))
        locked = seed("c" * 64, age=conductor.BUILD_CACHE_RETENTION_SECONDS + 10, checkout=str(self.repo))
        current = seed("d" * 64, checkout=str(self.repo))
        orphan = seed("f" * 64, checkout=str(self.root / "removed-worktree"))
        redundant = seed("0" * 64, age=10, checkout=str(self.repo))
        marker = legacy.parent / "unknown"
        marker.touch()
        with cache.key_lock("c" * 64, exclusive=False):
            report = cache.enforce_retention(dry_run=True)
            self.assertEqual(report["reclaimableBytes"], 40)
            self.assertTrue(legacy.exists())
            result = cache.enforce_retention()
        self.assertEqual(result["reclaimedBytes"], 40)
        self.assertFalse(orphan.exists())
        self.assertFalse(redundant.exists())
        self.assertEqual(result["remainingBytes"], 20)
        self.assertFalse(stale.exists())
        self.assertFalse(legacy.exists())
        self.assertTrue(all(path.exists() for path in (locked, current, marker, legacy.parent / "meta.json")))
        self.assertEqual(cache.enforce_retention()["reclaimedBytes"], 10)
        self.assertEqual(current.parent.parent.name, "checkout-v2")
        self.assertNotIn(current.parent.name, {child.name for child in root.iterdir()})

        interrupted = seed("e" * 64, age=conductor.BUILD_CACHE_RETENTION_SECONDS + 10, checkout=str(self.repo))
        with mock.patch.object(conductor.shutil, "rmtree", side_effect=OSError("interrupted cleanup")):
            result = cache.enforce_retention()
        self.assertEqual(result["reclaimedBytes"], 0)
        self.assertFalse(interrupted.exists())
        self.assertEqual(cache._meta("e" * 64)["generation"], 1)
        self.assertFalse(cache._validate_seed("e" * 64, cache._meta("e" * 64)))
        self.assertEqual(len(list(interrupted.parent.glob("seed.tmp-*"))), 1)

    def test_cache_source_history_detects_missing_and_behind_commits(self) -> None:
        def git(*args: str) -> str:
            return subprocess.check_output(["git", *args], cwd=self.repo, text=True).strip()

        git("init", "-q")
        git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.org", "-c", "commit.gpgsign=false",
            "commit", "--quiet", "--allow-empty", "-m", "seed base")
        base = git("rev-parse", "HEAD")
        git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.org", "-c", "commit.gpgsign=false",
            "commit", "--quiet", "--allow-empty", "-m", "new head")
        head = git("rev-parse", "HEAD")
        with mock.patch.dict(os.environ, {"GIT_DIR": str(self.root / "wrong-repo"), "GIT_ALLOW_PROTOCOL": "file"}):
            self.assertEqual(conductor.BuildCacheManager._source_head(self.repo), head)
        self.assertIsNone(conductor.BuildCacheManager._source_head(self.root))

        def obsolete(path: Path, sha: str) -> bool:
            return conductor.BuildCacheManager._obsolete_source(path, sha, conductor.time.monotonic() + 5)

        self.assertFalse(obsolete(self.repo, base))
        self.assertTrue(obsolete(self.repo, "1" * 40))
        self.assertFalse(obsolete(self.repo, "unverified source"))
        self.assertFalse(obsolete(self.root, base))
        with mock.patch.object(conductor, "BUILD_CACHE_MAX_BEHIND_COMMITS", 0):
            self.assertTrue(obsolete(self.repo, base))
            self.assertFalse(obsolete(self.repo, head))

    def test_default_state_creates_a_private_parent(self) -> None:
        self.store.rmdir()
        conductor.ensure_state_dirs(self.paths)
        self.assertTrue(conductor.private_retention_directory(self.store))

    def test_build_keys_are_checkout_specific(self) -> None:
        other = self.root / "other"
        other.mkdir()
        snapshots = [conductor.BuildCacheManager(path, probe_provider=lambda: {"swift": "same"},
                                                 startup_hygiene=False).snapshot("debug", {})
                     for path in (self.repo, other)]
        self.assertEqual(snapshots[0].toolchain_signature, snapshots[1].toolchain_signature)
        self.assertNotEqual(snapshots[0].key, snapshots[1].key)

    def test_idle_daemon_schedules_once_and_retains_live_jobs(self) -> None:
        conductor.ensure_state_dirs(self.paths)
        state = conductor.DaemonState(self.paths)
        states = ("queued", "running", "completed", "completed")
        jobs = []
        for index, status in enumerate(states):
            ticket = f"{index:08d}-abcd-4126-b149-1425a1afc48e"
            path = self.paths.jobs_dir / f"{ticket}.log"
            job = conductor.Job(ticket=ticket, request_key=None, fingerprint="fp", operation="test",
                                args={}, lanes=[], timeout=None, verbose=False, env={},
                                created_at=self.stale, log_path=path, state=status,
                                finished_at=self.stale if status == "completed" else None)
            path.touch()
            os.utime(path, (self.stale, self.stale))
            state.jobs[ticket] = job
            jobs.append(job)
        jobs[2].waiter_count = 1
        with mock.patch.object(conductor.threading, "Thread") as thread:
            state.schedule_storage_maintenance()
            state.schedule_storage_maintenance()
        state._io_worker.join()
        thread.return_value.start.assert_called_once()
        self.assertEqual(set(state.jobs), {job.ticket for job in jobs[:3]})
        self.assertTrue(all(job.log_path.exists() for job in jobs[:3]))
        self.assertFalse(jobs[3].log_path.exists())
        self.assertEqual(state.status_payload()["storageRetention"]["checkoutFilesReclaimed"], 1)

    def test_job_log_rotation_preserves_head_and_latest_tail(self) -> None:
        conductor.ensure_state_dirs(self.paths)
        state = conductor.DaemonState(self.paths)
        path = self.paths.jobs_dir / f"{self.ticket}.log"
        job = conductor.Job(ticket=self.ticket, request_key=None, fingerprint="fp", operation="test",
                            args={}, lanes=[], timeout=None, verbose=False, env={},
                            created_at=conductor.now(), log_path=path)
        state.jobs[job.ticket] = job
        with mock.patch.multiple(conductor, JOB_LOG_HEAD_BYTES=16, JOB_LOG_TAIL_BYTES=16, JOB_LOG_LIMIT_BYTES=128):
            with state.condition:
                for payload in [b"H" * 16, *[b"X" * 96] * 4, b"terminal-output!"]:
                    state._queue_job_log_bytes_locked(job, payload)
            state._io_worker.join()
        self.assertLessEqual(path.stat().st_size, 128)
        self.assertTrue(path.read_bytes().startswith(b"H" * 16 + conductor.JOB_LOG_ROTATION_MARKER))
        self.assertTrue(path.read_bytes().endswith(b"terminal-output!"))
        self.assertEqual(job.log_truncation_reason, "storageLimit")


class OversizePublicationTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        self.repo = root / "repo"
        (self.repo / ".build").mkdir(parents=True)
        self.key = "a" * 64
        self.time = 16000.0
        self.clone = mock.Mock(side_effect=self.clone_fixture)
        self.cache = conductor.BuildCacheManager(
            self.repo, store_root=root / "cache", env={"REPOPROMPT_DEV_BUILD_CACHE_LIMIT_BYTES": "10"},
            clock=lambda: self.time, clone_runner=self.clone, startup_hygiene=False,
        )
        self.snapshot = conductor.BuildCacheSnapshot(
            self.key, {"configuration": "debug", "checkoutPath": str(self.repo)}, "toolchain",
        )
        self.sanitize = mock.Mock()
        self.size = mock.Mock(return_value=11)
        for name, replacement in (
            ("snapshot", mock.Mock(return_value=self.snapshot)),
            ("_sanitize_seed", self.sanitize),
            ("_disk_usage_bytes", self.size),
            ("_source_head", mock.Mock(return_value=None)),
        ):
            patch = mock.patch.object(self.cache, name, replacement)
            patch.start()
            self.addCleanup(patch.stop)
        self.key_dir = self.cache._key_dir(self.key)
        self.record = self.key_dir / "oversize.json"

    @staticmethod
    def clone_fixture(_source: Path, destination: Path) -> bool:
        destination.mkdir()
        return True

    def publish(self, generation: int = 0) -> dict:
        return self.cache.publish(conductor.BuildCacheContext(self.snapshot, generation, False, {}))

    def test_repeat_does_not_clone_sanitize_measure_or_refresh(self) -> None:
        first = self.publish()
        self.assertEqual(first["reason"], "seed exceeds cache budget")
        self.time += 3599
        # Assert on the work first so this fails on repeated cloning with the old code.
        repeat = self.publish()
        for operation in (self.clone, self.sanitize, self.size):
            self.assertEqual(operation.call_count, 1)
        self.assertEqual(first, {
            "state": "publicationSkipped", "reason": "seed exceeds cache budget",
            "generation": 0, "limitBytes": 10, "sizeBytes": 11,
        })
        self.assertEqual(repeat, first | {"reason": "repeat oversized seed backoff"})
        self.assertEqual(json.loads(self.record.read_text()), {
            "schemaVersion": 1, "generation": 0, "limitBytes": 10, "sizeBytes": 11, "observedAt": 16000.0,
        })
        self.assertEqual(set(self.key_dir.iterdir()), {self.record})
        job = conductor.Job(ticket="fixture", request_key=None, fingerprint="fp", operation="swift-build",
                            args={"product": "RepoPrompt"}, lanes=[], timeout=None, verbose=False, env={},
                            created_at=self.time, log_path=self.repo / "fixture.log")
        job.build_cache["publication"] = repeat
        self.assertEqual(job.timing_record()["buildCache"]["publicationReason"], repeat["reason"])

    def test_exact_expiry_does_not_move_after_skip(self) -> None:
        self.publish()
        self.time += 3599
        self.assertEqual(self.publish()["reason"], "repeat oversized seed backoff")
        self.time += 1
        self.assertEqual(self.publish()["reason"], "seed exceeds cache budget")
        self.assertEqual(self.clone.call_count, 2)
        self.assertEqual(json.loads(self.record.read_text())["observedAt"], self.time)

    def test_changed_budget_is_sampled_once_and_retries(self) -> None:
        self.publish()
        with mock.patch.object(self.cache, "_retention_limit_bytes", side_effect=[9]):
            self.assertEqual(self.publish()["limitBytes"], 9)
        self.assertEqual(self.clone.call_count, 2)

    def test_changed_generation_retries_for_updated_context(self) -> None:
        self.publish()
        with self.cache.key_lock(self.key, exclusive=True):
            conductor._atomic_write_json(self.key_dir / "meta.json", {"generation": 1})
        self.assertEqual(self.publish()["reason"], "newer generation already published")
        self.assertEqual(self.publish(generation=1)["reason"], "seed exceeds cache budget")
        self.assertEqual(self.clone.call_count, 2)
        self.assertEqual(json.loads(self.record.read_text())["generation"], 1)

    def test_backwards_clock_and_malformed_records_retry(self) -> None:
        self.publish()
        self.time -= 1
        self.assertEqual(self.publish()["reason"], "seed exceeds cache budget")
        valid = json.loads(self.record.read_text())
        for bad in (
            b"\xff", b"{", json.dumps(valid | {"schemaVersion": True}).encode(),
            json.dumps(valid | {"generation": False}).encode(),
            json.dumps(valid | {"limitBytes": 10.0}).encode(),
            json.dumps(valid | {"sizeBytes": 10}).encode(),
            json.dumps(valid | {"observedAt": float("inf")}).encode(),
            json.dumps(valid | {"observedAt": "16000"}).encode(),
            json.dumps(valid | {"observedAt": 10**400}).encode(),
        ):
            with self.subTest(bad=bad[:80]):
                self.record.write_bytes(bad)
                before = self.clone.call_count
                self.assertEqual(self.publish()["reason"], "seed exceeds cache budget")
                self.assertEqual(self.clone.call_count, before + 1)

    def test_write_failure_does_not_replace_existing_seed(self) -> None:
        self.size.return_value = 5
        self.assertEqual(self.publish()["state"], "published")
        meta_path = self.key_dir / "meta.json"
        meta = meta_path.read_bytes()
        seed = self.key_dir / "seed"
        inode = seed.stat().st_ino
        self.time += 3600
        self.size.return_value = 11
        original_write = conductor._atomic_write_json

        def fail_advisory(path: Path, payload: dict) -> None:
            if path == self.record:
                raise OSError("fixture write failed")
            original_write(path, payload)

        with mock.patch.object(conductor, "_atomic_write_json", side_effect=fail_advisory):
            for _ in range(2):
                self.assertEqual(self.publish(generation=1)["reason"], "seed exceeds cache budget")
        self.assertEqual(self.clone.call_count, 3)
        self.assertFalse(self.record.exists())
        self.assertEqual(seed.stat().st_ino, inode)
        self.assertEqual(meta_path.read_bytes(), meta)
        self.assertTrue(self.cache._validate_seed(self.key, json.loads(meta)))

    def test_advisory_read_failure_falls_through(self) -> None:
        self.publish()
        original_read = conductor.read_storage_record

        def fail_advisory(path: Path):
            if path == self.record:
                raise OSError("fixture read failed")
            return original_read(path)

        with mock.patch.object(conductor, "read_storage_record", side_effect=fail_advisory):
            self.assertEqual(self.publish()["reason"], "seed exceeds cache budget")
        self.assertEqual(self.clone.call_count, 2)

    def test_clone_or_measurement_failure_does_not_create_advisory(self) -> None:
        self.clone.side_effect = None
        self.clone.return_value = False
        self.assertEqual(self.publish()["reason"], "COW publication clone failed")
        self.assertFalse(self.record.exists())
        self.clone.side_effect = self.clone_fixture
        self.size.side_effect = conductor.ConductorError("fixture measurement failed")
        with self.assertRaisesRegex(conductor.ConductorError, "fixture measurement failed"):
            self.publish()
        self.assertFalse(self.record.exists())

    def test_backoff_is_local_to_its_cache_key(self) -> None:
        self.publish()
        snapshot = conductor.BuildCacheSnapshot("b" * 64, self.snapshot.payload, self.snapshot.toolchain_signature)
        self.cache.snapshot.return_value = snapshot
        result = self.cache.publish(conductor.BuildCacheContext(snapshot, 0, False, {}))
        self.assertEqual(result["reason"], "seed exceeds cache budget")
        self.assertEqual(self.clone.call_count, 2)

    def test_successful_publication_clears_advisory(self) -> None:
        self.publish()
        self.time += 3600
        self.size.return_value = 5
        self.assertEqual(self.publish()["state"], "published")
        self.assertFalse(self.record.exists())
        self.assertEqual(self.publish(generation=1)["reason"], "publication throttled")

    def test_competing_publishers_share_one_oversize_measurement(self) -> None:
        first_inside_clone = threading.Event()
        second_at_lock = threading.Event()
        release_first = threading.Event()
        original_lock = self.cache.key_lock

        def clone(source: Path, destination: Path) -> bool:
            first_inside_clone.set()
            if not release_first.wait(10):
                raise TimeoutError("fixture first publisher was not released")
            return self.clone_fixture(source, destination)

        def lock(key: str, **kwargs):
            if threading.current_thread().name.startswith("second") and not kwargs.get("nonblocking"):
                second_at_lock.set()
            return original_lock(key, **kwargs)

        self.clone.side_effect = clone
        with mock.patch.object(self.cache, "key_lock", side_effect=lock):
            with ThreadPoolExecutor(max_workers=1) as first, ThreadPoolExecutor(max_workers=1, thread_name_prefix="second") as second:
                one = first.submit(self.publish)
                try:
                    self.assertTrue(first_inside_clone.wait(10))
                    two = second.submit(self.publish)
                    self.assertTrue(second_at_lock.wait(10))
                finally:
                    release_first.set()
                self.assertEqual(one.result(timeout=10)["reason"], "seed exceeds cache budget")
                self.assertEqual(two.result(timeout=10)["reason"], "repeat oversized seed backoff")
        self.assertEqual(self.clone.call_count, 1)

    def test_retention_preserves_live_backoff_when_generation_cannot_be_read(self) -> None:
        # Publication can write compatibility data larger than a bounded sweep reads.
        self.snapshot.payload["environment"] = {"OTHER_SWIFT_FLAGS": "-DDEBUG " * 8192}
        self.size.return_value = 5
        self.assertEqual(self.publish()["state"], "published")
        meta = self.key_dir / "meta.json"
        self.assertGreater(meta.stat().st_size, 64 * 1024)
        self.time += 3600
        self.size.return_value = 11
        self.assertEqual(self.publish(generation=1)["reason"], "seed exceeds cache budget")

        self.assertEqual(self.cache.enforce_retention()["oversizeRecordsRemoved"], 0)
        self.assertEqual(self.publish(generation=1)["reason"], "repeat oversized seed backoff")
        self.assertEqual(self.clone.call_count, 2)
        self.time += 3600
        self.assertEqual(self.cache.enforce_retention()["oversizeRecordsRemoved"], 1)
        self.assertFalse(self.record.exists())
        self.assertEqual(json.loads(meta.read_text())["generation"], 1)

    def test_publication_leaves_unowned_advisory_paths_alone(self) -> None:
        self.publish()
        target = self.repo / "unrelated"
        self.record.rename(target)
        self.record.symlink_to(target)
        self.assertEqual(self.publish()["reason"], "seed exceeds cache budget")
        self.assertTrue(self.record.is_symlink())
        self.size.return_value = 5
        self.assertEqual(self.publish()["state"], "published")
        self.assertTrue(self.record.is_symlink())
        self.assertTrue(self.record.samefile(target))

    def test_retention_dry_run_and_reap_current_namespace_only(self) -> None:
        self.publish()
        old = json.loads(self.record.read_text())
        self.time += 3600

        def entry(char: str, *, legacy: bool = False, record: dict = old) -> Path:
            namespace = self.cache.cache_root if legacy else self.cache.store_root
            path = namespace / (char * 64)
            conductor.ensure_private_dir(path)
            (namespace / "locks" / f"{path.name}.lock").touch(mode=0o600)
            conductor._atomic_write_json(path / "oversize.json", record)
            return path / "oversize.json"

        locked = entry("b")
        malformed = entry("c", record={})
        live = entry("d", record=old | {"observedAt": self.time})
        superseded = entry("e", record=old | {"observedAt": self.time})
        meta_path = superseded.with_name("meta.json")
        conductor._atomic_write_json(meta_path, {"generation": 1})
        legacy = entry("f", legacy=True)
        lock = self.cache.locks_dir / f"{self.key}.lock"
        inode = lock.stat().st_ino
        with self.cache.key_lock("b" * 64, exclusive=True):
            dry = self.cache.enforce_retention(dry_run=True)
            self.assertEqual(dry["oversizeRecordsReclaimable"], 3)
            self.assertEqual(dry["oversizeRecordsRemoved"], 0)
            self.assertTrue(all(p.exists() for p in (self.record, locked, malformed, live, superseded, legacy)))
            wet = self.cache.enforce_retention()
        self.assertEqual(wet["oversizeRecordsRemoved"], 3)
        self.assertTrue(all(not p.exists() for p in (self.record, malformed, superseded)))
        self.assertTrue(all(p.exists() for p in (locked, live, legacy, meta_path)))
        self.assertEqual(lock.stat().st_ino, inode)


if __name__ == "__main__":
    unittest.main(verbosity=2)
