#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Instrumented tests, a cold start of the installed watch app without a phone,
# and a picture of every demo screen. Used by .github/workflows/wear-os.yml;
# needs one running Wear emulator and the debug APKs already built.
set -uo pipefail
out="${1:?output directory}"
mkdir -p "$out/screens"
app=pl.personal.chat
failed=0
(cd wear && ./gradlew :app:connectedDebugAndroidTest) || failed=1
adb logcat -c
adb install -r -g wear/app/build/outputs/apk/debug/app-debug.apk || exit 1
adb shell am start -W -n "$app/pl.personal.chatloom.wear.MainActivity" | tee "$out/start.txt"
sleep 5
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
  adb shell pidof "$app" > /dev/null || { echo "Not running: $screen" >&2; failed=1; }
done
adb logcat -d > "$out/logcat.txt"
if grep -E "FATAL EXCEPTION|ANR in $app" "$out/logcat.txt"; then
  echo 'The watch app crashed or hung' >&2
  failed=1
fi
exit "$failed"
