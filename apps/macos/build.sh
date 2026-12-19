#!/usr/bin/env bash
# Builds dist/devsite.app for Apple Silicon, at the version in packages/devsite/package.json, in the layout the real-machine check settled (#177).
# Usage: apps/macos/build.sh [--published-release] [<signing identity>]. With no identity the app is signed ad hoc, which runs on this machine only. SIGNING_KEYCHAIN names the keychain that holds the identity.
# --published-release turns on the node's updater (ADR 0008); only the release workflow passes it, so a local build never replaces itself with a release.
set -euo pipefail

swift_flags=(-c release --arch arm64)
if [ "${1:-}" = --published-release ]; then
  swift_flags+=(-Xswiftc -DPUBLISHED_RELEASE)
  shift
fi
identity=${1:--}
root=$(cd "$(dirname "$0")/../.." && pwd)
src=$root/apps/macos
pkg=$root/packages/devsite
app=$root/dist/devsite.app
version=$(jq -r .version "$pkg/package.json")

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Library/LaunchAgents"

# The firewall prompt names the node's file, so the node is the one named devsite.
swift build --package-path "$src" "${swift_flags[@]}"
bin=$(swift build --package-path "$src" "${swift_flags[@]}" --show-bin-path)
cp "$bin/devsite" "$app/Contents/MacOS/devsite"
# The node links Sparkle at @rpath, which SwiftPM points at the build folder only.
mkdir -p "$app/Contents/Frameworks"
ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/devsite"

swiftc -O -target arm64-apple-macos13 "$src/launcher.swift" -o "$app/Contents/MacOS/devsite-app"

cp "$src/Info.plist" "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
cp "$src/ai.den.devsite.app.node.plist" "$app/Contents/Library/LaunchAgents/"
install -m 755 "$src/devsite setup.command" "$app/Contents/Resources/"

iconset=$(mktemp -d)/AppIcon.iconset
swift "$src/icon.swift" "$src/AppIcon.svg" "$iconset"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$iconset")"

# Notarization needs the hardened runtime and a secure timestamp. An ad hoc signature takes neither: the hardened runtime refuses to load an ad hoc Sparkle.framework, as an ad hoc signature has no Team ID to match.
sign=(codesign --force --sign "$identity")
[ "$identity" = - ] || sign+=(--options runtime --timestamp)
[ -z "${SIGNING_KEYCHAIN:-}" ] || sign+=(--keychain "$SIGNING_KEYCHAIN")
# Inside out, in the order Sparkle's documentation gives for a re-sign, as io's release script does: SwiftPM leaves Sparkle's parts with no hardened runtime, which notarization requires.
sparkle_version_dir=$app/Contents/Frameworks/Sparkle.framework/Versions/B
"${sign[@]}" "$sparkle_version_dir/XPCServices/Installer.xpc"
"${sign[@]}" --preserve-metadata=entitlements "$sparkle_version_dir/XPCServices/Downloader.xpc"
"${sign[@]}" "$sparkle_version_dir/Autoupdate"
"${sign[@]}" "$sparkle_version_dir/Updater.app"
"${sign[@]}" "$app/Contents/Frameworks/Sparkle.framework"
"${sign[@]}" --identifier ai.den.devsite.node "$app/Contents/MacOS/devsite"
"${sign[@]}" "$app"
codesign --verify --strict --deep "$app"
