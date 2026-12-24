#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Download the unsigned watch APK of a `wear-os.yml` run and sign it with the
personal release key.

The Data Layer connects the two apps only when package and certificate match,
so this uses the key, the checks and the tools of scripts/android/sign-ci-apk.py.
Run after `source scripts/devbox-env.sh`:

  python3 scripts/wear/sign-watch-apk.py --run-id 123456789 --out ../artifacts/wear
"""
import argparse
import importlib.util
import json
import os
import re
import shutil
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("sign_ci_apk", ROOT / "scripts/android/sign-ci-apk.py")
phone = importlib.util.module_from_spec(spec)
spec.loader.exec_module(phone)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--out", type=Path, required=True, help="new directory for the signed APK")
    parser.add_argument("--key-root", type=Path, default=ROOT,
                        help="checkout that holds android/key.properties (default: this one)")
    args = parser.parse_args()
    if args.out.exists():
        phone.fail(f"{args.out} exists; choose a new directory")
    repo = phone.origin_repo()
    run = json.loads(phone.run(["gh", "run", "view", args.run_id, "--repo", repo, "--json",
                                "headSha,workflowName,event,jobs"]))
    if run["workflowName"] != "Wear OS checks" or run["event"] == "pull_request":
        phone.fail("not a branch run of the Wear OS checks")
    if not any(j["name"] == "watch-release" and j["conclusion"] == "success" for j in run["jobs"]):
        phone.fail("the watch-release job of this run did not succeed")

    signer, aapt, zipalign = (phone.build_tool(n) for n in ("apksigner", "aapt", "zipalign"))
    phone.ROOT = args.key_root.resolve()
    keys = phone.key_properties()
    with tempfile.TemporaryDirectory(prefix="sign-watch-apk-") as temp:
        work = Path(temp)
        phone.run(["gh", "run", "download", args.run_id, "--repo", repo, "--name", "watch-release",
                   "--dir", str(work / "download")])
        found = list((work / "download").rglob("app-release-unsigned.apk"))
        if len(found) != 1:
            phone.fail("the artifact does not hold exactly one unsigned release APK")
        phone.run([zipalign, "-c", "4", str(found[0])])
        signed = work / "signed.apk"
        env = dict(os.environ, CHATLOOM_KS_PASS=keys["storePassword"], CHATLOOM_KEY_PASS=keys["keyPassword"])
        phone.run([signer, "sign", "--ks", keys["storeFile"], "--ks-key-alias", keys["keyAlias"],
                   "--ks-pass", "env:CHATLOOM_KS_PASS", "--key-pass", "env:CHATLOOM_KEY_PASS",
                   "--out", str(signed), str(found[0])], env=env)
        certs = phone.run([signer, "verify", "--verbose", "--print-certs", str(signed)])
        digests = set(re.findall(r"(?m)certificate SHA-256 digest:\s*([0-9a-fA-F]{64})\s*$", certs))
        if digests != {phone.EXPECTED_CERTIFICATE}:
            phone.fail("the signed APK does not carry exactly the personal release certificate")
        badging = phone.run([aapt, "dump", "badging", str(signed)])
        package = re.search(r"package: name='([^']+)'.*versionName='([^']*)'", badging)
        if not package or package.group(1) != phone.EXPECTED_PACKAGE:
            phone.fail("unexpected package name in the APK")
        if "uses-feature: name='android.hardware.type.watch'" not in badging:
            phone.fail("this is not a watch APK")
        if "application-debuggable" in badging:
            phone.fail("the APK is debuggable")
        args.out.mkdir(parents=True)
        target = args.out / "chatloom-wear-release.apk"
        shutil.copy2(signed, target)
        digest = phone.sha256(target)
        (args.out / "SHA256SUMS").write_text(f"{digest}  {target.name}\n")
        (args.out / "BUILD.txt").write_text(
            f"commit {run['headSha']}\nworkflow run {args.run_id}\nversion {package.group(2)}\n"
            f"certificate {phone.EXPECTED_CERTIFICATE}\nsha256 {digest}\n")
    print(f"Signed {target} (commit {run['headSha'][:9]}, version {package.group(2)}, sha256 {digest[:16]}…)")


if __name__ == "__main__":
    main()
