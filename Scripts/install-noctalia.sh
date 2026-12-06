#!/usr/bin/env bash
set -euo pipefail
umask 077

die() { echo "install-noctalia: $*" >&2; exit 1; }
usage() { die "use install PACKAGE_DIRECTORY, rollback, or uninstall."; }
[[ $(uname -s) == Linux ]] || die "run this installer on the target Linux machine."
action=${1:-}
case $action in
    install) [[ $# == 2 ]] || usage; package=$(realpath -e -- "$2") ;;
    rollback|uninstall) [[ $# == 1 ]] || usage ;;
    *) usage ;;
esac
data=${XDG_DATA_HOME:-"$HOME/.local/share"}
[[ $HOME == /* && $data == /* ]] || die "HOME and XDG_DATA_HOME must be absolute."
base="$data/promptfuel-noctalia"
launcher="$HOME/.local/bin/promptfuel-noctalia"
plugin="$data/noctalia/plugins/promptfuel"
id=dileep-kishore/promptfuel
marker=promptfuel-noctalia-install-v1
mkdir -p -- "$data"
exec 9<"$data"
flock -w 30 9 || die "another installer is active."
if [[ ! -e $base && ! -L $base ]]; then
    [[ $action == install ]] || { [[ $action == uninstall ]] && exit 0; die "no installation found."; }
    mkdir -m 700 "$base"
    echo "$marker" > "$base/.owner"
fi
[[ ! -L $base && -d $base && -O $base && -f $base/.owner && $(<"$base/.owner") == "$marker" ]] ||
    die "another installation occupies $base."
for entry in "$launcher" "$plugin"; do
    target="$base/current/plugin"
    [[ $entry != "$launcher" ]] || target="$base/current/bin/promptfuel-noctalia"
    if [[ -e $entry || -L $entry ]]; then
        [[ -L $entry && $(readlink -- "$entry") == "$target" ]] || die "another installation owns $entry."
    fi
done

staging=''
fixture=''
cleanup() {
    [[ -z $staging ]] || rm -rf -- "$staging"
    [[ -z $fixture ]] || rm -rf -- "$fixture"
}
trap cleanup EXIT

current=none
previous=none
if [[ -L $base/current ]]; then
    link=$(readlink -- "$base/current")
    [[ $link =~ ^pairs/([a-f0-9]{64})-(none|[a-f0-9]{64})$ && -d $base/$link ]] || die "invalid version selector."
    current=${BASH_REMATCH[1]}
    previous=${BASH_REMATCH[2]}
elif [[ -e $base/current ]]; then
    die "invalid version selector."
fi

shell_available=false
enabled=false
if listing=$(timeout 5 noctalia msg plugins list 2>/dev/null); then
    shell_available=true
    if awk -v id="$id" '$1 == id && $NF == "enabled" {enabled=1} END {exit !enabled}' <<< "$listing"; then
        enabled=true
    fi
else
    for socket in "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"/noctalia-*.sock; do
        [[ ! -S $socket ]] || die "a Noctalia session exists. Run the installer in its graphical session."
    done
fi

select_pair() {
    local active=$1 prior=$2 pair="$base/pairs/$1-$2" scratch
    if [[ ! -d $pair ]]; then
        scratch=$(mktemp -d "$base/pairs/.new.XXXXXXXX")
        ln -s "../../releases/$active/bin" "$scratch/bin"
        ln -s "../../releases/$active/plugin" "$scratch/plugin"
        ln -s "../../releases/$active/noctalia-bar.py" "$scratch/noctalia-bar.py"
        ln -s "../../releases/$active/install-noctalia.sh" "$scratch/install-noctalia.sh"
        mv -T "$scratch" "$pair"
    fi
    scratch=$(mktemp -d "$base/.select.XXXXXXXX")
    ln -s "pairs/$active-$prior" "$scratch/current"
    mv -Tf "$scratch/current" "$base/current"
    rmdir "$scratch"
}

generation() {
    "$launcher" display 2>/dev/null | python3 -c '
import json, sys, uuid
try:
    reply = json.load(sys.stdin)
    assert reply["version"] == 1 and reply["ok"] is True and isinstance(reply["display"], dict)
    print(uuid.UUID(reply["generation"]))
except (ValueError, KeyError, AssertionError):
    sys.exit(1)'
}

restart_and_check() {
    local last=$1 next
    timeout 6 noctalia msg config-reload >/dev/null || return 1
    timeout 6 noctalia msg plugins disable "$id" >/dev/null || return 1
    timeout 6 noctalia msg plugins enable "$id" >/dev/null || return 1
    for _ in {1..20}; do
        if next=$(generation) && [[ $next != "$last" ]]; then return 0; fi
        sleep 0.5
    done
    return 1
}

# A killed live update may have stopped its service after switching the package.
if [[ -f $base/.pending ]]; then
    read -r restore old_prior < "$base/.pending"
    [[ $restore =~ ^[a-f0-9]{64}$ && $old_prior =~ ^(none|[a-f0-9]{64})$ && -d $base/releases/$restore ]] ||
        die "invalid pending update record."
    $shell_available || die "restart the installer inside the original Noctalia session to recover its interrupted update."
    select_pair "$restore" "$old_prior"
    timeout 6 noctalia msg config-reload >/dev/null
    timeout 6 noctalia msg plugins enable "$id" >/dev/null
    restart_and_check '' || die "the previous package was restored. Check its Noctalia service."
    rm "$base/.pending"
    current=$restore
    previous=$old_prior
    enabled=true
fi

if [[ $action == uninstall ]]; then
    $enabled && die "restore the bar and disable $id before uninstalling."
    [[ ! -L $plugin ]] || rm -- "$plugin"
    [[ ! -L $launcher ]] || rm -- "$launcher"
    rm -rf -- "$base"
    if $shell_available; then timeout 6 noctalia msg config-reload >/dev/null; fi
    echo "PromptFuel package removed. Your preferences, history and keyring entries were retained."
    exit 0
fi

if [[ $action == install ]]; then
    [[ -f $package/SHA256SUMS ]] || die "missing package manifest."
    mkdir -p "$base/releases" "$base/pairs"
    staging=$(mktemp -d "$base/releases/.install.XXXXXXXX")
    cp -a -- "$package/." "$staging/"
    if [[ -n $(find "$staging" -mindepth 1 ! -type d ! -type f -print -quit) ]]; then
        die "the package contains an unexpected link or special file."
    fi
    (cd "$staging"; find . -type f ! -path './SHA256SUMS' -printf '%P\0' | LC_ALL=C sort -z | xargs -0 sha256sum) |
        cmp -s - "$staging/SHA256SUMS" || die "package manifest verification failed."
    next=$(sha256sum "$staging/SHA256SUMS" | cut -d' ' -f1)
    for file in bin/promptfuel-noctalia bin/promptfuel-noctalia-core plugin/plugin.toml; do
        [[ -f $staging/$file ]] || die "package is missing $file."
    done
    timeout 10 noctalia plugins lint "$staging/plugin" >/dev/null || die "the staged plugin failed Noctalia validation."
    fixture=$(mktemp -d /tmp/pf-install.XXXXXXXX)
    mkdir -p "$fixture/run"
    env -u DBUS_SESSION_BUS_ADDRESS HOME="$fixture" XDG_STATE_HOME="$fixture/state" XDG_DATA_HOME="$fixture/data" \
        XDG_CONFIG_HOME="$fixture/config" XDG_RUNTIME_DIR="$fixture/run" timeout 25 "$staging/bin/promptfuel-noctalia" doctor ||
        die "the staged package failed its standalone self-check."
    if [[ -d $base/releases/$next ]]; then
        cmp -s "$staging/SHA256SUMS" "$base/releases/$next/SHA256SUMS" &&
            (cd "$base/releases/$next"; sha256sum -c --status SHA256SUMS) || die "the existing release has changed."
    else
        mv -T "$staging" "$base/releases/$next"
        staging=''
    fi
else
    [[ $previous != none && -d $base/releases/$previous ]] || die "no previous release is available."
    next=$previous
fi
mkdir -p "$(dirname "$launcher")" "$(dirname "$plugin")"
[[ -L $launcher ]] || ln -s "$base/current/bin/promptfuel-noctalia" "$launcher"
[[ -L $plugin ]] || ln -s "$base/current/plugin" "$plugin"
if [[ $next == "$current" ]]; then
    echo "The requested PromptFuel release is already active."
    exit 0
fi

last=''
if $enabled && [[ $current != none ]]; then
    last=$(generation || true)
    printf '%s %s\n' "$current" "$previous" > "$base/.pending.new"
    mv -T "$base/.pending.new" "$base/.pending"
fi
select_pair "$next" "$current"
if [[ -f $base/.pending ]]; then
    if ! restart_and_check "$last"; then
        select_pair "$current" "$previous"
        timeout 6 noctalia msg config-reload >/dev/null || true
        timeout 6 noctalia msg plugins enable "$id" >/dev/null || true
        restart_and_check '' || die "the previous release was restored but the service could not restart. Retry inside Noctalia."
        rm "$base/.pending"
        die "Noctalia failed to start the update. The previous release is active again."
    fi
    rm "$base/.pending"
elif $shell_available; then
    timeout 6 noctalia msg config-reload >/dev/null || die "the package is installed. Reload Noctalia in your session."
fi
echo "PromptFuel active release: $next"
