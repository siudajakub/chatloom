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
(cd wear && ./gradlew :app:connectedDebugAndroidTest) || failed=1
alive || gone
adb logcat -c
adb install -r -g wear/app/build/outputs/apk/debug/app-debug.apk || exit 1
adb shell settings put global animator_duration_scale 1
for _ in 1 2 3; do
  adb shell am start -S -W -n "$app/pl.personal.chatloom.wear.MainActivity" | tee -a "$out/start.txt"
  sleep 4
done
adb exec-out screencap -p > "$out/no-phone.png"
adb shell dumpsys meminfo "$app" > "$out/meminfo.txt"
adb shell pidof "$app" || { echo 'The watch app is not running after a cold start' >&2; failed=1; }
# The enum constants of DemoScreen.kt: one per line, four spaces in.
screens=$(sed -nE '/^\) \{/,/^    ;/s/^    ([A-Z][A-Za-z]+)[(,].*/\1/p' \
  wear/app/src/debug/kotlin/pl/personal/chatloom/wear/demo/DemoScreen.kt)
[ -n "$screens" ] || { echo 'No demo screens found' >&2; failed=1; }
for screen in $screens; do
  adb shell am start -S -W -n "$app/pl.personal.chatloom.wear.demo.DemoActivity" --es screen "$screen" > /dev/null
  sleep 3
  adb exec-out screencap -p > "$out/screens/$screen.png"
  adb shell dumpsys gfxinfo "$app" reset > /dev/null
  sleep 4
  frames=$(adb shell dumpsys gfxinfo "$app" | sed -nE 's/^ *Total frames rendered: ([0-9]+).*/\1/p' | head -1)
  echo "$screen ${frames:-unknown}" | tee -a "$out/idle-frames.txt"
  # A skeleton may move while it waits; the clock may tick once.
  case "$screen" in
    *Loading*) ;;
    *) [ "${frames:-99}" -le 5 ] || { alive || gone; echo "Still drawing at rest: $screen ($frames frames in 4 s)" >&2; failed=1; } ;;
  esac
  adb shell pidof "$app" > /dev/null || { alive || gone; echo "Not running: $screen" >&2; failed=1; }
done
# Left alone in the background, the process must not use the CPU.
adb shell am start -S -W -n "$app/pl.personal.chatloom.wear.MainActivity" > /dev/null
sleep 5
adb shell input keyevent KEYCODE_HOME
sleep 8
ticks() { adb shell "cat /proc/\$(pidof $app)/stat" 2>/dev/null | awk '{print $14 + $15}'; }
before=$(ticks); sleep 20; after=$(ticks)
echo "Background CPU ticks (10 ms) in 20 s: before=${before:-none} after=${after:-none}" | tee "$out/background.txt"
if [ -n "$before" ] && [ -n "$after" ] && [ $((after - before)) -gt 20 ]; then
  echo 'The watch app is busy in the background' >&2
  failed=1
fi
adb logcat -d > "$out/logcat.txt"
if grep -E "FATAL EXCEPTION|ANR in $app" "$out/logcat.txt"; then
  echo 'The watch app crashed or hung' >&2
  failed=1
fi
exit "$failed"
