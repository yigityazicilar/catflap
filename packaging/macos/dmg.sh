#!/bin/bash
# Builds the Catflap disk image: a read-only, compressed DMG holding Catflap.app, a shortcut to
# /Applications to drag it onto, the licence, and a short note on installing. Then it checks
# the image the way a person meets it: verify, mount read-only, check the app's signature as
# it sits on the image, and unmount.
#
#   packaging/macos/dmg.sh [--app PATH] [--output DIR]
#
#   --app PATH     package this Catflap.app (default: build one with bundle.sh)
#   --output DIR   where the DMG and its .sha256 go (default: build/ in the checkout)
#
# CATFLAP_SIGN_IDENTITY   a "Developer ID Application" identity: bundle.sh signs the app with
#                         the hardened runtime, and the image is signed too. Without it both
#                         are ad hoc and only this Mac trusts them.
# CATFLAP_NOTARY_PROFILE  a notarytool keychain profile (xcrun notarytool store-credentials).
#                         With it the image is notarized, the ticket stapled, and Gatekeeper
#                         asked to accept it. It needs CATFLAP_SIGN_IDENTITY.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app=""
output="$root/build"
while (($#)); do
    case "$1" in
        --app) app="$2"; shift 2 ;;
        --output) output="$2"; shift 2 ;;
        *) echo "usage: dmg.sh [--app PATH] [--output DIR]" >&2; exit 64 ;;
    esac
done
identity="${CATFLAP_SIGN_IDENTITY:-}"
profile="${CATFLAP_NOTARY_PROFILE:-}"
if [[ -n "$profile" && -z "$identity" ]]; then
    echo "dmg.sh: notarizing needs CATFLAP_SIGN_IDENTITY, a Developer ID Application identity" >&2
    exit 64
fi
mkdir -p "$output"
if [[ -z "$app" ]]; then
    app="$("$root/packaging/macos/bundle.sh" --output "$output" | tail -n 1)"
fi
[[ -d "$app" && "$(basename "$app")" == Catflap.app ]] || { echo "dmg.sh: no Catflap.app at $app" >&2; exit 1; }
codesign --verify --strict --deep "$app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
arch="$(lipo -archs "$app/Contents/MacOS/catflap" | tr ' ' '-')"
image="$output/Catflap-$version-macos-$arch.dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/catflap-dmg.XXXXXXXX")"
mounted=""
cleanup() {
    [[ -z "$mounted" ]] || hdiutil detach -quiet "$mounted" || hdiutil detach -quiet -force "$mounted" || true
    rm -rf "$work"
}
trap cleanup EXIT

stage="$work/Catflap"
mkdir -p "$stage"
# ditto keeps the signature's extended attributes and the bundle's exact layout.
ditto "$app" "$stage/Catflap.app"
ln -s /Applications "$stage/Applications"
cp "$root/LICENSE" "$stage/LICENSE.txt"
cat > "$stage/Install.txt" <<EOF
Catflap $version

To install, drag Catflap onto the Applications folder beside it, then open Catflap from
Applications. It lives in the menu bar; it has no Dock icon.

To update, quit Catflap from its menu-bar menu, drag the new Catflap onto Applications and
choose Replace. Your paired devices and history stay: they live in your Library, not in the
app.

Source: https://github.com/yigityazicilar/catflap
EOF

rm -f "$image" "$image.sha256"
hdiutil create -quiet -volname "Catflap" -srcfolder "$stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$image"
if [[ -n "$identity" ]]; then
    codesign --force --timestamp --sign "$identity" "$image"
    codesign --verify --strict "$image"
fi
if [[ -n "$profile" ]]; then
    # --wait returns the verdict; a rejected submission fails here, with its log id printed.
    xcrun notarytool submit "$image" --keychain-profile "$profile" --wait --timeout 30m
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
fi

# The image as a person gets it: intact, mountable read-only, the app signed in place.
hdiutil verify -quiet "$image"
mounted="$work/mount"
mkdir -p "$mounted"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mounted" "$image"
[[ -L "$mounted/Applications" && "$(readlink "$mounted/Applications")" == /Applications ]] || { echo "dmg.sh: the Applications shortcut is missing" >&2; exit 1; }
[[ -f "$mounted/Install.txt" && -f "$mounted/LICENSE.txt" ]] || { echo "dmg.sh: the notes are missing" >&2; exit 1; }
codesign --verify --strict --deep "$mounted/Catflap.app"
[[ -f "$mounted/Catflap.app/Contents/Resources/Catflap.icns" ]] || { echo "dmg.sh: the app icon is missing" >&2; exit 1; }
if [[ -n "$profile" ]]; then
    spctl --assess --type execute --verbose=2 "$mounted/Catflap.app"
fi
hdiutil detach -quiet "$mounted"
mounted=""

(cd "$output" && shasum -a 256 "$(basename "$image")" > "$(basename "$image").sha256")
echo "$image"
