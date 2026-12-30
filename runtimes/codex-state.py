#!/usr/bin/env python3
"""Host-facing agentctl state CLI."""

import argparse
import json
from pathlib import Path
import os
import select
import sqlite3
import subprocess
import sys
import tarfile
import tempfile

if sys.version_info < (3, 11):
    sys.exit("agentctl state requires Python 3.11 or newer")

from codex_state import (
    BUNDLE_KIND,
    StateError,
    copy_snapshot,
    executable_version,
    extract_archive,
    input_state,
    json_bytes,
    make_bundle,
    summarize,
)
from codex_state_migration import run_migration


def write_stdout(data):
    fd = sys.stdout.fileno()
    pending = memoryview(data)
    while pending:
        try:
            pending = pending[os.write(fd, pending):]
        except BlockingIOError:
            select.select([], [fd], [])


def parse_args(argv):
    parser = argparse.ArgumentParser(prog="agentctl state")
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("inspect", "backup"):
        cli = commands.add_parser(command)
        origin = cli.add_mutually_exclusive_group()
        origin.add_argument("--source", help="Codex home, extracted state, or state tar")
        origin.add_argument("--codex-home", help="native Codex home (default: CODEX_HOME or ~/.codex)")
        origin.add_argument("--name", help="stopped agentctl container")
        origin.add_argument("--image", help="existing agentctl backup image")
        origin.add_argument("--mounted-home", help=argparse.SUPPRESS)
        cli.add_argument("--sqlite-home", help="explicit SQLite directory")
        cli.add_argument("--original-codex-home", help="original state path recorded in an older archive")
        cli.add_argument("--codex-bin", help="trusted Codex executable to query for version")
        cli.add_argument("--runtime", choices=("codex",), default="codex", help=argparse.SUPPRESS)
        cli.add_argument("--json", action="store_true", help="emit JSON")
        if command == "inspect":
            privacy = cli.add_mutually_exclusive_group()
            privacy.add_argument("--show-paths", action="store_true", help="include working directory counts and project roots")
            privacy.add_argument("--redact", action="store_true", help="report aggregates only (default)")
        else:
            cli.add_argument("--out", required=True, type=Path)
    cli = commands.add_parser("extract")
    cli.add_argument("--archive", type=Path, required=True)
    cli.add_argument("--out", type=Path, required=True)
    cli.add_argument("--json", action="store_true")
    migrate = commands.add_parser("migrate", help="relocate and merge pinned Codex bundles")
    operations = migrate.add_subparsers(dest="migration_command", required=True)
    plan = operations.add_parser("plan")
    plan.add_argument("--manifest", type=Path, required=True)
    plan.add_argument("--out", type=Path, required=True)
    plan.add_argument("--json", action="store_true")
    for operation in ("apply", "verify"):
        operation_cli = operations.add_parser(operation)
        operation_cli.add_argument("--plan", type=Path, required=True)
        operation_cli.add_argument("--json", action="store_true")
        if operation == "apply":
            operation_cli.add_argument("--dry-run", action="store_true")
        else:
            operation_cli.add_argument("--native", action="store_true", help="compare history through Codex App Server")
            operation_cli.add_argument("--codex-bin", help="trusted Codex executable matching the plan version")
    operation_cli = operations.add_parser("prepare-restore")
    operation_cli.add_argument("--plan", type=Path, required=True)
    operation_cli.add_argument("--out", type=Path, required=True)
    operation_cli.add_argument("--json", action="store_true")
    restore = commands.add_parser("restore", help="install structurally verified history into a fresh stopped container")
    restore.add_argument("--name", required=True)
    restore.add_argument("--plan", required=True, type=Path)
    restore.add_argument("--dry-run", action="store_true")
    restore.add_argument("--json", action="store_true")
    return parser.parse_args(argv)


def main(argv):
    args = parse_args(argv)
    try:
        if args.command == "restore":
            raise StateError("Run managed restore through agentctl state restore")
        if args.command == "migrate":
            result = run_migration(args)
        elif args.command == "extract":
            if os.path.lexists(args.out):
                raise FileExistsError
            with tempfile.TemporaryDirectory(dir=args.out.parent, prefix=".agentctl-state-extract-") as directory:
                staged = Path(directory) / "state"
                staged.mkdir(mode=0o700)
                manifest = extract_archive(args.archive, staged)
                if os.path.lexists(args.out):
                    raise FileExistsError
                staged.rename(args.out)
            result = {"output": str(args.out), "kind": BUNDLE_KIND if manifest else "legacy-archive"}
        else:
            with input_state(args) as (codex, sqlite, original, manifest, kind):
                version = (manifest or {}).get("codex_version")
                if args.codex_bin or kind == "home":
                    version = executable_version(args.codex_bin)
                if args.command == "backup":
                    result = make_bundle(codex, sqlite, original, version, args.out)
                else:
                    with tempfile.TemporaryDirectory(prefix="agentctl-codex-inspect-") as directory:
                        stage = Path(directory)
                        journals = copy_snapshot(codex, sqlite, stage, history=False)
                        result = summarize(codex, stage / "sqlite", original, show_paths=args.show_paths)
                    result["source"] = {
                        "kind": kind,
                        "codex_version": version,
                        "split_sqlite_home": sqlite != codex and (bool(args.sqlite_home) or kind in ("home", "directory")),
                    }
                    result["source"]["sqlite_journal_bytes"] = journals
    except StateError as error:
        message = str(error)
    except FileExistsError:
        message = "The output already exists"
    except (OSError, ValueError, sqlite3.Error, tarfile.TarError, subprocess.SubprocessError):
        message = "Unable to read or validate the selected Codex state or write the output"
    else:
        if args.json or args.command in ("inspect", "migrate"):
            write_stdout(json_bytes(result))
        else:
            write_stdout(((result.get("bundle") or result["output"]) + "\n").encode())
        return 0
    if args.json:
        write_stdout(json_bytes({"schema_version": 1, "error": message}))
    else:
        print(f"agentctl state: {message}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
