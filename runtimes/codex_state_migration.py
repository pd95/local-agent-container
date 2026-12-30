"""Relocate and merge whole portable bundles for the tested Codex schemas."""

from contextlib import contextmanager
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import sqlite3
import tarfile
import tempfile
import uuid

from codex_rollout_validation import missing_prefix_boundaries
from codex_state import (
    ROLLOUT_ROOTS,
    StateError,
    executable_version,
    extract_archive,
    hash_file,
    json_bytes,
    matching_rollout,
    open_staged_database,
    physical_rollout_id,
    publish_bundle,
    rollout_inventory,
    stored_rollout_relative,
    summarize,
)
from codex_state_native import verify_native


# SQLx history and the actual tables, indexes, triggers, and views.
STATE_SCHEMA = (
    "ba24d8b9a9b28e84bdb4b6b86510dab9562987958bdac8fe353f3ce65c98b9e9",
    "fedd5084f7d62a49fb02285a49d4f2c1c361db0b0ca208f0946f33a4f0a796f5",
)
HISTORY_11 = (
    "b3fb1e9275b5c2498c643c436db9bbb48f1d129b2f006c56e0f6afaf88e265b0",
    "55c9805099fed1dcaa4b573d8dbe52013334510697a59ad1e5bb810549e32e9c",
)
HISTORY_SCHEMAS = {
    "0.175.0": (
        "a4733f0f0372d60f88cb4d2727dd97875bde1d53ba1df94c2593ce2b864313dc",
        "e83801ec375cc61919a191cbbabebc5c81e38f05857226db68172d0856321a94",
    ),
    "0.179.0": HISTORY_11,
    "0.180.0": HISTORY_11,
}
STATE_TABLES = (
    "thread_sections", "projects", "project_roots", "threads", "thread_spawn_edges",
    "thread_dynamic_tools", "thread_attachments", "thread_read_receipts", "session_model_ids",
)
RESET_TABLES = (
    "remote_control_enrollments", "external_agent_config_imports", "guardian_review_feedback",
    "project_idempotency_keys", "rollout_migration_state", "rollout_migration_skipped_rollouts",
)
HISTORY_TABLES = ("thread_turns", "thread_items", "thread_history_projection_state", "thread_realtime_items")


def absolute_path(value):
    if not isinstance(value, str) or not value.startswith("/") or value.startswith("//"):
        raise StateError("Migration paths must be absolute POSIX paths")
    if ".." in PurePosixPath(value).parts or "\\" in value or any(ord(char) < 32 for char in value):
        raise StateError("Invalid migration path")
    return str(PurePosixPath(value))


def path_rules(entries):
    if not isinstance(entries, list) or not entries:
        raise StateError("Each source requires at least one path mapping")
    rules = {}
    for entry in entries:
        if not isinstance(entry, dict):
            raise StateError("Invalid source path mapping")
        start = absolute_path(entry.get("from"))
        if start in rules:
            raise StateError("Duplicate source path prefix")
        rules[start] = absolute_path(entry.get("to"))
    return sorted(rules.items(), key=lambda pair: (-len(PurePosixPath(pair[0]).parts), pair[0]))


def map_path(path, rules):
    original = PurePosixPath(absolute_path(path))
    for start, destination in rules:
        if original.is_relative_to(PurePosixPath(start)):
            return str(PurePosixPath(destination) / original.relative_to(start)), start
    raise StateError("A thread cwd or project root has no source-specific path mapping")


def read_configuration(path):
    if path.stat().st_size > 2 * 1024 * 1024:
        raise StateError("Migration manifest is too large")
    config = json.loads(path.read_text())
    if not isinstance(config, dict) or config.get("schema_version") != 1 or config.get("runtime") != "codex":
        raise StateError("Expected a version 1 Codex migration manifest")
    return config


def plan_file(directory, value):
    if not isinstance(value, str) or not value or any(ord(char) < 32 for char in value):
        raise StateError("Invalid migration plan file path")
    return (directory / value).resolve()


def configuration_plan(path, plan_directory):
    config = read_configuration(path)
    if config.get("policies", {"conflicts": "error", "configuration": "target"}) != {
        "conflicts": "error", "configuration": "target",
    }:
        raise StateError("This migration supports conflict rejection and target-owned configuration")
    target, sources = config.get("target"), config.get("sources")
    if not isinstance(target, dict) or target.get("base") != "empty":
        raise StateError("Target must be a fresh Codex home")
    version = target.get("codex_version")
    if not isinstance(version, str) or version not in HISTORY_SCHEMAS:
        raise StateError("Target Codex version must be one of " + ", ".join(HISTORY_SCHEMAS))
    if not isinstance(target.get("output"), str):
        raise StateError("Target output directory is required")
    if not isinstance(sources, list) or not sources:
        raise StateError("At least one portable bundle is required")
    names = set()
    inputs = []
    for source in sources:
        if not isinstance(source, dict):
            raise StateError("Invalid migration source")
        name = source.get("id")
        if not isinstance(name, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]*", name) or name in names:
            raise StateError("Migration sources must have unique names")
        if source.get("select") or not isinstance(source.get("path"), str):
            raise StateError("This migration accepts whole portable bundle files")
        names.add(name)
        bundle = plan_file(path.parent, source["path"])
        if not bundle.is_file():
            raise StateError("Migration source must be a portable bundle file")
        inputs.append({
            "id": name,
            "path": os.path.relpath(bundle, plan_directory),
            "sha256": hash_file(bundle),
            "path_mappings": [{"from": old, "to": new} for old, new in path_rules(source.get("path_mappings"))],
        })
    return {
        "schema_version": 1,
        "runtime": "codex",
        "codex_version": version,
        "output": os.path.relpath(plan_file(path.parent, target["output"]) / "codex-state.tar", plan_directory),
        "guest_codex_home": absolute_path(target.get("guest_codex_home")),
        "sources": sorted(inputs, key=lambda item: item["id"]),
    }


def check_projection_offsets(stage, version):
    # Projection positions belong to the physical rollout's decoded stream,
    # including after a revert or compression. Zero is the start of the file.
    rollouts = {physical_rollout_id(name): path for name, path in rollout_inventory(stage / "codex").items()}
    columns = "next_rollout_byte_offset"
    if HISTORY_SCHEMAS[version] == HISTORY_11:
        columns += ", items_revision_byte_offset"
    with open_staged_database(stage / "sqlite/thread_history_1.sqlite") as db:
        for thread, *positions in db.execute(f"SELECT thread_id, {columns} FROM thread_history_projection_state"):
            path = rollouts.get(thread)
            if not path or any(type(offset) is not int or offset < 0 for offset in positions if offset is not None):
                raise StateError("Invalid history projection position")
            if missing_prefix_boundaries(path, {offset for offset in positions if offset}, validate_stream=False):
                raise StateError("Invalid history projection byte boundary")


def require_supported(stage, original_home, version):
    report = summarize(stage / "codex", stage / "sqlite", original_home, strict_rollouts=True)
    fingerprints = {
        name: (item["migration_fingerprint"], item["schema_fingerprint"])
        for name, item in report["databases"].items()
    }
    expected = {"state_5.sqlite": STATE_SCHEMA, "thread_history_1.sqlite": HISTORY_SCHEMAS[version]}
    if fingerprints != expected or not report["threads"]:
        raise StateError(f"Native migration requires the verified Codex {version} core SQLite schemas")
    if report["threads"]["backfill_complete"] is not True:
        raise StateError("Complete Codex metadata backfill on an isolated source copy before native migration")
    errors = sorted({
        item["code"] for item in report["diagnostics"]
        if item["severity"] == "error" or item["code"] == "pagination_projection_missing"
    })
    if errors:
        raise StateError("Native migration requires complete rollout and projection state (" + ", ".join(errors) + ")")
    if version == "0.175.0" and any(group["mode"] != "paginated" for group in report["threads"]["groups"]):
        raise StateError("Normalize legacy threads on an isolated source copy before native migration")
    check_projection_offsets(stage, version)
    return report


def relocate(stage, original_home, guest_home, rules):
    rollouts = rollout_inventory(stage / "codex")
    mapped_roots = {}
    coverage = {
        start: {"from": start, "to": destination, "threads": 0, "archived_threads": 0, "project_roots": 0}
        for start, destination in rules
    }
    with open_staged_database(stage / "sqlite/state_5.sqlite") as db, db:
        db.execute("PRAGMA foreign_keys=ON")
        roots = db.execute("SELECT project_id, position, path FROM project_roots").fetchall()
        for project, position, path in roots:
            mapped, start = map_path(path, rules)
            coverage[start]["project_roots"] += 1
            db.execute("UPDATE project_roots SET path=? WHERE project_id=? AND position=?", (mapped, project, position))
        rows = db.execute("SELECT id, rollout_path, cwd, archived FROM threads").fetchall()
        for thread, rollout, cwd, archived in rows:
            relative = stored_rollout_relative(rollout, original_home)
            if not matching_rollout(rollouts, relative):
                raise StateError("Unable to resolve a selected rollout within its original home")
            mapped, start = map_path(cwd, rules)
            coverage[start]["threads"] += 1
            coverage[start]["archived_threads"] += bool(archived)
            mapped_roots[thread] = coverage[start]["to"]
            db.execute("UPDATE threads SET rollout_path=?, cwd=? WHERE id=?",
                       (str(PurePosixPath(guest_home) / relative), mapped, thread))
        for table in RESET_TABLES:
            db.execute(f"DELETE FROM {table}")
    return mapped_roots, list(coverage.values())


def merge_database(target, source, tables):
    with open_staged_database(target) as db:
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("ATTACH DATABASE ? AS incoming", (str(source),))
        with db:
            if tables == STATE_TABLES and db.execute(
                "SELECT 1 FROM main.threads JOIN incoming.threads USING (id) LIMIT 1"
            ).fetchone():
                raise StateError("Thread UUID collision between sources")
            for table in tables:
                columns = db.execute(f"PRAGMA main.table_info({table})").fetchall()
                if not columns or columns != db.execute(f"PRAGMA incoming.table_info({table})").fetchall():
                    raise StateError("Source database columns differ from the pinned merge schema")
                # For the pinned identical schemas, EXCEPT eliminates only equal rows.
                # SQLite then enforces uniqueness for divergent records.
                db.execute(f"INSERT INTO main.{table} SELECT * FROM incoming.{table} EXCEPT SELECT * FROM main.{table}")


def merge_files(source, target):
    source = source / "codex"
    target = target / "codex"
    for file in sorted(source.rglob("*")):
        if not file.is_file():
            continue
        relative = file.relative_to(source)
        destination = target / relative
        if relative == Path("session_index.jsonl"):
            target.mkdir(exist_ok=True)
            with destination.open("a+b") as output, file.open("rb") as stream:
                if output.tell():
                    output.seek(-1, 2)
                    if output.read(1) != b"\n":
                        output.write(b"\n")
                shutil.copyfileobj(stream, output)
        elif destination.exists():
            if hash_file(destination) != hash_file(file):
                raise StateError("Divergent rollout or attachment files share a target path")
        else:
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(file, destination)


def add_project_associations(stage, mapping_roots):
    with open_staged_database(stage / "sqlite/state_5.sqlite") as db, db:
        db.execute("PRAGMA foreign_keys=ON")
        projects_by_root = {}
        for project, root in db.execute("SELECT project_id, path FROM project_roots"):
            projects_by_root.setdefault(root, set()).add(project)
        rows = db.execute("SELECT id, created_at_ms FROM threads WHERE project_id IS NULL ORDER BY id").fetchall()
        for thread, created in rows:
            root = mapping_roots[thread]
            projects = projects_by_root.get(root, set())
            if len(projects) > 1:
                raise StateError("Several existing projects share a mapped destination root")
            if not projects:
                project = str(uuid.uuid5(uuid.NAMESPACE_URL, "agentctl-codex-project:" + root))
                position = db.execute("SELECT coalesce(max(position) + 1, 0) FROM projects").fetchone()[0]
                db.execute("INSERT INTO projects(id, name, position, created_at_ms, updated_at_ms) VALUES (?, ?, ?, ?, ?)",
                           (project, PurePosixPath(root).name or root, position, created or 0, created or 0))
                db.execute("INSERT INTO project_roots VALUES (?, 0, ?)", (project, root))
                projects_by_root[root] = {project}
            else:
                project = next(iter(projects))
            db.execute("UPDATE threads SET project_id=? WHERE id=?", (project, thread))


def content_inventory(stage):
    codex = stage / "codex"
    return {
        path.relative_to(stage).as_posix(): hash_file(path)
        for path in sorted(codex.rglob("*"))
        if path.is_file() and path != codex / "session_index.jsonl"
    }


@contextmanager
def stage_plan(plan, plan_directory):
    guest_home = absolute_path(plan.get("guest_codex_home"))
    with tempfile.TemporaryDirectory(prefix="agentctl-codex-migration-") as directory:
        stage = Path(directory) / "merged"
        source_counts = []
        mapping_summary = []
        mapping_roots = {}
        expected_content = {}
        physical_ids = {}
        for index, entry in enumerate(plan["sources"]):
            bundle = plan_file(plan_directory, entry["path"])
            if hash_file(bundle) != entry["sha256"]:
                raise StateError("A source bundle changed since planning")
            source = Path(directory) / str(index)
            source.mkdir()
            manifest = extract_archive(bundle, source)
            if not manifest or not manifest.get("original_codex_home"):
                raise StateError("Capture this source as a portable bundle with a known original Codex home")
            (source / "manifest.json").unlink()
            if hash_file(bundle) != entry["sha256"]:
                raise StateError("A source bundle changed during staging")
            original_home = absolute_path(manifest["original_codex_home"])
            report = require_supported(source, original_home, plan["codex_version"])
            source_counts.append({"id": entry["id"], "threads": report["threads"]["count"]})
            contents = content_inventory(source)
            for name, digest in contents.items():
                if expected_content.setdefault(name, digest) != digest:
                    raise StateError("Divergent rollout or attachment paths")
                if PurePosixPath(name).parts[1] in ROLLOUT_ROOTS:
                    rollout_id = physical_rollout_id(name)
                    if not rollout_id or physical_ids.setdefault(rollout_id, name) != name:
                        raise StateError("A physical rollout ID is invalid or appears at multiple paths")
            rules = path_rules(entry["path_mappings"])
            try:
                roots, coverage = relocate(source, original_home, guest_home, rules)
            except StateError as error:
                raise StateError(f"Source {entry['id']}: {error}") from error
            mapping_roots.update(roots)
            mapping_summary.append({"id": entry["id"], "mappings": coverage})
            if index == 0:
                source.rename(stage)
            else:
                merge_files(source, stage)
                try:
                    merge_database(stage / "sqlite/state_5.sqlite", source / "sqlite/state_5.sqlite", STATE_TABLES)
                    merge_database(stage / "sqlite/thread_history_1.sqlite", source / "sqlite/thread_history_1.sqlite", HISTORY_TABLES)
                except sqlite3.IntegrityError as error:
                    raise StateError("Conflicting source metadata or history records") from error
        add_project_associations(stage, mapping_roots)
        report = require_supported(stage, guest_home, plan["codex_version"])
        if report["threads"]["count"] != sum(row["threads"] for row in source_counts):
            raise StateError("The migrated thread count differs from the source inventory")
        if content_inventory(stage) != expected_content:
            raise StateError("A migration payload differs from the original")
        result = {
            "sources": source_counts,
            "threads": report["threads"]["count"],
            "rollout_and_attachment_files": len(expected_content),
            "mapping_summary": mapping_summary,
        }
        scoped = sum(row["count"] for row in report["diagnostics"] if row["code"] in (
            "resume_picker_requires_matching_account", "resume_picker_account_scope_without_creator",
        ))
        if scoped:
            result["account_scoped_threads"] = scoped
        yield stage, result


def write_plan(path, plan):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".agentctl-plan-") as stream:
        stream.write(json_bytes(plan))
        stream.flush()
        os.fsync(stream.fileno())
        os.link(stream.name, path)


def read_plan(path):
    plan = read_configuration(path)
    if not isinstance(plan.get("codex_version"), str) or plan["codex_version"] not in HISTORY_SCHEMAS:
        raise StateError("Unsupported Codex migration plan")
    absolute_path(plan.get("guest_codex_home"))
    plan_file(path.parent, plan.get("output"))
    sources = plan.get("sources")
    if not isinstance(sources, list) or not sources or not isinstance(plan.get("expected"), dict):
        raise StateError("Migration plan is missing its source inventory")
    seen = set()
    for source in sources:
        if not isinstance(source, dict) or not isinstance(source.get("id"), str) or source["id"] in seen:
            raise StateError("Migration plan contains an invalid or repeated source")
        if not re.fullmatch(r"[0-9a-f]{64}", str(source.get("sha256"))):
            raise StateError("Migration plan contains an invalid source fingerprint")
        plan_file(path.parent, source.get("path"))
        path_rules(source.get("path_mappings"))
        seen.add(source["id"])
    return plan


def same_database_rows(expected, candidate):
    with open_staged_database(expected) as db:
        db.execute("ATTACH DATABASE ? AS candidate", (candidate.as_uri() + "?mode=ro",))

        def schema(name):
            return db.execute(
                f"SELECT type, name, tbl_name, sql FROM {name}.sqlite_schema "
                "WHERE name != 'sqlite_sequence' ORDER BY type, name"
            ).fetchall()

        def sequences(name):
            if db.execute(f"SELECT 1 FROM {name}.sqlite_schema WHERE name='sqlite_sequence'").fetchone():
                return db.execute(f"SELECT name, seq FROM {name}.sqlite_sequence ORDER BY name, seq").fetchall()
            return []

        expected_schema = schema("main")
        # VACUUM may remove an empty sqlite_sequence table after the last
        # AUTOINCREMENT table is dropped. Compare the counters themselves.
        if expected_schema != schema("candidate") or sequences("main") != sequences("candidate"):
            return False
        for kind, name, _, _ in expected_schema:
            if kind != "table":
                continue
            name = '"' + name.replace('"', '""') + '"'
            left, right = f"main.{name}", f"candidate.{name}"
            if db.execute(f"SELECT count(*) FROM {left}").fetchone() != db.execute(f"SELECT count(*) FROM {right}").fetchone():
                return False
            for first, second in ((left, right), (right, left)):
                if db.execute(f"SELECT 1 FROM (SELECT * FROM {first} EXCEPT SELECT * FROM {second}) LIMIT 1").fetchone():
                    return False
    return True


@contextmanager
def verified_candidate(output, plan, stage):
    with tempfile.TemporaryDirectory(prefix="agentctl-codex-verify-") as directory:
        candidate = Path(directory)
        manifest = extract_archive(output, candidate)
        if (not manifest or manifest.get("codex_version") != plan["codex_version"]
                or manifest.get("migration") != hashlib.sha256(json_bytes(plan)).hexdigest()):
            raise StateError("The candidate bundle does not match this migration plan")
        require_supported(candidate, plan["guest_codex_home"], plan["codex_version"])
        files = {path.relative_to(stage).as_posix() for path in stage.rglob("*") if path.is_file()}
        if files != manifest["files"].keys():
            raise StateError("Candidate inventory differs from the verified migration")
        for name in files:
            if hash_file(stage / name) == manifest["files"][name]["sha256"]:
                continue
            if name.startswith("sqlite/") and same_database_rows(stage / name, candidate / name):
                continue
            raise StateError("Candidate state differs from the verified migration")
        (candidate / "manifest.json").unlink()
        yield candidate


def pack_restore(stage, output, version):
    with tarfile.open(output, "x", format=tarfile.PAX_FORMAT) as archive:
        data = (version + "\n").encode("ascii")
        entry = tarfile.TarInfo("agentctl-codex.version")
        entry.size = len(data)
        entry.mode = 0o600
        archive.addfile(entry, io.BytesIO(data))
        hashes = [f"{hashlib.sha256(data).hexdigest()}  {entry.name}\n"]
        for path in sorted(stage.rglob("*")):
            if not path.is_file():
                continue
            _, relative = path.relative_to(stage).as_posix().split("/", 1)
            name = ".codex/" + relative
            entry = tarfile.TarInfo(name)
            entry.size = path.stat().st_size
            entry.mtime = path.stat().st_mtime
            entry.mode = 0o600
            hashes.append(f"{hash_file(path)}  {name}\n")
            with path.open("rb") as stream:
                archive.addfile(entry, stream)
        checksum = "".join(hashes).encode("utf-8")
        entry = tarfile.TarInfo("agentctl-codex.sha256")
        entry.size = len(checksum)
        entry.mode = 0o600
        archive.addfile(entry, io.BytesIO(checksum))


def run_migration(args):
    if args.migration_command == "plan":
        plan_directory = args.out.parent.resolve()
        plan = configuration_plan(args.manifest, plan_directory)
        with stage_plan(plan, plan_directory) as (_, result):
            plan["expected"] = result
        write_plan(args.out, plan)
        return plan
    plan = read_plan(args.plan)
    plan_directory = args.plan.parent.resolve()
    with stage_plan(plan, plan_directory) as (stage, result):
        expected = plan["expected"]
        approved_result = result.copy()
        # Earlier v1 plans may lack additive reporting fields.
        for field in ("mapping_summary", "account_scoped_threads"):
            if field not in expected:
                approved_result.pop(field, None)
        if approved_result != expected:
            raise StateError("Migration inputs differ from the approved plan")
        output = plan_file(plan_directory, plan["output"])
        if args.migration_command in ("verify", "prepare-restore") or output.exists():
            verification = "structural"
            with verified_candidate(output, plan, stage) as candidate:
                if args.migration_command == "prepare-restore":
                    if plan["guest_codex_home"] != "/home/coder/.codex":
                        raise StateError("Managed restore requires the target guest Codex home /home/coder/.codex")
                    pack_restore(candidate, args.out, plan["codex_version"])
                if args.migration_command == "verify" and (args.native or args.codex_bin):
                    binary = args.codex_bin or shutil.which("codex")
                    if not binary or executable_version(binary) != plan["codex_version"]:
                        raise StateError(f"Native verification requires Codex {plan['codex_version']}")
                    sources = [plan_file(plan_directory, entry["path"]) for entry in plan["sources"]]
                    result.update(verify_native(str(Path(binary).resolve()), candidate, plan["guest_codex_home"], sources))
                    verification = "native"
            return {"bundle": str(output), "verified": True, "verification": verification, **result}
        if args.dry_run:
            return {"bundle": str(output), "dry_run": True, **result}
        output.parent.mkdir(parents=True, exist_ok=True)
        published = publish_bundle(
            stage, plan["guest_codex_home"], plan["codex_version"], output,
            "native-metadata-relocation", hashlib.sha256(json_bytes(plan)).hexdigest(),
        )
        return published | result
