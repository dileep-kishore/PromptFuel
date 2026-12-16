"""Project local usage counters into bounded, versioned SSH responses.

Runs on the system Python (including macOS 3.9) with no installed packages.
Codex record keys and token inclusion rules follow CodexBar's MIT schema 2.
"""

from __future__ import annotations

import datetime as dt
import errno
import hashlib
import json
import os
import re
import select
import selectors
import signal
import sqlite3
import stat
import subprocess
import sys
import time
from contextlib import closing, contextmanager
from pathlib import Path
from zoneinfo import ZoneInfo

DAY = 86_400_000
PAGE = 20_000
MAX_FILE_LINE = 12 * 1024 * 1024
MAX_LEDGER = 32 * 1024 * 1024
MAX_INPUT = 5 * 1024**3
MAX_EVENTS = 100_000
DIGEST = re.compile(r"[a-f0-9]{64}\Z")
MODEL = re.compile(
    r"(?:openai/|anthropic/)?(?:gpt-|codex-|claude-|o[134](?:-|$))[a-z0-9.-]{0,80}\Z"
)
UTC = dt.timezone.utc
AG_ALIAS = re.compile(r"antigravity:(?:7|11|12):[A-Za-z0-9._-]{1,240}\Z", re.ASCII)
AG_RATE_MODEL = re.compile(
    r"(?:gemini-[1-9][0-9]?(?:\.[0-9]{1,2})?-(?:pro|flash(?:-lite)?)"
    r"(?:-preview(?:-[0-9]{2}-[0-9]{2})?|-[0-9]{3})?"
    r"|claude-(?:sonnet|opus|haiku)-[1-9][0-9]?(?:-[0-9]{1,2})?(?:-[0-9]{8})?)\Z",
    re.ASCII,
)
AG_RATE_SUFFIX = re.compile(
    r"(?:-(?:extra-low|low|medium|high|tiered|control|thinking|agent|orchestrator|trial|n|r))+\Z"
)
UNSUPPORTED_WORK_MODEL = "unsupported"
EPOCH = dt.datetime(1970, 1, 1, tzinfo=UTC)
RFC3339 = re.compile(
    r"(\d{4}-\d\d-\d\d[Tt]\d\d:\d\d:\d\d)(?:\.(\d+))?([Zz]|[+-](?:[01]\d|2[0-3]):[0-5]\d)",
    re.ASCII,
)


def packed(value: object) -> bytes:
    return json.dumps(value, separators=(",", ":"), allow_nan=False).encode()


def digest(*parts: str) -> str:
    framed = b"".join(str(len(x.encode())).encode() + b":" + x.encode() for x in parts)
    return hashlib.sha256(framed).hexdigest()


def integer(value: object) -> int:
    if type(value) is not int or not 0 <= value <= 10**13:
        raise ValueError("invalid counter")
    return value


def millis(value: str) -> int:
    match = RFC3339.fullmatch(value)
    if match is None:
        raise ValueError("invalid timestamp")
    seconds, fraction, zone = match.groups()
    if zone.upper() == "Z":
        zone = "+00:00"
    delta = dt.datetime.fromisoformat(seconds.upper() + zone) - EPOCH
    return (delta.days * 86400 + delta.seconds) * 1000 + int(
        ((fraction or "") + "000")[:3]
    )


def read_json(path: Path, limit: int) -> dict:
    with path.open("rb") as stream:
        raw = stream.read(limit + 1)
    if len(raw) > limit:
        raise ValueError("file limit")
    return json.loads(raw)


def files(roots: list, since: int, failure) -> list:
    seen, paths = set(), []
    visits = 0
    for root in roots:
        if not root.is_dir():
            continue
        for parent, _, names in os.walk(
            root, followlinks=False, onerror=lambda _: failure()
        ):
            for name in names:
                visits += 1
                if visits > 160000:
                    raise ValueError("file count limit")
                if not name.endswith(".jsonl"):
                    continue
                path = Path(parent, name)
                try:
                    st = path.stat()
                    key = (st.st_dev, st.st_ino)
                    if key in seen or st.st_mtime_ns < since * 1_000_000:
                        continue
                    if not path.is_file() or path.is_symlink():
                        failure()
                        continue
                    seen.add(key)
                    paths.append((path, st))
                except OSError:
                    failure()
    return paths


class TransferLimit(RuntimeError):
    pass


class Projection:
    def __init__(self, start: int, end: int):
        self.start, self.end = start, end
        self.rows = {}
        self.conflicts = set()
        self.conflict_groups = []
        self.alias_evidence = []
        self.complete = set(range(start, end, DAY))
        self.available = True
        self.split = False
        self.account_scope = None
        self.provider_time = None
        self.notes = set()

    def gap(self, note="excluded", stamp=None):
        self.notes.add(note)
        if stamp is None:
            self.complete.clear()
        else:
            self.complete.discard(stamp // DAY * DAY)

    def add(self, row: dict):
        key = row["id"]
        if key in self.conflicts:
            return
        old = self.rows.get(key)
        if old and old != row:
            if merge_pricing(old, row):
                return
            self.conflicts.add(key)
            self.rows.pop(key)
            self.gap("conflict", old["stamp"])
            self.gap("conflict", row["stamp"])
        else:
            self.rows[key] = row
        if len(self.rows) + len(self.conflicts) > MAX_EVENTS:
            raise TransferLimit("record count limit")


def native_row(
    key: str, stamp: int, account: str, usage: list, model: object, tier="standard"
):
    label = model if isinstance(model, str) and MODEL.fullmatch(model) else None
    row = {
        "id": key,
        "stamp": stamp,
        "account": account,
        "usage": usage,
        "model": label,
        "tier": tier if tier in ("standard", "priority", "included") else None,
    }
    if (tier is not None and row["tier"] is None) or (
        model and label is None and tier != "included"
    ):
        row["pricingUnavailable"] = True
    return row


def merge_pricing(saved: dict, copy: dict) -> bool:
    """Merge pricing evidence only for identical token measurements."""
    if saved["account"] not in ("claude", "unattributed") or any(
        saved[key] != copy[key] for key in ("stamp", "account", "usage")
    ):
        return False
    if saved.get("pricingUnavailable") or copy.get("pricingUnavailable") or any(
        saved[key] and copy[key] and saved[key] != copy[key] for key in ("model", "tier")
    ):
        saved.update(model=None, tier=None, pricingUnavailable=True)
    else:
        saved["model"] = saved["model"] or copy["model"]
        saved["tier"] = saved["tier"] or copy["tier"]
    return True


def parse_claude(obj, out, stream_rows):
    if obj.get("type") != "assistant":
        return
    message = obj.get("message") or {}
    usage = message.get("usage")
    if not isinstance(usage, dict):
        return
    stamp = millis(obj["timestamp"])
    if message.get("model") == "<synthetic>":
        return
    message_id = message.get("id")
    request = obj.get("requestId") or obj.get("request_id")
    session = obj.get("sessionId")
    if not message_id or not (request or session):
        if out.start <= stamp < out.end:
            out.gap("unidentified", stamp)
        return
    key = digest(
        "claude", "request" if request else "session", request or session, message_id
    )
    # Older completed records omit stop_reason. An explicit null is a streaming snapshot.
    pending = ("stop_reason" in message and message["stop_reason"] is None) or not (
        {"input_tokens", "output_tokens"} <= usage.keys()
    )
    previous = stream_rows.get(key)
    if previous is not None and (previous[1] is not None, previous[0]) > (
        not pending,
        stamp,
    ):
        return
    row = None
    if not pending:
        inp, cached, creation, output = [
            integer(usage.get(k, 0))
            for k in (
                "input_tokens",
                "cache_read_input_tokens",
                "cache_creation_input_tokens",
                "output_tokens",
            )
        ]
        long_write = integer(
            (usage.get("cache_creation") or {}).get("ephemeral_1h_input_tokens", 0)
        )
        if long_write > creation:
            if out.start <= stamp < out.end:
                out.gap("invalid", stamp)
            return
        row = native_row(
            key,
            stamp,
            "claude",
            [inp, cached, creation, long_write, output, 0],
            message.get("model"),
            "fast" if message.get("speed") == "fast" else "standard",
        )
    stream_rows[key] = (stamp, row)
    if len(stream_rows) > MAX_EVENTS:
        raise TransferLimit("file record limit")


class ClaudeRequests:
    """Resolve streamed responses across aliased, truncated and copied session files."""

    def __init__(self):
        self.winners = {}
        self.conflicts = set()

    def merge(self, stream_rows: dict, out: Projection) -> None:
        for key, candidate in stream_rows.items():
            stamp, row = candidate
            if key in self.conflicts:
                if row is not None:
                    self.mark_conflict(out, key, stamp)
                continue
            old = self.winners.get(key)
            if old is None:
                self.winners[key] = candidate
            elif row is not None and old[1] is not None and old[1] != row:
                if merge_pricing(old[1], row):
                    continue
                self.conflicts.add(key)
                del self.winners[key]
                self.mark_conflict(out, key, old[0])
                self.mark_conflict(out, key, stamp)
            elif (row is not None, stamp) > (old[1] is not None, old[0]):
                self.winners[key] = candidate
            if len(self.winners) + len(self.conflicts) > MAX_EVENTS:
                raise TransferLimit("record count limit")

    @staticmethod
    def mark_conflict(out: Projection, key: str, stamp: int) -> None:
        if out.start <= stamp < out.end:
            out.gap("conflict", stamp)
            out.conflicts.add(key)

    def finish(self, out: Projection) -> None:
        for stamp, row in self.winners.values():
            if out.start <= stamp < out.end:
                if row is None:
                    out.gap("incomplete", stamp)
                else:
                    out.add(row)


def codex_counts(usage: dict) -> tuple:
    inp, cached, output, reasoning = [
        integer(usage.get(k, 0) if i in (1, 3) else usage[k])
        for i, k in enumerate(
            (
                "input_tokens",
                "cached_input_tokens",
                "output_tokens",
                "reasoning_output_tokens",
            )
        )
    ]
    if cached > inp or reasoning > output:
        raise ValueError("invalid subsets")
    return inp, cached, output, reasoning


def scan_native(home: Path, source: str, out: Projection) -> None:
    is_codex = source == "codex"
    roots = (
        [
            home / part / suffix
            for part in (".codex", ".codex_work")
            for suffix in ("sessions", "archived_sessions")
        ]
        if is_codex
        else [home / ".claude/projects"]
    )
    if not any(p.is_dir() for p in roots):
        out.available = False
        out.gap("absent")
        return
    bytes_read = 0
    claude = ClaudeRequests() if not is_codex else None
    for path, before in files(roots, out.start, out.gap):
        owner = None
        stream_rows = {}
        try:
            with path.open("rb") as stream:
                while True:
                    data = stream.readline(MAX_FILE_LINE + 1)
                    if not data:
                        break
                    bytes_read += len(data)
                    if bytes_read > MAX_INPUT:
                        raise TransferLimit("scan size limit")
                    if len(data) > MAX_FILE_LINE:
                        out.gap("oversize")
                        while data and not data.endswith(b"\n"):
                            data = stream.readline(MAX_FILE_LINE)
                            bytes_read += len(data)
                            if bytes_read > MAX_INPUT:
                                raise TransferLimit("scan size limit")
                        continue
                    if is_codex:
                        if not any(
                            m in data
                            for m in (
                                b'"session_meta"',
                                b'"token_usage_record"',
                                b'"token_count"',
                            )
                        ):
                            continue
                    elif b'"usage"' not in data and b'"assistant"' not in data[:200]:
                        continue
                    try:
                        obj = json.loads(data)
                        if not is_codex:
                            parse_claude(obj, out, stream_rows)
                            continue
                        kind = obj.get("type")
                        payload = obj.get("payload") or {}
                        if kind == "session_meta":
                            if owner is None:
                                owner = payload.get("id")
                            continue
                        if kind != "token_usage_record":
                            if (
                                kind == "event_msg"
                                and payload.get("type") == "token_count"
                            ):
                                ts = millis(obj["timestamp"])
                                if out.start <= ts < out.end:
                                    out.gap("legacy", ts)
                            continue
                        stamp = millis(obj["timestamp"])
                        if not out.start <= stamp < out.end:
                            continue
                        thread, response = (
                            payload.get("thread_id"),
                            payload.get("response_id"),
                        )
                        if (
                            not owner
                            or owner != thread
                            or payload.get("session_id", owner) != owner
                            or not response
                        ):
                            out.gap("unowned", stamp)
                            continue
                        inp, cached, output, reasoning = codex_counts(payload["usage"])
                        totals = codex_counts(payload["thread_token_usage"])
                        if any(
                            c > limit
                            for c, limit in zip(
                                (inp, cached, output, reasoning), totals
                            )
                        ):
                            out.gap("invalid", stamp)
                            continue
                        model = payload.get("model")
                        if model and "/" in model and not model.startswith("openai/"):
                            continue
                        key = digest("codex", thread, response)
                        out.add(
                            native_row(
                                key,
                                stamp,
                                "unattributed",
                                [inp - cached, cached, 0, 0, output, reasoning],
                                model,
                                None,
                            )
                        )
                    except (
                        KeyError,
                        TypeError,
                        ValueError,
                        AttributeError,
                        OverflowError,
                    ):
                        out.gap("invalid")
            if claude is not None:
                claude.merge(stream_rows, out)
            after = path.stat()
            if (after.st_size, after.st_mtime_ns) != (
                before.st_size,
                before.st_mtime_ns,
            ):
                out.gap("changing")
        except OSError:
            out.gap("readError")
    if claude is not None:
        claude.finish(out)


class PageExpired(RuntimeError):
    pass


PAGE_SIGNALS = (signal.SIGALRM, signal.SIGHUP, signal.SIGTERM)


@contextmanager
def page_budget(duration_ms: int, expires_ms: int | None):
    if not 0 < duration_ms <= 65_000:
        raise ValueError("invalid budget")
    seconds = duration_ms / 1000
    if expires_ms is not None:
        seconds = min(seconds, (expires_ms - time.time_ns() // 1_000_000) / 1000)
    if seconds <= 0:
        raise PageExpired("page expired")

    def interrupt(*_):
        raise PageExpired("page interrupted")

    previous = {sig: signal.signal(sig, interrupt) for sig in PAGE_SIGNALS}
    try:
        signal.setitimer(signal.ITIMER_REAL, seconds)
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        for sig, handler in previous.items():
            signal.signal(sig, handler)


def wait_for_remote_exit(pid: int, deadline: float) -> None:
    """Wait for exit without reaping the PID that reserves the remote process group."""
    if hasattr(os, "waitid"):
        while os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT | os.WNOHANG) is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError()
            time.sleep(min(0.01, remaining))
        return

    # Darwin's system Python 3.9 has kqueue but lacks os.waitid. A zombie is already invisible to EVFILT_PROC.
    with closing(select.kqueue()) as queue:
        event = select.kevent(
            pid,
            filter=select.KQ_FILTER_PROC,
            flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
            fflags=select.KQ_NOTE_EXIT,
        )
        try:
            seen = queue.control([event], 1, max(0, deadline - time.monotonic()))
        except ProcessLookupError:
            return
        if not seen:
            raise TimeoutError()
        if seen[0].flags & select.KQ_EV_ERROR and seen[0].data not in (0, errno.ESRCH):
            raise OSError(seen[0].data, "Unable to observe CLI exit")


def darwin_group_exited(pid: int) -> bool:
    import ctypes

    deadline = time.monotonic() + 0.1
    try:
        wait_for_remote_exit(pid, deadline)
    except TimeoutError:
        return False

    # Keep the leader unreaped while launchd removes any other exiting group members.
    members = (ctypes.c_int * 2)()
    list_members = ctypes.CDLL("/usr/lib/libproc.dylib").proc_listpgrppids
    list_members.argtypes = (ctypes.c_int, ctypes.POINTER(ctypes.c_int), ctypes.c_int)
    while True:
        if list_members(pid, members, ctypes.sizeof(members)) == 1 and members[0] == pid:
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(0.01, remaining))


@contextmanager
def cli_process(command: list, env: dict):
    interrupted = False

    def defer_interrupt(*_):
        nonlocal interrupted
        interrupted = True

    def restore_handlers():
        for sig, handler in previous.items():
            signal.signal(sig, handler)

    # A signal received while Popen creates the child must wait until our cleanup owns its PID.
    previous = {sig: signal.signal(sig, defer_interrupt) for sig in PAGE_SIGNALS}
    remote = bool(os.environ.get("SSH_CONNECTION"))
    # SIG_IGN can auto-reap children. This single-threaded projector is its CLI's only waiter.
    child_signal = signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    try:
        child = subprocess.Popen(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            start_new_session=remote,
        )
        try:
            restore_handlers()
            if interrupted:
                raise PageExpired("page interrupted")
            yield child, remote
        finally:
            mask = signal.pthread_sigmask(signal.SIG_BLOCK, PAGE_SIGNALS)
            try:
                # The local CLI shares the Swift runner's killable group. Remote children need their own group.
                if child.returncode is None:
                    try:
                        if remote:
                            try:
                                os.killpg(child.pid, signal.SIGKILL)
                            except PermissionError:
                                if sys.platform != "darwin" or not darwin_group_exited(child.pid):
                                    raise
                        else:
                            child.kill()
                    except ProcessLookupError:
                        pass
                    child.wait(timeout=1)
            finally:
                child.stdout.close()
                signal.pthread_sigmask(signal.SIG_SETMASK, mask)
    finally:
        signal.signal(signal.SIGCHLD, child_signal)
        restore_handlers()


def run_cli(path: Path, codex_home: Path, start: int, end: int):
    command = [
        str(path),
        "cost",
        "--provider",
        "codex",
        "--identified-only",
        "--format",
        "json",
        "--days",
        str((end - start) // DAY),
        "--identified-end",
        str(end - 1),
    ]
    env = {
        "HOME": str(codex_home.parent),
        "CODEX_HOME": str(codex_home),
        "PATH": "/usr/bin:/bin",
    }
    with cli_process(command, env) as (child, remote):
        buf = bytearray()
        deadline = time.monotonic() + 36
        with closing(selectors.DefaultSelector()) as selector:
            selector.register(child.stdout, selectors.EVENT_READ)
            while True:
                wait = deadline - time.monotonic()
                if wait <= 0 or not selector.select(wait):
                    raise TimeoutError()
                data = os.read(child.stdout.fileno(), 65536)
                if not data:
                    break
                buf.extend(data)
                if len(buf) > MAX_LEDGER:
                    raise TransferLimit("ledger size")
        if remote:
            wait_for_remote_exit(child.pid, deadline)
        else:
            child.wait(timeout=max(0.1, deadline - time.monotonic()))
    if child.returncode:
        raise ValueError("native ledger unavailable")
    return json.loads(buf)


def codex(home: Path, out: Projection):
    cli = next(
        (
            p
            for p in [
                Path("/opt/homebrew/bin/codexbar"),
                Path("/usr/local/bin/codexbar"),
                Path("/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI"),
            ]
            if p.is_file() and os.access(p, os.X_OK)
        ),
        None,
    )
    if not cli:
        scan_native(home, "codex", out)
        out.gap("projected")
        return out
    # Distinct homes can share an active archive but own separate archived_sessions.
    seen = set()
    for profile in (home / ".codex", home / ".codex_work"):
        paths = [profile / "sessions", profile / "archived_sessions"]
        key = tuple(os.path.realpath(p) if p.is_dir() else None for p in paths)
        if key in seen or key == (None, None):
            continue
        seen.add(key)
        j = run_cli(cli, profile, out.start, out.end)
        if (
            j.get("schemaVersion"),
            j.get("provider"),
            j.get("startUnixMs"),
            j.get("endUnixMs"),
        ) != (2, "codex", out.start, out.end - 1):
            raise ValueError("unexpected Codex schema")
        records, conflicts = j["records"], j["conflictingIDs"]
        if len(records) > 50000 or len(conflicts) > 50000:
            raise TransferLimit("ledger count")
        if j["partial"] or j["excludedCount"] or conflicts:
            out.gap("excluded")
        for key in conflicts:
            if not DIGEST.fullmatch(key):
                raise ValueError("invalid ID")
            out.conflicts.add(key)
            out.rows.pop(key, None)
        for r in records:
            inp, cached = integer(r["inputTokens"]), integer(r["cacheReadTokens"])
            output, reasoning = (
                integer(r["outputTokens"]),
                integer(r.get("reasoningTokens") or 0),
            )
            stamp, key = integer(r["timestampUnixMs"]), r["id"]
            if (
                cached > inp
                or reasoning > output
                or not DIGEST.fullmatch(key)
                or not out.start <= stamp < out.end
            ):
                raise ValueError("invalid ledger record")
            tier = (
                "included" if r.get("includedInPlan") is True else r.get("pricingMode")
            )
            out.add(
                native_row(
                    key,
                    stamp,
                    "unattributed",
                    [inp - cached, cached, 0, 0, output, reasoning],
                    r.get("model"),
                    tier,
                )
            )
    if not seen:
        out.available = False
        out.gap("absent")
    return out


def grok(home: Path, out: Projection):
    file = home / ".t3/userdata/usage-cursor-account-cache-v2.json"
    if not file.is_file():
        out.available = False
        out.gap("absent")
        return
    doc = read_json(file, 24 << 20)
    if doc.get("version") != 2:
        raise ValueError("unknown Cursor cache")
    accounts = list(doc["accounts"].values())
    if len(accounts) != 1:
        out.available = False
        out.gap("ambiguous")
        return
    source, strs = accounts[0], doc["strings"]
    if not DIGEST.fullmatch(source["accountKey"]):
        raise ValueError("unknown account scope")
    out.account_scope = digest("cursor-account", source["accountKey"])
    out.provider_time = integer(source["fetchedAtMs"])
    low, high = (
        integer(source["sinceMs"]),
        min(integer(source["untilMs"]), integer(source["fetchedAtMs"])),
    )
    out.complete = {day for day in out.complete if low <= day and day + DAY <= high}
    for r in source["records"]:
        stamp = integer(r[0])
        if not out.start <= stamp < out.end:
            continue
        model = strs[integer(r[1])].lower()
        is_model, is_bot = (
            bool(re.match(r"grok-4\.7(?:$|[-/])", model)),
            model.startswith("grok-bot-"),
        )
        if not (is_model or is_bot):
            continue
        if not isinstance(r[8], str) or not r[8]:
            out.gap("unidentified", stamp)
            continue
        key = digest("cursor", source["accountKey"], r[8])
        row = native_row(key, stamp, "grok", [0] * 6, None, None)
        row.update(grokModel=is_model, grokBot=is_bot)
        out.add(row)


def file_signature(path: Path) -> tuple:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("untrusted cache file")
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def work_sessions(database: Path) -> set[str]:
    # A normal read-only transaction sees committed WAL rows. Immutable mode ignores a live WAL.
    original = file_signature(database)
    with database.open("rb") as f:
        header = f.read(100)
    wal = Path(str(database) + "-wal")
    uri = database.as_uri() + "?mode=ro"
    checkpointed = False
    if header[18:19] == b"\x02" and not Path(str(database) + "-shm").is_file():
        if wal.exists() and wal.stat().st_size:
            raise ValueError("live database read-only snapshot unavailable")
        # A closed, checkpointed WAL database can be opened without creating shared-memory sidecars.
        checkpointed = True
        uri += "&immutable=1"
    with closing(sqlite3.connect(uri, uri=True, timeout=0.3)) as connection:
        connection.execute("PRAGMA query_only=ON")
        until = time.monotonic() + 2
        connection.set_progress_handler(lambda: int(time.monotonic() >= until), 1000)
        query = """SELECT json_extract(payload_json, '$.nativeThreadRef.nativeId'), provider_instance_id
                   FROM orchestration_v2_projection_provider_threads
                   WHERE driver='antigravity' AND json_extract(payload_json, '$.nativeThreadRef.strength')='strong'
                   LIMIT 50001"""
        work, others = set(), set()
        for i, (session, instance) in enumerate(connection.execute(query)):
            if i == 50_000:
                raise ValueError("session limit")
            if isinstance(session, str) and 0 < len(session) <= 256:
                (work if instance == "antigravity" else others).add(session)
    if checkpointed and (
        file_signature(database) != original or wal.exists() and wal.stat().st_size
    ):
        raise ValueError("checkpoint changed during session verification")
    return work - others


class WorkRequests:
    """Group T3 generation candidates by every request alias before applying the weekly window."""

    def __init__(self):
        self.parents = {}
        self.rows = []

    def root(self, alias: str) -> str:
        parent = self.parents
        while alias != parent[alias]:
            parent[alias] = parent[parent[alias]]
            alias = parent[alias]
        return alias

    def add(
        self,
        candidate: list,
        out: Projection,
        retained: int,
        observed: int,
        strings: list,
    ) -> None:
        quality = integer(candidate[11])
        raw_stamp = candidate[0]
        # Quality 0 can be a filesystem mtime with fractional milliseconds.
        if quality < 2 and type(raw_stamp) is float and 0 <= raw_stamp <= 10**13:
            raw_stamp = int(raw_stamp)
        stamp = integer(raw_stamp)
        if not retained <= stamp <= observed:
            return
        aliases = candidate[12]
        if not isinstance(aliases, list) or len(aliases) > 64:
            raise ValueError("invalid request aliases")
        if not aliases:
            if out.start <= stamp < out.end:
                out.notes.add("unidentified")
            return
        if not all(isinstance(a, str) and AG_ALIAS.fullmatch(a) for a in aliases):
            raise ValueError("unsupported request alias")
        for alias in aliases:
            self.parents.setdefault(alias, alias)
        head = self.root(aliases[0])
        for alias in aliases[1:]:
            other = self.root(alias)
            self.parents[other] = head
        usage = tuple(integer(n) for n in candidate[3:8])
        if (
            quality not in (0, 1, 2)
            or any(n > 10_000_000_000 for n in usage)
            or usage[4] > usage[3]
        ):
            raise ValueError("invalid request metrics")
        self.rows.append(
            (aliases[0], stamp, quality, usage, work_rate_model(candidate, strings))
        )
        if len(self.rows) > MAX_EVENTS or len(self.parents) > 3 * MAX_EVENTS:
            raise ValueError("weekly request limit")

    def finish(self, out: Projection, until: int) -> None:
        groups, alias_sets = {}, {}
        for alias, stamp, quality, usage, model in self.rows:
            groups.setdefault(self.root(alias), []).append(
                (stamp, quality, usage, model)
            )
        for alias in self.parents:
            keys = alias_sets.setdefault(self.root(alias), [])
            keys.append(digest("antigravity-work-request", alias))
            if len(keys) > 64:
                raise ValueError("weekly alias component limit")
        for group, copies in groups.items():
            times = {stamp for stamp, quality, _, _ in copies if quality == 2}
            aliases = sorted(alias_sets[group])
            if times and not any(out.start <= stamp < until for stamp in times):
                prior = [stamp for stamp in times if stamp < out.start]
                if prior:
                    out.alias_evidence.append(
                        {"aliases": aliases, "priorStamp": max(prior)}
                    )
                continue
            if times and (min(times) < out.start or max(times) >= out.end):
                out.conflicts.update(aliases)
                out.conflict_groups.append(aliases)
                out.notes.add("conflict")
                continue
            # T3 step and generation copies can update different counters for one request.
            uncached, cached, written, output, reasoning = map(
                max, zip(*(usage for _, _, usage, _ in copies))
            )
            usage = [uncached, cached, written, 0, output, reasoning]
            models = {model for _, _, _, model in copies if model is not None}
            pricing = {}
            if len(models) > 1 or UNSUPPORTED_WORK_MODEL in models:
                pricing["pricingUnavailable"] = True
            elif models:
                pricing["model"] = models.pop()
            if not times:
                # Other hosts can date this request. A fallback timestamp cannot assign its week.
                out.alias_evidence.append(
                    {"aliases": aliases, "usage": usage, **pricing}
                )
                if any(out.start <= stamp < until for stamp, _, _, _ in copies):
                    out.notes.add("unidentified")
                continue
            row = native_row(
                aliases[0],
                min(times),
                "work",
                usage,
                None,
                None,
            )
            row["aliases"] = aliases
            row.update(pricing)
            out.add(row)


def work_rate_model(candidate: list, strings: list) -> str | None:
    # Only quality 4 comes from concrete, request-level T3 metadata.
    if type(candidate[10]) is not int or candidate[10] != 4:
        return None
    index = candidate[1]
    if type(index) is not int or not 0 <= index < len(strings):
        return UNSUPPORTED_WORK_MODEL
    name = strings[index]
    if not isinstance(name, str) or len(name) > 100:
        return UNSUPPORTED_WORK_MODEL
    model = AG_RATE_SUFFIX.sub("", name)
    if model == "gemini-3-flash":
        model = "gemini-3-flash-preview"
    if AG_RATE_MODEL.fullmatch(model):
        return model
    if len(model) <= 80 and re.fullmatch(r"(?:gemini|claude)-[A-Za-z0-9]+(?:[.@_-][A-Za-z0-9]+)*", model):
        # The collecting Mac can look up its Vertex rate without receiving a private model name.
        return "sha256:" + hashlib.sha256(("vertex_ai/" + model).encode("ascii")).hexdigest()
    return UNSUPPORTED_WORK_MODEL


def antigravity(home: Path, out: Projection) -> None:
    out.gap("projected")
    base = (home / ".t3/userdata").resolve()
    cache = base / "usage-antigravity-cache-v1.json"
    settings = base / "settings.json"
    database = base / "statev2.sqlite"
    root = (
        base
        / "providers/antigravity"
        / hashlib.sha256(b"antigravity").hexdigest()
        / "antigravity-acp/conversations"
    )
    if not settings.is_file():
        out.available = False
        out.notes.add("absent")
        return
    signatures = {settings: file_signature(settings)}
    profile = (
        read_json(settings, 4 << 20).get("providerInstances", {}).get("antigravity", {})
    )
    driver = profile.get("driver")
    access = profile.get("usageAccess")
    config = profile.get("config") or {}
    auth = config.get("authMethod")
    project = config.get("gcpProject")
    has_project = isinstance(project, str) and bool(project.strip())
    name = profile.get("displayName")
    # Match Swift, which rejects a non-string name and the Personal name for both sign-ins.
    personal = name is not None and (
        not isinstance(name, str) or name.lower() == "antigravity - personal"
    )
    # agy 1.5.29 dropped oauth-business; a Google sign-in with a GCP project still bills that project.
    work_auth = not personal and (
        auth == "oauth-business" or (auth == "oauth-personal" and has_project)
    )
    if (
        profile.get("enabled") is False
        or access == "denied"
        or (driver is not None and driver != "antigravity")
        or (auth is not None and not work_auth)
    ):
        if file_signature(settings) != signatures[settings]:
            raise ValueError("work settings changed during read")
        out.available = False
        out.notes.add("accessDenied")
        return
    if driver != "antigravity" or access != "allowed" or not work_auth or not has_project:
        out.available = False
        out.notes.add("unowned")
        return
    out.account_scope = digest("antigravity-work-project", project)
    present = all(p.is_file() for p in (cache, database)) and root.is_dir()
    owned = work_sessions(database) if present and root.resolve() == root else set()
    if not owned:
        if file_signature(settings) != signatures[settings]:
            raise ValueError("work settings changed during read")
        out.available = False
        out.notes.add("unowned" if present else "absent")
        return
    signatures[cache] = file_signature(cache)
    doc = read_json(cache, 32 << 20)
    strings, databases = doc["strings"], doc["databases"]
    # T3 version 2 adds a per-shard model map ("m") and keeps the 13-field candidate layout read here.
    if (
        doc.get("version") not in (1, 2)
        or not isinstance(strings, list)
        or not isinstance(databases, dict)
        or len(databases) > 20_000
    ):
        raise ValueError("unknown work request cache")
    observed = signatures[cache][3] // 1_000_000
    now = time.time_ns() // 1_000_000
    if observed > now:
        raise ValueError("future source observation")
    retained = (min(now, out.end) // DAY - 30) * DAY
    requests = WorkRequests()
    matched_shard = False
    for name, entry in databases.items():
        path = Path(name)
        if (
            not path.is_absolute()
            or path.suffix != ".db"
            or path.parent.resolve() != root
            or path.is_symlink()
        ):
            continue
        if path.stem not in owned:
            out.notes.add("unowned")
            continue
        matched_shard = True
        if entry.get("n") is True:
            if "c" in entry:
                raise ValueError("conflicting source shard")
            out.notes.add("incomplete")
            continue
        candidates = entry.get("c")
        if not isinstance(candidates, list):
            raise TypeError("invalid source shard")
        for candidate in candidates:
            if not isinstance(candidate, list) or len(candidate) != 13:
                raise ValueError("invalid work request candidate")
            session = strings[integer(candidate[2])]
            if session != path.stem:
                out.notes.add("unowned")
                continue
            requests.add(candidate, out, retained, observed, strings)
    requests.finish(out, min(out.end, now + 1, observed + 1))
    if any(file_signature(p) != signature for p, signature in signatures.items()):
        raise ValueError("work source changed during read")
    if not matched_shard:
        out.available = False
        out.notes.add("unowned")
        return
    out.provider_time = observed


def project(home: Path, source: str, start: int, end: int) -> Projection:
    out = Projection(start, end)
    if source == "codex":
        return codex(home, out)
    if source == "claude":
        scan_native(home, source, out)
    elif source == "grok":
        grok(home, out)
    elif source == "antigravity":
        antigravity(home, out)
    else:
        raise ValueError("unsupported source")
    return out


def envelope(out: Projection, host: str, source: str, offset: int, expected: str):
    rows = [out.rows[k] for k in sorted(out.rows)]
    conflicts = sorted(out.conflicts)
    material = [rows, conflicts, sorted(out.complete), sorted(out.notes), out.available]
    groups = sorted(out.conflict_groups)
    evidence = sorted(out.alias_evidence, key=lambda item: item["aliases"][0])
    if source == "antigravity":
        material.extend([groups, evidence, out.provider_time, out.account_scope])
    revision = hashlib.sha256(packed(material)).hexdigest()
    if expected != "-" and expected != revision:
        raise ValueError("source changed during paging")
    size = len(rows) + len(evidence)
    if offset < 0 or offset > size:
        raise ValueError("invalid cursor")
    split = out.split or (
        source != "antigravity"
        and (size > PAGE or len(conflicts) > PAGE)
        and out.end - out.start > DAY
    )
    if len(conflicts) > PAGE and not split:
        raise ValueError("too many conflicts in one day")
    stop = min(size, offset + PAGE)
    if source == "antigravity":
        # Large alias components can reach the transport byte limit before the shared row limit.
        remaining = (8 << 20) - len(packed([groups, conflicts])) - 4096
        for index in range(offset, stop):
            item = rows[index] if index < len(rows) else evidence[index - len(rows)]
            remaining -= len(packed(item)) + 1
            if remaining < 0:
                if index == offset:
                    raise ValueError("weekly evidence exceeds page limit")
                stop = index
                break
    page = {
        "version": 1,
        "host": host,
        "source": source,
        "start": out.start,
        "end": out.end,
        "revision": revision,
        "accountScope": out.account_scope,
        "providerTime": out.provider_time,
        "available": out.available,
        "notes": sorted(out.notes),
        "complete": sorted(out.complete),
        "rows": [] if split else rows[offset:stop],
        "conflicts": [] if split else conflicts,
        "split": split,
        "offset": offset,
        "next": stop if not split and stop < size else None,
        "finished": not split and stop == size,
    }
    if source == "antigravity":
        page["conflictGroups"] = groups
        page["outsideAliases"] = []
        page["aliasEvidence"] = evidence[
            max(0, offset - len(rows)) : max(0, stop - len(rows))
        ]
    return page


def valid_work_week(start: int, end: int) -> bool:
    pacific = ZoneInfo("America/Los_Angeles")
    opening, closing = (
        dt.datetime.fromtimestamp(n / 1000, pacific) for n in (start, end)
    )
    return (
        opening.weekday() == 4
        and opening.time() == dt.time()
        and closing == opening + dt.timedelta(days=7)
        and start <= time.time_ns() // 1_000_000
    )


def main():
    host, source, start, end, offset, expected = sys.argv[1:7]
    start, end, offset = map(int, (start, end, offset))
    if (
        host not in ("local", "peer1", "peer2")
        or not 0 < end - start <= 30 * DAY
        or not (
            valid_work_week(start, end)
            if source == "antigravity"
            else start % DAY == 0
            and end % DAY == 0
            and end <= time.time_ns() // 1_000_000
        )
    ):
        raise ValueError("invalid scope")
    options = sys.argv[7:]
    fixture = options[-1:] == ["fixture"]
    if fixture:
        options = options[:-1]
    if len(options) not in (0, 2):
        raise ValueError("invalid budget arguments")
    duration = int(options[0]) if options else 55_000
    expires = int(options[1]) if options else None
    with page_budget(duration, expires):
        emit_page(host, source, start, end, offset, expected, fixture)


def emit_page(host, source, start, end, offset, expected, fixture):
    if fixture and source == "antigravity":
        out = Projection(start, end)
        out.gap("projected")
        key = digest("antigravity-work-request", "antigravity:11:fixture")
        item = native_row(key, start, "work", [70, 30, 0, 0, 40, 15], None, None)
        item["aliases"] = [key]
        out.add(item)
        out.add(item)
        out.provider_time = start
    elif fixture:
        out = Projection(start, end)
        key = digest("codex", "fixture-thread", "fixture-response")
        item = native_row(
            key, start + 1, "unattributed", [70, 30, 0, 0, 40, 15], None, None
        )
        out.add(item)
        out.add(item)
    else:
        try:
            out = project(Path.home(), source, start, end)
        except TransferLimit:
            if source == "antigravity" or end - start <= DAY:
                raise
            out = Projection(start, end)
            out.complete.clear()
            out.split = True
    payload = packed(envelope(out, host, source, offset, expected))
    if len(payload) > 8 << 20:
        raise ValueError("output size")
    sys.stdout.buffer.write(payload)
    sys.stdout.buffer.flush()


if __name__ == "__main__":
    try:
        main()
    except (
        OSError,
        ValueError,
        TypeError,
        AttributeError,
        IndexError,
        KeyError,
        RuntimeError,
        subprocess.TimeoutExpired,
        OverflowError,
        sqlite3.Error,
    ):
        sys.stderr.write(
            "History source failed validation or exceeded its scan budget.\n"
        )
        sys.exit(2)
