#!/bin/bash
set -euo pipefail

if [[ $# -ne 0 ]]; then
  echo "Использование: $0 (другой путь к приложению: TVMIRROR_APP=...)" >&2
  exit 2
fi
cd -- "$(dirname -- "$0")"
root="$(pwd -P)"
app="${TVMIRROR_APP:-$root/TVMirror/build/TVMirrorHeadless.app}"
if ! executable_dir="$(cd -P -- "$app/Contents/MacOS" 2>/dev/null && pwd -P)"; then
  printf 'Не найден каталог исполняемого файла: %s/Contents/MacOS\n' "$app" >&2
  exit 2
fi
exe="$executable_dir/TVMirror"
plist="$app/Contents/Info.plist"
if ! /usr/bin/plutil -lint "$plist" >/dev/null; then
  printf 'Не удалось проверить Info.plist выбранной сборки: %s\n' "$plist" >&2
  exit 2
fi
support="$(/usr/libexec/PlistBuddy -c 'Print :TVMirrorProcessSupport' "$plist" 2>/dev/null || true)"
helper="${TVMIRROR_PID_HELPER:-}"
case "$support" in
  2) exec "${helper:-$exe}" --stop-session "$exe" ;;
  '')
    identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || true)"
    if [[ "$identifier" != local.tvmirror.app ]]; then
      echo 'Выбранная сборка не опознана как legacy TVMirror.' >&2
      exit 2
    fi
    if [[ -z "$helper" || ! -x "$helper" ]]; then
      echo 'Для остановки старой сборки укажите TVMIRROR_PID_HELPER — бинарь TVMirror из обновлённой сборки.' >&2
      exit 2
    fi
    exec "$helper" --stop-session "$exe" --legacy
    ;;
  *)
    echo 'Эта сборка использует другой формат блокировки сеанса; остановите её скриптом от её версии.' >&2
    exit 2
    ;;
esac
