#!/usr/bin/env bash
# Adds Metadata.appintents to a bundle: what iOS reads to list its App Intents, App Shortcuts and
# controls. Xcode makes it during its build, xtool (SwiftPM) doesn't. macOS with Xcode only.
#
#   scripts/appintents-metadata.sh <const values file> [module] [bundle] [bundle id] [expected...]
#
# Defaults to the app (Tetherly, xtool/Tetherly.app). Run after `xtool dev build -c release` with
# TETHERLY_APP_INTENTS=1 and TETHERLY_CONST_VALUES (or _CONTROLS) set to the same file (Package.swift).
set -euo pipefail
cd "$(dirname "$0")/.."

const=${1:?usage: scripts/appintents-metadata.sh <const values file> [module] [bundle] [bundle id] [expected...]}
module=${2:-Tetherly}
app="$PWD/${3:-xtool/Tetherly.app}"
bundle_id=${4:-com.tetherly.dev}
shift $(( $# < 4 ? $# : 4 ))
expected=("$@")
# the two intents and the App Shortcuts (by a phrase)
[ ${#expected[@]} -gt 0 ] || expected=(GetClipboardIntent SetClipboardIntent "Get the PC clipboard")
test -s "$const" || { echo "appintents-metadata: no const values at $const" >&2; exit 1; }
test -d "$app" || { echo "appintents-metadata: no $app" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
find "$PWD/Sources/$module" -name '*.swift' | sort > "$work/sources.txt"
echo "$const" > "$work/constvals.txt"

exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Info.plist")
dev=$(xcode-select -p)
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcode=$(xcodebuild -version | awk '/Build version/ {print $3}')

# no --metadata-file-list, --static-metadata-file-list or --dependency-file: with those (empty) the
# processor says "No AppIntents.framework dependency found" and writes nothing
rm -rf "$app/Metadata.appintents"
xcrun appintentsmetadataprocessor \
  --toolchain-dir "$dev/Toolchains/XcodeDefault.xctoolchain" \
  --module-name "$module" \
  --sdk-root "$sdk" \
  --xcode-version "$xcode" \
  --platform-family iOS \
  --deployment-target 17.0 \
  --bundle-identifier "$bundle_id" \
  --output "$app" \
  --target-triple arm64-apple-ios17.0 \
  --binary-file "$app/$exe" \
  --source-file-list "$work/sources.txt" \
  --swift-const-vals-list "$work/constvals.txt" \
  --compile-time-extraction \
  --no-app-shortcuts-localization \
  --force

meta="$app/Metadata.appintents/extract.actionsdata"
test -s "$meta" || { echo "appintents-metadata: $meta was not written" >&2; exit 1; }
for want in "${expected[@]}"; do
  if ! grep -q "$want" "$meta"; then
    echo "appintents-metadata: \"$want\" is not in $meta; its keys:" >&2
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print({k: type(v).__name__ for k, v in d.items()})' "$meta" >&2
    exit 1
  fi
done
ls -l "$app/Metadata.appintents"
