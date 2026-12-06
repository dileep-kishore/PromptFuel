#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
archive=false
case "${1:-}" in
  "") ;;
  --archive) archive=true ;;
  *) echo "Usage: $0 [--archive]" >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { echo "Usage: $0 [--archive]" >&2; exit 2; }
mkdir -p dist
staging="$(mktemp -d "$PWD/dist/.package.XXXXXXXX")"
buildroot=""
cleanup() {
  rm -rf "$staging"
  if [[ -n "$buildroot" ]]; then rm -rf "$buildroot"; fi
}
trap cleanup EXIT
source_root="$PWD"
if "$archive"; then
  # SwiftPM embeds a fallback bundle path, so keep personal checkout paths out of distribution builds.
  buildroot="$(mktemp -d /tmp/PromptFuel-build.XXXXXXXX)"
  mkdir "$buildroot/PromptFuel"
  source_root="$buildroot/PromptFuel"
  cp Package.swift "$source_root/"
  ditto --norsrc --noextattr Sources "$source_root/Sources"
  ditto --norsrc --noextattr Tests "$source_root/Tests"
fi
swift build --package-path "$source_root" --configuration release --product PromptFuel
products="$(swift build --package-path "$source_root" --configuration release --show-bin-path)"
app="$staging/PromptFuel.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$products/PromptFuel" "$app/Contents/MacOS/PromptFuel"
strip -S "$app/Contents/MacOS/PromptFuel"
for bundle in PromptFuel_PromptFuelApp.bundle PromptFuel_PromptFuelCore.bundle; do
  [[ -d "$products/$bundle" ]] || { echo "Missing SwiftPM resource bundle $bundle" >&2; exit 1; }
  ditto --norsrc --noextattr "$products/$bundle" "$app/Contents/Resources/$bundle"
done
iconset="$staging/PromptFuel.iconset"
mkdir "$iconset"
for points in 16 32 128 256 512; do
  for scale in 1 2; do
    pixels=$((points * scale))
    suffix=""
    if [[ $scale == 2 ]]; then suffix="@2x"; fi
    sips -s format png -z "$pixels" "$pixels" Sources/PromptFuelApp/Resources/PromptFuel.svg \
      --out "$iconset/icon_${points}x${points}${suffix}.png" >/dev/null
  done
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/PromptFuel.icns"
install -m 644 Packaging/Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist" >/dev/null
signer="${CODE_SIGN_IDENTITY:-}"
if [[ -z "$signer" && "$archive" == false ]]; then
  signer="$(git config --local --get promptfuel.signingIdentity 2>/dev/null || true)"
fi
codesign --force --sign "${signer:--}" --identifier io.github.dileep-kishore.PromptFuel "$app"
codesign --verify --strict "$app"
# Only replace our finished build after the new bundle has passed verification.
if [[ -e dist/PromptFuel.app ]]; then mv dist/PromptFuel.app "$staging/previous.app"; fi
if ! mv "$app" dist/PromptFuel.app; then
  if [[ -d "$staging/previous.app" ]]; then mv "$staging/previous.app" dist/PromptFuel.app; fi
  exit 1
fi
echo "$PWD/dist/PromptFuel.app"
if "$archive"; then
  version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' dist/PromptFuel.app/Contents/Info.plist)
  name="PromptFuel-${version}-macOS-$(uname -m).zip"
  ditto -c -k --norsrc --noextattr --keepParent dist/PromptFuel.app "$staging/$name"
  mv "$staging/$name" "dist/$name"
  (cd dist && shasum -a 256 "$name" > "$name.sha256")
  echo "$PWD/dist/$name"
fi
