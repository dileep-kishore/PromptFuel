#!/usr/bin/env bash
set -euo pipefail

if [[ ${1:-} != private ]]; then
    fixture=$(mktemp -d)
    trap 'rm -rf -- "$fixture"' EXIT
    mkdir -m 700 "$fixture/run"
    env -i PATH="$PATH" LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}" HOME="$fixture" \
        XDG_STATE_HOME="$fixture/state" XDG_DATA_HOME="$fixture/data" XDG_RUNTIME_DIR="$fixture/run" \
        dbus-run-session -- bash "$0" private "$@"
    exit
fi

[[ -d "$HOME/run" && "$XDG_RUNTIME_DIR" == "$HOME/run" && -n "$DBUS_SESSION_BUS_ADDRESS" ]]
export GNOME_KEYRING_CONTROL="$XDG_RUNTIME_DIR/keyring"
mkdir -m 700 "$GNOME_KEYRING_CONTROL"
start_store() {
    printf '%s' fixture-password | gnome-keyring-daemon --foreground --unlock --components=secrets \
        --control-directory="$GNOME_KEYRING_CONTROL" >/dev/null 2>&1 &
    daemon=$!
    for ((attempt=0; attempt<50; attempt++)); do
        if [[ -S "$GNOME_KEYRING_CONTROL/control" ]]; then break; fi
        sleep 0.1
    done
    gdbus call --session --dest org.freedesktop.secrets --object-path /org/freedesktop/secrets \
        --method org.freedesktop.Secret.Service.ReadAlias default | grep -Fq '/org/freedesktop/secrets/collection/login'
}
start_store
trap 'kill "$daemon" 2>/dev/null || true; wait "$daemon" 2>/dev/null || true' EXIT

# Only the disposable bus and its owner-only default collection may receive these mutations.
dbus-monitor --session "type='method_call',interface='org.freedesktop.Secret.Prompt',member='Prompt'" > "$HOME/prompts" &
monitor=$!
trap 'kill "$monitor" "$daemon" 2>/dev/null || true; wait "$monitor" "$daemon" 2>/dev/null || true' EXIT
export PROMPTFUEL_PRIVATE_KEYRING_TEST=1
log="$HOME/test.log"
for phase in editing recovered; do
    if [[ $phase == recovered ]]; then
        kill "$daemon"
        wait "$daemon" || true
        start_store
    fi
    PROMPTFUEL_KEYRING_PHASE=$phase swift test --skip-build --filter isolatedSecretServiceRevisions | tee "$log"
    grep -Eq 'Test run with [1-9][0-9]* tests? in .* passed' "$log"
done
if [[ $# == 3 ]]; then
    python3 -IB Tests/NoctaliaIsolation/helper-credentials.py "$2" "$3"
fi
if grep -Fq 'member=Prompt' "$HOME/prompts"; then
    echo 'A background operation requested a keyring prompt.' >&2
    exit 1
fi
