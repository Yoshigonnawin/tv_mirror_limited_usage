#!/bin/bash
# Apple Silicon / macOS 14+: builds without SwiftUI or full Xcode.
set -euo pipefail

root="$(cd -- "$(dirname -- "$0")" && pwd -P)"
src="$root/TVMirror"
build="$src/build"
menu=false
if [[ "${1:-}" == --menubar ]]; then menu=true; shift; fi
if "$menu"; then
  name=TVMirrorMenu
  identifier=local.tvmirror.menu
else
  name=TVMirrorHeadless
  identifier=local.tvmirror.app
fi
app="${1:-$build/$name.app}"
if [[ $# -gt 1 || "$app" != *.app || "$(basename -- "$app")" == .app ]]; then
  echo "Использование: $0 [--menubar] [путь/к/$name.app]" >&2
  exit 2
fi

mkdir -p -- "$(dirname -- "$app")"
out="$(cd -- "$(dirname -- "$app")" && pwd -P)"
app="$out/$(basename -- "$app")"
work="$build"
if [[ "$out" == "$build" || "$out" == "$build/"* ]]; then work="$out"; fi
mkdir -p -- "$work/headless-cache" "$work/headless-tmp"

scratch="$(mktemp -d "$work/headless-tmp/build.XXXXXX")"
stage=''
cleanup() {
  rm -rf -- "$scratch"
  if [[ -n "$stage" ]]; then rm -rf -- "$stage"; fi
}
trap cleanup EXIT
export TMPDIR="$scratch/"
cache="$work/headless-cache"
stage="$(mktemp -d "$out/.tvmirror-build.XXXXXX")"
bundle="$stage/$(basename -- "$app")"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"

target=arm64-apple-macos14.0
sources=()
for file in "$src"/Sources/*.swift; do
  [[ "${file##*/}" == App.swift ]] || sources+=("$file")
done
defines=()
if "$menu"; then
  defines=(-D TVMIRROR_MENUBAR)
  sources+=("$src"/Menu/*.swift)
fi
clang -c -fobjc-arc -O2 -target "$target" \
  -fmodules-cache-path="$cache" "$src/Sources/VirtualDisplayShim.m" -o "$scratch/VirtualDisplayShim.o"
swiftc -O -swift-version 5 -target "$target" -module-name TVMirror \
  -module-cache-path "$cache" -import-objc-header "$src/Sources/VirtualDisplayShim.h" \
  ${defines[@]+"${defines[@]}"} "${sources[@]}" "$scratch/VirtualDisplayShim.o" -o "$bundle/Contents/MacOS/TVMirror"

cp "$src/Info.plist" "$bundle/Contents/Info.plist"
plist="$bundle/Contents/Info.plist"
if "$menu"; then
  revision="$(git -C "$root" rev-parse --short=12 HEAD 2>/dev/null || printf 'unknown')"
  if [[ -n "$(git -C "$root" status --porcelain 2>/dev/null)" ]]; then revision="$revision-dirty"; fi
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $identifier" \
    -c 'Set :CFBundleName TVMirrorMenu' -c 'Set :CFBundleDisplayName TVMirror Menu' \
    -c 'Add :TVMirrorMenu bool true' -c 'Add :LSUIElement bool true' \
    -c "Add :TVMirrorBuildRevision string $revision" "$plist"
else
  /usr/libexec/PlistBuddy -c 'Add :TVMirrorHeadless bool true' "$plist"
fi
cp "$src/Resources/AppIcon.icns" "$bundle/Contents/Resources/"
cp -R "$src/Resources/ru.lproj" "$bundle/Contents/Resources/"
codesign --force --sign - --identifier "$identifier" \
  -r "=designated => identifier \"$identifier\"" "$bundle"
codesign --verify --strict "$bundle"

"$bundle/Contents/MacOS/TVMirror" --install-headless "$bundle" "$app"
printf 'Готово: %s\n' "$app"
echo 'После пересборки может понадобиться заново выдать разрешения «Запись экрана» и «Локальная сеть».'
