#!/usr/bin/env bash
# Fetches libopus 1.6.1 (https://opus-codec.org, BSD-3-Clause) into Sources/COpus, the C target Package.swift builds. Only
# the files in scripts/opus-files.txt are copied (the float build, no SIMD paths). The tarball is
# checked against its SHA-256; a copy already at this version is kept.
#
#   bash scripts/fetch-opus.sh
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dest="$root/Sources/COpus"
pin="opus-1.6.1 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"
if [ -f "$dest/.fetched" ] && [ "$(cat "$dest/.fetched")" = "$pin" ]; then
  exit 0
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 5 --retry-delay 5 -o "$tmp/opus.tar.gz" https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz
want=6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1
got=$( (sha256sum "$tmp/opus.tar.gz" 2>/dev/null || shasum -a 256 "$tmp/opus.tar.gz") | cut -d' ' -f1)
[ "$got" = "$want" ] || { echo "fetch-opus: SHA-256 mismatch: expected $want, got $got" >&2; exit 1; }
tar -xzf "$tmp/opus.tar.gz" -C "$tmp"
rm -rf "$dest" && mkdir -p "$dest"
(cd "$tmp/opus-1.6.1" && tr -d '\r' < "$root/scripts/opus-files.txt" | tar -cf - -T -) | tar -xf - -C "$dest"
# a dot file, so the IPA's source hash (ipa-stamp) skips it
printf '%s\n' "$pin" > "$dest/.fetched"
echo "fetch-opus: libopus 1.6.1 in Sources/COpus"
