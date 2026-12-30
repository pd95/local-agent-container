"""Compare read-only App Server views in scratch Codex homes."""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading

from codex_state import StateError, extract_archive, json_bytes, open_staged_database, stored_rollout_relative


# An omitted sourceKinds filter lists only interactive threads in 0.175.0.
THREAD_SOURCE_KINDS = (
    "cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
    "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown",
)


def rebase_for_read(stage, original):
    with open_staged_database(stage / "sqlite/state_5.sqlite") as db, db:
        threads = db.execute("SELECT id, rollout_path, cwd, project_id, history_mode FROM threads ORDER BY id").fetchall()
        for thread, rollout, _, _, _ in threads:
            relative = stored_rollout_relative(rollout, original)
            if relative is None:
                raise StateError("Cannot rebase a rollout for native verification")
            db.execute("UPDATE threads SET rollout_path=? WHERE id=?", (str(stage / "codex" / relative), thread))
    return [(thread, cwd, project, mode) for thread, _, cwd, project, mode in threads]


def enqueue_messages(stdout, messages):
    try:
        for line in stdout:
            messages.put(json.loads(line))
    except (OSError, ValueError):
        pass
    finally:
        messages.put(None)


@contextmanager
def app_server(binary, stage):
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(stage),
        "CODEX_HOME": str(stage / "codex"),
        "CODEX_SQLITE_HOME": str(stage / "sqlite"),
        "TMPDIR": str(stage),
        "LANG": "C.UTF-8",
    }
    process = subprocess.Popen(
        [binary, "app-server", "--listen", "stdio://"],
        env=env, cwd=stage, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, text=True,
    )
    messages = queue.Queue()
    threading.Thread(target=enqueue_messages, args=(process.stdout, messages), daemon=True).start()
    request_id = 0

    def send(message):
        process.stdin.write(json.dumps(message) + "\n")
        process.stdin.flush()

    def call(method, params):
        nonlocal request_id
        request_id += 1
        send({"id": request_id, "method": method, "params": params})
        while True:
            try:
                message = messages.get(timeout=20)
            except queue.Empty as error:
                raise StateError(f"App Server request timed out ({method})") from error
            if message is None:
                raise StateError("App Server closed during native verification")
            if "id" in message and "method" in message:
                send({"id": message["id"], "error": {"code": -32601, "message": "Verification client handles reads only"}})
            elif message.get("id") == request_id:
                if "result" not in message:
                    raise StateError(f"App Server could not verify stored history ({method})")
                return message["result"]

    try:
        call("initialize", {
            "clientInfo": {"name": "agentctl_state_verify", "version": "1"},
            "capabilities": {"experimentalApi": True},
        })
        send({"method": "initialized"})
        yield call
    finally:
        process.stdin.close()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        process.stdout.close()


def pages(call, method, params):
    cursor = None
    used = set()
    while True:
        result = call(method, {**params, "cursor": cursor, "limit": 100, "sortDirection": "asc"})
        yield from result["data"]
        cursor = result.get("nextCursor")
        if cursor is None:
            return
        if cursor in used:
            raise StateError("App Server pagination repeated a history cursor")
        used.add(cursor)


def history_digest(call, thread, cwd, project, mode):
    legacy = mode == "legacy"
    result = call("thread/read", {"threadId": thread, "includeTurns": legacy})["thread"]
    if (result["id"], result["cwd"], result.get("projectId")) != (thread, cwd, project):
        raise StateError("App Server read differs from the expected thread metadata")
    # Legacy threads have no item projection. Only the full read includes
    # their conversation, while paginated histories need both cursor lists.
    if legacy:
        return hashlib.sha256(json_bytes(result["turns"])).hexdigest()
    digest = hashlib.sha256()
    for turn in pages(call, "thread/turns/list", {"threadId": thread}):
        digest.update(json_bytes(turn))
        for item in pages(call, "thread/items/list", {"threadId": thread, "turnId": turn["id"]}):
            digest.update(json_bytes(item))
    return digest.hexdigest()


def list_native_threads(call, **filters):
    return {
        (thread["id"], archived): (thread["cwd"], thread.get("projectId"))
        for archived in (False, True)
        for thread in pages(call, "thread/list", {
            "archived": archived,
            "currentAccountOnly": False,
            "modelProviders": [],
            "sourceKinds": THREAD_SOURCE_KINDS,
            "useStateDbOnly": True,
            **filters,
        })
    }


def verify_filtered_lists(call, target):
    metadata = {thread: (cwd, project) for thread, cwd, project, _ in target}
    listed = list_native_threads(call)
    for (thread, _), assignment in listed.items():
        if metadata.get(thread) != assignment:
            raise StateError("App Server list differs from the expected thread metadata")
    for index, field in enumerate(("cwd", "projectId")):
        groups = {assignment[index]: {} for assignment in metadata.values()}
        for key, assignment in listed.items():
            groups[assignment[index]][key] = assignment
        for value, expected in groups.items():
            if list_native_threads(call, **{field: value}) != expected:
                raise StateError(f"App Server {field} filter differs from the expected thread assignments")
    return set(listed)


def verify_native(binary, stage, guest_home, sources):
    target = rebase_for_read(stage, guest_home)
    with app_server(binary, stage) as call:
        expected = {thread: history_digest(call, thread, cwd, project, mode) for thread, cwd, project, mode in target}
        listed = verify_filtered_lists(call, target)
        visible = {
            thread["id"] for thread in pages(call, "thread/list", {"currentAccountOnly": True})
        } & expected.keys()
    listed_at_source = set()
    for source in sources:
        with tempfile.TemporaryDirectory(prefix="agentctl-codex-native-source-") as directory:
            home = Path(directory)
            manifest = extract_archive(source, home)
            threads = rebase_for_read(home, manifest["original_codex_home"])
            with app_server(binary, home) as call:
                listed_at_source.update(list_native_threads(call))
                for thread, cwd, project, mode in threads:
                    if history_digest(call, thread, cwd, project, mode) != expected.pop(thread, None):
                        raise StateError("App Server conversation content differs from the source")
    if expected:
        raise StateError("A thread in the candidate has no verified source")
    if listed != listed_at_source:
        raise StateError("App Server listing differs from the source histories")
    indexed_ids = {thread for thread, _, _, _ in target}
    listed_ids = {thread for thread, _ in listed}
    return {
        "native_threads_verified": len(target),
        "native_listed_threads": len(listed),
        "native_indexed_unlisted_threads": len(indexed_ids - listed_ids),
        "native_signed_out_list_threads": len(visible),
    }
