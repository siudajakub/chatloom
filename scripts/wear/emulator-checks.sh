#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Instrumented tests, cold starts of the installed watch app without a phone,
# a picture of every demo screen, and a check that a screen at rest draws
# nothing (each needless frame costs battery). Used by .github/workflows/wear-os.yml;
# needs one running Wear emulator and the debug APKs already built.
set -uo pipefail
out="${1:?output directory}"
mkdir -p "$out/screens"
app=pl.personal.chat
failed=0
# The emulator can die under the hosted runner; without a limit adb waits for ever.
adb() { timeout 60 adb "$@"; }
alive() { [ "$(timeout 20 adb get-state 2>/dev/null)" = device ]; }
gone() { echo 'The emulator itself stopped' >&2; exit 3; }
fail() { alive || gone; echo "$1" >&2; failed=1; }
# A check that could not run has not passed.
start() { # component, more arguments
  local answer
  answer=$(adb shell am start -S -W -n "$app/$1" "${@:2}") || fail "Could not start $1"
  echo "$answer"
  grep -q '^Status: ok' <<< "$answer" || fail "Did not start: $1 ${*:2}"
}
picture() { # file
  adb exec-out screencap -p > "$1" || fail "No picture: $1"
  [ "$(head -c 4 "$1" | tail -c 3)" = PNG ] || fail "Not a picture: $1"
}
running() { adb shell pidof "$app" | tr -d '\r'; }
# Some time after its start the system covers whatever is open with its charging
# screen, once. An emulator always charges; off the charger there is no such screen.
adb shell dumpsys battery unplug || fail 'Still on the charger'
(cd wear && ./gradlew :app:connectedDebugAndroidTest) || failed=1
alive || gone
adb logcat -d > "$out/logcat-tests.txt" || fail 'No log of the tests'
adb logcat -c
adb install -r -g wear/app/build/outputs/apk/debug/app-debug.apk || exit 1
adb shell settings put global animator_duration_scale 1
for _ in 1 2 3; do
  start pl.personal.chatloom.wear.MainActivity >> "$out/start.txt"
  sleep 4
done
cat "$out/start.txt"
picture "$out/no-phone.png"
adb shell dumpsys meminfo "$app" > "$out/meminfo.txt"
[ -n "$(running)" ] || fail 'The watch app is not running after a cold start'
# Searching with the keyboard of the watch itself: no test of ours reaches into it.
dump() { adb exec-out uiautomator dump /dev/tty 2> /dev/null | tee "$1"; }
tap() { # words of a node, file with the screen
  local at
  at=$(python3 - "$1" "$2" <<'PY'
import re, sys
for node in re.findall(r"<node [^>]*>", open(sys.argv[2], errors="replace").read()):
    if re.search(sys.argv[1], " ".join(re.findall(r'(?:text|content-desc)="([^"]*)"', node))):
        a, b, c, d = map(int, re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', node).groups())
        print((a + c) // 2, (b + d) // 2)
        break
PY
)
  # shellcheck disable=SC2086
  [ -n "$at" ] && adb shell input tap $at
}
start pl.personal.chatloom.wear.demo.DemoActivity > /dev/null
sleep 4
dump "$out/search-0.xml" > /dev/null
tap 'Search by name' "$out/search-0.xml" || fail 'No search button'
sleep 3
picture "$out/search-start.png"
dump "$out/search-start.xml" > /dev/null
tap 'Type a name' "$out/search-start.xml" || fail 'No search field'
sleep 6
picture "$out/search-1.png"
dump "$out/search-1.xml" > /dev/null
adb shell dumpsys activity activities | grep -E 'ResumedActivity|topResumed' | tee "$out/search-activity.txt"
tap '(?i)keyboard|^type' "$out/search-1.xml" && sleep 4
# On its first use Gboard may ask for the contacts.
dump "$out/search-2.xml" > /dev/null
tap 'Cancel the warning' "$out/search-2.xml" && sleep 3
picture "$out/search-2.png"
adb shell input text an
sleep 2
picture "$out/search-3.png"
dump "$out/search-3.xml" > /dev/null
adb shell input keyevent KEYCODE_ENTER
sleep 5
picture "$out/search-4.png"
dump "$out/search-4.xml" > /dev/null
grep -q 'Anna Nowak' "$out/search-4.xml" || fail 'Searching for "an" does not show Anna Nowak'
# The enum constants of DemoScreen.kt: one per line, four spaces in.
screens=$(sed -nE '/^\) \{/,/^    ;/s/^    ([A-Z][A-Za-z]+)[(,].*/\1/p' \
  wear/app/src/debug/kotlin/pl/personal/chatloom/wear/demo/DemoScreen.kt)
[ "$(wc -w <<< "$screens")" -ge 30 ] || fail "Too few demo screens found: $screens"
for screen in $screens; do
  start pl.personal.chatloom.wear.demo.DemoActivity --es screen "$screen" > /dev/null
  sleep 3
  picture "$out/screens/$screen.png"
  adb shell dumpsys gfxinfo "$app" reset > /dev/null
  sleep 4
  frames=$(adb shell dumpsys gfxinfo "$app" | sed -nE 's/^ *Total frames rendered: ([0-9]+).*/\1/p' | head -1)
  echo "$screen ${frames:-unknown}" | tee -a "$out/idle-frames.txt"
  # A skeleton moves while it waits, a progress bar while it plays; the clock may tick once.
  case "$screen" in
    *Loading* | *Playing) ;;
    *) [ "${frames:-99}" -le 5 ] || fail "Still drawing at rest: $screen (${frames:-unknown} frames in 4 s)" ;;
  esac
  [ -n "$(running)" ] || fail "Not running: $screen"
done
# Left alone in the background, the process must not use the CPU.
start pl.personal.chatloom.wear.MainActivity > /dev/null
sleep 5
adb shell input keyevent KEYCODE_HOME
sleep 8
ticks() { adb shell cat "/proc/$1/stat" 2>/dev/null | awk '{print $14 + $15}'; }
pid=$(running); before=$(ticks "$pid"); sleep 20; after=$(ticks "$pid")
echo "Background CPU ticks (10 ms) in 20 s: before=${before:-none} after=${after:-none}" | tee "$out/background.txt"
if [ -z "$pid" ] || [ -z "$before" ] || [ -z "$after" ] || [ "$(running)" != "$pid" ]; then
  fail 'No two CPU samples of the same process in the background'
elif [ $((after - before)) -gt 20 ]; then
  fail 'The watch app is busy in the background'
fi
# The shrunk release, signed with a key made for this run: does it start, and
# does it get as far as looking for the phone?
work=$(mktemp -d)
release="$work/release.apk"
adb uninstall "$app" > /dev/null
tools=$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)
keytool -genkeypair -keystore "$work/key.p12" -storetype PKCS12 -storepass throwaway \
  -alias check -dname CN=check -keyalg RSA -keysize 2048 -validity 2 2> /dev/null &&
  "$tools/zipalign" -f 4 wear/app/build/outputs/apk/release/app-release-unsigned.apk "$release" &&
  "$tools/apksigner" sign --ks "$work/key.p12" --ks-pass pass:throwaway "$release" &&
  adb install -r -g "$release" || fail 'The release could not be installed'
adb shell dumpsys package "$app" | grep -q 'flags=.*DEBUGGABLE' && fail 'This is not the release'
for _ in 1 2 3; do
  start pl.personal.chatloom.wear.MainActivity | tee -a "$out/start-release.txt"
  sleep 4
done
sleep 8
picture "$out/release.png"
[ -n "$(running)" ] || fail 'The release is not running'
adb exec-out uiautomator dump /dev/tty > "$out/release.xml"
grep -qE 'Phone not connected|Phone app not found' "$out/release.xml" || fail 'The release does not show its first screen'
adb logcat -d > "$out/logcat.txt" || fail 'No log'
[ -s "$out/logcat.txt" ] || fail 'The log is empty'
if grep -E "FATAL EXCEPTION|ANR in $app" "$out/logcat.txt"; then
  echo 'The watch app crashed or hung' >&2
  failed=1
fi
alive || gone
exit "$failed"
