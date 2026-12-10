#!/usr/bin/env python3
"""Exercise the migration CLI with stores created by Codex 0.175.0."""

import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tarfile
import tempfile
import unittest
import uuid


AGENTCTL = Path(__file__).resolve().parents[1] / "agentctl"
CODEX = shutil.which("codex")


class NativeCodexStateTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        if CODEX is None or self.codex(self.root, "--version").strip() != "codex-cli 0.175.0":
            self.skipTest("Codex 0.175.0 is required")

    def codex(self, home, *arguments):
        env = {
            "PATH": os.environ["PATH"], "HOME": str(self.root),
            "CODEX_HOME": str(home), "CODEX_SQLITE_HOME": str(home), "TMPDIR": str(self.root),
        }
        return subprocess.run([CODEX, *arguments], cwd=self.root, env=env, check=True,
                              capture_output=True, text=True, timeout=20).stdout

    def state(self, *arguments, success=True):
        completed = subprocess.run([AGENTCTL, "state", *arguments, "--json"],
                                   check=False, capture_output=True, text=True, timeout=60)
        self.assertEqual(completed.returncode, 0 if success else 1, completed.stderr + completed.stdout)
        return json.loads(completed.stdout)

    def make_source(self, name, archived, thread=None, account_scoped=False, source_kind="cli", indexed_preview=None):
        home = self.root / name
        scope = "archived_sessions" if archived else "sessions/2025/01/03"
        directory = home / scope
        directory.mkdir(parents=True)
        thread = thread or str(uuid.uuid4())
        timestamp = "2025-01-03T12:00:00.000Z"
        rollout = directory / f"rollout-2025-01-03T12-00-00-{thread}.jsonl"
        text = f"{name} historical content mentions /workdir"
        metadata = {
            "id": thread, "session_id": thread, "timestamp": timestamp, "cwd": "/workdir",
            "originator": "codex_cli_rs", "cli_version": "0.175.0", "source": source_kind,
            "model_provider": "openai", "history_mode": "legacy",
        }
        if account_scoped:
            metadata.update(account_scoped=True, creator_user_id="fixture-user", creator_account_id="fixture-account")
        entries = [
            ("session_meta", metadata),
            ("event_msg", {"type": "turn_started", "turn_id": thread, "started_at": 1735905600}),
            ("response_item", {"type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]}),
            ("event_msg", {"type": "user_message", "message": text, "kind": "plain"}),
            ("event_msg", {"type": "turn_complete", "turn_id": thread, "completed_at": 1735905601}),
        ]
        rollout.write_text("".join(json.dumps({"type": kind, "payload": record, "timestamp": timestamp}) + "\n"
                                   for kind, record in entries))
        result = json.loads(self.codex(home, "migrate-rollouts", "--apply", "--json"))
        self.assertEqual([entry["status"] for entry in result["outcomes"]], ["migrated"])
        if indexed_preview is not None:
            with sqlite3.connect(home / "state_5.sqlite") as db:
                db.execute("UPDATE threads SET preview=? WHERE id=?", (indexed_preview, thread))
        if archived:
            try:
                zstd = ctypes.CDLL("libzstd.so.1")
            except OSError:
                zstd = None
            if zstd is not None:
                data = rollout.read_bytes()
                zstd.ZSTD_compressBound.argtypes = [ctypes.c_size_t]
                zstd.ZSTD_compressBound.restype = ctypes.c_size_t
                zstd.ZSTD_compress.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int]
                zstd.ZSTD_compress.restype = ctypes.c_size_t
                buffer = ctypes.create_string_buffer(zstd.ZSTD_compressBound(len(data)))
                size = zstd.ZSTD_compress(buffer, len(buffer), data, len(data), 3)
                self.assertLessEqual(size, len(buffer))
                compressed = rollout.with_suffix(".jsonl.zst")
                compressed.write_bytes(buffer.raw[:size])
                rollout.unlink()
                rollout = compressed
        bundle_name = name + ".tar"
        self.state("backup", "--source", home, "--original-codex-home", home, "--out", self.root / bundle_name)
        return rollout, {
            "id": name, "path": bundle_name,
            "path_mappings": [{"from": "/workdir", "to": "/mnt/" + name}],
        }

    def repack_bundle(self, extracted, output, member):
        manifest_path = extracted / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        data = (extracted / member).read_bytes()
        manifest["files"][member] = {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
        manifest_path.write_text(json.dumps(manifest))
        with tarfile.open(output, "w") as archive:
            for name in ("manifest.json", *manifest["files"]):
                archive.add(extracted / name, arcname=name, recursive=False)

    def test_multi_source_publication_and_native_verification(self):
        first, a = self.make_source("first", False, "018ccb8b-4560-7000-8000-000000000001",
                                    account_scoped=True, source_kind="exec")
        second, b = self.make_source("second", True, "018ccb8b-4560-7000-8000-000000000002")
        a["path_mappings"][0]["to"] = "/mnt/project"
        a["path_mappings"].append({"from": "/", "to": "/mnt/other"})
        b["path_mappings"][0]["to"] = "/mnt/project/docs"
        hashes = {file.name: hashlib.sha256(file.read_bytes()).digest() for file in (first, second)}
        manifest = self.root / "migration.json"
        config = {
            "schema_version": 1, "runtime": "codex",
            "target": {"base": "empty", "output": "target", "codex_version": "0.175.0",
                       "guest_codex_home": "/home/coder/.codex"},
            "sources": [a, b],
        }
        manifest.write_text(json.dumps(config))
        plan = self.root / "plan.json"
        planned = self.state("migrate", "plan", "--manifest", manifest, "--out", plan)["expected"]
        self.assertEqual(planned["threads"], 2)
        self.assertEqual(planned["account_scoped_threads"], 1)
        self.assertEqual(planned["mapping_summary"], [
            {"id": "first", "mappings": [
                {"from": "/workdir", "to": "/mnt/project", "threads": 1, "archived_threads": 0, "project_roots": 0},
                {"from": "/", "to": "/mnt/other", "threads": 0, "archived_threads": 0, "project_roots": 0},
            ]},
            {"id": "second", "mappings": [
                {"from": "/workdir", "to": "/mnt/project/docs", "threads": 1, "archived_threads": 1, "project_roots": 0},
            ]},
        ])
        dry_run = self.state("migrate", "apply", "--plan", plan, "--dry-run")
        self.assertEqual(dry_run["mapping_summary"], planned["mapping_summary"])
        self.assertFalse((self.root / "target").exists())
        self.state("migrate", "apply", "--plan", plan)
        result = self.state("migrate", "verify", "--plan", plan, "--native", "--codex-bin", CODEX)
        self.assertEqual(result["verification"], "native")
        self.assertEqual(result["native_threads_verified"], 2)
        self.assertEqual(result["native_listed_threads"], 2)
        self.assertEqual(result["native_indexed_unlisted_threads"], 0)
        self.assertEqual(result["native_signed_out_list_threads"], 0)
        old_plan = self.root / "old-plan.json"
        old_data = json.loads(plan.read_text())
        old_data["output"] = "old-target/codex-state.tar"
        old_data["expected"].pop("mapping_summary")
        old_data["expected"].pop("account_scoped_threads")
        old_plan.write_text(json.dumps(old_data))
        self.state("migrate", "apply", "--plan", old_plan)
        old_result = self.state("migrate", "verify", "--plan", old_plan, "--native", "--codex-bin", CODEX)
        self.assertEqual(old_result["native_threads_verified"], 2)
        output = self.root / "extracted"
        self.state("extract", "--archive", result["bundle"], "--out", output)
        observed = {file.name: hashlib.sha256(file.read_bytes()).digest() for file in output.rglob("rollout-*")}
        self.assertEqual(observed, hashes)
        self.assertEqual({file.name: hashlib.sha256(file.read_bytes()).digest() for file in (first, second)}, hashes)
        moved = self.root / "moved"
        moved.mkdir()
        for path in (plan, self.root / a["path"], self.root / b["path"]):
            shutil.copyfile(path, moved / path.name)
        bundle = moved / "target/codex-state.tar"
        bundle.parent.mkdir()
        database = "sqlite/state_5.sqlite"
        original = hashlib.sha256((output / database).read_bytes()).digest()
        with sqlite3.connect(output / database) as db:
            self.assertEqual(db.execute(
                "SELECT t.cwd, r.path FROM threads t JOIN project_roots r USING (project_id) ORDER BY t.id"
            ).fetchall(), [("/mnt/project", "/mnt/project"), ("/mnt/project/docs", "/mnt/project/docs")])
            db.execute("PRAGMA page_size=8192")
            db.execute("VACUUM")
        self.assertNotEqual(hashlib.sha256((output / database).read_bytes()).digest(), original)
        self.repack_bundle(output, bundle, database)
        portable = self.state("migrate", "verify", "--plan", moved / plan.name, "--native", "--codex-bin", CODEX)
        self.assertEqual(portable["native_threads_verified"], 2)
        restore_input = moved / "restore.tar"
        self.state("migrate", "prepare-restore", "--plan", moved / plan.name, "--out", restore_input)
        with tarfile.open(restore_input) as archive:
            self.assertEqual(archive.extractfile(".codex/state_5.sqlite").read(), (output / database).read_bytes())
        with sqlite3.connect(output / database) as db:
            db.execute("UPDATE threads SET cwd='/different/project'")
        self.repack_bundle(output, bundle, database)
        failure = self.state("migrate", "verify", "--plan", moved / plan.name, success=False)
        self.assertIn("differs from the verified migration", failure["error"])
        with sqlite3.connect(output / database) as db:
            db.execute("UPDATE backfill_state SET status='pending'")
        self.repack_bundle(output, bundle, database)
        failure = self.state("migrate", "verify", "--plan", moved / plan.name, success=False)
        self.assertIn("metadata backfill", failure["error"])
        with sqlite3.connect(output / database) as db:
            db.execute("UPDATE backfill_state SET status='complete'")
            db.execute("CREATE TABLE vendor_history_extra(content TEXT NOT NULL)")
            db.execute("INSERT INTO vendor_history_extra VALUES ('unsupported fixture')")
        self.repack_bundle(output, bundle, database)
        failure = self.state("migrate", "verify", "--plan", moved / plan.name, success=False)
        self.assertIn("verified Codex 0.175.0 core SQLite schemas", failure["error"])
        config["sources"] = [a, {**a, "id": "duplicate"}]
        manifest.write_text(json.dumps(config))
        failure = self.state("migrate", "plan", "--manifest", manifest, "--out", self.root / "bad-plan.json", success=False)
        self.assertIn("UUID collision", failure["error"])
        config["sources"] = [{**a, "path_mappings": [{"from": "/workdir-old", "to": "/mnt/other"}]}]
        manifest.write_text(json.dumps(config))
        failure = self.state("migrate", "plan", "--manifest", manifest, "--out", self.root / "bad-plan.json", success=False)
        self.assertEqual(failure["error"], "Source first: A thread cwd or project root has no source-specific path mapping")


    def test_native_history_verification_reports_indexed_unlisted_threads(self):
        _, source = self.make_source("without-preview", False, indexed_preview="")
        manifest = self.root / "migration.json"
        manifest.write_text(json.dumps({
            "schema_version": 1, "runtime": "codex", "sources": [source],
            "target": {"base": "empty", "output": "target", "codex_version": "0.175.0",
                       "guest_codex_home": "/home/coder/.codex"},
        }))
        plan = self.root / "plan.json"
        self.state("migrate", "plan", "--manifest", manifest, "--out", plan)
        self.state("migrate", "apply", "--plan", plan)

        structural = self.state("migrate", "verify", "--plan", plan)
        self.assertTrue(structural["verified"])
        self.assertEqual(structural["verification"], "structural")
        prepared = self.state("migrate", "prepare-restore", "--plan", plan, "--out", self.root / "restore.tar")
        self.assertEqual(prepared["verification"], "structural")
        self.assertNotIn("native_threads_verified", prepared)

        result = self.state("migrate", "verify", "--plan", plan, "--native", "--codex-bin", CODEX)
        self.assertEqual(result["verification"], "native")
        self.assertEqual(result["native_threads_verified"], 1)
        self.assertEqual(result["native_listed_threads"], 0)
        self.assertEqual(result["native_indexed_unlisted_threads"], 1)
        self.assertEqual(result["native_signed_out_list_threads"], 1)


if __name__ == "__main__":
    unittest.main()
