#!/usr/bin/env python3
"""Exercise the migration CLI with isolated stores created by supported Codex releases."""

import ctypes
from ctypes.util import find_library
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import unittest
import uuid


AGENTCTL = Path(__file__).resolve().parents[1] / "agentctl"
sys.path.insert(0, str(AGENTCTL.parent / "runtimes"))
from codex_state_native import app_server, list_native_threads, rebase_for_read

CODEX = shutil.which("codex")


class NativeCodexStateTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.version = self.codex(self.root, "--version").strip().removeprefix("codex-cli ") if CODEX else None
        if self.version not in ("0.175.0", "0.179.0", "0.180.0"):
            self.skipTest("Codex 0.175.0, 0.179.0 or 0.180.0 is required")

    def codex(self, home, *arguments):
        env = {
            "PATH": os.environ["PATH"], "HOME": str(self.root),
            "CODEX_HOME": str(home), "CODEX_SQLITE_HOME": str(home), "TMPDIR": str(self.root),
        }
        return subprocess.run([CODEX, *arguments], cwd=self.root, env=env, check=True,
                              capture_output=True, text=True, timeout=20).stdout

    def state(self, *arguments, success=True):
        env = {"PATH": os.environ["PATH"], "HOME": str(self.root), "TMPDIR": str(self.root)}
        completed = subprocess.run([AGENTCTL, "state", *arguments, "--json"], env=env,
                                   check=False, capture_output=True, text=True, timeout=60)
        self.assertEqual(completed.returncode, 0 if success else 1, completed.stderr + completed.stdout)
        return json.loads(completed.stdout)

    def write_rollout(self, name, archived, thread, account_scoped, source_kind, producer, cwd):
        home = self.root / name
        scope = "archived_sessions" if archived else "sessions/2025/01/03"
        directory = home / scope
        directory.mkdir(parents=True, exist_ok=True)
        timestamp = "2025-01-03T12:00:00.000Z"
        rollout = directory / f"rollout-2025-01-03T12-00-00-{thread}.jsonl"
        text = f"{name} historical content mentions /workdir"
        metadata = {
            "id": thread, "session_id": thread, "timestamp": timestamp, "cwd": cwd,
            "originator": "codex_cli_rs", "cli_version": producer or self.version, "source": source_kind,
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
        return rollout

    def make_source(self, name, archived, thread=None, account_scoped=False, source_kind="cli", indexed_preview=None,
                    producer=None, cwd="/workdir", mixed=False):
        home = self.root / name
        thread = thread or str(uuid.uuid4())
        rollout = self.write_rollout(name, archived, thread, account_scoped, source_kind, producer, cwd)
        result = json.loads(self.codex(home, "migrate-rollouts", "--apply", "--json"))
        self.assertEqual([entry["status"] for entry in result["outcomes"]], ["migrated"])
        if mixed:
            legacy = str(uuid.uuid4())
            self.write_rollout(name, True, legacy, True, "cli", "0.179.0", "/workdir/old-worktree")
            # Index an archived legacy rollout without converting it.
            stage = self.root / "index"
            stage.mkdir()
            (stage / "codex").symlink_to(home)
            (stage / "sqlite").symlink_to(home)
            with app_server(CODEX, stage) as call:
                result = call("thread/read", {"threadId": legacy, "includeTurns": True})["thread"]
                self.assertTrue(result["turns"][0]["items"])
            (home / "attachments").mkdir()
            (home / "attachments" / "fixture.bin").write_bytes(b"synthetic\x00attachment")
        if indexed_preview is not None:
            with sqlite3.connect(home / "state_5.sqlite") as db:
                db.execute("UPDATE threads SET preview=? WHERE id=?", (indexed_preview, thread))
        if archived:
            try:
                library = find_library("zstd")
                zstd = ctypes.CDLL(library) if library else None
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
            "target": {"base": "empty", "output": "target", "codex_version": self.version,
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
        self.assertIn(f"verified Codex {self.version} core SQLite schemas", failure["error"])
        config["sources"] = [a, {**a, "id": "duplicate"}]
        manifest.write_text(json.dumps(config))
        failure = self.state("migrate", "plan", "--manifest", manifest, "--out", self.root / "bad-plan.json", success=False)
        self.assertIn("UUID collision", failure["error"])
        config["sources"] = [{**a, "path_mappings": [{"from": "/workdir-old", "to": "/mnt/other"}]}]
        manifest.write_text(json.dumps(config))
        failure = self.state("migrate", "plan", "--manifest", manifest, "--out", self.root / "bad-plan.json", success=False)
        self.assertEqual(failure["error"], "Source first: A thread cwd or project root has no source-specific path mapping")


    def restore_fixture(self, archive, guest):
        guest.mkdir()
        if sys.platform != "linux":
            # The guest script uses Linux utilities. Test the prepared archive
            # and native reads directly on other hosts.
            with tarfile.open(archive) as stream:
                stream.extractall(guest, filter="data")
            return
        tools = self.root / "tools"
        tools.mkdir()
        (tools / "codex").symlink_to(CODEX)
        # Isolate the writer check from unrelated processes on the test machine.
        (tools / "pgrep").write_text("#!/bin/sh\nexit 1\n")
        (tools / "pgrep").chmod(0o700)
        # A real container's home is outside its system temporary directory.
        # Codex skips helper alias creation when the home is inside TMPDIR.
        temporary = guest / "tmp"
        temporary.mkdir()
        home = guest / ".codex"
        home.mkdir()
        (home / "AGENTS.md").symlink_to("/etc/agentctl/image.md")
        (home / "config.toml").write_text("")
        env = {"PATH": str(tools) + os.pathsep + os.environ["PATH"], "HOME": str(guest), "TMPDIR": str(temporary),
               "CODEX_HOME": str(home), "CODEX_SQLITE_HOME": str(home),
               "AGENTCTL_TOOLS_BIN_DIR": str(tools),
               "AGENTCTL_RUNTIME_REGISTRY_DIR": str(AGENTCTL.parent / "runtimes.d")}
        command = ["bash", AGENTCTL.parent / "agent.sh", "state", "import", "--codex-history"]
        result = subprocess.run(command, env=env, input=archive.read_bytes(), capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((home / "tmp").exists())
        self.assertTrue((home / "AGENTS.md").is_symlink())
        self.assertEqual((home / "config.toml").read_text(), "")

    def test_mixed_history_restore_and_resume(self):
        if self.version == "0.175.0":
            self.skipTest("Mixed history requires the migration 11 pair")
        _, a = self.make_source("first", False, producer="0.180.0", mixed=True)
        compressed, b = self.make_source("second", True, producer="0.179.0")
        self.assertEqual(compressed.suffix, ".zst", "Install libzstd for the compressed migration fixture")
        a["path_mappings"].append({"from": "/workdir/old-worktree", "to": "/mnt/first"})
        manifest = self.root / "migration.json"
        config = {
            "schema_version": 1, "runtime": "codex", "sources": [a, b],
            "target": {"base": "empty", "output": "target", "codex_version": self.version,
                       "guest_codex_home": "/home/coder/.codex"},
        }
        manifest.write_text(json.dumps(config))
        plan = self.root / "plan.json"
        for source in (a, b):
            report = self.state("inspect", "--source", self.root / source["path"])
            self.assertIsNone(report["source"]["codex_version"])
        source_hashes = {path: hashlib.sha256(path.read_bytes()).digest() for path in self.root.glob("*.tar")}
        planned = self.state("migrate", "plan", "--manifest", manifest, "--out", plan)["expected"]
        self.assertEqual(planned["threads"], 3)
        self.assertEqual(planned["account_scoped_threads"], 1)
        self.assertEqual([row["threads"] for row in planned["mapping_summary"][0]["mappings"]], [1, 1])
        self.state("migrate", "apply", "--plan", plan, "--dry-run")
        self.state("migrate", "apply", "--plan", plan)
        verified = self.state("migrate", "verify", "--plan", plan, "--native", "--codex-bin", CODEX)
        self.assertEqual(verified["native_threads_verified"], 3)
        self.assertEqual(verified["native_listed_threads"], 3)
        self.assertEqual(verified["native_signed_out_list_threads"], 1)
        restore = self.root / "restore.tar"
        self.state("migrate", "prepare-restore", "--plan", plan, "--out", restore)
        guest = self.root / "guest"
        self.restore_fixture(restore, guest)
        home = guest / ".codex"
        for source in (self.root / "first", self.root / "second"):
            for original in source.rglob("rollout-*.jsonl*"):
                self.assertEqual((home / original.relative_to(source)).read_bytes(), original.read_bytes())
        self.assertEqual((home / "attachments/fixture.bin").read_bytes(), b"synthetic\x00attachment")
        for path, digest in source_hashes.items():
            self.assertEqual(hashlib.sha256(path.read_bytes()).digest(), digest)
        with closing(sqlite3.connect(home / "state_5.sqlite")) as db:
            rows = db.execute("SELECT id, cwd, archived, history_mode, cli_version FROM threads ORDER BY cwd, archived").fetchall()
            self.assertEqual([row[1:] for row in rows], [
                ("/mnt/first", 0, "paginated", "0.180.0"),
                ("/mnt/first", 1, "legacy", "0.179.0"),
                ("/mnt/second", 1, "paginated", "0.179.0"),
            ])
            self.assertEqual(db.execute("SELECT count(*) FROM projects").fetchone()[0], 2)
        with closing(sqlite3.connect(home / "thread_history_1.sqlite")) as db:
            for source in ("first", "second"):
                with closing(sqlite3.connect(self.root / source / "thread_history_1.sqlite")) as original:
                    for table in ("thread_turns", "thread_items", "thread_history_projection_state"):
                        self.assertLessEqual(set(original.execute(f"SELECT * FROM {table}")),
                                             set(db.execute(f"SELECT * FROM {table}")))
        # Only the disposable copy needs its absolute Codex root adjusted for this host.
        (guest / "codex").symlink_to(home)
        (guest / "sqlite").symlink_to(home)
        rebase_for_read(guest, "/home/coder/.codex")
        with app_server(CODEX, guest) as call:
            self.assertEqual(set(list_native_threads(call)), {(tid, bool(archived)) for tid, _, archived, _, _ in rows})
            for tid, cwd, archived, _, _ in rows:
                thread = call("thread/read", {"threadId": tid, "includeTurns": True})["thread"]
                self.assertEqual(thread["cwd"], cwd)
                self.assertIn("historical content mentions /workdir", json.dumps(thread["turns"]))
                if archived:
                    call("thread/unarchive", {"threadId": tid})
                resumed = call("thread/resume", {"threadId": tid, "cwd": cwd})["thread"]
                self.assertEqual((resumed["id"], resumed["cwd"]), (tid, cwd))

    def test_fork_keeps_inherited_prefix(self):
        if self.version == "0.175.0":
            self.skipTest("This fixture exercises the migration 11 pair")
        parent, source = self.make_source("parent", False)
        home = self.root / "parent"
        stage = self.root / "fork"
        stage.mkdir()
        (stage / "codex").symlink_to(home)
        (stage / "sqlite").symlink_to(home)
        parent_id = json.loads(parent.read_text().splitlines()[0])["payload"]["id"]
        with app_server(CODEX, stage) as call:
            child = call("thread/fork", {"threadId": parent_id, "cwd": "/workdir"})["thread"]
            leaf = call("thread/fork", {"threadId": child["id"], "cwd": "/workdir"})["thread"]
            for ancestor in (parent_id, child["id"]):
                call("thread/archive", {"threadId": ancestor})
        archived = home / "archived_sessions"
        rollouts = [archived / parent.name, archived / Path(child["path"]).name, Path(leaf["path"])]
        for ancestor, descendant in zip(rollouts, rollouts[1:]):
            header = json.loads(descendant.read_text().splitlines()[0])["payload"]
            ancestor_header = json.loads(ancestor.read_text().splitlines()[0])["payload"]
            self.assertEqual(header["history_base"]["thread_id"], ancestor_header["id"])
            self.assertEqual(header["history_base"]["end_byte_offset"], ancestor.stat().st_size)
        source["path"] = "fork.tar"
        self.state("backup", "--source", home, "--original-codex-home", home, "--out", self.root / "fork.tar")
        manifest = self.root / "migration.json"
        manifest.write_text(json.dumps({
            "schema_version": 1, "runtime": "codex", "sources": [source],
            "target": {"base": "empty", "output": "target", "codex_version": self.version,
                       "guest_codex_home": "/home/coder/.codex"},
        }))
        plan = self.root / "plan.json"
        self.state("migrate", "plan", "--manifest", manifest, "--out", plan)
        self.state("migrate", "apply", "--plan", plan)
        result = self.state("migrate", "verify", "--plan", plan, "--native", "--codex-bin", CODEX)
        self.assertEqual(result["native_threads_verified"], 3)
        with tarfile.open(result["bundle"]) as archive:
            for rollout in rollouts:
                self.assertEqual(archive.extractfile("codex/" + str(rollout.relative_to(home))).read(), rollout.read_bytes())

        restore = self.root / "restore.tar"
        self.state("migrate", "prepare-restore", "--plan", plan, "--out", restore)
        guest = self.root / "guest"
        self.restore_fixture(restore, guest)
        (guest / "codex").symlink_to(guest / ".codex")
        (guest / "sqlite").symlink_to(guest / ".codex")
        rebase_for_read(guest, "/home/coder/.codex")
        with app_server(CODEX, guest) as call:
            self.assertEqual(set(list_native_threads(call)), {
                (parent_id, True), (child["id"], True), (leaf["id"], False),
            })
            for tid in (parent_id, child["id"], leaf["id"]):
                thread = call("thread/read", {"threadId": tid, "includeTurns": True})["thread"]
                self.assertEqual(thread["cwd"], "/mnt/parent")
                self.assertIn("parent historical content", json.dumps(thread["turns"]))
        with app_server(CODEX, guest) as call:
            resumed = call("thread/resume", {"threadId": leaf["id"], "cwd": "/mnt/parent"})["thread"]
            self.assertEqual((resumed["id"], resumed["cwd"]), (leaf["id"], "/mnt/parent"))
            self.assertIn("parent historical content", json.dumps(resumed["turns"]))

    def test_rejects_wrong_version_and_unverified_history(self):
        _, source = self.make_source("source", False, mixed=self.version != "0.175.0")
        manifest = self.root / "migration.json"
        config = {
            "schema_version": 1, "runtime": "codex", "sources": [source],
            "target": {"base": "empty", "output": "target", "codex_version": self.version,
                       "guest_codex_home": "/home/coder/.codex"},
        }
        plan = self.root / "plan.json"
        for version, error in (("0.178.0", "Target Codex version"),
                               ("0.175.0" if self.version != "0.175.0" else "0.180.0", "core SQLite schemas")):
            config["target"]["codex_version"] = version
            manifest.write_text(json.dumps(config))
            result = self.state("migrate", "plan", "--manifest", manifest, "--out", plan, success=False)
            self.assertIn(error, result["error"])
            self.assertFalse(plan.exists())
        config["target"]["codex_version"] = self.version
        manifest.write_text(json.dumps(config))
        self.state("migrate", "plan", "--manifest", manifest, "--out", plan)
        self.state("migrate", "apply", "--plan", plan)
        wrong = self.root / "wrong"
        wrong.write_text("#!/bin/sh\necho codex-cli " + ("0.179.0" if self.version == "0.180.0" else "0.180.0") + "\n")
        wrong.chmod(0o700)
        result = self.state("migrate", "verify", "--plan", plan, "--native", "--codex-bin", wrong, success=False)
        self.assertIn(f"requires Codex {self.version}", result["error"])
        extracted = self.root / "changed"
        self.state("extract", "--archive", self.root / source["path"], "--out", extracted)
        member = "sqlite/thread_history_1.sqlite"
        with sqlite3.connect(extracted / member) as db:
            db.execute("UPDATE thread_history_projection_state SET next_rollout_byte_offset = 1")
        self.repack_bundle(extracted, self.root / source["path"], member)
        result = self.state("migrate", "plan", "--manifest", manifest, "--out", self.root / "bad.json", success=False)
        self.assertIn("projection byte boundary", result["error"])
        with sqlite3.connect(extracted / member) as db:
            db.execute("DELETE FROM thread_history_projection_state")
        self.repack_bundle(extracted, self.root / source["path"], member)
        result = self.state("migrate", "plan", "--manifest", manifest, "--out", self.root / "bad.json", success=False)
        self.assertIn("pagination_projection_missing", result["error"])
        with sqlite3.connect(extracted / member) as db:
            db.execute("UPDATE _sqlx_migrations SET checksum = X'00' WHERE version = 1")
        self.repack_bundle(extracted, self.root / source["path"], member)
        result = self.state("migrate", "plan", "--manifest", manifest, "--out", self.root / "bad.json", success=False)
        self.assertIn("core SQLite schemas", result["error"])

    def test_native_history_verification_reports_indexed_unlisted_threads(self):
        _, source = self.make_source("without-preview", False, indexed_preview="")
        manifest = self.root / "migration.json"
        manifest.write_text(json.dumps({
            "schema_version": 1, "runtime": "codex", "sources": [source],
            "target": {"base": "empty", "output": "target", "codex_version": self.version,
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
