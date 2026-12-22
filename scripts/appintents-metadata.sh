#!/usr/bin/env bash
# Adds Metadata.appintents to xtool/Tetherly.app: what iOS reads to list the app's App Intents and
# App Shortcuts. Xcode makes it during its build, xtool (SwiftPM) doesn't. macOS with Xcode only.
#
#   scripts/appintents-metadata.sh <const values file>
#
# Run after `xtool dev build -c release` with TETHERLY_APP_INTENTS=1 and TETHERLY_CONST_VALUES set
# to the same file (Package.swift).
set -euo pipefail
cd "$(dirname "$0")/.."

const=${1:?usage: scripts/appintents-metadata.sh <const values file>}
app="$PWD/xtool/Tetherly.app"
test -s "$const" || { echo "appintents-metadata: no const values at $const" >&2; exit 1; }
test -d "$app" || { echo "appintents-metadata: no $app" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
find "$PWD/Sources/Tetherly" -name '*.swift' | sort > "$work/sources.txt"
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
  --module-name Tetherly \
  --sdk-root "$sdk" \
  --xcode-version "$xcode" \
  --platform-family iOS \
  --deployment-target 17.0 \
  --bundle-identifier com.tetherly.dev \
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
# the two intents and the App Shortcuts (by a phrase)
for want in GetClipboardIntent SetClipboardIntent "Get the PC clipboard"; do
  if ! grep -q "$want" "$meta"; then
    echo "appintents-metadata: \"$want\" is not in $meta; its keys:" >&2
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print({k: type(v).__name__ for k, v in d.items()})' "$meta" >&2
    exit 1
  fi
done
ls -l "$app/Metadata.appintents"
