# SPDX-License-Identifier: AGPL-3.0-or-later
"""Outage alerts: worker reports, status tokens and refused FCM credentials."""
import hashlib
import http.client
import json
from pathlib import Path
import sys
import tempfile
import threading
import types
import unittest
from unittest.mock import Mock, patch

from test_gateway import gateway, Publisher, packet as notify_packet, APP, NONCE, TOKEN
from test_diagnostics import Clock, OWNER, USER, upload

RELAY = "r" * 43
BEARER = "Bearer " + RELAY
LOCAL = "127.0.0.1"


def proof(owner=OWNER):
    return {"account_sha256": owner, "openid": upload()["openid"]}


class HealthTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        credential = Path(self.directory.name) / "relay.json"
        credential.write_text(json.dumps({"token": RELAY}))
        credential.chmod(0o600)
        self.clock = Clock()
        self.now = int(self.clock())
        self.config = gateway.Config(
            project_id="fixture-project", service_account_file="/fixture/account.json",
            registrations=(gateway.Registration(TOKEN, APP, NONCE),),
            state_directory=str(Path(self.directory.name) / "state"),
            registration_allowed_users_sha256=(OWNER,), reminder_credential_file=str(credential))
        self.publisher = Publisher()
        self.app = self.start()
        identity = patch.object(gateway, "http_request",
                                return_value=(200, {}, json.dumps({"sub": USER}).encode()))
        self.http = identity.start()
        self.addCleanup(identity.stop)

    def start(self):
        return gateway.Gateway(self.config, self.publisher, clock=self.clock)

    def report(self, issues=(), authorization=BEARER, peer=LOCAL, **values):
        trace = gateway.RequestTrace("worker_health")
        return self.app.report_worker({"v": 1, "issues": list(issues), **values}, authorization, peer, trace)

    def token(self):
        return self.app.issue_health_token(proof(), gateway.RequestTrace("health_token"))["token"]

    def status(self, token):
        return self.app.health_status("Bearer " + token)

    def error(self, status, reason, call):
        with self.assertRaises(gateway.GatewayError) as caught:
            call()
        self.assertEqual((caught.exception.status, caught.exception.reason), (status, reason))

    def test_status_before_any_worker_and_after_a_report(self):
        token = self.token()
        self.assertEqual(self.status(token), {
            "v": 1, "now": self.now, "startedAt": self.now,
            "worker": {"seenAt": None, "issues": []}, "push": {"failingSince": None}})
        issues = [{"code": "ai_key_rejected", "since": self.now - 60},
                  {"code": "network_signed_out:whatsapp", "since": self.now - 3600}]
        self.assertEqual(self.report(issues), {})
        self.clock.value += 600
        self.assertEqual(self.status(token)["worker"], {"seenAt": self.now, "issues": issues})
        # The last sign of life survives a restart of the gateway.
        self.app = self.start()
        status = self.status(token)
        self.assertEqual(status["worker"], {"seenAt": self.now, "issues": issues})
        self.assertEqual(status["startedAt"], self.now + 600)
        self.report()
        self.assertEqual(self.status(token)["worker"], {"seenAt": self.now + 600, "issues": []})

    def test_only_the_local_worker_reports_and_only_codes_and_times(self):
        self.error(403, "auth", lambda: self.report(authorization="Bearer wrong"))
        self.error(403, "auth", lambda: self.report(authorization=None))
        self.error(403, "peer", lambda: self.report(peer="203.0.113.1"))
        issue = {"code": "transcripts_stuck", "since": self.now}
        for issues in ([{**issue, "code": "a room name"}], [{**issue, "code": "network_signed_out:"}],
                       [{**issue, "code": "network_signed_out:!room:server"}], [{**issue, "note": "x"}],
                       [{**issue, "since": self.now + 3600}], [{**issue, "since": True}],
                       [{**issue, "since": "1"}], ["transcripts_stuck"]):
            with self.subTest(issues=issues):
                self.error(400, "issue", lambda: self.report(issues))
        self.error(400, "envelope", lambda: self.report([issue] * 17))
        self.error(400, "envelope", lambda: self.report(v=2))
        self.error(400, "envelope", lambda: self.report(extra=1))
        self.assertIsNone(self.app.worker_health["seenAt"])

    def test_a_worker_without_relay_credential_does_not_exist_here(self):
        self.app.reminder_token = None
        self.error(404, "disabled", self.report)

    def test_a_locked_database_does_not_lose_the_sign_of_life(self):
        with patch.object(self.app, "database", side_effect=gateway.sqlite3.OperationalError("locked")):
            self.assertEqual(self.report(), {})
        self.assertEqual(self.app.worker_health["seenAt"], self.now)

    def test_tokens_need_a_verified_allowed_account_and_are_stored_hashed(self):
        trace = gateway.RequestTrace("health_token")
        self.error(403, "account", lambda: self.app.issue_health_token(proof("f" * 64), trace))
        self.error(400, "envelope", lambda: self.app.issue_health_token({**proof(), "x": 1}, trace))
        self.http.assert_not_called()
        self.http.return_value = (200, {}, b'{"sub":"@other:matrix.beeper.com"}')
        self.error(403, "openid_subject", lambda: self.app.issue_health_token(proof(), trace))
        self.http.return_value = (200, {}, json.dumps({"sub": USER}).encode())
        token = self.token()
        self.assertGreaterEqual(len(token), 43)
        self.assertNotIn(token, self.app.db_path.read_bytes().decode("latin1"))
        self.app = self.start()
        self.assertEqual(self.status(token)["v"], 1)

    def test_unknown_expired_and_disallowed_tokens_never_open_the_database(self):
        token = self.token()
        with patch.object(self.app, "database", side_effect=AssertionError("no database")):
            for value in (None, "", "Bearer ", "Bearer wrong", "Bearer \udce9", token):
                self.error(401, "token", lambda: self.app.health_status(value))
            self.assertEqual(self.status(token)["v"], 1)
            self.clock.value += gateway.HEALTH_TOKEN_SECONDS
            self.error(401, "token", lambda: self.status(token))
        self.clock.value = self.now
        object.__setattr__(self.app.config, "registration_allowed_users_sha256", ("f" * 64,))
        self.error(401, "token", lambda: self.status(token))

    def test_the_oldest_token_goes_and_issuing_is_limited(self):
        tokens = [self.token() for _ in range(gateway.HEALTH_TOKENS_PER_ACCOUNT + 1)]
        self.error(401, "token", lambda: self.status(tokens[0]))
        for token in tokens[1:]:
            self.assertEqual(self.status(token)["v"], 1)
        for _ in range(gateway.HEALTH_TOKENS_PER_HOUR - len(tokens)):
            self.token()
        self.error(429, "account_rate", self.token)
        self.clock.value += 3600
        self.token()

    def test_refused_credentials_are_dated_until_the_provider_answers(self):
        token = self.token()
        refused = gateway.PublishResult("transient", credentials=True)
        self.publisher.outcomes = [gateway.PublishResult("transient"), refused, refused,
                                   gateway.PublishResult("transient"), gateway.PublishResult("accepted")]

        def push(event):
            try:
                self.app.notify(notify_packet(event=event))
            except gateway.GatewayError as error:
                self.assertEqual(error.status, 503)
            return self.status(token)["push"]["failingSince"]

        self.assertIsNone(push("$one"))
        self.assertEqual(push("$two"), self.now)
        self.clock.value += 600
        self.assertEqual(push("$three"), self.now)
        self.assertEqual(push("$four"), self.now)
        self.assertIn("fcm_refuses_gateway_credentials",
                      gateway.read_stats(self.config.state_directory)["hints"])
        self.app = self.start()
        self.assertEqual(self.status(token)["push"]["failingSince"], self.now)
        self.assertIsNone(push("$five"))
        self.app = self.start()
        self.assertIsNone(self.status(token)["push"]["failingSince"])

    def test_provider_answers_about_the_gateway_and_about_a_device_differ(self):
        def body(code):
            return json.dumps({"error": {"details": [
                {"@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError", "errorCode": code}]}}).encode()
        for status in (401, 403):
            self.assertEqual(gateway.provider_result(status, b"{}"),
                             gateway.PublishResult("transient", credentials=True))
        self.assertEqual(gateway.provider_result(403, body("SENDER_ID_MISMATCH")), gateway.PublishResult("rejected"))
        for status in (404, 429, 500, 503):
            self.assertFalse(gateway.provider_result(status, b"{}").credentials)

    def test_a_refused_key_differs_from_an_unreachable_token_endpoint(self):
        class RefreshError(Exception):
            def __init__(self, retryable=False):
                self.retryable = retryable

        exceptions = types.ModuleType("google.auth.exceptions")
        exceptions.RefreshError = RefreshError
        modules = {"google": types.ModuleType("google"), "google.auth": types.ModuleType("google.auth"),
                   "google.auth.exceptions": exceptions}
        publisher = gateway.FcmPublisher.__new__(gateway.FcmPublisher)
        publisher.project_id, publisher.timeout = "fixture-project", 8
        publisher.auth_request, publisher.auth_lock = None, threading.Lock()
        for error, expected in ((RefreshError(), True), (RefreshError(retryable=True), False),
                                (OSError("SECRET_CANARY"), False)):
            with self.subTest(error=type(error)), patch.dict(sys.modules, modules):
                publisher.credentials = types.SimpleNamespace(before_request=Mock(side_effect=error))
                self.assertEqual(publisher.publish(TOKEN, {}, "high"),
                                 gateway.PublishResult("transient", credentials=expected))

    def test_http_routes_and_quiet_log(self):
        server = gateway.Server(self.app, address=(LOCAL, 0))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def call(method, path, body=None, authorization=None):
            headers = {"Content-Type": "application/json"} if body is not None else {}
            if authorization:
                headers["Authorization"] = authorization
            connection = http.client.HTTPConnection(*server.server_address, timeout=2)
            try:
                connection.request(method, path, json.dumps(body) if body is not None else None, headers)
                response = connection.getresponse()
                return response.status, json.loads(response.read())
            finally:
                connection.close()

        try:
            with self.assertLogs("personal-push", "INFO") as logs:
                report = {"v": 1, "issues": [{"code": "ai_credit_empty", "since": self.now}]}
                self.assertEqual(call("POST", "/internal/health", report, BEARER), (200, {}))
                self.assertEqual(call("POST", "/internal/health", report, "Bearer no")[0], 403)
                status, answer = call("POST", "/_personal/health/v1/token", proof())
                self.assertEqual((status, set(answer)), (200, {"token"}))
                bearer = "Bearer " + answer["token"]
                status, value = call("GET", "/_personal/health/v1/status", authorization=bearer)
                self.assertEqual((status, value["worker"]["issues"]), (200, report["issues"]))
                self.assertEqual(call("GET", "/_personal/health/v1/status"), (401, {"errcode": "M_UNKNOWN_TOKEN"}))
                self.assertEqual(call("GET", "/internal/health", authorization=BEARER)[0], 404)
                self.assertEqual(call("POST", "/_personal/health/v1/status", {}, bearer)[0], 404)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)
        output = "\n".join(logs.output)
        # A report a minute is counted, but only refused ones are journal lines.
        self.assertNotIn("path=worker_health status=200", output)
        self.assertIn("path=worker_health status=403 reason=auth", output)
        for secret in (answer["token"], RELAY, OWNER, "CANARY"):
            self.assertNotIn(secret, output)


if __name__ == "__main__":
    unittest.main()
