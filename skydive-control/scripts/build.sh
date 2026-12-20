#!/bin/sh
# Maintainers only. Build both slices before replacing the bundled CLI.
set -eu
cd "$(dirname "$0")"
out="$(mktemp -d ./build.XXXXXXXX)"
trap 'rm -rf "$out"' EXIT
for arch in arm64 x86_64; do
    /usr/bin/swiftc -O -target "$arch-apple-macosx14.0" skylive.swift -o "$out/$arch"
done
/usr/bin/lipo -create "$out/arm64" "$out/x86_64" -output "$out/skylive"
/usr/bin/codesign --force --sign - --identifier io.github.totxox.skylive "$out/skylive"
/usr/bin/codesign --verify --strict --all-architectures "$out/skylive"
/usr/bin/lipo "$out/skylive" -verify_arch arm64 x86_64
mv "$out/skylive" ./skylive
