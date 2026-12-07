"""Exercise the shipped CLI and widgets in a disposable Wayland session."""

import hashlib
import json
import os
import pwd
import shutil
import signal
import subprocess
import sys
import threading
import time
import tomllib
from collections.abc import Callable
from datetime import UTC, datetime
from importlib import import_module
from pathlib import Path

import dbus
import dbus.service
from dbus.lowlevel import SignalMessage
from dbus.mainloop.glib import DBusGMainLoop

PLUGIN = "dileep-kishore/promptfuel"
BAR = PLUGIN + ":bar"
PANEL = PLUGIN + ":panel"
HELPER = Path.home() / ".local/bin/promptfuel-noctalia"
LAYOUT = Path("/tmp/scripts/noctalia-bar.py")


def run(*argv: str | Path, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(argv, capture_output=True, text=True, timeout=15, check=check)


def msg(*args: str) -> str:
    return run("noctalia", "msg", *args).stdout.strip()


def wait(check: Callable[[], bool], action: str, seconds: float = 10.0) -> None:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if check():
                return
        except (subprocess.CalledProcessError, FileNotFoundError, ValueError):
            pass
        time.sleep(0.12)
    raise RuntimeError(f"Timed out waiting for {action}")


def start(*args: str) -> subprocess.Popen[bytes]:
    return subprocess.Popen(
        args,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )


def stop(process: subprocess.Popen[bytes]) -> None:
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=3)


def bar() -> list[str]:
    return tomllib.loads("value=" + msg("config-get", "bar.default.end"))["value"]


def apply(*args: str) -> None:
    run("python3", "-IB", LAYOUT, *args)


def current_panel() -> str | None:
    status = json.loads(msg("status"))
    return status["activePanelId"] if status["panelOpen"] else None


def display() -> dict:
    return json.loads(run(HELPER, "display").stdout)["display"]


def test_profile() -> None:
    t3 = Path.home() / ".t3/userdata"
    t3.mkdir(parents=True)
    t3.joinpath("settings.json").write_text(
        json.dumps(
            {
                "providerInstances": {
                    "claudeAgent": {"driver": "claudeAgent", "usageAccess": "allowed"}
                },
            }
        )
    )
    now = int(time.time() * 1000)
    reset = datetime.fromtimestamp(now / 1000 + 18, UTC).isoformat(timespec="seconds")
    Path.home().joinpath(".claude.json").write_text(
        json.dumps(
            {
                "oauthAccount": {
                    "accountUuid": "fixture",
                    "emailAddress": "fixture@example.invalid",
                    "organizationUuid": "organization",
                    "profileFetchedAt": now - 60000,
                },
                "cachedUsageUtilization": {
                    "accountUuid": "fixture",
                    "fetchedAtMs": now,
                    "utilization": {
                        "five_hour": {"utilization": 22, "resets_at": reset},
                        "seven_day": {"utilization": 46},
                    },
                },
            }
        )
    )


def install_peer_fixture() -> Path:
    # OpenSSH reads its config from the passwd home, which is hidden by session.sh's private /home.
    ssh = Path(pwd.getpwuid(os.getuid()).pw_dir) / ".ssh"
    if not ssh.is_relative_to("/home"):
        raise RuntimeError(
            "The test account needs a home inside the private /home mount."
        )
    ssh.mkdir(mode=0o700, parents=True, exist_ok=True)
    script = Path("/tmp/promptfuel-peer")
    log = Path("/tmp/peer-starts")
    script.write_text('#!/bin/sh\necho "$$" >> /tmp/peer-starts\nexec sleep 40\n')
    script.chmod(0o700)
    (ssh / "config").write_text(
        f"Host fixture-peer fixture-second fixture-third fixture-fourth\n    HostName 127.0.0.1\n    ProxyCommand {script}\n"
    )
    log.touch()
    return log


def live_peer_pids(log: Path) -> set[int]:
    return {
        int(pid) for pid in log.read_text().splitlines() if Path("/proc", pid).exists()
    }


def sleep_event(bus: dbus.SessionBus, flag: bool, events: Path) -> None:
    token = "suspend" if flag else "resume"
    count = events.read_text().splitlines().count(token)
    notice = SignalMessage(
        "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "PrepareForSleep"
    )
    notice.append(flag, signature="b")
    bus.send_message(notice)
    bus.flush()
    wait(
        lambda: events.read_text().splitlines().count(token) > count,
        f"service forwarding {token}",
    )


def record_shell_commands() -> Path:
    original = HELPER.with_name("original-helper")
    HELPER.rename(original)
    events = Path("/tmp/observed-commands")
    HELPER.write_text(
        '#!/bin/sh\ncase "$3" in opened|closed|refresh|display|suspend|resume) '
        'echo "$3" >> /tmp/observed-commands ;; esac\n'
        'if [ "$3" = display ]; then\n'
        '  "$(dirname "$0")/original-helper" "$@" > "/tmp/latest-display.$$"\n'
        '  result=$?; cat "/tmp/latest-display.$$"; mv "/tmp/latest-display.$$" /tmp/latest-display; exit "$result"\n'
        'fi\nexec "$(dirname "$0")/original-helper" "$@"\n'
    )
    HELPER.chmod(0o700)
    events.touch()
    return events


def check_theme(mode: str) -> None:
    assert msg("theme-mode-set", mode) == "ok"
    wait(lambda: msg("theme-mode-get") == mode, f"{mode} palette")
    screen = Path("/tmp") / (mode + ".png")

    def visible() -> bool:
        run(
            "env",
            "QT_QPA_PLATFORM=wayland",
            "spectacle",
            "-b",
            "-n",
            "-f",
            "-o",
            screen,
        )
        area = tomllib.loads(Path("/tmp/package/plugin/plugin.toml").read_text())[
            "panel"
        ][0]
        cropped = Path("/tmp/panel-text.png")
        run(
            "magick",
            screen,
            "-gravity",
            "North",
            "-crop",
            f"{area['width']}x{area['height']}+0+34",
            "+repage",
            "-resize",
            "240%",
            "-colorspace",
            "gray",
            "-auto-level",
            cropped,
        )
        caption = run("tesseract", cropped, "stdout", "--psm", "11").stdout.casefold()
        return all(
            text in caption
            for text in ("promptfuel", "claude work", "78%", "unavailable", "refresh")
        )

    wait(visible, f"legible native panel and account readings in {mode} mode")


def latest_bar_value() -> str | None:
    display = json.loads(Path("/tmp/latest-display").read_text()).get("display", {})
    return next(
        (pin["value"] for pin in display.get("pins", []) if pin["id"] == "claudeWork"),
        None,
    )


def collector_pids() -> set[int]:
    parents: dict[int, int] = {}
    for entry in Path("/proc").glob("[0-9]*/cmdline"):
        try:
            argv = entry.read_bytes().split(b"\0")
            if b"serve" in argv and b"promptfuel-noctalia" in argv[0]:
                status = (entry.parent / "status").read_text().splitlines()
                parents[int(entry.parent.name)] = next(
                    int(row.split()[1]) for row in status if row.startswith("PPid:")
                )
        except FileNotFoundError:
            continue
    # Forked subprocess supervisors retain the helper's argv until they reap their child.
    return {pid for pid, parent in parents.items() if parent not in parents}


def upgrade_with_child(peers: Path) -> None:
    run(HELPER, "peer", "peer2", "fixture-third")
    msg("plugins", "disable", PLUGIN)
    wait(lambda: not collector_pids() and not live_peer_pids(peers), "clean disable")
    msg("plugins", "enable", PLUGIN)
    wait(
        lambda: bool(live_peer_pids(peers)),
        "active history child before package upgrade",
    )
    old = collector_pids()
    children = live_peer_pids(peers)
    HELPER.with_name("original-helper").replace(HELPER)
    staged = Path("/tmp/upgrade")
    shutil.copytree("/tmp/package", staged)
    stamp = staged / "fixture-release.txt"
    stamp.write_text("Isolated package upgrade\n")
    manifest = staged / "SHA256SUMS"
    entries = [
        *manifest.read_text().splitlines(),
        f"{hashlib.sha256(stamp.read_bytes()).hexdigest()}  {stamp.name}",
    ]
    manifest.write_text(
        "\n".join(sorted(entries, key=lambda line: line.split("  ", 1)[1])) + "\n"
    )
    run(staged / "install-noctalia.sh", "install", staged)
    assert not old.intersection(collector_pids())
    wait(
        lambda: not children.intersection(live_peer_pids(peers)),
        "upgraded descendant cleanup",
    )
    assert display()["preferences"]["windows"]["claudeWork"] == "Session"
    run(HELPER, "peer", "peer2", "fixture-fourth")
    msg("plugins", "disable", PLUGIN)
    msg("plugins", "enable", PLUGIN)
    wait(lambda: bool(live_peer_pids(peers)), "running history child at disable")


def main() -> None:
    if (
        Path.home() != Path("/home/tester")
        or not LAYOUT.is_file()
        or Path("/run/user").exists()
    ):
        raise RuntimeError("Run from session.sh inside the private shell fixture.")
    mode = sys.argv[1]
    Path("/tmp/runtime").chmod(0o700)
    config = Path(os.environ["XDG_CONFIG_HOME"]) / "noctalia"
    config.mkdir(parents=True)
    config.joinpath("config.toml").write_text(
        '[shell]\nsetup_wizard_enabled=false\n[plugins]\nauto_update="none"\nenabled=[]\n[widget.usage]\n'
        'type="ayagmar/headroom:usage"\nshow_value=false\n[bar.default]\nend=["usage","clock"]\n'
    )
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    os.environ["DBUS_SYSTEM_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]
    bus.request_name("org.freedesktop.login1")
    login = dbus.service.Object(bus, "/org/freedesktop/login1")
    loop = import_module("gi.repository.GLib").MainLoop()
    threading.Thread(target=loop.run, daemon=True).start()
    kwin = start(
        "kwin_wayland",
        "--virtual",
        "--no-lockscreen",
        "--no-global-shortcuts",
        "--no-kactivities",
        "--socket",
        os.environ["WAYLAND_DISPLAY"],
    )
    shell = None
    try:
        wait(lambda: Path("/tmp/runtime/pf-test").is_socket(), "virtual Wayland output")
        shell = start("noctalia")
        wait(lambda: bar() == ["usage", "clock"], "test bar")
        if mode == "layout":
            original = msg("config-get", "widget.usage")
            apply("beside")
            apply("beside")
            assert bar() == ["usage", BAR, "clock"]
            assert run("python3", "-IB", LAYOUT, "replace", check=False).returncode
            assert bar() == ["usage", BAR, "clock"]
            msg(
                "config-set",
                "bar.default.end",
                json.dumps(["usage", BAR, "clock", "tray"]),
            )
            apply("replace", "--verified")
            apply("replace", "--verified")
            stop(shell)
            shell = start("noctalia")
            wait(lambda: bar() == [BAR, "clock", "tray"], "persistent replacement")
            assert msg("config-get", "widget.usage") == original
            apply("restore")
            apply("restore")
            stop(shell)
            shell = start("noctalia")
            wait(lambda: bar() == ["usage", "clock", "tray"], "persistent restoration")
            assert msg("config-get", "widget.usage") == original
            apply("beside")
            apply("replace", "--verified")
            assert bar() == [BAR, "clock", "tray"]
            print(
                "Native layout passed beside, gate, replace, two restarts, restore and repeated cutover."
            )
            return
        test_profile()
        peers = install_peer_fixture()
        run("/tmp/scripts/install-noctalia.sh", "install", "/tmp/package")
        wait(lambda: PLUGIN in msg("plugins", "list"), "plugin discovery")
        events = record_shell_commands()
        msg("plugins", "enable", PLUGIN)
        wait(
            lambda: (
                len(collector_pids()) == 1
                and run(HELPER, "display", check=False).returncode == 0
            ),
            "one healthy collector",
            20,
        )
        wait(
            lambda: any(
                p["id"] == "claudeWork" and p["remaining"] in (54, 78)
                for p in display()["pins"]
                if p.get("remaining") is not None
            ),
            "fixture allowance",
        )
        run(HELPER, "pin", "openRouter", "on")
        run(HELPER, "window", "claudeWork", "Session")
        run(HELPER, "budget", "100")
        run(HELPER, "peer", "peer1", "fixture-peer")
        assert display()["hosts"] == ["local"]
        assert any(
            p["id"] == "claudeWork" and p["remaining"] == 78 for p in display()["pins"]
        )
        apply("beside")
        msg("config-set", "bar.default.start", json.dumps([BAR]))
        assert len(collector_pids()) == 1
        msg("panel-open", PANEL)
        wait(lambda: current_panel() == PANEL, "panel open")
        wait(
            lambda: "opened" in events.read_text().splitlines(),
            "panel notifying its service",
        )
        check_theme("dark")
        check_theme("light")
        # Noctalia ignores a close request during its opening animation.
        wait(
            lambda: msg("panel-close", PANEL) == "ok" and current_panel() is None,
            "panel close",
        )
        wait(lambda: "closed" in events.read_text().splitlines(), "closed panel hook")
        assert latest_bar_value() == "78%"
        wait(
            lambda: latest_bar_value() == "Reset",
            "bar-only service publishing the expired window",
            18,
        )
        run(HELPER, "refresh")
        generation = collector_pids()
        msg("plugins", "disable", PLUGIN)
        wait(lambda: not collector_pids(), "collector cleanup")
        msg("plugins", "enable", PLUGIN)
        wait(
            lambda: len(collector_pids()) == 1 and collector_pids() != generation,
            "new generation",
        )
        wait(
            lambda: display()["hosts"] == ["local", "peer1"], "restarted history scope"
        )
        assert "openRouter" in display()["preferences"]["enabled"]
        assert display()["preferences"]["windows"]["claudeWork"] == "Session"
        wait(lambda: bool(live_peer_pids(peers)), "an active SSH history child")
        sleep_event(bus, True, events)
        wait(
            lambda: not live_peer_pids(peers),
            "suspend cancelling the active history child",
        )
        before = peers.read_text()
        msg("plugin", PLUGIN + ":collector", "all", "refresh")
        time.sleep(0.75)
        assert peers.read_text() == before, "a peer started while suspended"
        prior = events.read_text().splitlines().count("display")
        sleep_event(bus, False, events)
        wait(
            lambda: events.read_text().splitlines().count("display") > prior,
            "resumed display evaluation",
        )
        run(HELPER, "refresh")
        assert peers.read_text() == before, (
            "manual refresh bypassed the interrupted peer's floor"
        )
        run(HELPER, "peer", "peer2", "fixture-second")
        msg("plugins", "disable", PLUGIN)
        wait(
            lambda: not collector_pids() and not live_peer_pids(peers),
            "disable cleanup",
        )
        msg("plugins", "enable", PLUGIN)
        wait(
            lambda: bool(live_peer_pids(peers)),
            "running child on the new history scope",
        )
        active_peers = live_peer_pids(peers)
        old = collector_pids().pop()
        os.kill(old, signal.SIGKILL)
        wait(
            lambda: (
                len(collector_pids()) == 1
                and old not in collector_pids()
                and run(HELPER, "display", check=False).returncode == 0
            ),
            "helper recovery",
            35,
        )
        wait(
            lambda: not active_peers.intersection(live_peer_pids(peers)),
            "forced-loss descendant cleanup",
        )
        upgrade_with_child(peers)
        msg("plugins", "disable", PLUGIN)
        wait(
            lambda: not collector_pids() and not live_peer_pids(peers),
            "final helper and descendant cleanup",
        )
        print(
            "Native shell passed two widgets, light/dark panel text, closed-panel reset, suspend/resume, peer refresh floor, settings persistence and child cleanup on disable, upgrade and forced helper loss."
        )
    finally:
        if shell:
            stop(shell)
        stop(kwin)
        login.remove_from_connection()
        loop.quit()


if __name__ == "__main__":
    main()
