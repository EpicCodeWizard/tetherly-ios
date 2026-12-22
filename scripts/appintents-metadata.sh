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
: > "$work/metadata.txt"
: > "$work/static-metadata.txt"

exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Info.plist")
dev=$(xcode-select -p)
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcode=$(xcodebuild -version | awk '/Build version/ {print $3}')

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
  --dependency-file "$work/deps.dat" \
  --stringsdata-file "$work/ExtractedAppShortcutsMetadata.stringsdata" \
  --source-file-list "$work/sources.txt" \
  --metadata-file-list "$work/metadata.txt" \
  --static-metadata-file-list "$work/static-metadata.txt" \
  --swift-const-vals-list "$work/constvals.txt" \
  --compile-time-extraction \
  --deployment-aware-processing \
  --validate-assistant-intents \
  --no-app-shortcuts-localization

meta="$app/Metadata.appintents/extract.actionsdata"
if ! test -s "$meta"; then
  echo "appintents-metadata: $meta was not written" >&2
  otool -L "$app/$exe" | grep -i -e intents -e "$exe" >&2 || echo "no AppIntents load command" >&2
  grep -o '"file": "[^"]*"' "$const" | sort -u >&2
  grep -c ClipboardIntent "$const" >&2 || true
  head -3 "$work/sources.txt" >&2
  ls -la "$app" "$work" >&2
  plutil -p "$work/ExtractedAppShortcutsMetadata.stringsdata" >&2 || true
  log show --last 5m --info --debug --style compact \
    --predicate 'process == "appintentsmetadataprocessor"' 2>&1 | tail -150 >&2 || true
  exit 1
fi
for intent in GetClipboardIntent SetClipboardIntent; do
  grep -q "$intent" "$meta" || { echo "appintents-metadata: $intent is not in $meta" >&2; exit 1; }
done
ls -l "$app/Metadata.appintents"
