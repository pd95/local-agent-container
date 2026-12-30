"""Read rollout metadata and validate byte-preserving history dependencies."""

from collections import Counter, defaultdict
from contextlib import closing
import ctypes
from ctypes.util import find_library
from functools import cache
import json
import re
import shutil
import subprocess

try:
    from compression import zstd
except ImportError:
    zstd = None

DECODE_ERRORS = (OSError, EOFError, ValueError) + ((zstd.ZstdError,) if zstd is not None else ())

CHUNK_SIZE = 64 * 1024
HEADER_LIMIT = 16 * 1024 * 1024
UUID_TEXT = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
ROLLOUT_ID = re.compile(rf"({UUID_TEXT})\.jsonl(?:\.zst)?$")


class DecoderUnavailable(Exception):
    pass


class ZstdBuffer(ctypes.Structure):
    _fields_ = [("data", ctypes.c_void_p), ("size", ctypes.c_size_t), ("position", ctypes.c_size_t)]


def physical_rollout_id(name):
    match = ROLLOUT_ID.search(name)
    return match[1].lower() if match else None


@cache
def zstd_library():
    name = find_library("zstd")
    if name is None:
        return None
    try:
        library = ctypes.CDLL(name)
    except OSError:
        return None
    library.ZSTD_createDStream.restype = ctypes.c_void_p
    library.ZSTD_freeDStream.argtypes = [ctypes.c_void_p]
    library.ZSTD_freeDStream.restype = ctypes.c_size_t
    library.ZSTD_initDStream.argtypes = [ctypes.c_void_p]
    library.ZSTD_initDStream.restype = ctypes.c_size_t
    library.ZSTD_decompressStream.argtypes = [
        ctypes.c_void_p, ctypes.POINTER(ZstdBuffer), ctypes.POINTER(ZstdBuffer),
    ]
    library.ZSTD_decompressStream.restype = ctypes.c_size_t
    library.ZSTD_isError.argtypes = [ctypes.c_size_t]
    library.ZSTD_isError.restype = ctypes.c_uint
    return library


def library_chunks(path, library):
    decoder = library.ZSTD_createDStream()
    if not decoder:
        raise OSError("Unable to allocate a Zstandard decoder")
    try:
        result = library.ZSTD_initDStream(decoder)
        if library.ZSTD_isError(result):
            raise OSError("Unable to initialize a Zstandard decoder")
        output = ctypes.create_string_buffer(CHUNK_SIZE)
        with path.open("rb") as stream:
            while True:
                chunk = stream.read(CHUNK_SIZE)
                if not chunk and result == 0:
                    return
                data = ctypes.c_char_p(chunk)
                source = ZstdBuffer(ctypes.cast(data, ctypes.c_void_p), len(chunk), 0)
                while True:
                    target = ZstdBuffer(ctypes.addressof(output), CHUNK_SIZE, 0)
                    before = source.position
                    result = library.ZSTD_decompressStream(decoder, target, source)
                    if library.ZSTD_isError(result):
                        raise OSError("Invalid Zstandard rollout")
                    if target.position:
                        yield output.raw[:target.position]
                    if not chunk and result == 0:
                        return
                    if chunk and source.position == source.size and (target.position < CHUNK_SIZE or result == 0):
                        break
                    if source.position == before and target.position == 0:
                        raise OSError("Truncated Zstandard rollout")
    finally:
        library.ZSTD_freeDStream(decoder)


def rollout_chunks(path):
    if path.suffix != ".zst":
        with path.open("rb") as stream:
            yield from iter(lambda: stream.read(CHUNK_SIZE), b"")
    elif zstd is not None:
        with zstd.open(path, "rb") as stream:
            yield from iter(lambda: stream.read(CHUNK_SIZE), b"")
    elif library := zstd_library():
        yield from library_chunks(path, library)
    elif executable := shutil.which("zstd"):
        with subprocess.Popen([executable, "-dc", "--", str(path)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
            try:
                yield from iter(lambda: process.stdout.read(CHUNK_SIZE), b"")
                if process.wait() != 0:
                    raise OSError("Invalid Zstandard rollout")
            finally:
                if process.poll() is None:
                    process.kill()
    else:
        raise DecoderUnavailable


def read_rollout_header(path):
    header = bytearray()
    with closing(rollout_chunks(path)) as chunks:
        for chunk in chunks:
            line, separator, _ = chunk.partition(b"\n")
            header.extend(line)
            if len(header) > HEADER_LIMIT:
                break
            if separator:
                record = json.loads(header)
                if isinstance(record, dict) and record.get("type") == "session_meta":
                    payload = record.get("payload")
                    if isinstance(payload, dict):
                        return payload
                break
    raise ValueError("Unrecognized rollout header")


def missing_prefix_boundaries(path, offsets, *, validate_stream):
    wanted = iter(sorted(offsets))
    offset = next(wanted, None)
    start = 0
    missing = 0
    with closing(rollout_chunks(path)) as chunks:
        for chunk in chunks:
            end = start + len(chunk)
            while offset is not None and offset <= end:
                if chunk[offset - start - 1] != 10:
                    missing += 1
                offset = next(wanted, None)
            if offset is None and not validate_stream:
                return missing
            start = end
    return missing + (1 + sum(1 for _ in wanted) if offset is not None else 0)


def rollout_diagnostics(rollouts, selected, strict):
    issues = Counter()
    physical = {}
    headers = {}
    undecoded = set()
    for name, path in sorted(rollouts.items()):
        if identifier := physical_rollout_id(name):
            # A canonical path can resolve its compressed sibling. Prefer the
            # plain file when both names exist, as the native resolver does.
            physical.setdefault(identifier, name)
        try:
            headers[name] = read_rollout_header(path)
        except DecoderUnavailable:
            undecoded.add(name)
            issues["zstd_decoder_unavailable", "error" if strict else "warning"] += 1
        except DECODE_ERRORS:
            issues["rollout_header_unreadable", "error" if name in selected else "warning"] += 1

    scoped = {}
    for name, header in headers.items():
        if name in selected:
            thread, mode = selected[name]
            if header.get("id") != thread or header.get("history_mode", "legacy") != mode:
                issues["indexed_rollout_header_mismatch", "error"] += 1
            if mode == "legacy" and header.get("history_base") is not None:
                issues["invalid_inherited_rollout_reference", "error"] += 1
            account_header = header
            identifier = physical_rollout_id(name)
            if isinstance(thread, str) and identifier is not None and identifier != thread.lower() and not header.get("account_scoped"):
                # The native picker consults the original logical-ID rollout if
                # an older revert omitted the scope marker from the new leaf.
                account_header = headers.get(physical.get(thread.lower()), {})
                if account_header.get("id") != thread:
                    issues["resume_picker_original_rollout_unavailable", "warning"] += 1
            if account_header.get("id") == thread and account_header.get("account_scoped") is True:
                scoped[thread] = any(account_header.get(field) is not None
                                     for field in ("creator_user_id", "creator_account_id"))

    dependencies = {}
    offsets = defaultdict(set)
    for name, header in headers.items():
        base = header.get("history_base")
        if base is None:
            continue
        identifier = base.get("thread_id") if isinstance(base, dict) else None
        offset = base.get("end_byte_offset") if isinstance(base, dict) else None
        ordinal = base.get("end_ordinal_exclusive") if isinstance(base, dict) else None
        if (not isinstance(identifier, str) or re.fullmatch(UUID_TEXT, identifier) is None
                or type(offset) is not int or offset <= 0 or type(ordinal) is not int or ordinal <= 0):
            issues["invalid_inherited_rollout_reference", "error"] += 1
            continue
        ancestor = physical.get(identifier.lower())
        if ancestor is None:
            issues["inherited_rollout_missing", "error"] += 1
        elif ancestor in headers:
            if headers[ancestor].get("history_mode") != "paginated":
                issues["invalid_inherited_rollout_reference", "error"] += 1
            else:
                dependencies[name] = ancestor
                offsets[ancestor].add(offset)
        elif ancestor not in undecoded or strict:
            issues["inherited_rollout_unreadable", "error"] += 1

    visited = set()
    for start in dependencies:
        chain = set()
        node = start
        while node in dependencies and node not in visited and node not in chain:
            chain.add(node)
            node = dependencies[node]
        if node in chain:
            issues["inherited_rollout_cycle", "error"] += 1
        visited.update(chain)
    for name, path in rollouts.items():
        boundaries = offsets.get(name, ())
        validate_stream = strict and path.suffix == ".zst" and name not in undecoded
        if not boundaries and not validate_stream:
            continue
        try:
            count = missing_prefix_boundaries(path, boundaries, validate_stream=validate_stream)
        except DECODE_ERRORS:
            issues["rollout_stream_unreadable", "error"] += 1
            continue
        if count:
            issues["invalid_inherited_rollout_boundary", "error"] += count
    matching_account = sum(scoped.values())
    issues["resume_picker_requires_matching_account", "warning"] += matching_account
    issues["resume_picker_account_scope_without_creator", "info"] += len(scoped) - matching_account
    return [{"code": code, "severity": severity, "count": count}
            for (code, severity), count in sorted(issues.items()) if count]
