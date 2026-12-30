"""Inspect Codex homes and create portable conversation state bundles."""

from collections import Counter
from contextlib import contextmanager
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import sqlite3
import stat
import subprocess
import tarfile
import tempfile

import tomllib

from codex_rollout_validation import physical_rollout_id, rollout_diagnostics


BUNDLE_KIND = "agentctl-codex-state"
ROLLOUT_ROOTS = ("sessions", "archived_sessions")
BLOB_ROOTS = ("attachments",)
ROLLOUT_SUFFIXES = (".jsonl", ".jsonl.zst")
CORE_DB = re.compile(r"(?:state|thread_history)_\d+\.sqlite")
DATABASE = re.compile(r"[a-z][a-z0-9_]*_\d+\.sqlite")
PRODUCER_VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?")
SIDECARS = ("-wal", "-journal")
MANIFEST_LIMIT = 16 * 1024 * 1024


class StateError(Exception):
    pass


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=True, sort_keys=True, indent=2) + "\n").encode()


def signature(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def file_signature(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode):
        raise StateError("A selected state member is a symbolic link or special file")
    return signature(info)


def copy_member(source, target, expected):
    target.parent.mkdir(parents=True, exist_ok=True)
    with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW), "rb") as input_file:
        if signature(os.fstat(input_file.fileno())) != expected:
            raise StateError("Source changed during capture. Quiesce all Codex writers and retry")
        with target.open("xb") as output:
            shutil.copyfileobj(input_file, output, length=1024 * 1024)
    os.utime(target, ns=(expected[3], expected[3]))


def is_rollout(path):
    return path.name.startswith("rollout-") and path.name.endswith(ROLLOUT_SUFFIXES)


def sqlite_name(name):
    for suffix in SIDECARS + ("-shm",):
        if name.endswith(suffix):
            return name[: -len(suffix)]
    return name


def raise_walk_error(error):
    raise error


def inventory(codex, sqlite, include_rollouts, include_all_databases):
    files = {}
    if codex.is_dir():
        index = codex / "session_index.jsonl"
        if stamp := file_signature(index):
            files["codex/session_index.jsonl"] = (index, stamp)
        if include_rollouts:
            for name in ROLLOUT_ROOTS + BLOB_ROOTS:
                root = codex / name
                if root.is_symlink():
                    raise StateError(f"The {name} root is a symbolic link")
                if not root.exists():
                    continue
                for directory, dirs, filenames in os.walk(root, onerror=raise_walk_error):
                    if any((Path(directory) / dirname).is_symlink() for dirname in dirs):
                        raise StateError(f"The {name} tree contains a symbolic link")
                    for filename in filenames:
                        path = Path(directory) / filename
                        if name in BLOB_ROOTS or is_rollout(path):
                            relative = path.relative_to(codex).as_posix()
                            files["codex/" + relative] = (path, file_signature(path))
    pattern = DATABASE if include_all_databases else CORE_DB
    if sqlite.is_dir():
        for path in sqlite.iterdir():
            if not pattern.fullmatch(sqlite_name(path.name)) or path.name.endswith("-shm"):
                continue
            if stamp := file_signature(path):
                files["sqlite/" + path.name] = (path, stamp)
    return files


def copy_snapshot(codex, sqlite, staging, *, history):
    initial = inventory(codex, sqlite, history, not history)
    for name, (source, stamp) in initial.items():
        if stamp is None:
            raise StateError("Source changed during capture. Quiesce all Codex writers and retry")
        copy_member(source, staging / name, stamp)
    if inventory(codex, sqlite, history, not history) != initial:
        raise StateError("Source changed during capture. Quiesce all Codex writers and retry")
    for file in (staging / "sqlite").glob("*"):
        if file.name.endswith(SIDECARS) and not file.with_name(sqlite_name(file.name)).is_file():
            raise StateError("A SQLite journal is missing its primary database")
    return {
        Path(name).name: stamp[2]
        for name, (_, stamp) in initial.items()
        if name.startswith("sqlite/") and name.endswith(SIDECARS)
    }


@contextmanager
def open_staged_database(path):
    # The disposable directory is writable so SQLite can recover WAL or rollback journals.
    connection = sqlite3.connect(path.as_uri() + "?mode=rw", uri=True)
    try:
        connection.execute("PRAGMA trusted_schema=OFF")
        yield connection
    finally:
        connection.close()


def database_summary(path):
    with open_staged_database(path) as db:
        tables = {name for (name,) in db.execute("SELECT name FROM sqlite_schema WHERE type='table'")}
        schema = db.execute(
            "SELECT type, name, tbl_name, sql FROM sqlite_schema "
            "WHERE name NOT GLOB 'sqlite_*' ORDER BY type, name"
        ).fetchall()
        migrations = []
        if "_sqlx_migrations" in tables:
            records = db.execute("SELECT version, checksum, success FROM _sqlx_migrations ORDER BY version").fetchall()
            if all(success == 1 for _, _, success in records):
                migrations = [(version, checksum.hex()) for version, checksum, _ in records]
        return {
            "max_migration": migrations[-1][0] if migrations else None,
            "migration_fingerprint": hashlib.sha256(json_bytes(migrations)).hexdigest() if migrations else None,
            "schema_fingerprint": hashlib.sha256(json_bytes(schema)).hexdigest(),
            "user_version": db.execute("PRAGMA user_version").fetchone()[0],
            "quick_check": all(result == "ok" for (result,) in db.execute("PRAGMA quick_check")),
            "foreign_key_violations": sum(1 for _ in db.execute("PRAGMA foreign_key_check")),
            "tables": sorted(tables - {"sqlite_sequence"}),
        }


def rollout_inventory(codex):
    for name in ROLLOUT_ROOTS:
        if (codex / name).is_symlink():
            raise StateError(f"The {name} root is a symbolic link")
    return {
        path.relative_to(codex).as_posix(): path
        for name in ROLLOUT_ROOTS
        for path in (codex / name).rglob("*")
        if is_rollout(path) and path.is_file() and not path.is_symlink()
    }


def stored_rollout_relative(value, original_home):
    path = PurePosixPath(value)
    if ".." in path.parts:
        return None
    if not path.is_absolute() and path.parts and path.parts[0] in ROLLOUT_ROOTS:
        return path.as_posix()
    if original_home is None:
        # Legacy archives sometimes lack origin paths. Infer only the managed relative suffix.
        for index, part in enumerate(path.parts):
            if part in ROLLOUT_ROOTS:
                return PurePosixPath(*path.parts[index:]).as_posix()
        return None
    try:
        relative = path.relative_to(PurePosixPath(original_home))
    except ValueError:
        return None
    if relative.parts and relative.parts[0] in ROLLOUT_ROOTS:
        return relative.as_posix()
    return None


def matching_rollout(rollouts, relative):
    if relative in rollouts:
        return relative
    if relative:
        sibling = relative.removesuffix(".zst") if relative.endswith(".zst") else relative + ".zst"
        if sibling in rollouts:
            return sibling
    return None


def indexed_threads(staged_sqlite, *, show_paths=False):
    state_db = sorted(staged_sqlite.glob("state_*.sqlite"))
    if len(state_db) != 1:
        return None
    with open_staged_database(state_db[0]) as db:
        columns = {row[1] for row in db.execute("PRAGMA table_info(threads)")}
        if not {"id", "rollout_path", "cwd"} <= columns:
            return None
        archive = "archived" if "archived" in columns else "0"
        mode = "history_mode" if "history_mode" in columns else "'legacy'"
        version = "cli_version" if "cli_version" in columns else "NULL"
        rows = db.execute(f"SELECT id, rollout_path, cwd, {archive}, {mode}, {version} FROM threads").fetchall()
        tables = {name for (name,) in db.execute("SELECT name FROM sqlite_schema WHERE type='table'")}
        related = {
            name: db.execute(f"SELECT count(*) FROM {name}").fetchone()[0]
            for name in ("projects", "project_roots", "thread_spawn_edges", "thread_attachments")
            if name in tables
        }
        backfill_complete = None
        if "backfill_state" in tables:
            backfill_complete = db.execute("SELECT status FROM backfill_state WHERE id=1").fetchone() == ("complete",)
        project_roots = []
        if show_paths and "project_roots" in tables:
            columns = {row[1] for row in db.execute("PRAGMA table_info(project_roots)")}
            if "path" in columns:
                project_roots = [path for (path,) in db.execute("SELECT DISTINCT path FROM project_roots ORDER BY path")]
        return rows, related, backfill_complete, project_roots


def summarize(codex, sqlite, original_home, *, show_paths=False, strict_rollouts=False):
    rollouts = rollout_inventory(codex)
    report = {
        "schema_version": 1,
        "rollouts": {
            scope: {
                "plain": sum(p.startswith(scope + "/") and p.endswith(".jsonl") for p in rollouts),
                "zstd": sum(p.startswith(scope + "/") and p.endswith(".zst") for p in rollouts),
            }
            for scope in ROLLOUT_ROOTS
        },
        "databases": {},
        "diagnostics": [],
        "attachment_files": sum(1 for root in BLOB_ROOTS for path in (codex / root).rglob("*") if path.is_file() and not path.is_symlink()),
    }
    diagnostics = report["diagnostics"]
    if any(name.endswith(".zst") and name[:-4] in rollouts for name in rollouts):
        diagnostics.append({"code": "duplicate_rollout_representation", "severity": "warning"})
    for path in sorted(sqlite.glob("*.sqlite")):
        result = database_summary(path)
        report["databases"][path.name] = result
        if not result["quick_check"]:
            diagnostics.append({"code": "sqlite_integrity_failed", "severity": "error", "database": path.name})
        if result["foreign_key_violations"]:
            diagnostics.append({"code": "sqlite_foreign_keys_failed", "severity": "error", "database": path.name})
    indexed = indexed_threads(sqlite, show_paths=show_paths)
    if indexed is None:
        diagnostics.append({"code": "thread_index_unavailable", "severity": "warning"})
        diagnostics.extend(rollout_diagnostics(rollouts, {}, strict_rollouts))
        report["threads"] = None
        return report
    rows, related, backfill_complete, project_roots = indexed
    groups = Counter()
    producers = Counter()
    working_directories = Counter()
    archived_directories = Counter()
    paginated = set()
    selected = {}
    missing = 0
    placement_mismatch = 0
    for thread_id, value, cwd, archived, mode, version in rows:
        mode = mode if mode in ("paginated", "legacy") else "unsupported"
        groups[(mode, bool(archived))] += 1
        if isinstance(version, str) and len(version) <= 64 and PRODUCER_VERSION.fullmatch(version):
            producers[version] += 1
        if cwd:
            working_directories[cwd] += 1
            archived_directories[cwd] += bool(archived)
        relative = stored_rollout_relative(value, original_home) if value else None
        physical = matching_rollout(rollouts, relative)
        if mode == "paginated":
            paginated.add((physical_rollout_id(physical) if physical else None) or thread_id)
        if physical:
            if physical in selected:
                diagnostics.append({"code": "shared_indexed_rollout", "severity": "error"})
            selected[physical] = (thread_id, mode)
        if not physical:
            missing += 1
        elif physical.startswith("archived_sessions/") != bool(archived):
            placement_mismatch += 1
    report["threads"] = {
        "count": len(rows),
        "groups": [
            {"mode": mode, "archived": archived, "count": count}
            for (mode, archived), count in sorted(groups.items())
        ],
        "cwd_count": len(working_directories),
        "producer_versions": dict(producers),
        "related_rows": related,
        "backfill_complete": backfill_complete,
    }
    if show_paths:
        directories = sorted(working_directories)
        report["threads"]["working_directories"] = directories
        report["threads"]["working_directory_counts"] = [
            {"path": cwd, "threads": working_directories[cwd], "archived_threads": archived_directories[cwd]}
            for cwd in directories
        ]
        report["threads"]["project_root_paths"] = project_roots
    for code, count in (("indexed_rollout_missing", missing), ("archive_placement_mismatch", placement_mismatch)):
        if count:
            diagnostics.append({"code": code, "severity": "error", "count": count})
    projections = set()
    history = sorted(sqlite.glob("thread_history_*.sqlite"))
    if len(history) == 1:
        with open_staged_database(history[0]) as db:
            tables = {name for (name,) in db.execute("SELECT name FROM sqlite_schema WHERE type='table'")}
            if "thread_history_projection_state" in tables:
                projections = {row[0] for row in db.execute("SELECT thread_id FROM thread_history_projection_state")}
            report["history_rows"] = {
                name: db.execute(f"SELECT count(*) FROM {name}").fetchone()[0]
                for name in ("thread_turns", "thread_items", "thread_realtime_items")
                if name in tables
            }
    if paginated - projections:
        diagnostics.append({
            "code": "pagination_projection_missing",
            "severity": "warning" if history else "error",
            "count": len(paginated - projections),
        })
    known_projections = {row[0] for row in rows} | {physical_rollout_id(name) for name in rollouts}
    if projections - known_projections:
        diagnostics.append({"code": "orphan_history_projection", "severity": "error", "count": len(projections - known_projections)})
    if any(mode == "unsupported" for mode, _ in groups):
        diagnostics.append({"code": "unknown_history_mode", "severity": "error"})
    if backfill_complete is False:
        diagnostics.append({"code": "metadata_backfill_pending", "severity": "warning"})
    diagnostics.extend(rollout_diagnostics(rollouts, selected, strict_rollouts))
    return report


def portable_member(name):
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts or "\\" in name or any(ord(ch) < 32 for ch in name):
        raise StateError("Unsafe state archive member path")
    return path


def bundle_member(name):
    path = portable_member(name)
    parts = path.parts
    if len(parts) >= 3 and parts[0] == "codex" and (
        parts[1] in BLOB_ROOTS or (parts[1] in ROLLOUT_ROOTS and is_rollout(path))
    ):
        return path
    if parts == ("codex", "session_index.jsonl"):
        return path
    if len(parts) == 2 and parts[0] == "sqlite" and CORE_DB.fullmatch(parts[1]):
        return path
    raise StateError("Unsupported member in portable state manifest")


def write_archive_member(archive, member, destination):
    if not member.isfile() or member.issparse():
        raise StateError("A selected archive member is a symbolic link or special file")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with archive.extractfile(member) as source, destination.open("xb") as output:
        shutil.copyfileobj(source, output, length=1024 * 1024)
    os.utime(destination, (member.mtime, member.mtime))


def hash_file(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def validate_manifest(manifest):
    if not isinstance(manifest, dict) or manifest.get("kind") != BUNDLE_KIND or manifest.get("schema_version") != 1:
        raise StateError("Unsupported portable state manifest")
    if not isinstance(manifest.get("files"), dict) or not manifest["files"]:
        raise StateError("Portable state manifest has no file inventory")
    origin = manifest.get("original_codex_home")
    if origin is not None and (not isinstance(origin, str) or not PurePosixPath(origin).is_absolute()):
        raise StateError("Invalid original Codex home in portable state manifest")
    for name, entry in manifest["files"].items():
        if bundle_member(name).as_posix() != name or not isinstance(entry, dict):
            raise StateError("Invalid portable state file inventory")
        if not isinstance(entry.get("size"), int) or entry["size"] < 0:
            raise StateError("Invalid portable state file size")
        if not re.fullmatch(r"[0-9a-f]{64}", str(entry.get("sha256"))):
            raise StateError("Invalid portable state file digest")


def extract_archive(path, output):
    with tarfile.open(path, "r:*") as archive:
        manifest = None
        entries = {}
        for member in archive:
            archive_path = portable_member(member.name)
            if member.isdir():
                continue
            name = archive_path.as_posix()
            if name in entries:
                raise StateError("Duplicate state archive member")
            entries[name] = member
            if name == "manifest.json":
                if not member.isfile() or member.size > MANIFEST_LIMIT:
                    raise StateError("Invalid portable state manifest member")
                with archive.extractfile(member) as stream:
                    manifest = json.load(stream)
                validate_manifest(manifest)
        if manifest is not None:
            if entries.keys() - {"manifest.json"} != manifest["files"].keys():
                raise StateError("Portable state archive does not match its manifest")
            for name, entry in manifest["files"].items():
                if entries[name].size != entry["size"]:
                    raise StateError("Portable state member size check failed")
                target = output / name
                write_archive_member(archive, entries[name], target)
                if hash_file(target) != entry["sha256"]:
                    raise StateError("Portable state member checksum failed")
            (output / "manifest.json").write_bytes(json_bytes(manifest))
            return manifest
        members = {}
        for name, member in entries.items():
            parts = PurePosixPath(name).parts
            if parts[:3] == ("home", "coder", ".codex"):
                parts = parts[3:]
            elif parts[:1] == (".codex",):
                parts = parts[1:]
            if not parts:
                continue
            if len(parts) == 1 and DATABASE.fullmatch(sqlite_name(parts[0])) and not parts[0].endswith("-shm"):
                destination = output / "sqlite" / parts[0]
            elif parts == ("session_index.jsonl",) or (
                len(parts) >= 2 and (parts[0] in BLOB_ROOTS or (
                    parts[0] in ROLLOUT_ROOTS and is_rollout(PurePosixPath(*parts))
                ))
            ):
                destination = output / "codex" / Path(*parts)
            else:
                continue
            if destination in members:
                raise StateError("Ambiguous Codex state in archive")
            members[destination] = member
        if not members:
            raise StateError("No recognized Codex state found in archive")
        for destination, member in members.items():
            write_archive_member(archive, member, destination)
        return None


def configured_sqlite(codex, requested):
    if requested:
        return Path(requested).expanduser().resolve(strict=True)
    override = os.environ.get("CODEX_SQLITE_HOME")
    if override:
        return Path(override).expanduser().resolve(strict=True)
    config = codex / "config.toml"
    if config.is_file():
        with config.open("rb") as stream:
            value = tomllib.load(stream).get("sqlite_home")
        if value:
            if not Path(value).is_absolute():
                raise StateError("Pass --sqlite-home for a relative configured SQLite directory")
            return Path(value).resolve(strict=True)
    return codex


def executable_version(explicit):
    executable = explicit or shutil.which("codex")
    if not executable:
        return None
    with tempfile.TemporaryDirectory(prefix="agentctl-codex-version-") as directory:
        env = {**os.environ, "CODEX_HOME": directory, "CODEX_SQLITE_HOME": directory}
        result = subprocess.run([executable, "--version"], env=env, check=False, capture_output=True, text=True, timeout=10)
    match = re.fullmatch(r"codex(?:-cli)? ([0-9][0-9A-Za-z.+-]*)\s*", result.stdout)
    if not result.returncode and match:
        return match[1]
    if explicit:
        raise StateError("Unable to determine version from the specified Codex binary")
    return None


def copy_extracted_bundle(source, stage, manifest):
    expected = manifest["files"]
    seen = set()
    for directory, subdirectories, filenames in os.walk(source, onerror=raise_walk_error):
        folder = Path(directory)
        if any((folder / name).is_symlink() for name in subdirectories):
            raise StateError("Extracted portable state contains a symbolic link")
        for filename in filenames:
            member = folder / filename
            relative = member.relative_to(source).as_posix()
            if relative == "manifest.json":
                continue
            entry = expected.get(relative)
            if entry is None:
                raise StateError("Extracted portable state does not match its inventory")
            stamp = file_signature(member)
            if stamp is None or stamp[2] != entry["size"]:
                raise StateError("Extracted portable state member size check failed")
            destination = stage / relative
            copy_member(member, destination, stamp)
            if hash_file(destination) != entry["sha256"]:
                raise StateError("Extracted portable state member checksum failed")
            seen.add(relative)
    if seen != expected.keys():
        raise StateError("Extracted portable state does not match its inventory")


def source_subdirectory(source, *components):
    directory = source
    for component in components:
        directory /= component
        if directory.is_symlink():
            raise StateError("An implicitly selected Codex state directory is a symbolic link")
        if not directory.is_dir():
            return None
    return directory


@contextmanager
def input_state(args):
    if args.mounted_home:
        home = Path(args.mounted_home).resolve(strict=True)
        codex = source_subdirectory(home, ".codex")
        if codex is None:
            raise StateError("The mounted Codex home is unavailable on the host")
        sqlite = Path(args.sqlite_home).expanduser().resolve(strict=True) if args.sqlite_home else codex
        yield codex, sqlite, args.original_codex_home, None, "directory"
        return
    if args.source:
        source = Path(args.source).expanduser().resolve(strict=True)
        if source.is_file():
            with tempfile.TemporaryDirectory(prefix="agentctl-codex-input-") as directory:
                root = Path(directory)
                manifest = extract_archive(source, root)
                original = args.original_codex_home or (manifest or {}).get("original_codex_home")
                if manifest and args.sqlite_home:
                    raise StateError("A portable bundle already specifies its SQLite files")
                sqlite = Path(args.sqlite_home).expanduser().resolve(strict=True) if args.sqlite_home else root / "sqlite"
                yield root / "codex", sqlite, original, manifest, "archive"
            return
        bundle = source / "manifest.json"
        if stamp := file_signature(bundle):
            if args.sqlite_home:
                raise StateError("A portable bundle already specifies its SQLite files")
            if stamp[2] > MANIFEST_LIMIT:
                raise StateError("Invalid portable state manifest")
            manifest = json.loads(bundle.read_text())
            validate_manifest(manifest)
            with tempfile.TemporaryDirectory(prefix="agentctl-codex-input-") as directory:
                root = Path(directory)
                copy_extracted_bundle(source, root, manifest)
                yield root / "codex", root / "sqlite", args.original_codex_home or manifest.get("original_codex_home"), manifest, "bundle"
            return
        extracted = source_subdirectory(source, "codex")
        if extracted is not None:
            sqlite = source_subdirectory(source, "sqlite")
            if sqlite is not None or source_subdirectory(extracted, "sessions") is not None:
                yield extracted, sqlite or source / "sqlite", args.original_codex_home, None, "extracted"
                return
        for components in (("home", "coder", ".codex"), (".codex",), ()):
            root = source_subdirectory(source, *components)
            if root is None:
                continue
            if root.is_dir():
                sqlite = Path(args.sqlite_home).expanduser().resolve(strict=True) if args.sqlite_home else root
                yield root, sqlite, args.original_codex_home, None, "directory"
                return
    codex = Path(args.codex_home or os.environ.get("CODEX_HOME") or Path.home() / ".codex").expanduser().resolve(strict=True)
    if not codex.is_dir():
        raise StateError("Codex home must be a directory")
    yield codex, configured_sqlite(codex, args.sqlite_home), args.original_codex_home or str(codex), None, "home"


def fold_journals(sqlite):
    for path in sorted(sqlite.glob("*.sqlite")):
        with open_staged_database(path) as db:
            db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            db.execute("PRAGMA journal_mode=DELETE")
        for suffix in SIDECARS:
            if (path.parent / (path.name + suffix)).exists():
                raise StateError("Could not fold SQLite journal into the staged backup")


def make_bundle(codex, sqlite, original, version, output):
    with tempfile.TemporaryDirectory(prefix="agentctl-codex-capture-") as directory:
        stage = Path(directory)
        copy_snapshot(codex, sqlite, stage, history=True)
        fold_journals(stage / "sqlite")
        return publish_bundle(stage, original, version, output, "stable-files-and-sqlite-journal-replay")


def publish_bundle(stage, original, version, output, capture, provenance=None):
    output = output.expanduser().absolute()
    report = summarize(stage / "codex", stage / "sqlite", original, strict_rollouts=True)
    errors = sorted({item["code"] for item in report["diagnostics"] if item["severity"] == "error"})
    if errors:
        raise StateError("Captured state failed validation (" + ", ".join(errors) + ")")
    files = {}
    for file in sorted(stage.rglob("*")):
        if file.is_file():
            name = file.relative_to(stage).as_posix()
            bundle_member(name)
            files[name] = {"size": file.stat().st_size, "sha256": hash_file(file)}
    manifest = {
        "kind": BUNDLE_KIND,
        "schema_version": 1,
        "capture": capture,
        "codex_version": version,
        "original_codex_home": original,
        "databases": report["databases"],
        "files": files,
    }
    if provenance is not None:
        manifest["migration"] = provenance
    validate_manifest(manifest)
    with tempfile.NamedTemporaryFile(dir=output.parent, prefix=".agentctl-state-") as temporary:
        with tarfile.open(fileobj=temporary, mode="w", format=tarfile.PAX_FORMAT) as archive:
            data = json_bytes(manifest)
            info = tarfile.TarInfo("manifest.json")
            info.mode = 0o600
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
            for name in files:
                file = stage / name
                info = tarfile.TarInfo(name)
                info.size = files[name]["size"]
                info.mode = 0o600
                info.mtime = file.stat().st_mtime
                with file.open("rb") as stream:
                    archive.addfile(info, stream)
        temporary.flush()
        os.fsync(temporary.fileno())
        # Publishing through an exclusive link preserves any existing destination.
        os.link(temporary.name, output)
    return {"bundle": str(output), "files": len(files), "diagnostics": report["diagnostics"]}
