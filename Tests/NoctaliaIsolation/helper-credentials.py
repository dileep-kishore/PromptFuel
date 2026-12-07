"""Exercise account consent and billing recovery through the packaged helper."""

import ctypes
import json
import os
import socket
import subprocess
import sys
import time
import uuid
from collections.abc import Callable
from datetime import UTC, datetime
from importlib import import_module
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from Tests.NoctaliaIPC.check_transport import CANARY, command, notice, server


def run(*args: str, data: bytes | None = None) -> bytes:
    """Return a bounded fixture command's private stdout."""
    return subprocess.run(
        args, input=data, check=True, capture_output=True, timeout=5
    ).stdout


def profile(home: Path, subject: str) -> None:
    """Write one account-bound quota sample to the disposable Claude home."""
    now = int(time.time() * 1000)
    value = {
        "oauthAccount": {
            "accountUuid": subject,
            "emailAddress": subject + "@example.invalid",
            "organizationUuid": "lab",
            "profileFetchedAt": now - 60000,
        },
        "cachedUsageUtilization": {
            "accountUuid": subject,
            "fetchedAtMs": now,
            "utilization": {"seven_day": {"utilization": 21}},
        },
    }
    (home / ".claude.json").write_text(json.dumps(value))


def observe_reads(path: Path) -> int:
    """Watch for reads of the token without opening it."""
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(os.O_CLOEXEC | os.O_NONBLOCK)
    assert fd >= 0 and libc.inotify_add_watch(fd, os.fsencode(path), 1) >= 0
    return fd


def read_seen(descriptor: int) -> bool:
    """Consume pending IN_ACCESS events for the synthetic credential."""
    try:
        return bool(os.read(descriptor, 4096))
    except BlockingIOError:
        return False


def set_keyring_locked(locked: bool) -> None:
    """Drive the private GNOME collection directly so the prompt monitor stays active."""
    dbus = import_module("dbus")
    bus = dbus.SessionBus()
    name = "org.freedesktop.secrets"
    root = "/org/freedesktop/secrets"
    login = root + "/collection/login"
    endpoint = bus.get_object(name, root)
    service = dbus.Interface(endpoint, "org.freedesktop.Secret.Service")
    if locked:
        service.Lock([login])
    else:
        _, session = service.OpenSession("plain", dbus.String("", variant_level=1))
        desktop = dbus.Interface(
            endpoint, "org.gnome.keyring.InternalUnsupportedGuiltRiddenInterface"
        )
        desktop.UnlockWithMasterPassword(
            login, (session, b"", b"fixture-password", "text/plain")
        )
    collection = dbus.Interface(
        bus.get_object(name, login), "org.freedesktop.DBus.Properties"
    )
    assert bool(collection.Get("org.freedesktop.Secret.Collection", "Locked")) is locked


def main(binary: Path, fixture: Path) -> None:
    """Check grants, revisions and retry holds across helper generations."""
    home = Path.home()
    assert home.is_relative_to("/tmp") and os.environ["XDG_RUNTIME_DIR"] == str(
        home / "run"
    )
    assert os.environ["GNOME_KEYRING_CONTROL"] == str(home / "run/keyring")
    assert (
        socket.gethostbyname("api.anthropic.com")
        == socket.gethostbyname("openrouter.ai")
        == "127.0.0.1"
    )
    assert {name for _, name in socket.if_nameindex()} == {"lo"}
    os.umask(0o077)
    env = dict(os.environ)
    state = home / "state/promptfuel"
    policy = state / "refresh-state-v1.json"
    journal = state / "Credentials/billing-openRouter.json"
    t3 = home / ".t3/userdata"
    t3.mkdir(parents=True)
    (t3 / "settings.json").write_text(
        json.dumps(
            {
                "providerInstances": {
                    "claudeAgent": {"driver": "claudeAgent", "usageAccess": "allowed"},
                }
            }
        )
    )
    profile(home, "first")
    version = home / ".local/share/claude/versions/2.1.337"
    version.parent.mkdir(parents=True)
    version.touch(mode=0o700)
    launcher = home / ".local/bin/claude"
    launcher.parent.mkdir(parents=True)
    launcher.symlink_to(version)
    secret = CANARY + "-" + uuid.uuid4().hex
    credential = home / ".claude/.credentials.json"
    credential.parent.mkdir()
    credential.write_text(json.dumps({"claudeAiOauth": {"accessToken": secret}}))
    watch = observe_reads(credential)
    events = fixture / "requests"
    attrs = (
        "xdg:schema",
        "io.github.dileep-kishore.PromptFuel.billing.v1",
        "provider",
        "openRouter",
    )
    protected = [secret, "first@example.invalid", "second@example.invalid"]

    def display() -> dict:
        reply = command(binary, env, "display")
        wire_text = json.dumps(reply)
        assert all(value not in wire_text for value in protected)
        return reply["display"]

    def row(view: dict, key: str) -> dict:
        section = "details" if key == "claudeWork" else "billing"
        return next(item for item in view[section] if item["id"] == key)

    def wait(check: Callable[[], bool], message: str) -> None:
        deadline = time.monotonic() + 12
        for _ in range(80):
            if check():
                return
            if time.monotonic() >= deadline:
                break
            time.sleep(0.12)
        detail = row(display(), "claudeWork")
        wallet = row(display(), "openRouter")
        summary = {
            "claudeState": detail["state"],
            "connected": detail.get("connected"),
            "creditValue": detail.get("credits", {}).get("state"),
            "walletConfigured": wallet["configured"],
            "walletBalance": wallet.get("balanceUSD"),
            "requests": events.read_text().splitlines(),
        }
        raise AssertionError(f"{message}. Fixture observations: {summary}")

    def hold(key: str) -> float:
        return (
            json.loads(policy.read_bytes())["statuses"].get(key, {}).get("retryAt", 0)
        )

    def held(key: str) -> bool:
        swift_epoch = datetime(2001, 1, 1, tzinfo=UTC).timestamp()
        return swift_epoch + hold(key) > time.time()

    def saved_clear() -> None:
        for path in [
            *state.rglob("*.json"),
            *(home / ".config/promptfuel").glob("*.json"),
        ]:
            text = path.read_text()
            assert all(value not in text for value in protected), (
                "private input reached the snapshot or settings"
            )

    with server(binary, env) as owner:
        generation = notice(owner, "ready", 15)["generation"]
        wait(
            lambda: row(display(), "claudeWork").get("connected") is False,
            "Claude did not request consent for the fixture account",
        )
        assert not read_seen(watch) and "/api/oauth/" not in events.read_text()
        command(binary, env, "--generation", generation, "connect", "claudeWork")
        wait(
            lambda: row(display(), "claudeWork")["credits"].get("count") == 2,
            "verified Claude reset credits were missing",
        )
        assert (
            read_seen(watch)
            and events.read_text().splitlines().count("/api/oauth/usage") == 1
        )
        consent_path = Path("Credentials/claude-consent.json")
        first_grant = (state / consent_path).read_bytes()
        assert row(display(), "openRouter")["configured"] is False
        command(binary, env, "billing", "openRouter", "set")
        wait(
            lambda: (
                row(display(), "openRouter").get("balanceUSD") == 37
                and held("openRouter")
            ),
            "the masked editor did not produce a wallet and retry hold",
        )
        payload = run("secret-tool", "lookup", *attrs).decode().strip().split("\n")
        assert len(payload) == 2 and str(uuid.UUID(payload[1])) == payload[1]
        protected.append(payload[1])
        revision = json.loads(journal.read_bytes())["active"]
        assert payload[0] == revision
        wallet_hold = hold("openRouter")
        set_keyring_locked(True)
        locked = row(display(), "openRouter")
        assert locked["configured"] and locked.get("balanceUSD") is None, (
            "locked wallet disclosed a verified value"
        )
        assert "Unlock the default keyring" in json.dumps(locked), (
            "locked wallet did not explain recovery"
        )
        assert (
            json.loads(journal.read_bytes())["active"] == revision
            and hold("openRouter") == wallet_hold
        )
        saved_clear()

    # Reuse the original owner's real grant in a fresh state with no retry deadline.
    foreign_state = home / "other-state" / "promptfuel"
    profile(home, "second")
    before_foreign = events.read_text()
    env["XDG_STATE_HOME"] = str(foreign_state.parent)
    other_grant = foreign_state / consent_path
    other_grant.parent.mkdir(mode=0o700, parents=True)
    other_grant.write_bytes(first_grant)
    assert not (foreign_state / "refresh-state-v1.json").exists()
    with server(binary, env) as eligible:
        notice(eligible, "ready", 15)

        def credit_permission_requested() -> bool:
            detail = row(display(), "claudeWork")
            return detail["state"] == "measured" and any(
                entry["title"] == "Available" and entry["value"] == "Permission needed"
                for section in detail["sections"]
                if section["title"] == "Limit Reset Credits"
                for entry in section["rows"]
            )

        # This status is emitted by the credit job when it rejects the foreign grant.
        wait(
            credit_permission_requested,
            "eligible Claude reset-credit job did not return its consent error",
        )
        second_binding = (foreign_state / "QuotaIdentities/claudeWork").read_text()
        assert (
            len(second_binding) == 64
            and second_binding != json.loads(first_grant)["owner"]
        )
        assert (
            not other_grant.exists()
            and not read_seen(watch)
            and events.read_text() == before_foreign
        )
    print(
        "Eligible reset-credit job rejected the previous owner's grant without reading the token or contacting Anthropic.",
        flush=True,
    )
    profile(home, "first")
    env["XDG_STATE_HOME"] = str(state.parent)

    (fixture / "hold-claude").touch()
    with server(binary, env) as restarted:
        assert notice(restarted, "ready", 15)["generation"] != generation
        wait(
            lambda: (
                events.read_text().splitlines().count("/api/oauth/usage") == 2
                and held("claudeResetCredits")
            ),
            "restarted Claude did not record the mock provider's retry hold",
        )
        assert (
            read_seen(watch)
            and row(display(), "claudeWork")["credits"].get("count") is None
        )
        assert (
            row(display(), "openRouter").get("balanceUSD") is None
            and hold("openRouter") == wallet_hold
        )
        set_keyring_locked(False)
        assert (
            run("secret-tool", "lookup", *attrs).decode().strip().split("\n")[0]
            == revision
        )
        saved_wallet = json.loads((state / "snapshot-v1.json").read_bytes())[
            "snapshot"
        ]["billing"]
        assert "openRouter" in saved_wallet, (
            "persisted wallet was lost on keyring lock/restart"
        )
        wait(
            lambda: row(display(), "openRouter").get("balanceUSD") == 37,
            "unlock did not restore the original wallet",
        )
        assert hold("openRouter") == wallet_hold
        assert events.read_text().splitlines().count("/api/v1/credits") == 1
        run(
            "secret-tool",
            "store",
            "--label=PromptFuel fixture",
            *attrs,
            data=b"x" * 4201,
        )
        malformed = row(display(), "openRouter")
        assert malformed["configured"] and malformed.get("balanceUSD") is None
        assert (
            hold("openRouter") == wallet_hold
            and json.loads(journal.read_bytes())["active"] == revision
        )
        assert any(
            field.get("detail") == "The saved billing item could not be verified."
            for section in malformed["sections"]
            for field in section["rows"]
        ), "an oversized item in the unlocked collection lost its recovery explanation"
        run(
            "secret-tool",
            "store",
            "--label=PromptFuel fixture",
            *attrs,
            data="\n".join(payload).encode(),
        )
        wait(
            lambda: row(display(), "openRouter").get("balanceUSD") == 37,
            "repaired item did not recover its wallet",
        )
        assert events.read_text().splitlines().count("/api/v1/credits") == 1
        # Simulate a replacement by another process while the original wallet is displayed.
        new_revision, new_key = str(uuid.uuid4()).upper(), str(uuid.uuid4())
        protected.append(new_key)
        before = command(binary, env, "display")["revision"]
        run(
            "secret-tool",
            "store",
            "--label=PromptFuel fixture",
            *attrs,
            data=(new_revision + "\n" + new_key).encode(),
        )
        assert row(display(), "openRouter").get("balanceUSD") != 37, (
            "rotated key inherited its predecessor's wallet"
        )
        for _ in range(80):
            if notice(restarted, "change", 5)["revision"] > before:
                break
        else:
            raise AssertionError("key rotation did not invalidate the published frame")
        wait(
            lambda: row(display(), "openRouter").get("balanceUSD") == 81,
            "new wallet never appeared",
        )
        assert json.loads(journal.read_bytes())["active"] == new_revision
        command(binary, env, "billing", "openRouter", "remove")
        wait(
            lambda: row(display(), "openRouter")["configured"] is False,
            "removed key still appeared configured",
        )
        assert row(display(), "openRouter").get("balanceUSD") is None
        assert not hold("openRouter") and not json.loads(journal.read_bytes()).get(
            "active"
        )
        saved_clear()

    prior_calls = events.read_text()
    with server(binary, env) as final:
        notice(final, "ready", 15)
        assert row(display(), "claudeWork")["credits"].get("count") is None
        assert held("claudeResetCredits"), "Claude retry hold disappeared after restart"
        profile(home, "second")
        claude = row(display(), "claudeWork")
        assert not claude.get("connected") and claude["credits"].get("count") is None
        command(binary, env, "refresh")
        display()
        assert not read_seen(watch) and events.read_text() == prior_calls
        assert not (state / "Credentials/claude-consent.json").exists()
        saved_clear()
    os.close(watch)
    print(
        "Packaged helper: consent, private credential reads, owner change, memory-only credits, key editing, lock, revision rotation, removal and restart passed."
    )


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
