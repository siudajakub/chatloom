#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Read the diagnostics the gateway stored and print per-device summaries or a
merged timeline (docs/diagnostics-upload.md). Read-only, stdlib only.

Examples:
  diagnostics_report.py --since 24h
  diagnostics_report.py --since 2h --install 3f9a --timeline
  diagnostics_report.py --since 6h --kind op. --timeline --worker-journal worker.txt
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from datetime import datetime, timezone
import json
import math
from pathlib import Path
import re
import sys
import time

try:
    from zoneinfo import ZoneInfo
    LOCAL = ZoneInfo("Europe/Warsaw")
except Exception:  # no tzdata: fall back to the host's local time
    LOCAL = None

DEFAULT_STATE = "/var/lib/personal-push-gateway"
_DAY_FILE = re.compile(r"(\d{4}-\d{2}-\d{2})\.jsonl")
_INSTALL = re.compile(r"[0-9a-f]{32}")
_SAFE = re.compile(r"[A-Za-z0-9_.:+-]{1,64}")
OP_STAGES = ("staged", "published", "acked", "unconfirmed", "reissued", "conflict", "rejected")


def parse_since(value: str) -> float:
    match = re.fullmatch(r"(\d+)\s*([smhd])", value.strip())
    if not match:
        raise argparse.ArgumentTypeError("use e.g. 30m, 24h or 7d")
    return int(match.group(1)) * {"s": 1, "m": 60, "h": 3600, "d": 86400}[match.group(2)]


def percentile(values, fraction):
    """Nearest-rank percentile of a non-empty list."""
    ordered = sorted(values)
    index = max(0, min(len(ordered) - 1, math.ceil(fraction * len(ordered)) - 1))
    return ordered[index]


def ms(value) -> str:
    if value is None:
        return "-"
    value = int(value)
    if abs(value) < 1000:
        return f"{value}ms"
    if abs(value) < 60000:
        return f"{value / 1000:.1f}s"
    if abs(value) < 3600000:
        return f"{value / 60000:.1f}m"
    return f"{value / 3600000:.1f}h"


def spread(values) -> str:
    if not values:
        return "n=0"
    return (f"n={len(values)} p50={ms(percentile(values, .5))} p90={ms(percentile(values, .9))} "
            f"max={ms(max(values))}")


def local_time(stamp_ms: int, with_date=True) -> str:
    moment = datetime.fromtimestamp(stamp_ms / 1000, timezone.utc)
    moment = moment.astimezone(LOCAL) if LOCAL is not None else moment.astimezone()
    return moment.strftime("%Y-%m-%d %H:%M:%S.%f")[:-3] if with_date else moment.strftime("%H:%M:%S")


def load_devices(root: Path) -> dict:
    try:
        value = json.loads((root / "devices.json").read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def load_records(root: Path, since_ms: int, install_prefix="", kind_prefix=""):
    """{install: [record, ...]} sorted by device time, records with t >= since_ms."""
    first_day = datetime.fromtimestamp(since_ms / 1000 - 86400, timezone.utc).date().isoformat()
    found: dict[str, list] = {}
    if not root.is_dir():
        return found
    for directory in sorted(root.iterdir()):
        if not directory.is_dir() or not _INSTALL.fullmatch(directory.name):
            continue
        if not directory.name.startswith(install_prefix):
            continue
        records = []
        for path in sorted(directory.iterdir()):
            match = _DAY_FILE.fullmatch(path.name)
            # Clamped records may sit in a later day file than their t: read
            # every file from one day before the window on.
            if not match or match.group(1) < first_day:
                continue
            with open(path, encoding="utf-8", errors="replace") as file:
                for line in file:
                    try:
                        record = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(record, dict) or type(record.get("t")) is not int:
                        continue
                    if record["t"] < since_ms or not str(record.get("k", "")).startswith(kind_prefix):
                        continue
                    records.append(record)
        if records:
            records.sort(key=lambda r: (r["t"], r.get("rt", 0)))
            found[directory.name] = records
    return found


def parse_worker_journal(path: Path, since_ms: int):
    """`journalctl -u personal-worker -o short-iso` lines with `Journal op`."""
    records = []
    positional = ("outcome", "op", "ns", "dev")
    aliases = {"outcome": "outcome", "result": "outcome", "status": "outcome", "op": "op", "kind": "op",
               "ns": "ns", "namespace": "ns", "dev": "dev", "device": "dev"}
    with open(path, encoding="utf-8", errors="replace") as file:
        for line in file:
            if "Journal op" not in line:
                continue
            head, _, rest = line.partition("Journal op")
            stamp = head.split(" ", 1)[0]
            stamp = re.sub(r"([+-]\d{2})(\d{2})$", r"\1:\2", stamp)
            try:
                moment = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
            except ValueError:
                continue
            if moment.tzinfo is None:
                moment = moment.astimezone()
            values = {}
            order = iter(positional)
            for token in rest.replace(",", " ").split():
                token = token.strip(":;")
                if "=" in token:
                    key, _, value = token.partition("=")
                    key = aliases.get(key.lower())
                else:
                    key, value = next(order, None), token
                    while key in values:
                        key = next(order, None)
                if key and _SAFE.fullmatch(value) and key not in values:
                    values[key] = value
            stamp_ms = int(moment.timestamp() * 1000)
            if stamp_ms >= since_ms:
                records.append({"t": stamp_ms, "k": "worker", "v": values})
    records.sort(key=lambda r: r["t"])
    return records


def compact(values) -> str:
    if not isinstance(values, dict):
        return ""
    parts = []
    for key, value in values.items():
        if isinstance(value, bool):
            value = "y" if value else "n"
        elif type(value) is int and key in ("ms", "wait", "db", "after", "idle"):
            value = ms(value)
        parts.append(f"{key}={value}")
    return " ".join(parts)


def print_timeline(install, device, records, worker, out):
    first, last = (records[0]["t"], records[-1]["t"]) if records else (0, 0)
    joined = list(records) + [r for r in worker if first - 600000 <= r["t"] <= last + 600000]
    joined.sort(key=lambda r: r["t"])
    print(f"\n== {install} {device.get('platform', '?')} {device.get('app', '?')}  ({len(records)} records)", file=out)
    for record in joined:
        print(f"{local_time(record['t'])}  {record.get('k', '?'):<16} {compact(record.get('v'))}", file=out)


def summarize(install, device, records, out):
    def values(kind):
        return [r.get("v") or {} for r in records if r.get("k") == kind]

    last_seen = device.get("last")
    print(f"\n== {install[:12]}  {device.get('platform', '?')}  app {device.get('app', '?')}  "
          f"last seen {local_time(last_seen) if type(last_seen) is int else '?'}  records {len(records)}", file=out)
    print(f"   span {local_time(records[0]['t'])} .. {local_time(records[-1]['t'])}", file=out)
    starts = values("app.start")
    if starts:
        print(f"   app.start {len(starts)} (cold {sum(1 for v in starts if v.get('cold') is True)}, "
              f"headless {sum(1 for v in starts if v.get('headless') is True)})", file=out)

    print("  Push (messages late?)", file=out)
    to_sync = values("push.to_sync")
    for label, flag in (("on screen", True), ("background", False)):
        group = [v["ms"] for v in to_sync if v.get("on_screen") is flag and type(v.get("ms")) is int]
        print(f"   push -> sync, {label:<10}: {spread(group)}", file=out)
    received = values("push.recv")
    if received:
        print(f"   push.recv {len(received)} (event already local {sum(1 for v in received if v.get('local') is True)})",
              file=out)
    after = [v["ms"] for v in values("push.after_sync") if type(v.get("ms")) is int]
    if after:
        print(f"   push after sync: {spread(after)}", file=out)
    never = values("push.never")
    print(f"   push.never (no sync within 15 min): {len(never)}"
          + (f" (on screen {sum(1 for v in never if v.get('on_screen') is True)})" if never else ""), file=out)

    print("  Sync", file=out)
    by_kind = defaultdict(list)
    for v in values("sync.ok"):
        by_kind[str(v.get("kind", "?"))].append(v)
    for kind in sorted(by_kind):
        group = by_kind[kind]
        print(f"   sync.ok {kind:<8} n={len(group)}", file=out)
        for phase in ("wait", "db", "after"):
            numbers = [v[phase] for v in group if type(v.get(phase)) is int]
            if numbers:
                print(f"     {phase:<6} {spread(numbers)}", file=out)
    stalls = values("sync.stall")
    fails = values("sync.fail")
    restarts = values("sync.restart")
    print(f"   sync.stall {len(stalls)}" + (f"  phases {top(stalls, 'phase')}" if stalls else ""), file=out)
    print(f"   sync.fail {len(fails)}" + (f"  errors {top(fails, 'err')}" if fails else ""), file=out)
    print(f"   sync.restart {len(restarts)}" + (f"  reasons {top(restarts, 'reason')}" if restarts else ""), file=out)

    ops = defaultdict(lambda: {"counts": Counter(), "acked": []})
    for record in records:
        kind = record.get("k", "")
        if not kind.startswith("op."):
            continue
        v = record.get("v") or {}
        stage = kind[3:]
        entry = ops[(str(v.get("op", "?")), str(v.get("ns", "?")))]
        entry["counts"][stage] += 1
        if stage == "acked" and type(v.get("ms")) is int:
            entry["acked"].append(v["ms"])
    if ops:
        print("  Private sync ops (change didn't reach the other device?)", file=out)
        for (op, ns), entry in sorted(ops.items()):
            counts = entry["counts"]
            stages = " ".join(f"{stage}={counts[stage]}" for stage in OP_STAGES if counts[stage])
            latency = (f"  acked p50={ms(percentile(entry['acked'], .5))} p90={ms(percentile(entry['acked'], .9))}"
                       if entry["acked"] else "")
            flag = "  <- not acked" if counts["staged"] > counts["acked"] + counts["rejected"] else ""
            print(f"   {op} {ns}: {stages}{latency}{flag}", file=out)
    remote = values("meta.remote")
    if remote:
        print(f"   meta.remote {len(remote)}  ns {top(remote, 'ns')}", file=out)
    ignored = sum(1 for v in values("worker.trust") if v.get("ignored") is True)
    if ignored:
        print(f"   worker.trust ignored=true: {ignored}  <- the worker does not trust this device", file=out)
    uploads = values("diag.upload")
    failed = [v for v in uploads if v.get("status") != 200]
    print(f"   diag.upload {len(uploads)}, failed {len(failed)}"
          + (f"  statuses {top(failed, 'status')}" if failed else ""), file=out)


def top(values, key, limit=4) -> str:
    counts = Counter(str(v.get(key, "?")) for v in values)
    return ", ".join(f"{name}×{n}" for name, n in counts.most_common(limit))


def summarize_worker(worker, out):
    if not worker:
        return
    print("\n== worker journal ops", file=out)
    counts = Counter((r["v"].get("op", "?"), r["v"].get("ns", "?"), r["v"].get("outcome", "?")) for r in worker)
    for (op, ns, outcome), n in sorted(counts.items()):
        print(f"   {op} {ns}: {outcome}={n}", file=out)


def main(argv=None, out=sys.stdout, now=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--state-dir", default=DEFAULT_STATE)
    parser.add_argument("--since", type=parse_since, default=parse_since("24h"), help="30m, 24h, 7d (default 24h)")
    parser.add_argument("--install", default="", help="install id prefix")
    parser.add_argument("--kind", default="", help="record kind prefix, e.g. sync. or op.")
    parser.add_argument("--timeline", action="store_true", help="print the merged per-device timeline")
    parser.add_argument("--worker-journal", type=Path,
                        help="text output of journalctl -u personal-worker -o short-iso")
    args = parser.parse_args(argv)
    now = time.time() if now is None else now
    since_ms = int((now - args.since) * 1000)
    root = Path(args.state_dir) / "diagnostics"
    devices = load_devices(root)
    found = load_records(root, since_ms, args.install, args.kind)
    worker = parse_worker_journal(args.worker_journal, since_ms) if args.worker_journal else []
    print(f"Diagnostics since {local_time(since_ms)} ({'Europe/Warsaw' if LOCAL else 'local time'}), "
          f"{len(found)} device(s)", file=out)
    if not found:
        print("No records in this window.", file=out)
    for install, records in sorted(found.items(), key=lambda item: -item[1][-1]["t"]):
        device = devices.get(install) if isinstance(devices.get(install), dict) else {}
        if args.timeline:
            print_timeline(install, device, records, worker, out)
        else:
            summarize(install, device, records, out)
    if args.timeline and worker and not found:
        print_timeline("worker", {}, [], [], out)
        for record in worker:
            print(f"{local_time(record['t'])}  {'worker':<16} {compact(record['v'])}", file=out)
    if not args.timeline:
        summarize_worker(worker, out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
