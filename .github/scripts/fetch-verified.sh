#!/usr/bin/env bash
# Downloads a pinned upstream file and refuses it unless its SHA-256 matches the pin below.
# usage: fetch-verified.sh <pin-name> <dest-file>
set -euo pipefail

name=${1:?pin name}; dest=${2:?destination file}
# a case, not an associative array: macOS ships bash 3.2
case "$name" in
  # xtool 1.24.0 (macOS app bundle that contains the CLI)
  xtool) pin="https://github.com/xtool-org/xtool/releases/download/1.24.0/xtool.app.zip a56e98d69dea02a97a17e609f0ae8771c57ffaab23f1d62513fd9ada222026b3" ;;
  *) echo "::error::no pin named $name"; exit 2 ;;
esac
read -r url want <<<"$pin"

mkdir -p "$(dirname "$dest")"
if [ -f "$dest" ] && echo "$want  $dest" | shasum -a 256 -c --status 2>/dev/null; then
  echo "cached: $dest"
  exit 0
fi
curl -fsSL --retry 5 --retry-delay 5 -o "$dest.part" "$url"
got=$(shasum -a 256 "$dest.part" | cut -d' ' -f1)
if [ "$got" != "$want" ]; then
  echo "::error::SHA-256 mismatch for $name ($url): expected $want, got $got"
  rm -f "$dest.part"
  exit 1
fi
mv "$dest.part" "$dest"
echo "verified $name: $dest"
