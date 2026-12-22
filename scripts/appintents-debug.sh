#!/usr/bin/env bash
# temporary: tries processor variants on $1 (const values) $2 (binary) $3 (sources dir)
set -u
const=$1; bin=$2; src=$3
dev=$(xcode-select -p); tc="$dev/Toolchains/XcodeDefault.xctoolchain"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcode=$(xcodebuild -version | awk '/Build version/ {print $3}')
echo "xcode $xcode sdk $sdk"; xcodebuild -version
run() {
  name=$1; shift
  out=$(mktemp -d)
  echo "=== $name"
  "$tc/usr/bin/appintentsmetadataprocessor" "$@" --output "$out" ; echo "exit $?"
  find "$out" -type f | head
}
srcs=(); for f in "$src"/*.swift; do srcs+=(--source-files "$f"); done
find "$src" -name '*.swift' | sort > /tmp/src.txt; echo "$const" > /tmp/cv.txt
run chromium --toolchain-dir "$tc" --sdk-root "$sdk" --deployment-target 17.0 --target-triple arm64-apple-ios17.0 \
  --module-name Tetherly --binary-file "$bin" --compile-time-extraction "${srcs[@]}" --swift-const-vals "$const" --xcode-version "$xcode"
run chromium-ios18 --toolchain-dir "$tc" --sdk-root "$sdk" --deployment-target 18.0 --target-triple arm64-apple-ios18.0 \
  --module-name Tetherly --binary-file "$bin" --compile-time-extraction "${srcs[@]}" --swift-const-vals "$const" --xcode-version "$xcode"
run lists --toolchain-dir "$tc" --sdk-root "$sdk" --deployment-target 17.0 --target-triple arm64-apple-ios17.0 \
  --module-name Tetherly --binary-file "$bin" --compile-time-extraction --source-file-list /tmp/src.txt --swift-const-vals-list /tmp/cv.txt \
  --xcode-version "$xcode" --platform-family iOS --bundle-identifier com.tetherly.dev --force
run nocompiletime --toolchain-dir "$tc" --sdk-root "$sdk" --deployment-target 17.0 --target-triple arm64-apple-ios17.0 \
  --module-name Tetherly --binary-file "$bin" --source-file-list /tmp/src.txt --swift-const-vals-list /tmp/cv.txt \
  --xcode-version "$xcode" --platform-family iOS --bundle-identifier com.tetherly.dev --force
true
