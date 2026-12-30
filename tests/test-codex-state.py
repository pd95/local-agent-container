#!/usr/bin/env python3
"""Exercise the host state CLI with disposable Codex homes."""

import hashlib
import io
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


AGENTCTL = Path(__file__).resolve().parents[1] / "agentctl"
THREAD = "fixture-thread"


def rollout_header(**metadata):
    return json.dumps({"type": "session_meta", "payload": metadata}, separators=(",", ":")).encode() + b"\n"


def raw_zstd_frame(data):
    # Single-segment frame with raw blocks. The descriptor determines the
    # width of the uncompressed-content-size field.
    size = len(data)
    descriptor, size_width = (b"\x20", 1) if size < 256 else (b"\xa0", 4)
    frame = bytearray(b"\x28\xb5\x2f\xfd" + descriptor + size.to_bytes(size_width, "little"))
    block_size = 128 * 1024
    for offset in range(0, size, block_size):
        block = data[offset:offset + block_size]
        last = offset + len(block) == size
        frame.extend(((len(block) << 3) | last).to_bytes(3, "little"))
        frame.extend(block)
    return bytes(frame)


class CodexStateTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.home = self.root / "codex"
        self.sqlite = self.root / "sqlite"
        self.sqlite.mkdir()
        self.relative = "sessions/2025/01/03/rollout-2025-01-03T12-00-00-fixture.jsonl"
        rollout = self.home / (self.relative + ".zst")
        rollout.parent.mkdir(parents=True)
        self.rollout_bytes = raw_zstd_frame(rollout_header(id=THREAD, history_mode="paginated"))
        rollout.write_bytes(self.rollout_bytes)
        (self.home / "config.toml").write_text("sqlite_home = " + json.dumps(str(self.sqlite)))
        (self.home / "auth.json").write_text('{"token":"fixture-credential"}')
        attachment = self.home / "attachments" / "fixture"
        attachment.mkdir(parents=True)
        (attachment / "plan.txt").write_text("attachment fixture")
        state = sqlite3.connect(self.sqlite / "state_5.sqlite")
        self.addCleanup(state.close)
        state.execute("PRAGMA journal_mode=WAL")
        state.execute("PRAGMA wal_autocheckpoint=0")
        state.execute("CREATE TABLE threads(id TEXT, rollout_path TEXT, cwd TEXT, archived INTEGER, history_mode TEXT, cli_version TEXT)")
        state.execute("INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?)",
                      (THREAD, str(self.home / self.relative), "/private/fixture-project", 0, "paginated", "0.175.0"))
        state.execute("CREATE TABLE project_roots(path TEXT)")
        state.execute("INSERT INTO project_roots VALUES ('/private/fixture-root-without-threads')")
        state.commit()
        with sqlite3.connect(self.sqlite / "thread_history_1.sqlite") as history:
            history.execute("CREATE TABLE thread_history_projection_state(thread_id TEXT)")
            history.execute("INSERT INTO thread_history_projection_state VALUES (?)", (THREAD,))

    def cli(self, *arguments, success=True):
        completed = subprocess.run(
            [AGENTCTL, "state", *arguments, "--json"],
            env={key: value for key, value in os.environ.items() if key != "CODEX_SQLITE_HOME"},
            text=True, capture_output=True, check=False, timeout=20,
        )
        self.assertEqual(completed.returncode, 0 if success else 1, completed.stderr + completed.stdout)
        return json.loads(completed.stdout)

    def test_inspector_uses_split_sqlite_wal_and_redacts_paths(self):
        wal = self.sqlite / "state_5.sqlite-wal"
        digest = hashlib.sha256(wal.read_bytes()).digest()
        report = self.cli("inspect", "--codex-home", self.home)
        self.assertTrue(report["source"]["split_sqlite_home"])
        self.assertEqual(report["source"]["sqlite_journal_bytes"]["state_5.sqlite-wal"], wal.stat().st_size)
        self.assertEqual(report["threads"]["producer_versions"], {"0.175.0": 1})
        self.assertEqual(report["threads"]["groups"], [{"mode": "paginated", "archived": False, "count": 1}])
        self.assertEqual(report["rollouts"]["sessions"], {"plain": 0, "zstd": 1})
        self.assertNotIn("/private/", json.dumps(report))
        self.assertNotIn("fixture-credential", json.dumps(report))
        self.assertEqual(hashlib.sha256(wal.read_bytes()).digest(), digest)
        with_paths = self.cli("inspect", "--codex-home", self.home, "--show-paths")
        self.assertEqual(with_paths["threads"]["working_directories"], ["/private/fixture-project"])
        self.assertEqual(with_paths["threads"]["working_directory_counts"], [
            {"path": "/private/fixture-project", "threads": 1, "archived_threads": 0},
        ])
        self.assertEqual(with_paths["threads"]["project_root_paths"], ["/private/fixture-root-without-threads"])

    def test_inspector_waits_for_nonblocking_stdout(self):
        read_fd, write_fd = os.pipe()
        with os.fdopen(read_fd, "rb") as reader, os.fdopen(write_fd, "wb") as writer:
            os.set_blocking(write_fd, False)
            padding = 0
            for chunk in (b"x" * 4096, b"x"):
                while True:
                    try:
                        padding += os.write(write_fd, chunk)
                    except BlockingIOError:
                        break
            with subprocess.Popen(
                [AGENTCTL, "state", "inspect", "--codex-home", self.home, "--sqlite-home", self.sqlite, "--json"],
                stdout=writer, stderr=subprocess.PIPE,
            ) as process:
                with self.assertRaises(subprocess.TimeoutExpired):
                    process.wait(timeout=1)
                remained_nonblocking = not os.get_blocking(write_fd)
                writer.close()
                output = reader.read()
                _, errors = process.communicate(timeout=20)
        self.assertTrue(remained_nonblocking)
        self.assertEqual(process.returncode, 0, errors)
        self.assertEqual(errors, b"")
        self.assertEqual(json.loads(output[padding:])["threads"]["count"], 1)

    def test_capture_extract_and_verify_preserve_payload_and_fold_wal(self):
        bundle, extracted = self.root / "capture.tar", self.root / "extracted"
        self.cli("backup", "--codex-home", self.home, "--out", bundle)
        self.assertEqual(bundle.stat().st_mode & 0o777, 0o600)
        with tarfile.open(bundle) as archive:
            members = archive.getnames()
            self.assertIn("codex/attachments/fixture/plan.txt", members)
            self.assertFalse(any(name.endswith(("-wal", "-shm", "auth.json", "config.toml")) for name in members))
        self.cli("extract", "--archive", bundle, "--out", extracted)
        rollout = extracted / "codex" / (self.relative + ".zst")
        self.assertEqual(rollout.read_bytes(), self.rollout_bytes)
        with sqlite3.connect(extracted / "sqlite" / "state_5.sqlite") as state:
            self.assertEqual(state.execute("SELECT id FROM threads").fetchone(), (THREAD,))
        self.assertEqual(self.cli("inspect", "--source", bundle)["diagnostics"], [])
        self.assertEqual(self.cli("inspect", "--source", extracted)["threads"]["count"], 1)
        rollout.write_bytes(b"x" * len(self.rollout_bytes))
        self.assertIn("checksum", self.cli("inspect", "--source", extracted, success=False)["error"])

    def test_extracted_bundle_rejects_entries_outside_its_inventory(self):
        bundle, extracted = self.root / "capture.tar", self.root / "extracted"
        self.cli("backup", "--codex-home", self.home, "--out", bundle)
        self.cli("extract", "--archive", bundle, "--out", extracted)
        sqlite = extracted / "sqlite"
        extra = sqlite / "logs_2.sqlite"
        extra.touch()
        result = self.cli("inspect", "--source", extracted, success=False)
        self.assertIn("inventory", result["error"])
        extra.unlink()
        old_location = extracted / "original-sqlite"
        sqlite.rename(old_location)
        sqlite.symlink_to(old_location, target_is_directory=True)
        result = self.cli("inspect", "--source", extracted, success=False)
        self.assertIn("symbolic link", result["error"])

    def test_incomplete_capture_does_not_publish_output(self):
        (self.sqlite / "thread_history_1.sqlite").unlink()
        destination = self.root / "incomplete.tar"
        self.cli("backup", "--codex-home", self.home, "--out", destination, success=False)
        self.assertFalse(destination.exists())

    def test_missing_inherited_compressed_rollout_blocks_capture(self):
        rollout = self.home / (self.relative + ".zst")
        base_id = "018ccb8b-4560-7000-8000-000000000001"
        base_header = rollout_header(id=base_id, history_mode="paginated")
        rollout.write_bytes(raw_zstd_frame(rollout_header(id=THREAD, history_mode="paginated", history_base={
            "thread_id": base_id,
            "end_ordinal_exclusive": 1,
            "end_byte_offset": len(base_header),
        })))
        report = self.cli("inspect", "--codex-home", self.home)
        self.assertIn("inherited_rollout_missing", {item["code"] for item in report["diagnostics"]})
        destination = self.root / "incomplete.tar"
        result = self.cli("backup", "--codex-home", self.home, "--out", destination, success=False)
        self.assertIn("inherited_rollout_missing", result["error"])
        self.assertFalse(destination.exists())
        base = rollout.with_name(f"rollout-2025-01-03T12-00-00-{base_id}.jsonl.zst")
        base.write_bytes(raw_zstd_frame(base_header))
        self.assertEqual(self.cli("inspect", "--codex-home", self.home)["diagnostics"], [])
        self.cli("backup", "--codex-home", self.home, "--out", destination)

    def test_capture_rejects_compressed_data_truncated_after_its_header(self):
        rollout = self.home / (self.relative + ".zst")
        event = b'{"type":"event_msg","payload":{"synthetic":"' + b"x" * (200 * 1024) + b'"}}\n'
        full = raw_zstd_frame(rollout_header(id=THREAD, history_mode="paginated") + event)
        rollout.write_bytes(full[:-1000])
        destination = self.root / "broken.tar"
        result = self.cli("backup", "--codex-home", self.home, "--out", destination, success=False)
        self.assertIn("rollout_stream_unreadable", result["error"])
        self.assertFalse(destination.exists())
        rollout.write_bytes(full)
        self.cli("backup", "--codex-home", self.home, "--out", destination)

    def test_scope_warning_checks_original_header_after_revert(self):
        old_rollout = self.home / (self.relative + ".zst")
        old_rollout.unlink()
        logical = "018ccb8b-4560-7000-8000-000000000001"
        physical = "018ccb8b-4560-7000-8000-000000000002"
        prefix = "rollout-2025-01-03T12-00-00-"
        original = old_rollout.with_name(f"{prefix}{logical}.jsonl.zst")
        selected = old_rollout.with_name(f"{prefix}{logical}_{physical}.jsonl.zst")
        selected.write_bytes(raw_zstd_frame(rollout_header(id=logical, history_mode="paginated")))
        with sqlite3.connect(self.sqlite / "state_5.sqlite") as db:
            db.execute("UPDATE threads SET id=?, rollout_path=?", (logical, str(selected.with_suffix(""))))
        with sqlite3.connect(self.sqlite / "thread_history_1.sqlite") as db:
            db.execute("UPDATE thread_history_projection_state SET thread_id=?", (physical,))
        for creator, code, severity in (
            ("fixture-user", "resume_picker_requires_matching_account", "warning"),
            (None, "resume_picker_account_scope_without_creator", "info"),
        ):
            with self.subTest(creator=creator):
                original.write_bytes(raw_zstd_frame(rollout_header(
                    id=logical, history_mode="paginated", account_scoped=True, creator_user_id=creator,
                )))
                report = self.cli("inspect", "--codex-home", self.home)
                self.assertEqual(report["diagnostics"], [{"code": code, "severity": severity, "count": 1}])

    def test_implicit_homes_never_follow_state_links(self):
        for layout in ("home/coder/.codex", ".codex", "codex"):
            with self.subTest(layout=layout):
                source = self.root / "extracted-source"
                link = source / layout
                link.parent.mkdir(parents=True, exist_ok=True)
                link.symlink_to(self.home, target_is_directory=True)
                result = self.cli("inspect", "--source", source, success=False)
                self.assertIn("symbolic link", result["error"])
                if layout == ".codex":
                    result = self.cli("inspect", "--mounted-home", source, success=False)
                    self.assertIn("symbolic link", result["error"])
                link.unlink()

    @unittest.skipUnless(sys.platform == "linux", "Guest restore uses Linux utilities")
    def test_restore_preserves_a_write_just_before_publication(self):
        target = self.root / "target"
        home = target / ".codex"
        home.mkdir(parents=True)
        marker = home / "target-owned"
        marker.write_text("old")
        marker.chmod(0o640)
        instructions = home / "AGENTS.md"
        instructions.symlink_to("/etc/agentctl/image.md")
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        programs = {
            "codex": '''set -eu
mkdir -p "${CODEX_HOME:-$HOME/.codex}/tmp/arg0-linux"
touch "${CODEX_HOME:-$HOME/.codex}/tmp/arg0-linux/probe"
if [ "${FIXTURE_WRITE:-}" = yes ]; then
  printf concurrent >"$FIXTURE_CODEX_HOME/tmp/independent"
fi
printf "%s\\n" "codex-cli 0.175.0"''',
            "pgrep": "exit 1",
            "mv": '''if [ "${FIXTURE_RACE:-}" = yes ] && [ "${1:-}" = -T ] && [ "${3:-}" = "$FIXTURE_CODEX_HOME" ]; then
  printf concurrent >"$FIXTURE_CODEX_HOME/target-owned"
fi
exec "$FIXTURE_MV" "$@"''',
        }
        for name, script in programs.items():
            file = bin_dir / name
            file.write_text("#!/bin/sh\n" + script + "\n")
            file.chmod(0o755)
        members = {
            "agentctl-codex.version": b"0.175.0\n",
            ".codex/state_5.sqlite": b"fixture-state",
            ".codex/thread_history_1.sqlite": b"fixture-history",
        }
        def archive_bytes(files, *, checksum_version=True):
            checksums = "".join(f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in files.items()
                                if checksum_version or name != "agentctl-codex.version")
            archive_data = io.BytesIO()
            with tarfile.open(fileobj=archive_data, mode="w") as archive:
                for name, data in (files | {"agentctl-codex.sha256": checksums.encode()}).items():
                    info = tarfile.TarInfo(name)
                    info.size = len(data)
                    archive.addfile(info, io.BytesIO(data))
            return archive_data.getvalue()
        env = {
            "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
            "HOME": str(target),
            "AGENTCTL_TOOLS_BIN_DIR": str(bin_dir),
            "AGENTCTL_RUNTIME_REGISTRY_DIR": str(AGENTCTL.parent / "runtimes.d"),
            "FIXTURE_CODEX_HOME": str(home),
            "FIXTURE_MV": shutil.which("mv"),
        }
        command = ["bash", AGENTCTL.parent / "agent.sh", "state", "import", "--codex-history"]
        for version, error in (
            (b"0.179.0\n", b"This bundle requires Codex 0.179.0"),
            (b"0.180.0\n", b"This bundle requires Codex 0.180.0"),
            (b"0.181.0\n", b"Unsupported Codex history version"),
            (b"0.175.0\n\n", b"Invalid Codex history version"),
        ):
            with self.subTest(version=version):
                data = archive_bytes(members | {"agentctl-codex.version": version})
                result = subprocess.run(command, env=env, input=data, capture_output=True, timeout=20)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
                self.assertEqual(marker.read_text(), "old")
                self.assertFalse((home / "state_5.sqlite").exists())
        for data in (archive_bytes({name: data for name, data in members.items() if name != "agentctl-codex.version"}),
                     archive_bytes(members, checksum_version=False)):
            result = subprocess.run(command, env=env, input=data, capture_output=True, timeout=20)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(marker.read_text(), "old")
            self.assertFalse((home / "state_5.sqlite").exists())
        fixture = io.BytesIO(archive_bytes(members))
        binary = bin_dir / "codex"
        binary.write_text("#!/bin/sh\n" + programs["codex"] + "\nexit 1\n")
        result = subprocess.run(command, env=env, input=fixture.getvalue(), capture_output=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"Unable to check the target Codex version", result.stderr)
        self.assertEqual(marker.read_text(), "old")
        self.assertFalse((home / "state_5.sqlite").exists())
        binary.write_text("#!/bin/sh\n" + programs["codex"] + "\n")
        (home / "tmp").mkdir()
        result = subprocess.run(command, env={**env, "FIXTURE_WRITE": "yes"}, input=fixture.getvalue(),
                                capture_output=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"changed during restore", result.stderr)
        self.assertEqual((home / "tmp/independent").read_text(), "concurrent")
        self.assertFalse((home / "tmp/arg0-linux").exists())
        self.assertFalse((home / "state_5.sqlite").exists())
        result = subprocess.run(command, env={**env, "FIXTURE_RACE": "yes"}, input=fixture.getvalue(),
                                capture_output=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"changed during publication", result.stderr)
        self.assertEqual(marker.read_text(), "concurrent")
        self.assertFalse((home / "state_5.sqlite").exists())
        result = subprocess.run(command, env=env, input=fixture.getvalue(), capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(marker.read_text(), "concurrent")
        self.assertEqual((home / "tmp/independent").read_text(), "concurrent")
        self.assertFalse((home / "tmp/arg0-linux").exists())
        self.assertEqual(marker.stat().st_mode & 0o777, 0o640)
        self.assertEqual(os.readlink(instructions), "/etc/agentctl/image.md")

    def test_legacy_extraction_rejects_selected_link_and_escape(self):
        for name, link in ((".codex/" + self.relative, True), ("../escape", False)):
            with self.subTest(name=name):
                archive = self.root / "legacy.tar"
                with tarfile.open(archive, "w") as output:
                    info = tarfile.TarInfo(name)
                    if link:
                        info.type = tarfile.SYMTYPE
                        info.linkname = "/etc/passwd"
                        output.addfile(info)
                    else:
                        info.size = 3
                        output.addfile(info, io.BytesIO(b"bad"))
                destination = self.root / "extracted"
                self.cli("extract", "--archive", archive, "--out", destination, success=False)
                self.assertFalse(destination.exists())
                self.assertFalse((self.root / "escape").exists())


if __name__ == "__main__":
    unittest.main()
