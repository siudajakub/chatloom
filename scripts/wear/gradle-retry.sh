#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Runs ./gradlew in the current directory, again only when Maven Central
# answered 429. Finished downloads are kept between the tries.
set -uo pipefail
log=$(mktemp)
for wait in 60 120 0; do
  ./gradlew "$@" 2>&1 | tee "$log" && exit 0
  grep -q 'status code 429' "$log" || exit 1
  sleep "$wait"
done
exit 1
