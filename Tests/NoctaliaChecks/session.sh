#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd -P)
mode=${1:?expected layout or shell}
bind=()
graphics=(--setenv LIBGL_ALWAYS_SOFTWARE true)
if [[ $mode == shell ]]; then
    package=$(realpath "${2:?pass the staged Linux package directory}")
    shopt -s nullglob
    render_nodes=(/dev/dri/renderD*)
    if [[ ${#render_nodes[@]} == 0 || ! -r ${render_nodes[0]} || ! -w ${render_nodes[0]} ]]; then
        echo 'The native KWin test needs an accessible DRM render node.' >&2
        exit 1
    fi
    # KWin's software-only virtual backend can leave Wayland frame callbacks pending.
    graphics=(--dev-bind "${render_nodes[0]}" "${render_nodes[0]}" --setenv EGL_PLATFORM wayland)
    bind=(--ro-bind "$package" /tmp/package)
fi
exec timeout -k 4 180 bwrap --unshare-all --die-with-parent --new-session \
    --ro-bind / / --dev /dev --proc /proc --tmpfs /home --dir /home/tester \
    --tmpfs /root --tmpfs /etc/ssh --tmpfs /tmp --dir /tmp/runtime --tmpfs /run --tmpfs /var/tmp \
    --ro-bind "$repo/Tests/NoctaliaChecks" /tmp/checks --ro-bind "$repo/Scripts" /tmp/scripts \
    "${bind[@]}" --chdir /tmp --clearenv --setenv PATH /usr/bin:/bin \
    --setenv HOME /home/tester --setenv XDG_RUNTIME_DIR /tmp/runtime \
    --setenv XDG_CONFIG_HOME /tmp/config --setenv XDG_DATA_HOME /tmp/data \
    --setenv XDG_CACHE_HOME /tmp/cache --setenv XDG_STATE_HOME /tmp/state \
    --setenv WAYLAND_DISPLAY pf-test "${graphics[@]}" \
    --setenv QT_QPA_PLATFORM offscreen dbus-run-session -- python3 -IB /tmp/checks/session.py "$mode"
