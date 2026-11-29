#!/bin/bash
# Builds the SwiftUI GUI (TVMirror.app). Requires full Xcode; for CLT use ../build-headless.sh.
# ARCHS="arm64 x86_64" ./build.sh builds a universal app (Apple Silicon + Intel), as release.sh does.
set -euo pipefail
cd "$(dirname "$0")"
ARCHS="${ARCHS:-arm64}"
APP="build/TVMirror.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
slices=()
sources=()
for file in Sources/*.swift; do
  [[ "${file##*/}" == HeadlessStub.swift ]] || sources+=("$file")
done
for arch in $ARCHS; do
  obj="build/obj/$arch"
  mkdir -p "$obj"
  # Objective-C shim for the private virtual monitor API ("Second display" mode)
  clang -c -fobjc-arc -O2 -target "$arch-apple-macos14.0" Sources/VirtualDisplayShim.m -o "$obj/VirtualDisplayShim.o"
  swiftc -O -swift-version 5 -target "$arch-apple-macos14.0" -module-name TVMirror \
    -import-objc-header Sources/VirtualDisplayShim.h \
    "${sources[@]}" "$obj/VirtualDisplayShim.o" -o "$obj/TVMirror"
  slices+=("$obj/TVMirror")
done
if [ ${#slices[@]} -eq 1 ]; then
  cp "${slices[0]}" "$APP/Contents/MacOS/TVMirror"
else
  lipo -create "${slices[@]}" -output "$APP/Contents/MacOS/TVMirror"
fi
cp Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp -R Resources/*.lproj "$APP/Contents/Resources/"   # localized permission prompts
# Use an explicit requirement rather than the default ad-hoc cdhash. macOS may still ask for permissions again.
codesign --force --sign - --identifier local.tvmirror.app \
  -r '=designated => identifier "local.tvmirror.app"' "$APP"
echo "Done: $(pwd)/$APP"
