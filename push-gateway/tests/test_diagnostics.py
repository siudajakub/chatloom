# SPDX-License-Identifier: AGPL-3.0-or-later
from dataclasses import replace
from datetime import datetime, timezone
import hashlib
import http.client
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

import sqlite3

from test_gateway import gateway, Publisher, packet as notify_packet
from test_registration import enrollment

REPORT_MODULE = Path(__file__).resolve().parents[1] / "diagnostics_report.py"
_spec = importlib.util.spec_from_file_location("personal_diagnostics_report", REPORT_MODULE)
report = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = report
_spec.loader.exec_module(report)

USER = "@fixture:matrix.beeper.com"
OWNER = hashlib.sha256(USER.encode()).hexdigest()
INSTALL = "0123456789abcdef0123456789abcdef"
NOW = 1765101234.567  # 2025-12-07 UTC
NOW_MS = int(NOW * 1000)


class Clock:
    def __init__(self, value=NOW):
        self.value = value

    def __call__(self):
        return self.value


def upload(batch="batch_fixture_0000000000", records=None, **values):
    packet = {
        "account_sha256": OWNER,
        "openid": {"access_token": "SHORT_LIVED_PROOF_CANARY", "expires_in": 3600,
                   "token_type": "Bearer", "matrix_server_name": "matrix.beeper.com"},
        "device": {"platform": "android", "app": "1.0.0+123", "install": INSTALL},
        "batch": batch,
        "records": records if records is not None else [
            {"t": NOW_MS - 5000, "k": "sync.ok", "v": {"kind": "poll", "wait": 30012, "db": 41, "after": 3}},
            {"t": NOW_MS - 4000, "k": "push.to_sync", "v": {"ms": 812, "on_screen": False}},
        ],
    }
    packet.update(values)
    return packet


class DiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.clock = Clock()
        self.config = gateway.Config(project_id="fixture-project", service_account_file="/fixture/account.json",
            registrations=(), state_directory=self.directory.name, registration_allowed_users_sha256=(OWNER,))
        self.app = gateway.Gateway(self.config, Publisher(), clock=self.clock)
        self.identity = patch.object(gateway, "http_request", return_value=(200, {}, json.dumps({"sub": USER}).encode()))
        self.http = self.identity.start()
        self.addCleanup(self.identity.stop)
        self.root = Path(self.directory.name) / "diagnostics"

    def error(self, status, value, reason=None):
        trace = gateway.RequestTrace("diagnostics")
        with self.assertRaises(gateway.GatewayError) as caught:
            self.app.diagnostics(value, trace)
        self.assertEqual(caught.exception.status, status)
        if reason:
            self.assertEqual(caught.exception.reason, reason)
        self.assertNotIn("CANARY", trace.line())
        return caught.exception

    def stored_lines(self):
        lines = []
        for path in sorted(self.root.glob("*/*.jsonl")):
            lines += [json.loads(line) for line in path.read_text().splitlines()]
        return lines

    def test_happy_path_stores_lines_with_receive_time_and_platform(self):
        trace = gateway.RequestTrace("diagnostics")
        self.assertEqual(self.app.diagnostics(upload(), trace), {"stored": 2, "dropped": 0})
        day = datetime.fromtimestamp(NOW, timezone.utc).date().isoformat()
        path = self.root / INSTALL / f"{day}.jsonl"
        lines = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertEqual(lines[0], {"t": NOW_MS - 5000, "k": "sync.ok", "rt": NOW_MS, "p": "android",
                                    "v": {"kind": "poll", "wait": 30012, "db": 41, "after": 3}})
        devices = json.loads((self.root / "devices.json").read_text())
        self.assertEqual(devices, {INSTALL: {"platform": "android", "app": "1.0.0+123",
                                             "first": NOW_MS, "last": NOW_MS}})
        line = trace.line()
        self.assertIn("reason=stored", line)
        self.assertIn("stored=2", line)
        for secret in ("CANARY", INSTALL, OWNER, "batch_fixture"):
            self.assertNotIn(secret, line)
        self.assertNotIn("CANARY", self.app.db_path.read_bytes().decode("latin1"))
        # A later upload keeps the first-seen time.
        self.clock.value += 60
        self.app.diagnostics(upload(batch="batch_fixture_1111111111", device={
            "platform": "android", "app": "1.0.1+124", "install": INSTALL}))
        devices = json.loads((self.root / "devices.json").read_text())
        self.assertEqual(devices[INSTALL]["first"], NOW_MS)
        self.assertEqual(devices[INSTALL]["last"], NOW_MS + 60000)
        self.assertEqual(devices[INSTALL]["app"], "1.0.1+124")

    def test_bad_envelope_and_device_are_refused_before_identity(self):
        device = upload()["device"]
        cases = [
            (None, "envelope"), ({}, "envelope"), (upload(extra=1), "envelope"),
            (upload(device={**device, "platform": "beos"}), "device"),
            (upload(device={**device, "app": "1.0 beta"}), "device"),
            (upload(device={**device, "app": "x" * 33}), "device"),
            (upload(device={**device, "install": "0123456789ABCDEF0123456789ABCDEF"}), "device"),
            (upload(device={**device, "extra": "x"}), "device"),
            (upload(batch="short"), "batch"), (upload(batch="x" * 65), "batch"),
            (upload(batch="bad batch with spaces!!"), "batch"),
            (upload(records={}), "records"),
            (upload(records=[{"t": 1, "k": "a"}] * 1001), "records"),
        ]
        for value, reason in cases:
            self.error(400, value, reason)
        self.http.assert_not_called()
        self.assertFalse(self.root.exists())

    def test_wrong_account_and_rejected_proof(self):
        self.error(403, upload(account_sha256="a" * 64), "account")
        self.http.assert_not_called()
        bad = upload()
        bad["openid"]["matrix_server_name"] = "evil.invalid"
        self.error(403, bad, "proof")
        self.http.assert_not_called()
        self.http.return_value = (401, {}, b"{}")
        self.error(403, upload(), "openid_rejected")
        self.http.return_value = (200, {}, b'{"sub":"@other:invalid"}')
        self.error(403, upload(), "openid_subject")
        self.http.return_value = (503, {}, b"{}")
        self.assertEqual(self.error(503, upload(), "openid_unavailable").retry_after, 60)
        self.assertFalse(self.root.exists())
        # A failed proof is not cached.
        self.http.return_value = (200, {}, json.dumps({"sub": USER}).encode())
        self.assertEqual(self.app.diagnostics(upload())["stored"], 2)

    def test_disabled_without_allowlist(self):
        self.app.config = replace(self.config, registration_allowed_users_sha256=())
        self.error(503, upload(), "disabled")

    def test_proof_cache_skips_the_homeserver_until_expiry(self):
        self.app.diagnostics(upload(batch="batch_fixture_aaaaaaaaaa"))
        self.app.diagnostics(upload(batch="batch_fixture_bbbbbbbbbb"))
        self.assertEqual(self.http.call_count, 1)
        trace = gateway.RequestTrace("diagnostics")
        self.app.diagnostics(upload(batch="batch_fixture_cccccccccc"), trace)
        self.assertIn("proof=cached", trace.line())
        self.assertEqual(self.http.call_count, 1)
        # Another account cannot ride on a cached token.
        other = hashlib.sha256(b"@second:matrix.beeper.com").hexdigest()
        self.app.config = replace(self.config, registration_allowed_users_sha256=(OWNER, other))
        self.error(403, upload(account_sha256=other, batch="batch_fixture_dddddddddd"), "openid_subject")
        self.assertEqual(self.http.call_count, 1)
        # After the token's own lifetime the homeserver is asked again.
        self.clock.value += 3601
        self.app.diagnostics(upload(batch="batch_fixture_eeeeeeeeee"))
        self.assertEqual(self.http.call_count, 2)
        # Bounded: only token digests, at most PROOF_CACHE_ENTRIES.
        for index in range(gateway.PROOF_CACHE_ENTRIES + 5):
            value = upload(batch=f"batch_fixture_cache_{index:04d}")
            value["openid"]["access_token"] = f"token-{index}"
            self.clock.value += 7  # stay under the diagnostics budget of 10 OpenID checks/minute
            self.app.diagnostics(value)
        self.assertEqual(len(self.app.proof_cache), gateway.PROOF_CACHE_ENTRIES)
        self.assertNotIn("CANARY", repr(self.app.proof_cache))

    def test_record_validation_drops_identifiers_and_malformed_records(self):
        good = {"t": NOW_MS, "k": "op.acked", "v": {"op": "metadata.put", "ns": "moved-down", "ms": 120,
                                                    "code": "ok", "neg": -5, "flag": True, "e": ""}}
        bad = [
            {"t": NOW_MS, "k": "sync.fail", "v": {"err": "@a:b"}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"err": "!x:y"}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"err": "$abc"}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"err": "#room:server"}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"err": "https://example.org/x"}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"nested": {"a": 1}}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"list": [1]}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"err": "x" * 49}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"ms": 1.5}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"ms": 2 ** 53 + 1}},
            {"t": NOW_MS, "k": "sync.fail", "v": {"Bad": 1}},
            {"t": NOW_MS, "k": "sync.fail", "v": {f"k{i}": i for i in range(17)}},
            {"t": NOW_MS, "k": "sync.fail", "v": "text"},
            {"t": NOW_MS, "k": "sync.fail", "extra": 1},
            {"t": NOW_MS, "k": "Sync.Fail"},
            {"t": NOW_MS, "k": "a" * 49},
            {"t": "1", "k": "sync.ok"},
            {"t": True, "k": "sync.ok"},
            {"t": -1, "k": "sync.ok"},
            {"k": "sync.ok"},
            "not a record", None, [],
        ]
        self.assertEqual(self.app.diagnostics(upload(records=[good] + bad)), {"stored": 1, "dropped": len(bad)})
        lines = self.stored_lines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(lines[0]["v"], good["v"])
        raw = "".join(path.read_text() for path in self.root.glob("*/*.jsonl"))
        for leaked in ("@a:b", "!x:y", "$abc", "#room", "https", "nested"):
            self.assertNotIn(leaked, raw)

    def test_resent_batch_returns_earlier_counts_and_stores_nothing(self):
        records = upload()["records"] + [{"t": NOW_MS, "k": "BAD"}]
        first = self.app.diagnostics(upload(records=records))
        self.assertEqual(first, {"stored": 2, "dropped": 1})
        trace = gateway.RequestTrace("diagnostics")
        self.assertEqual(self.app.diagnostics(upload(records=records), trace), first)
        self.assertIn("reason=duplicate", trace.line())
        self.assertEqual(len(self.stored_lines()), 2)
        restarted = gateway.Gateway(self.config, Publisher(), clock=self.clock)
        self.assertEqual(restarted.diagnostics(upload(records=records)), first)
        self.assertEqual(len(self.stored_lines()), 2)

    def test_rate_limit_per_account_with_retry_after(self):
        for index in range(gateway.DIAG_UPLOADS_PER_HOUR):
            self.app.diagnostics(upload(batch=f"batch_fixture_rate_{index:04d}", records=[]))
            self.clock.value += 1
        error = self.error(429, upload(batch="batch_fixture_rate_over"), "account_rate")
        self.assertTrue(1 <= error.retry_after <= 3600)
        self.clock.value += error.retry_after
        self.assertEqual(self.app.diagnostics(upload(batch="batch_fixture_rate_over"))["stored"], 2)

    def test_absurd_device_clock_uses_receive_day(self):
        records = [{"t": NOW_MS + 5 * 86400000, "k": "app.start"}, {"t": 1000, "k": "app.start"},
                   {"t": NOW_MS - 86400000, "k": "app.start"}]
        self.app.diagnostics(upload(records=records))
        today = datetime.fromtimestamp(NOW, timezone.utc).date().isoformat()
        yesterday = datetime.fromtimestamp(NOW - 86400, timezone.utc).date().isoformat()
        names = sorted(path.name for path in (self.root / INSTALL).iterdir())
        self.assertEqual(names, [f"{yesterday}.jsonl", f"{today}.jsonl"])
        self.assertEqual(len((self.root / INSTALL / f"{today}.jsonl").read_text().splitlines()), 2)

    def test_file_permissions_are_private(self):
        self.app.diagnostics(upload())
        self.assertEqual(self.root.stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.root / INSTALL).stat().st_mode & 0o777, 0o700)
        for path in list(self.root.glob("*/*.jsonl")) + [self.root / "devices.json"]:
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.app.db_path.stat().st_mode & 0o777, 0o600)
        self.assertEqual([p.name for p in self.root.iterdir() if p.name.startswith(".")], [])

    def test_retention_deletes_old_days_caps_total_and_prunes_batches(self):
        directory = self.root / INSTALL
        directory.mkdir(parents=True, mode=0o700)
        self.root.chmod(0o700)
        old = (self.root / INSTALL / "2025-10-01.jsonl")
        old.write_text("{}\n")
        other = self.root / ("f" * 32)
        other.mkdir(mode=0o700)
        (other / "2025-10-02.jsonl").write_text("{}\n")
        with self.app.database() as db:
            db.execute("INSERT INTO diag_batches VALUES (?, 1, 0, ?)", ("batch_old_0000000000000", NOW_MS - 8 * 86400000))
            db.execute("INSERT INTO diag_batches VALUES (?, 1, 0, ?)", ("batch_new_0000000000000", NOW_MS - 86400000))
        (self.root / "devices.json").write_text(json.dumps({"f" * 32: {"platform": "macos", "app": "1", "first": 0,
                                                                         "last": NOW_MS - 40 * 86400000}}))
        trace = gateway.RequestTrace("diagnostics")
        self.app.diagnostics(upload(), trace)
        self.assertIn("pruned=2", trace.line())
        self.assertFalse(old.exists())
        self.assertFalse(other.exists())
        self.assertEqual(list(json.loads((self.root / "devices.json").read_text())), [INSTALL])
        with self.app.database() as db:
            batches = {row[0] for row in db.execute("SELECT batch FROM diag_batches")}
        self.assertEqual(batches, {"batch_new_0000000000000", "batch_fixture_0000000000"})
        # Pruning runs at most once an hour.
        stale = directory / "2025-10-03.jsonl"
        stale.write_text("{}\n")
        self.app.diagnostics(upload(batch="batch_fixture_2222222222"))
        self.assertTrue(stale.exists())
        # Total cap: the oldest days go first.
        self.app.config = replace(self.config, diagnostics_max_total_bytes=1048576)
        recent = directory / "2025-12-01.jsonl"
        recent.write_bytes(b"x" * 1048000)
        self.clock.value += 3600
        self.app.diagnostics(upload(batch="batch_fixture_3333333333"))
        self.assertFalse(stale.exists())
        self.assertFalse(recent.exists())
        self.assertTrue(any(directory.iterdir()))

    def test_http_endpoint_has_its_own_body_cap(self):
        server = gateway.Server(self.app, address=("127.0.0.1", 0))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def post(path, body):
            connection = http.client.HTTPConnection(*server.server_address, timeout=2)
            try:
                connection.request("POST", path, body, {"Content-Type": "application/json"})
                response = connection.getresponse()
                return response.status, response.read(), response.getheader("Cache-Control")
            finally:
                connection.close()

        try:
            # 40 KB is over max_body_bytes (16 KiB) but fine for diagnostics.
            records = [{"t": NOW_MS, "k": "sync.ok", "v": {"kind": "poll", "wait": i, "db": i, "after": i}}
                       for i in range(500)]
            body = json.dumps(upload(records=records))
            self.assertGreater(len(body), self.config.max_body_bytes)
            status, reply, cache = post(gateway.DIAGNOSTICS_ENDPOINT, body)
            self.assertEqual((status, json.loads(reply)), (200, {"stored": 500, "dropped": 0}))
            self.assertEqual(cache, "no-store")
            status, _, _ = post(gateway.REGISTER_ENDPOINT, body)
            self.assertEqual(status, 413)
            too_large = json.dumps(upload(batch="batch_fixture_large_000", records=[]))
            too_large += " " * (self.config.diagnostics_max_body_bytes + 1 - len(too_large))
            status, _, _ = post(gateway.DIAGNOSTICS_ENDPOINT, too_large)
            self.assertEqual(status, 413)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)

    def test_web_and_fuchsia_platforms_are_accepted(self):
        for index, platform in enumerate(("web", "fuchsia")):
            self.assertEqual(self.app.diagnostics(upload(batch=f"batch_fixture_platform_{index}", device={
                "platform": platform, "app": "1.0.0+123", "install": INSTALL})), {"stored": 2, "dropped": 0})

    def test_full_diagnostics_pool_answers_503_while_notify_is_served(self):
        # One push slot only: a stuck upload must hand it back, and a second
        # upload must be refused at once instead of waiting for any slot.
        self.app = gateway.Gateway(replace(self.config, max_concurrency=1, diagnostics_max_concurrency=1),
                                   Publisher(), clock=self.clock)
        entered, release = threading.Event(), threading.Event()

        def slow_homeserver(*_, **__):
            entered.set()
            release.wait(5)
            return 200, {}, json.dumps({"sub": USER}).encode()

        self.http.side_effect = slow_homeserver
        server = gateway.Server(self.app, address=("127.0.0.1", 0))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def post(path, value):
            connection = http.client.HTTPConnection(*server.server_address, timeout=5)
            try:
                connection.request("POST", path, json.dumps(value), {"Content-Type": "application/json"})
                response = connection.getresponse()
                return response.status, json.loads(response.read() or b"null"), response.getheader("Retry-After")
            finally:
                connection.close()

        first = {}
        uploader = threading.Thread(target=lambda: first.update(result=post(gateway.DIAGNOSTICS_ENDPOINT, upload())))
        try:
            uploader.start()
            self.assertTrue(entered.wait(5))
            status, reply, retry = post(gateway.DIAGNOSTICS_ENDPOINT, upload(batch="batch_fixture_busy_00000"))
            self.assertEqual((status, reply, retry), (503, {"errcode": "M_UNAVAILABLE"}, "30"))
            # The refused thread may still be closing its socket; the stuck
            # upload must not be holding the only push slot.
            self.assertTrue(server.slots.acquire(timeout=2))
            server.slots.release()
            status, _, _ = post(gateway.ENDPOINT, notify_packet())
            self.assertEqual(status, 200)
        finally:
            release.set()
            uploader.join(timeout=5)
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)
        self.assertEqual(first["result"][:2], (200, {"stored": 2, "dropped": 0}))
        # Both pools are free again.
        self.assertTrue(self.app.diag_slots.acquire(blocking=False))
        self.app.diag_slots.release()
        self.assertTrue(server.slots.acquire(blocking=False))
        server.slots.release()

    def test_diagnostics_openid_budget_never_touches_registration(self):
        # Random proofs for a known account use up only the diagnostics budget.
        self.app.diagnostics(upload(batch="batch_fixture_budget_real"))
        for index in range(gateway.DIAG_OPENID_PER_MINUTE - 1):
            self.app.diagnostics(upload(batch=f"batch_fixture_budget_{index:03}", openid={
                **upload()["openid"], "access_token": f"RANDOM_PROOF_{index}"}))
        error = self.error(429, upload(batch="batch_fixture_budget_over", openid={
            **upload()["openid"], "access_token": "RANDOM_PROOF_over"}), "rate_limited")
        self.assertEqual(error.retry_after, 60)
        self.assertEqual(self.app.registration_attempts, [])
        # Registration keeps its full budget of 20 homeserver checks.
        for index in range(gateway.REGISTRATION_OPENID_PER_MINUTE):
            self.assertEqual(self.app.register(enrollment()), {"registered": True})
        with self.assertRaises(gateway.GatewayError) as caught:
            self.app.register(enrollment())
        self.assertEqual((caught.exception.status, caught.exception.reason), (429, "rate_limited"))
        # A token verified earlier still needs no budget.
        self.assertEqual(self.app.diagnostics(upload(batch="batch_fixture_budget_cache")),
                         {"stored": 2, "dropped": 0})

    def test_storage_failures_answer_503_with_retry_after(self):
        failures = [
            ("database", lambda: patch.object(self.app, "database",
                                              side_effect=sqlite3.OperationalError("database is locked"))),
            ("append", lambda: patch.object(gateway, "_append_private", side_effect=OSError(28, "No space left"))),
        ]
        for index, (name, failure) in enumerate(failures):
            with self.subTest(name), failure():
                error = self.error(503, upload(batch=f"batch_fixture_storage_{index}"), "storage")
                self.assertEqual((error.code, error.retry_after), ("M_UNAVAILABLE", 30))
        # Failed attempts do not count against the hourly account limit.
        self.assertEqual(self.app.diag_uploads.get(OWNER), [])
        # The same batch succeeds once storage is back.
        self.assertEqual(self.app.diagnostics(upload(batch="batch_fixture_storage_0")), {"stored": 2, "dropped": 0})

    def test_storage_failure_over_http_is_503_not_500(self):
        server = gateway.Server(self.app, address=("127.0.0.1", 0))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with patch.object(self.app, "database", side_effect=sqlite3.OperationalError("database is locked")):
                connection = http.client.HTTPConnection(*server.server_address, timeout=2)
                try:
                    connection.request("POST", gateway.DIAGNOSTICS_ENDPOINT, json.dumps(upload()),
                                       {"Content-Type": "application/json"})
                    response = connection.getresponse()
                    self.assertEqual((response.status, response.getheader("Retry-After")), (503, "30"))
                    self.assertEqual(json.loads(response.read()), {"errcode": "M_UNAVAILABLE"})
                finally:
                    connection.close()
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)

    def test_failed_prune_keeps_the_stored_upload(self):
        with patch.object(self.app, "_diag_prune", side_effect=OSError(5, "I/O error")):
            trace = gateway.RequestTrace("diagnostics")
            self.assertEqual(self.app.diagnostics(upload(), trace), {"stored": 2, "dropped": 0})
        self.assertEqual(trace.counts["diagnostics.prune_failed"], 1)

    def test_config_keys_are_validated(self):
        for name, value in (("diagnostics_max_body_bytes", 10), ("diagnostics_retention_days", 0),
                            ("diagnostics_max_total_bytes", 5),
                            ("diagnostics_max_concurrency", 0), ("diagnostics_max_concurrency", 9)):
            with self.assertRaises(gateway.ConfigError):
                replace(self.config, **{name: value}).validate()


class ReportTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        root = Path(self.directory.name) / "diagnostics"
        (root / INSTALL).mkdir(parents=True)
        base = NOW_MS - 3600000
        records = [
            {"t": base, "k": "app.start", "v": {"cold": True, "headless": False}},
            {"t": base + 1000, "k": "sync.ok", "v": {"kind": "poll", "wait": 30000, "db": 40, "after": 3}},
            {"t": base + 2000, "k": "sync.ok", "v": {"kind": "poll", "wait": 10000, "db": 60, "after": 5}},
            {"t": base + 3000, "k": "push.to_sync", "v": {"ms": 800, "on_screen": False}},
            {"t": base + 4000, "k": "push.to_sync", "v": {"ms": 200, "on_screen": True}},
            {"t": base + 5000, "k": "push.never", "v": {"on_screen": False}},
            {"t": base + 6000, "k": "sync.stall", "v": {"phase": "processing", "ms": 20000}},
            {"t": base + 7000, "k": "sync.fail", "v": {"kind": "poll", "ms": 5, "err": "TimeoutException"}},
            {"t": base + 8000, "k": "sync.restart", "v": {"reason": "push", "phase": "waiting"}},
            {"t": base + 9000, "k": "op.staged", "v": {"op": "metadata.put", "ns": "moved-down", "ms": 0}},
            {"t": base + 9200, "k": "op.staged", "v": {"op": "metadata.put", "ns": "moved-down", "ms": 0}},
            {"t": base + 10000, "k": "op.acked", "v": {"op": "metadata.put", "ns": "moved-down", "ms": 900}},
            {"t": base + 11000, "k": "worker.trust", "v": {"ignored": True}},
            {"t": base + 12000, "k": "diag.upload", "v": {"n": 3, "ms": 100, "status": 503}},
            {"t": NOW_MS - 3 * 86400000, "k": "app.start", "v": {"cold": False}},  # outside 24h
        ]
        day = datetime.fromtimestamp(NOW, timezone.utc).date().isoformat()
        (root / INSTALL / f"{day}.jsonl").write_text("".join(json.dumps(r) + "\n" for r in records) + "garbage\n")
        (root / "devices.json").write_text(json.dumps({INSTALL: {"platform": "android", "app": "1.0.0+123",
                                                                  "first": base, "last": NOW_MS}}))
        self.journal = Path(self.directory.name) / "worker.txt"
        stamp = datetime.fromtimestamp((base + 9800) / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S+0000")
        self.journal.write_text(
            f"{stamp} host personal-worker[1]: Journal op accepted metadata.put moved-down 1a2b3c4d\n"
            f"{stamp} host personal-worker[1]: unrelated line\n")

    def run_report(self, *args):
        out = io.StringIO()
        report.main(["--state-dir", self.directory.name, *args], out=out, now=NOW)
        return out.getvalue()

    def test_summary(self):
        text = self.run_report("--worker-journal", str(self.journal))
        self.assertIn("android", text)
        self.assertIn("1 device(s)", text)
        self.assertIn("on screen : n=1 p50=200ms", text)
        self.assertIn("background: n=1 p50=800ms", text)
        self.assertIn("push.never (no sync within 15 min): 1", text)
        self.assertIn("sync.ok poll     n=2", text)
        self.assertIn("wait   n=2 p50=10.0s p90=30.0s max=30.0s", text)
        self.assertIn("sync.stall 1  phases processing×1", text)
        self.assertIn("errors TimeoutException×1", text)
        self.assertIn("reasons push×1", text)
        self.assertIn("metadata.put moved-down: staged=2 acked=1  acked p50=900ms p90=900ms  <- not acked", text)
        self.assertIn("worker.trust ignored=true: 1", text)
        self.assertIn("diag.upload 1, failed 1  statuses 503×1", text)
        self.assertIn("metadata.put moved-down: accepted=1", text)
        self.assertIn("app.start 1 (cold 1", text)

    def test_timeline_filters_and_worker_merge(self):
        text = self.run_report("--timeline", "--kind", "op.", "--worker-journal", str(self.journal))
        lines = [line for line in text.splitlines() if line[:2] == "20"]
        self.assertEqual([line.split()[2] for line in lines], ["op.staged", "op.staged", "worker", "op.acked"])
        self.assertIn("outcome=accepted op=metadata.put ns=moved-down dev=1a2b3c4d", text)
        self.assertIn("No records", self.run_report("--install", "ffff"))
        self.assertIn("0 device(s)", self.run_report("--since", "30m"))


if __name__ == "__main__":
    unittest.main()
