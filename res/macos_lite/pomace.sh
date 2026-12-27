#!/bin/bash
# cidre 0.4 invokes xcodebuild for one Objective-C file per enabled framework.
# This adapter is on PATH only for the lite Cargo build.
set -eu
if [[ ${CARGO_PKG_NAME:-} != cidre || ${1:-} != -project || ${2:-} != ./pomace/pomace.xcodeproj ||
      ${3:-} != -sdk || ${4:-} != macosx || ${5:-} != -arch || ${6:-} != arm64 ||
      ${7:-} != -configuration || ${8:-} != Release ]]; then
    echo "Unsupported xcodebuild request: $*" >&2
    exit 1
fi
shift 8
out="$OUT_DIR/Release"
mkdir -p "$out"
while [[ $1 == -target && $2 =~ ^[a-z_]+$ ]]; do
    clang -O2 -fobjc-arc -fmodules -c "pomace/$2/$2.m" -o "$out/$2.o"
    libtool -static -o "$out/lib$2.a" "$out/$2.o"
    shift 2
done
[[ $1 == build ]]
