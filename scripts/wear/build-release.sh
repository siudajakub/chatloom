#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Builds the watch APK signed with the phone app's release key and checks it.
# The Data Layer connects the two apps only when package and certificate match.
# Usage: source scripts/devbox-env.sh && scripts/wear/build-release.sh OUT_DIR
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="${1:?new output directory}"
[[ -e "$out" ]] && { echo "$out exists; choose a new directory" >&2; exit 1; }
[[ -f "$root/android/key.properties" ]] || { echo 'android/key.properties is missing' >&2; exit 1; }
expected="$(sed -n 's/^EXPECTED_CERTIFICATE = "\([0-9a-f]\{64\}\)"$/\1/p' "$root/scripts/android/sign-ci-apk.py")"
[[ -n "$expected" ]] || { echo 'expected certificate not found' >&2; exit 1; }
(cd "$root/wear" && ./gradlew :app:assembleRelease)
apk="$root/wear/app/build/outputs/apk/release/app-release.apk"
signer="$(ls -d "$ANDROID_HOME"/build-tools/*/apksigner | sort -V | tail -1)"
actual="$("$signer" verify --print-certs "$apk" | sed -n 's/.*certificate SHA-256 digest: *\([0-9a-f]\{64\}\).*/\1/p' | sort -u)"
[[ "$actual" == "$expected" ]] || { echo 'wrong signing certificate' >&2; exit 1; }
mkdir -p "$out"
cp "$apk" "$out/chatloom-wear-release.apk"
(cd "$out" && sha256sum chatloom-wear-release.apk > SHA256SUMS)
echo "Signed $out/chatloom-wear-release.apk"
