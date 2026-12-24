#!/usr/bin/env bash
set -euo pipefail
package=$(realpath -e -- "${1:?supply the built package directory}")
# The fixture can see distribution libraries and the package, never the build, real bus, shell or user files.
exec bwrap --die-with-parent --unshare-all --clearenv --ro-bind /usr /usr --ro-bind /etc /etc \
    --symlink usr/lib /lib --symlink usr/lib /lib64 --symlink usr/bin /bin --dev /dev --proc /proc \
    --tmpfs /tmp --tmpfs /run --perms 0700 --dir /run/pf --dir /home/user --ro-bind "$package" /package \
    --setenv HOME /home/user --setenv PATH /usr/bin --setenv LANG C --setenv XDG_RUNTIME_DIR /run/pf \
    bash -se <<'CHECK'
set -euo pipefail
umask 077
command -v swiftc >/dev/null && { echo "fixture exposes a Swift toolchain" >&2; exit 1; }
installer=/package/install-noctalia.sh
base="$HOME/.local/share/promptfuel-noctalia"
entry="$HOME/.local/bin/promptfuel-noctalia"
plugin="$HOME/.local/share/noctalia/plugins/promptfuel"
prefs="$HOME/.config/promptfuel/settings-v1.json"
mkdir -p "$(dirname "$prefs")" /tmp/shims
echo '{"keep":"selection"}' > "$prefs"
"$installer" install /package
first=$(readlink "$base/current")
"$entry" doctor
[[ -f $plugin/plugin.toml ]]
"$installer" install /package
[[ $(readlink "$base/current") == "$first" ]]
cp -a /package /tmp/next
echo 'Updated package fixture.' >> /tmp/next/licenses/Swift.txt
(cd /tmp/next; find . -type f ! -path './SHA256SUMS' -printf '%P\0' | LC_ALL=C sort -z | xargs -0 sha256sum > SHA256SUMS)

cat > /tmp/shims/mv <<'SHIM'
#!/usr/bin/env bash
set -eu
if [[ ${*: -1} == */current && $* == *'/.select.'* ]]; then
    if [[ $CUT == after ]]; then /usr/bin/mv "$@"; fi
    kill -KILL "$PPID"
    exit 1
fi
exec /usr/bin/mv "$@"
SHIM
chmod +x /tmp/shims/mv
for cut in before after; do
    if env PATH=/tmp/shims:/usr/bin CUT="$cut" "$installer" install /tmp/next; then
        echo "interrupted update reported success" >&2; exit 1
    fi
    if [[ $cut == before ]]; then [[ $(readlink "$base/current") == "$first" ]]
    else [[ $(readlink "$base/current") != "$first" ]]; fi
    "$entry" doctor
    release=$(dirname "$(dirname "$(readlink -f "$entry")")")
    [[ $(readlink -f "$plugin") == "$release/plugin" ]]
done
"$installer" install /tmp/next
second=$(readlink "$base/current")
"$installer" rollback
original=${first#pairs/}
[[ $(readlink -f "$entry") == *"/${original%-none}/bin/promptfuel-noctalia" ]]
"$installer" rollback
[[ $(readlink "$base/current") == "$second" ]]
"$entry" doctor

cp -a /package /tmp/broken
rm /tmp/broken/lib/libswiftCore.so
if /tmp/broken/bin/promptfuel-noctalia doctor >/tmp/missing 2>&1; then exit 1; fi
grep -q 'libswiftCore.so' /tmp/missing
if "$installer" install /tmp/broken; then exit 1; fi
[[ $(readlink "$base/current") == "$second" ]]
cat > /tmp/shims/noctalia <<'SHIM'
#!/usr/bin/env bash
echo 'noctalia v4.6.0'
SHIM
chmod +x /tmp/shims/noctalia
if env PATH=/tmp/shims:/usr/bin "$entry" doctor >/tmp/unsupported 2>&1; then exit 1; fi
grep -Fq 'Noctalia 5.6 or later is required. Found noctalia v4.6.0.' /tmp/unsupported
"$installer" uninstall
[[ ! -e $base && ! -L $entry && ! -L $plugin ]]
[[ $(<"$prefs") == '{"keep":"selection"}' ]]
"$installer" install /package
"$entry" doctor
"$installer" uninstall
echo 'Passed standalone startup, idempotent install, two interrupted switches, rollback in both directions, corrupt package, missing loader, unsupported shell and settings retention.'
CHECK
