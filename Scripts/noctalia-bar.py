#!/usr/bin/env python3
"""Place PromptFuel beside Headroom, replace it after verification, or restore it."""

import argparse
import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

BAR = "bar.default.end"
PROMPTFUEL = "dileep-kishore/promptfuel:bar"
HEADROOM = "ayagmar/headroom:usage"


class LayoutError(Exception):
    """The current bar cannot be edited safely."""


def message(*arguments: str) -> str:
    result = subprocess.run(
        ["noctalia", "msg", *arguments],
        capture_output=True,
        text=True,
        timeout=8,
        check=False,
    )
    if result.returncode:
        raise LayoutError(
            f"Noctalia could not run {arguments[0]}. Check the active shell session."
        )
    return result.stdout.strip()


def read_bar() -> list[str]:
    items = tomllib.loads("order = " + message("config-get", BAR))["order"]
    if not isinstance(items, list) or not all(isinstance(item, str) for item in items):
        raise LayoutError("Noctalia returned an invalid bar widget list.")
    return items


def definition(instance: str) -> str:
    if instance == HEADROOM:
        return f'type = "{HEADROOM}"'
    if not re.fullmatch(r"[A-Za-z0-9_-]+", instance):
        raise LayoutError("Choose a named Headroom widget or its qualified widget ID.")
    raw = message("config-get", "widget." + instance)
    if tomllib.loads(raw).get("type") != HEADROOM:
        raise LayoutError("The selected widget does not belong to Headroom.")
    return raw


def next_order(action: str, current: list[str], headroom: str) -> list[str]:
    result = current.copy()
    if result.count(headroom) > 1 or result.count(PROMPTFUEL) > 1:
        raise LayoutError("Multiple matching widgets make this bar edit ambiguous.")
    has_headroom, has_promptfuel = headroom in result, PROMPTFUEL in result
    if not (has_headroom or has_promptfuel):
        raise LayoutError(
            "Both widget occurrences are missing. Inspect the current bar."
        )
    if (
        has_headroom
        and has_promptfuel
        and result.index(PROMPTFUEL) != result.index(headroom) + 1
    ):
        raise LayoutError(
            "The two widgets moved apart. Inspect the current bar before continuing."
        )
    if action == "restore":
        if has_promptfuel:
            index = result.index(PROMPTFUEL)
            result[index : index + 1] = [] if has_headroom else [headroom]
    elif action == "beside":
        if not has_promptfuel:
            result.insert(result.index(headroom) + 1, PROMPTFUEL)
    elif action == "replace":
        if not has_promptfuel:
            raise LayoutError("Place and verify PromptFuel beside Headroom first.")
        if has_headroom:
            result.remove(headroom)
    else:
        raise LayoutError("Unknown bar operation.")
    return result


def save_receipt(path: Path, values: dict[str, object]) -> None:
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as handle:
        try:
            json.dump(values, handle)
            handle.flush()
            os.fsync(handle.fileno())
        except BaseException:
            Path(handle.name).unlink(missing_ok=True)
            raise
    os.replace(handle.name, path)


def configure(action: str, headroom: str, state: Path) -> None:
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    if (
        state.is_symlink()
        or state.stat().st_uid != os.getuid()
        or state.stat().st_mode & 0o077
    ):
        raise LayoutError("PromptFuel needs a private, user-owned state directory.")
    path = state / "bar-layout.json"
    with (state / "bar-layout.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        current = read_bar()
        saved = json.loads(path.read_text()) if path.exists() else None
        if saved and saved["instance"] != headroom:
            raise LayoutError("The saved bar receipt names another Headroom instance.")
        source = definition(headroom)
        if action == "status":
            print(
                json.dumps(
                    {
                        "bar": BAR,
                        "order": current,
                        "headroom": headroom,
                        "saved": bool(saved),
                    }
                )
            )
            return
        if not saved:
            if (
                action == "restore"
                and headroom in current
                and PROMPTFUEL not in current
            ):
                return
            if (
                action != "beside"
                or PROMPTFUEL in current
                or current.count(headroom) != 1
            ):
                raise LayoutError(
                    "Start with one Headroom widget and use beside to record its slot."
                )
            save_receipt(
                path, {"instance": headroom, "definition": source, "original": current}
            )
        updated = next_order(action, current, headroom)
        if updated != current:
            if current != read_bar():
                raise LayoutError(
                    "The bar changed during the edit. Run the command again."
                )
            message("config-set", BAR, json.dumps(updated, ensure_ascii=False))
        observed = read_bar()
        if observed != updated or definition(headroom) != source:
            if action in {"beside", "replace"} and updated != current:
                restored = next_order("restore", observed, headroom)
                if restored != observed and read_bar() == observed:
                    message("config-set", BAR, json.dumps(restored, ensure_ascii=False))
                if read_bar() == restored:
                    raise LayoutError("The layout changed during setup. Headroom is back in its slot.")
            raise LayoutError("The layout changed during setup. Inspect the current bar before retrying.")
        if action == "restore":
            path.unlink(missing_ok=True)
        print(json.dumps(updated, ensure_ascii=False))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["status", "beside", "replace", "restore"])
    parser.add_argument(
        "--headroom", default="usage", help="Headroom's existing widget name"
    )
    parser.add_argument(
        "--verified",
        action="store_true",
        help="confirm both live default-pin comparisons and a working panel",
    )
    args = parser.parse_args()
    if args.action == "replace" and not args.verified:
        parser.error("replace requires --verified after the live side-by-side check")
    os.umask(0o077)
    try:
        root = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
        configure(args.action, args.headroom, root / "promptfuel")
    except (
        LayoutError,
        OSError,
        ValueError,
        KeyError,
        subprocess.TimeoutExpired,
    ) as error:
        print(f"PromptFuel bar: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
