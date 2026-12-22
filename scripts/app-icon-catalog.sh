#!/usr/bin/env bash
# Compiles Resources/AppIcon.png into xtool/Tetherly.app/Assets.car and points CFBundleIcons at it
# (CFBundleIconName). Without it, Control Center's control picker and Shortcuts show a blank icon.
# macOS with Xcode only; run after the xtool build.
set -euo pipefail
cd "$(dirname "$0")/.."

app="$PWD/xtool/Tetherly.app"
test -d "$app" || { echo "app-icon-catalog: no $app" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
set_dir="$work/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$set_dir"
cp Resources/AppIcon.png "$set_dir/AppIcon.png"
printf '{"info":{"author":"xcode","version":1}}\n' > "$work/Assets.xcassets/Contents.json"
cat > "$set_dir/Contents.json" <<'JSON'
{
  "images": [{ "filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024" }],
  "info": { "author": "xcode", "version": 1 }
}
JSON

xcrun actool "$work/Assets.xcassets" \
  --compile "$app" \
  --platform iphoneos \
  --minimum-deployment-target 17.0 \
  --target-device iphone --target-device ipad \
  --app-icon AppIcon \
  --output-partial-info-plist "$work/partial.plist" \
  --output-format human-readable-text --notices --warnings --errors

test -s "$app/Assets.car" || { echo "app-icon-catalog: no Assets.car written" >&2; exit 1; }
# actool's CFBundleIcons (with CFBundleIconName) replace xtool's file-only ones
for key in CFBundleIcons 'CFBundleIcons~ipad'; do
  /usr/libexec/PlistBuddy -c "Delete :$key" "$app/Info.plist" 2>/dev/null || true
done
/usr/libexec/PlistBuddy -c "Merge $work/partial.plist" "$app/Info.plist"
/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "$app/Info.plist"
ls -l "$app/Assets.car"
