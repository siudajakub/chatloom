#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Runs ./gradlew in the current directory, again only when Maven Central
# refused a download (429, also for the Android images Robolectric fetches
# while testing). Finished downloads are kept between the tries.
set -uo pipefail
log=$(mktemp)
for wait in 60 120 0; do
  ./gradlew "$@" 2>&1 | tee "$log" && exit 0
  grep -qE 'status code 429|Failed to fetch maven artifact' "$log" ||
    grep -rqs 'Failed to fetch maven artifact' app/build/test-results || exit 1
  sleep "$wait"
done
exit 1
