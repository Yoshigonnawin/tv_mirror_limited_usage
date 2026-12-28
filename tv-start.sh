#!/bin/bash
set -euo pipefail

usage() {
  echo "Использование: $0 [kino|interactive] [extend|mirror]" >&2
  exit 2
}

[[ $# -le 2 ]] || usage
preset="${1-interactive}"
mode="${2-extend}"
args=(--headless --height 1080 --fps 60 --pad-kbps 8000)
case "$preset" in
  kino) args+=(--target 1.5) ;;
  interactive) args+=(--catchup --target 1.0 --catch-rate 0.85) ;;
  *) usage ;;
esac
case "$mode" in
  extend) args+=(--extend) ;;
  mirror) ;;
  *) usage ;;
esac

cd -- "$(dirname -- "$0")"
root="$(pwd -P)"
app="${TVMIRROR_APP:-$root/TVMirror/build/TVMirrorHeadless.app}"
if [[ "$app" != /* ]]; then app="$root/$app"; fi
exe="$app/Contents/MacOS/TVMirror"
if [[ ! -f "$app/Contents/Info.plist" || ! -f "$exe" || ! -x "$exe" ]]; then
  printf 'Приложение не найдено или повреждено: %s\nСначала запустите ./build-headless.sh.\n' "$app" >&2
  exit 2
fi

tv="${TV_IP:-}"
if [[ -z "$tv" && -e tv.conf ]]; then
  if ! tv="$(awk '
    { sub(/#.*/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
    !length { next }
    /^TV_IP[[:space:]]*=/ && !seen {
      sub(/^TV_IP[[:space:]]*=[[:space:]]*/, "")
    }
    /^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$/ && !seen {
      ip = $0; seen = 1; next
    }
    { bad = 1 }
    END { if (bad) exit 1; if (seen) print ip }
  ' tv.conf)"; then
    echo 'Не удалось прочитать tv.conf: ожидается одна строка с IPv4 или TV_IP=адрес (см. tv.conf.example).' >&2
    exit 2
  fi
fi

ip_error() {
  printf '%s\nЗадайте TV_IP или заполните tv.conf по образцу tv.conf.example.\nДля поиска ТВ: %q --discover\n' \
    "$1" "$exe" >&2
  exit 2
}

[[ -n "$tv" ]] || ip_error 'IP-адрес телевизора не задан.'
# DLNA.probe accepts private IPv4 addresses. Reject malformed addresses before stopping anything.
octet='(0|[1-9][0-9]{0,2})'
if ! [[ "$tv" =~ ^$octet\.$octet\.$octet\.$octet$ ]]; then
  ip_error 'Нужен локальный IPv4-адрес телевизора без кавычек.'
fi
a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}" d="${BASH_REMATCH[4]}"
if ! (( c <= 255 && d <= 255 && b <= 255 &&
        (a == 10 || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31)) )); then
  ip_error 'Нужен частный IPv4-адрес телевизора (10.x.x.x, 172.16–31.x.x или 192.168.x.x).'
fi

support="$(/usr/libexec/PlistBuddy -c 'Print :TVMirrorProcessSupport' "$app/Contents/Info.plist" 2>/dev/null || true)"
headless="$(/usr/libexec/PlistBuddy -c 'Print :TVMirrorHeadless' "$app/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$support" != 2 || "$headless" != true ]]; then
  printf 'Для запуска нужна обновлённая headless-сборка с новым форматом блокировки сеанса: %s\n' "$app" >&2
  exit 2
fi

executable_dir="$(cd -P -- "$app/Contents/MacOS" && pwd -P)"
helper="${TVMIRROR_PID_HELPER:-$exe}"
if [[ ! -x "$helper" ]]; then
  printf 'Не найден helper управления TVMirror: %s\n' "$helper" >&2
  exit 2
fi
# One acquisition in the helper covers both the stop and the call to open.
"$helper" --start-session "$executable_dir/TVMirror" "$app" "${args[@]}" --tv "$tv"
printf 'TVMirror: запуск передан macOS (%s, %s). Статус DLNA: %s\n' \
  "$preset" "$mode" "$HOME/Library/Logs/TVMirror.log"
