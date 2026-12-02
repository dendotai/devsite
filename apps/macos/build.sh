#!/usr/bin/env bash
# Builds dist/devsite.app for Apple Silicon, at the version in packages/devsite/package.json, in the layout the real-Mac check settled (#177).
# Usage: apps/macos/build.sh [<signing identity>]. With no identity the app is signed ad hoc, which runs on this Mac only. SIGNING_KEYCHAIN names the keychain that holds the identity.
set -euo pipefail

identity=${1:--}
root=$(cd "$(dirname "$0")/../.." && pwd)
src=$root/apps/macos
pkg=$root/packages/devsite
app=$root/dist/devsite.app
version=$(jq -r .version "$pkg/package.json")

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Library/LaunchAgents"

# The firewall prompt names the node's file, so the node is the one named devsite.
bun build --compile --target=bun-darwin-arm64 "$pkg/src/cli.ts" --outfile "$app/Contents/MacOS/devsite"
bun "$src/node-uuid.ts" "$app/Contents/MacOS/devsite"

swiftc -O -target arm64-apple-macos13 "$src/launcher.swift" -o "$app/Contents/MacOS/devsite-app"

cp "$src/Info.plist" "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
cp "$src/ai.den.devsite.app.node.plist" "$app/Contents/Library/LaunchAgents/"

iconset=$(mktemp -d)/AppIcon.iconset
swift "$src/icon.swift" "$src/AppIcon.svg" "$iconset"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$iconset")"

# Notarization needs the hardened runtime and a secure timestamp; an ad hoc signature takes no timestamp.
sign=(codesign --force --options runtime --sign "$identity")
[ "$identity" = - ] || sign+=(--timestamp)
[ -z "${SIGNING_KEYCHAIN:-}" ] || sign+=(--keychain "$SIGNING_KEYCHAIN")
# node.entitlements is the set Bun's code-signing guide lists for a compiled executable under the hardened runtime.
"${sign[@]}" --identifier ai.den.devsite.node --entitlements "$src/node.entitlements" \
  "$app/Contents/MacOS/devsite"
"${sign[@]}" "$app"
codesign --verify --strict --deep "$app"
