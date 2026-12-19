#!/usr/bin/env bash
# Release build of Tetherly.app with xtool, packed into an unsigned Tetherly.ipa in out/.
#
#   ./build.sh            release build
#   ./build.sh debug      debug build (much slower on the camera and audio paths)
#
# On Linux or macOS it runs xtool here. From Git Bash on Windows it copies the tree into a native
# WSL folder (~/build/tetherly-ios in the distro TETHERLY_WSL_DISTRO, default archlinux) and
# builds there: building on /mnt/c is slow and can hit a clang module cache race.
set -euo pipefail
cd "$(dirname "$0")"

bash scripts/fetch-opus.sh

config=${1:-release}
case "$config" in
  release|debug) ;;
  *) echo "usage: ./build.sh [release|debug]" >&2; exit 2 ;;
esac

build_here() {
  command -v xtool >/dev/null || { echo "build.sh: xtool is not on PATH (https://github.com/xtool-org/xtool)" >&2; exit 1; }
  # a clean tree can fail once with "Failed to query serialized dependencies"
  xtool dev build -c "$config" || xtool dev build -c "$config"
  local stage
  stage=$(mktemp -d)
  mkdir -p "$stage/Payload" out
  cp -R xtool/Tetherly.app "$stage/Payload/"
  # unsigned: the PC signs every bundle with the user's certificate at install
  find "$stage/Payload" \( -name _CodeSignature -o -name embedded.mobileprovision -o -name CodeResources \) -prune -exec rm -rf {} +
  rm -f out/Tetherly.ipa
  (cd "$stage" && zip -qry -X "$OLDPWD/out/Tetherly.ipa" Payload)
  rm -rf "$stage"
  echo "built $(pwd)/out/Tetherly.ipa"
}

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    distro=${TETHERLY_WSL_DISTRO:-archlinux}
    src=$(wsl.exe -d "$distro" -- wslpath -u "$(pwd -W)" | tr -d '\r')
    MSYS_NO_PATHCONV=1 wsl.exe -d "$distro" -- bash -lc "
      set -e
      mkdir -p ~/build/tetherly-ios
      rsync -a --delete --exclude=.build --exclude=xtool --exclude=.bsp --exclude=out '$src/' ~/build/tetherly-ios/
      cd ~/build/tetherly-ios && ./build.sh '$config'
      mkdir -p '$src/out' && cp out/Tetherly.ipa '$src/out/'
    "
    echo "copied to $(pwd -W)\\out\\Tetherly.ipa"
    ;;
  *)
    build_here
    ;;
esac
