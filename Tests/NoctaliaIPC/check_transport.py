"""Exercise the native Noctalia helper using a new XDG runtime, state and home."""

import contextlib
import json
import os
import selectors
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
import uuid
from collections.abc import Generator
from pathlib import Path
from typing import Any

CANARY = "fixture-private-field-8f579a"
LIMIT = 131071


@contextlib.contextmanager
def server(
    binary: Path, env: dict[str, str]
) -> Generator[subprocess.Popen[bytes], None, None]:
    """Start and reap a helper belonging to the current test."""
    process = subprocess.Popen(
        [str(binary), "serve"],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
        bufsize=0,
    )
    try:
        yield process
    finally:
        if process.poll() is None:
            process.terminate()
        try:
            out, err = process.communicate(timeout=7)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate(timeout=3)
            raise
        assert CANARY.encode() not in out + err


def notice(
    process: subprocess.Popen[bytes], kind: str, timeout: float
) -> dict[str, Any]:
    """Wait for a complete notice on the helper's actual process stream."""
    assert process.stdout is not None
    deadline = time.monotonic() + timeout
    with selectors.DefaultSelector() as selector:
        selector.register(process.stdout, selectors.EVENT_READ)
        while time.monotonic() < deadline:
            assert selector.select(deadline - time.monotonic()), (
                f"missing {kind} notice"
            )
            line = process.stdout.readline(513)
            assert line.endswith(b"\n") and len(line) <= 512, "invalid stream line"
            n = json.loads(line)
            assert set(n) == {"event", "generation", "revision", "version"}
            assert (
                n["version"] == 1 and type(n["revision"]) is int and n["revision"] >= 0
            )
            assert n["event"] in {"ready", "change", "refresh", "heartbeat", "paused"}
            uuid.UUID(n["generation"])
            if n["event"] == kind:
                return n
    raise AssertionError(f"missing {kind} notice")


def command(
    binary: Path, env: dict[str, str], *args: str, ok: bool = True
) -> dict[str, Any]:
    """Check the complete shell-facing reply including its process exit status."""
    result = subprocess.run(
        [str(binary), *args], env=env, capture_output=True, check=False, timeout=12
    )
    assert (result.returncode == 0) == ok, f"unexpected exit status for {args[-1]}"
    assert CANARY.encode() not in result.stdout + result.stderr
    assert len(result.stdout) <= LIMIT + 1
    reply = json.loads(result.stdout)
    assert reply["version"] == 1 and reply["ok"] is ok
    return reply


def exact(client: socket.socket, count: int) -> bytes:
    """Read a complete bounded reply from a stream socket."""
    body = bytearray()
    while len(body) < count:
        chunk = client.recv(count - len(body))
        assert chunk, "incomplete reply"
        body.extend(chunk)
    return bytes(body)


def wire(path: Path, value: dict[str, Any] | bytes) -> dict[str, Any]:
    """Send a synthetic request directly to the native validation boundary."""
    data = value if isinstance(value, bytes) else json.dumps(value).encode()
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(3)
        client.connect(str(path))
        client.sendall(struct.pack("!I", len(data)) + data)
        (size,) = struct.unpack("!I", exact(client, 4))
        assert 0 < size <= LIMIT
        reply = exact(client, size)
    assert CANARY.encode() not in reply
    return json.loads(reply)


def reject_inputs(path: Path, generation: str) -> None:
    """Unknown fields, unsupported versions and invalid actions produce closed errors."""
    base = {"version": 1, "generation": generation, "arguments": ["display"]}
    for request, error in (
        ({**base, "private": CANARY}, "invalidRequest"),
        ({**base, "version": 2}, "unsupportedVersion"),
        ({**base, "version": True}, "unsupportedVersion"),
        ({**base, "generation": None}, "invalidRequest"),
        ({**base, "generation": str(uuid.uuid4())}, "generationChanged"),
        ({**base, "arguments": ["window", "claudeWork", CANARY]}, "invalidRequest"),
        ({**base, "arguments": ["billing", "openAI", "set", CANARY]}, "invalidRequest"),
        ({**base, "arguments": ["peer", "peer1", "-invalid"]}, "invalidRequest"),
        ({**base, "arguments": ["budget", "nan"]}, "invalidRequest"),
        (b'{"broken":', "invalidRequest"),
    ):
        reply = wire(path, request)
        assert reply["ok"] is False and reply["error"] == error, (reply, error)
        assert set(reply) == {"version", "generation", "revision", "ok", "error"}

    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(3)
        client.connect(str(path))
        client.sendall(struct.pack("!I", 2049))
        assert client.recv(1) == b"", "oversized request was accepted"


def check(binary: Path, root: Path) -> None:
    """Verify lock handoff, bounded clients, generation and preference persistence."""
    env = {
        k: v for k, v in os.environ.items() if k in {"PATH", "LD_LIBRARY_PATH", "LANG"}
    }
    for name, leaf in (
        ("HOME", "home"),
        ("XDG_RUNTIME_DIR", "run"),
        ("XDG_STATE_HOME", "state"),
        ("XDG_CONFIG_HOME", "conf"),
        ("XDG_DATA_HOME", "data"),
        ("XDG_CACHE_HOME", "cache"),
    ):
        directory = root / leaf
        directory.mkdir(mode=0o700)
        env[name] = str(directory)
    env["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=" + str(root / "unavailable-bus")
    runtime = Path(env["XDG_RUNTIME_DIR"])
    channel = runtime / "promptfuel" / "ipc"
    for invalid in [str(root / ("a" * 150)), "relative", str(root / "absent")]:
        command(binary, {**env, "XDG_RUNTIME_DIR": invalid}, "display", ok=False)
    runtime.chmod(0o755)
    with server(binary, env) as rejected:
        assert rejected.wait(timeout=3) != 0 and not channel.exists()
    runtime.chmod(0o700)

    with server(binary, env) as first:
        generation = notice(first, "ready", 20)["generation"]
        assert stat.S_IMODE(channel.parent.stat().st_mode) == 0o700
        assert stat.S_IMODE(channel.stat().st_mode) == 0o600 and channel.is_socket()
        assert stat.S_IMODE((channel.parent / "lock").stat().st_mode) == 0o600
        assert channel.stat().st_uid == os.getuid()
        with server(binary, env) as duplicate:
            assert duplicate.wait(timeout=6) != 0
        assert command(binary, env, "display")["generation"] == generation
        reject_inputs(channel, generation)
        with socket.socket(socket.AF_UNIX) as slow:
            slow.settimeout(4)
            slow.connect(str(channel))
            slow.sendall(b"\0")
            reply = command(binary, env, "--generation", generation, "display")
            assert reply["display"]["preferences"]["enabled"] == [
                "claudeWork",
                "codexPersonal",
            ]
            assert slow.recv(1) == b""
        command(binary, env, "--generation", generation, "pin", "openRouter", "on")
        assert notice(first, "refresh", 7)["generation"] == generation
        reading = command(binary, env, "--generation", generation, "display")
        assert [row["id"] for row in reading["display"]["pins"]] == [
            "claudeWork",
            "codexPersonal",
            "openRouter",
        ]
        assert notice(first, "heartbeat", 7)["generation"] == generation
        with server(binary, env) as next_owner:
            time.sleep(0.15)
            assert next_owner.poll() is None
            first.terminate()
            assert first.wait(timeout=6) == 0
            next_generation = notice(next_owner, "ready", 20)["generation"]
            assert next_generation != generation
            result = command(
                binary,
                env,
                "--generation",
                generation,
                "pin",
                "openRouter",
                "off",
                ok=False,
            )
            assert result["error"] == "generationChanged"
            restored = command(binary, env, "--generation", next_generation, "display")
            assert "openRouter" in restored["display"]["preferences"]["enabled"]
            next_owner.kill()
            assert next_owner.wait(timeout=3) == -signal.SIGKILL

    with server(binary, env) as recovered:
        assert notice(recovered, "ready", 20)["generation"] not in {
            generation,
            next_generation,
        }
    assert not channel.exists()
    settings = Path(env["XDG_CONFIG_HOME"]) / "promptfuel" / "settings-v1.json"
    settings.write_bytes(b"corrupt synthetic settings")
    with server(binary, env) as paused:
        paused_generation = notice(paused, "paused", 20)["generation"]
        result = command(
            binary, env, "--generation", paused_generation, "display", ok=False
        )
        assert result["error"] == "unavailable"
    assert settings.read_bytes() == b"corrupt synthetic settings"
    command(binary, env, "display", ok=False)
    for base in [Path(env["XDG_CONFIG_HOME"]), Path(env["XDG_STATE_HOME"])]:
        for saved in base.rglob("*"):
            if saved.is_file():
                assert CANARY.encode() not in saved.read_bytes()


if __name__ == "__main__":
    helper = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="pf-ipc-", dir="/tmp") as workspace:
        check(helper, Path(workspace))
    print(
        "IPC isolation passed: private paths, 11 wire rejections, responsive clients, heartbeat, overlap, stale generation, interrupted ownership and pin persistence."
    )
