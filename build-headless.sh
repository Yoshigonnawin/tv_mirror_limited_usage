#!/bin/bash
# Apple Silicon / macOS 14+: builds without SwiftUI or full Xcode.
set -euo pipefail

root="$(cd -- "$(dirname -- "$0")" && pwd -P)"
src="$root/TVMirror"
build="$src/build"
app="${1:-$build/TVMirrorHeadless.app}"
if [[ $# -gt 1 || "$app" != *.app || "$(basename -- "$app")" == .app ]]; then
  echo "Использование: $0 [путь/к/TVMirrorHeadless.app]" >&2
  exit 2
fi

mkdir -p -- "$(dirname -- "$app")"
out="$(cd -- "$(dirname -- "$app")" && pwd -P)"
app="$out/$(basename -- "$app")"
identifier=local.tvmirror.app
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
clang -c -fobjc-arc -O2 -target "$target" \
  -fmodules-cache-path="$cache" "$src/Sources/VirtualDisplayShim.m" -o "$scratch/VirtualDisplayShim.o"
swiftc -O -swift-version 5 -target "$target" -module-name TVMirror \
  -module-cache-path "$cache" -import-objc-header "$src/Sources/VirtualDisplayShim.h" \
  "${sources[@]}" "$scratch/VirtualDisplayShim.o" -o "$bundle/Contents/MacOS/TVMirror"

cp "$src/Info.plist" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :TVMirrorHeadless bool true' "$bundle/Contents/Info.plist"
cp "$src/Resources/AppIcon.icns" "$bundle/Contents/Resources/"
cp -R "$src/Resources/ru.lproj" "$bundle/Contents/Resources/"
codesign --force --sign - --identifier "$identifier" \
  -r '=designated => identifier "local.tvmirror.app"' "$bundle"
codesign --verify --strict "$bundle"

# Only install into an unused path until safe replacement is available.
if [[ -e "$app" || -L "$app" ]]; then
  printf 'Путь уже занят: %s. Укажите другой путь к .app.\n' "$app" >&2
  exit 2
fi
mv -- "$bundle" "$app"
printf 'Готово: %s\n' "$app"
echo 'После пересборки может понадобиться заново выдать разрешения «Запись экрана» и «Локальная сеть».'
