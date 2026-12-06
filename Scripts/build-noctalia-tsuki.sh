#!/usr/bin/env bash
# Builds against CachyOS libraries with the compiler and its compatibility libraries in a disposable sandbox.
set -euo pipefail
umask 077
die() { echo "build-noctalia-tsuki: $*" >&2; exit 1; }
[[ $(uname -sm) == 'Linux x86_64' ]] || die "run on the target x86-64 CachyOS machine."
root=$(cd "$(dirname "$0")/.." && pwd -P)
out=$(realpath -m -- "${1:-$root/dist/noctalia}")
[[ ! -e $out && ! -L $out ]] || die "choose a new output directory."
for dep in bwrap bsdtar rsync pacman curl; do command -v "$dep" >/dev/null || die "$dep is required."; done
scratch=$(mktemp -d /var/tmp/promptfuel-build.XXXXXXXX)
trap 'rm -rf -- "$scratch"' EXIT
mkdir -p "$scratch"/{compiler,compat,src,home,output}
cd "$scratch"
swift_archive=swift-6.4.3-RELEASE-ubi10.tar.gz
curl -fL --retry 2 --max-time 1200 -o "$swift_archive" "https://download.swift.org/swift-6.4.3-release/ubi10/swift-6.4.3-RELEASE/$swift_archive"
echo "9ce6ec35b13bf5cb106ae67fa940a7e68939da0d677ca49352a079bab28e3deb  $swift_archive" | sha256sum -c -
tar -xf "$swift_archive" --strip-components=1 -C compiler
for pkg in extra/libxml2-legacy extra/patchelf; do
    read -r file url digest < <(pacman -Sddp --print-format '%f %l %h' "$pkg" | tail -1)
    [[ $digest =~ ^[a-f0-9]{64}$ ]] || die "pacman could not resolve $pkg with a SHA-256 checksum."
    curl -fsSL --retry 1 --max-time 90 -o "$file" "$url" ||
        curl -fsSL --retry 1 --max-time 90 -o "$file" "https://geo.mirror.pkgbuild.com/extra/os/x86_64/$file"
    echo "$digest  $file" | sha256sum -c -
    bsdtar -xf "$file" -C compat 'usr/*'
done
for path in Package.swift Sources Plugins Packaging Scripts Tests; do cp -R "$root/$path" src/; done
mounts=(--ro-bind /usr /usr --overlay-src /usr/lib --tmp-overlay /usr/lib)
for name in ncurses panel form; do
    if [[ ! -f /usr/lib/lib$name.so.6 ]]; then
        mounts+=(--ro-bind "/usr/lib/lib${name}w.so.6" "/usr/lib/lib$name.so.6")
    fi
done
mounts+=(--ro-bind "$scratch/compat/usr/lib/libxml2.so.2" /usr/lib/libxml2.so.2)
bwrap --die-with-parent --unshare-all --clearenv "${mounts[@]}" --ro-bind /etc /etc \
    --symlink usr/lib /lib --symlink usr/lib /lib64 --symlink usr/bin /bin --proc /proc --dev /dev \
    --tmpfs /tmp --tmpfs /run --perms 0700 --dir /run/pf --bind "$scratch/home" /home/build \
    --ro-bind "$scratch/compiler" /opt/swift --ro-bind "$scratch/compat" /opt/compat \
    --bind "$scratch/src" /src --bind "$scratch/output" /out --chdir /src \
    --setenv HOME /home/build --setenv XDG_RUNTIME_DIR /run/pf --setenv LANG C.UTF-8 \
    --setenv PATH /opt/swift/usr/bin:/opt/compat/usr/bin:/usr/bin \
    /src/Scripts/build-noctalia.sh /out/package
mkdir -p "$(dirname "$out")"
destination=$(mktemp -d "$(dirname "$out")/.promptfuel-output.XXXXXXXX")
if ! cp -a "$scratch/output/package/." "$destination/" || ! mv -Tn "$destination" "$out" || [[ -d $destination ]]; then
    rm -rf -- "$destination"
    die "could not create $out."
fi
echo "Install this package with: $out/install-noctalia.sh install $out"
