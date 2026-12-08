#!/usr/bin/env bash
set -euo pipefail

die() { echo "build-noctalia: $*" >&2; exit 1; }
[[ $(uname -sm) == 'Linux x86_64' ]] || die "build on x86-64 Linux with the target distribution's system libraries."
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
out=$(realpath -m -- "${1:-dist/noctalia}")
[[ ! -e $out && ! -L $out ]] || die "output already exists: $out. Choose a new directory."
for tool in swiftc swift patchelf pkg-config python3; do
    command -v "$tool" >/dev/null || die "$tool is required in the build environment."
done
pkg-config --exists sqlite3 glib-2.0 libsecret-1 libcurl || die "build requires SQLite, GLib, libsecret and libcurl development files."
swift build -c release -j "${SWIFTPM_MAXIMUM_CONCURRENT_OPERATIONS:-4}" --product promptfuel-noctalia
build=$(swift build -c release --show-bin-path)
runtime=$(swiftc -print-target-info | python3 -c 'import json, sys; print(json.load(sys.stdin)["paths"]["runtimeLibraryPaths"][0])')
prefix=$(dirname "$(dirname "$(dirname "$runtime")")")
mkdir -p -- "$(dirname "$out")"
stage=$(mktemp -d -- "$(dirname "$out")/.promptfuel-build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$stage"/{bin,lib,licenses}
install -m 755 "$build/promptfuel-noctalia" "$stage/bin/promptfuel-noctalia-core"
install -m 755 Packaging/Linux/promptfuel-noctalia "$stage/bin/"
# SwiftPM names the resource bundle .resources or .bundle depending on the build backend.
for extension in resources bundle; do
    resource="$build/PromptFuel_PromptFuelCore.$extension/history_projector.py"
    [[ ! -f $resource ]] || break
done
[[ -f $resource ]] || die "projector missing from the SwiftPM bundle."
install -Dm 644 "$resource" "$stage/bin/PromptFuel_PromptFuelCore.resources/history_projector.py"
cp -R -- Plugins/Noctalia/promptfuel "$stage/plugin"
install -m 644 "$prefix/share/swift/LICENSE.txt" "$stage/licenses/Swift.txt"
install -m 755 Scripts/install-noctalia.sh "$stage/"

# ldd resolves transitive dependencies as well. Keep system libraries on the distribution's update path.
libs=$(LD_LIBRARY_PATH="$runtime${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" LC_ALL=C ldd "$build/promptfuel-noctalia")
[[ $libs != *'not found'* ]] || die "the helper has unresolved libraries on this builder."
while read -r soname arrow path _; do
    [[ $arrow == '=>' && $path == "$runtime/"* ]] || continue
    install -m 755 "$(realpath "$path")" "$stage/lib/$soname"
    if [[ $(patchelf --print-rpath "$stage/lib/$soname") != '$ORIGIN' ]]; then
        patchelf --set-rpath '$ORIGIN' "$stage/lib/$soname"
    fi
done <<< "$libs"
[[ -f $stage/lib/libswiftCore.so ]] || die "could not resolve the helper's Swift runtime."
patchelf --set-rpath '$ORIGIN/../lib' "$stage/bin/promptfuel-noctalia-core"
[[ -s $stage/bin/PromptFuel_PromptFuelCore.resources/history_projector.py ]] || die "projector resource missing."
"$stage/bin/promptfuel-noctalia" preflight
(cd "$stage"; find bin lib plugin licenses install-noctalia.sh -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum > SHA256SUMS)
mv -T -- "$stage" "$out"
echo "PromptFuel package built in $out"
