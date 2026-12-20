#!/bin/sh
set -eu
cd "$(dirname "$0")"
out="$(mktemp -d ./build.XXXXXXXX)"
trap 'if [ -f "$out/skydive" ]; then unlink "$out/skydive"; fi; rmdir "$out"' EXIT
/usr/bin/swiftc -O skydive.swift -o "$out/skydive"
/usr/bin/codesign --verify "$out/skydive"
mv "$out/skydive" ./skydive
