#!/bin/bash
set -euo pipefail

root="$(cd -- "$(dirname -- "$0")/../../.." && pwd -P)"
out="${1:-$root/TVMirror/build/verify}"
mkdir -p -- "$out"
tmp="$(mktemp -d "$out/tvconf-test.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
cp "$root/tv-start.sh" "$tmp/"

# Neither this fake bundle nor the fake helper can start a session. The real
# tv.conf and real .app aren't used, even if present.
app="$tmp/Fake.app"
mkdir -p "$app/Contents/MacOS"
plist="$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :TVMirrorProcessSupport integer 2' \
  -c 'Add :TVMirrorHeadless bool true' "$plist" >/dev/null
cat > "$app/Contents/MacOS/TVMirror" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" > "$TVMIRROR_TEST_ARGS"
STUB
chmod +x "$app/Contents/MacOS/TVMirror"
export TVMIRROR_APP="$app" TVMIRROR_PID_HELPER="$app/Contents/MacOS/TVMirror"
export TVMIRROR_TEST_ARGS="$tmp/args"
unset TV_IP
cd -- "$tmp"

accept() {
  printf '%s\n' "$1" > tv.conf
  bash ./tv-start.sh >/dev/null
  [[ "$(tail -n 12 args | paste -sd' ' -)" == \
    '--fps 60 --pad-kbps 8000 --catchup --target 1.0 --catch-rate 0.85 --extend --tv 10.0.0.42' ]]
}
reject() {
  rm -f -- args
  printf '%s\n' "$1" > tv.conf
  rc=0
  bash ./tv-start.sh > out 2>&1 || rc=$?
  [[ $rc == 2 && ! -e args && ! -e should-not-exist ]]
}

accept $'# local TV\n\n TV_IP = 10.0.0.42 # inline'
accept $'\n 10.0.0.42 # local TV'
reject 'TV_IP=$(touch should-not-exist)'
reject 'junk'
reject '10.0.0.999'
reject $'10.0.0.42\nTV_IP=10.0.0.43'
reject $'\n# empty'
TV_IP=10.0.0.42 bash ./tv-start.sh >/dev/null
[[ "$(tail -n 1 args)" == 10.0.0.42 ]]
printf '%s\n' 'TVConf: assignment, bare IPv4, comments, priority OK; invalid and duplicate input rejected before helper'
