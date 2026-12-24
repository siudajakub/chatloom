"""Remote MCP: OAuth, passkeys, approvals, grant limits and the HTTP transport, end to end.

Synthetic data only; Beeper and the worker are fakes. Run:
``python3 -m unittest discover -s server/chatloom-mcp/tests -p 'test_remote.py'``
"""
import base64
import getpass
import json
import os
import random
import socket
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.parse
import wave

from cryptography.hazmat.primitives.asymmetric import ec
from remote_support import CLAUDE, Service, SoftPasskey, remote_app

import cimd
import gateway

WA, IG, TG, RO = "!wa1:beeper.local", "!ig1:beeper.local", "!tg1:beeper.local", "!ro:beeper.local"
ALL = ("chats.read", "chats.write", "chats.manage")


class Base(unittest.TestCase):
    config: dict = {}
    fetch = None

    def setUp(self):
        self.s = Service(fetch=self.fetch, **self.config)
        self.addCleanup(self.s.close)

    @property
    def sent(self):
        return self.s.beeper.state["sent"]


class DiscoveryTests(Base):
    def test_metadata_and_challenge(self):
        s = self.s
        res = s.rpc(None, "tools/list")
        self.assertEqual(res.status, 401)
        header = res.headers["WWW-Authenticate"]
        self.assertIn('resource_metadata="https://mcp.example.test/.well-known/oauth-protected-resource/mcp"', header)
        self.assertNotIn("offline_access", header)
        for path in ("/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource"):
            meta = s.http("GET", path).data
            self.assertEqual(meta["resource"], "https://mcp.example.test/mcp")
            self.assertEqual(meta["authorization_servers"], ["https://mcp.example.test"])
        auth = s.http("GET", "/.well-known/oauth-authorization-server").data
        self.assertEqual(auth["issuer"], "https://mcp.example.test")
        self.assertEqual(auth["code_challenge_methods_supported"], ["S256"])
        self.assertIn("none", auth["token_endpoint_auth_methods_supported"])
        self.assertTrue(auth["client_id_metadata_document_supported"])
        self.assertTrue(auth["authorization_response_iss_parameter_supported"])

    def test_http_hygiene(self):
        s = self.s
        self.assertEqual(s.http("GET", "/mcp").status, 405)
        self.assertEqual(s.http("DELETE", "/mcp").status, 405)
        self.assertEqual(s.http("GET", "/", host="evil.example").status, 421)
        self.assertEqual(s.http("GET", "/static/../app.py").status, 404)
        self.assertEqual(s.http("POST", "/mcp", "{}", {"Origin": "https://evil.example"}).status, 403)
        page = s.http("GET", "/")
        self.assertIn("frame-ancestors 'none'", page.headers["Content-Security-Policy"])
        self.assertNotIn("unsafe-inline", page.headers["Content-Security-Policy"])
        self.assertEqual(page.headers["Cache-Control"], "no-store")
        self.assertIn("Sign in", page.text)
        big = s.http("POST", "/oauth/register", "x" * 40000, {"Content-Type": "application/json"})
        self.assertEqual(big.status, 413)


class PasskeyTests(Base):
    def test_enrolment_link_is_single_use_and_expires(self):
        s = self.s
        self.assertEqual(s.api("/api/enrol/options", {"link": "x" * 43}).status, 403)
        link = s.store.put_once("enrolments", 900)
        s.clock.offset += 901
        self.assertEqual(s.api("/api/enrol/options", {"link": link}).status, 403)
        link = s.store.put_once("enrolments", 900)
        c = s.api("/api/enrol/options", {"link": link}).data
        cred = s.passkey.create(c["challenge"])
        self.assertEqual(s.api("/api/enrol", {"link": link, "credential": cred}).status, 200)
        self.assertEqual(s.api("/api/enrol", {"link": link, "credential": cred}).status, 403)

    def test_login_rejects_forgeries(self):
        s = self.s
        s.enrol()
        for kw in ({"origin": "https://evil.example"}, {"rp_id": "evil.example"}, {"flags": 0x01},
                   {"key": ec.generate_private_key(ec.SECP256R1())}):
            with self.subTest(kw=list(kw)):
                self.assertEqual(s.api("/api/login", {"assertion": s.sign("login", **kw)}).status, 400)
        self.assertEqual(s.cookies, {})
        assertion = s.sign("login")
        self.assertEqual(s.api("/api/login", {"assertion": assertion}).status, 200)
        self.assertEqual(s.api("/api/login", {"assertion": assertion}).status, 400)  # replay
        stranger = SoftPasskey(s.origin, s.passkey.rp_id)
        s.passkey = stranger
        self.assertEqual(s.api("/api/login", {"assertion": s.sign("login")}).status, 400)

    def test_expired_challenge_counter_and_malformed_input(self):
        s = self.s
        s.enrol()
        assertion = s.sign("login")
        s.clock.offset += 301
        self.assertEqual(s.api("/api/login", {"assertion": assertion}).status, 400)
        s.passkey.count = 0
        self.assertEqual(s.api("/api/login", {"assertion": s.sign("login")}).status, 400)  # cloned key
        for bad in (None, [], "x", {}, {"clientDataJSON": 5}, {"clientDataJSON": "!!", "id": "a"}):
            self.assertEqual(s.api("/api/login", {"assertion": bad}).status, 400)
        self.assertEqual([line for line in s.logs if "internal" in line], [])

    def test_api_needs_origin_and_session(self):
        s = self.s.ready()
        self.assertEqual(s.api("/api/revoke", {"grant": "x"}, origin="https://evil.example").status, 403)
        self.assertEqual(s.api("/api/revoke", {"grant": "x"}, cookies=False).status, 401)
        self.assertEqual(s.api("/api/challenge", {"purpose": "consent"}, cookies=False).status, 401)
        s.api("/api/logout", {})
        self.assertIn("Sign in", s.http("GET", "/", cookies=True).text)


class OAuthTests(Base):
    def test_full_flow_and_refresh(self):
        s = self.s.ready()
        t = s.connect()
        self.assertEqual((t.token_type, t.scope, t.expires_in), ("Bearer", "chats.read", 3600))
        self.assertTrue(s.tool(t.access_token, "search_chats")["chats"])
        new = s.form("/oauth/token", grant_type="refresh_token", refresh_token=t.refresh_token, client_id=t.client_id)
        self.assertEqual(new.status, 200)
        self.assertNotEqual(new.data["refresh_token"], t.refresh_token)
        self.assertEqual(new.headers["Cache-Control"], "no-store")
        s.clock.offset += 3601
        self.assertEqual(s.rpc(t.access_token, "tools/list").status, 401)
        self.assertIn("invalid_token", s.rpc(new.data["access_token"], "tools/list").headers["WWW-Authenticate"])

    def test_nothing_is_stored_in_clear(self):
        s = self.s.ready()
        t = s.connect()
        s.store.db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        with open(f"{s.tmp.name}/remote.sqlite", "rb") as f:
            blob = f.read()
        for secret in (t.access_token, t.refresh_token, t.code, *s.cookies.values()):
            self.assertNotIn(secret.encode(), blob)

    def test_no_page_without_login(self):
        s = self.s
        cid = s.register().data["client_id"]
        page = s.authorize(cid)
        self.assertIn("Sign in", page.text)
        self.assertNotIn("WhatsApp", page.text)
        self.assertNotIn("Agent", page.text)

    def test_consent_page_is_honest(self):
        s = self.s.ready()
        cid = s.register(client_name="<b>Claude</b>\u202e").data["client_id"]
        text = s.authorize(cid).text
        self.assertIn("claude.ai", text)
        self.assertNotIn("<b>Claude", text)
        self.assertNotIn("\u202e", text)
        self.assertNotRegex(text, r'name=scope value="chats\.write" checked')
        self.assertNotRegex(text, r"name=network[^>]*checked")
        local = s.register("http://127.0.0.1:1234/callback").data["client_id"]
        self.assertIn("program on the computer", s.authorize(local, "http://127.0.0.1:9/callback").text)

    def test_redirect_uri_allowlist(self):
        s = self.s
        for uri in ("https://evil.example/cb", "http://claude.ai/api/mcp/auth_callback", "https://claude.ai:444/cb",
                    "https://claude.ai@evil.example/cb", "https://evil.example\\@claude.ai/cb", "javascript:alert(1)",
                    "https://claude.ai/cb#x", "https://claude.ai.evil.example/cb", "cursor://x/cb",
                    "http://localhost.evil.example/cb", "https://claude.ai/\ncb", "http://127.0.0.1@evil.example/"):
            with self.subTest(uri=uri):
                self.assertEqual(s.register(uri, "192.0.2.2" + str(len(uri))).status, 400)
        for uri in ("https://claude.ai/redirect?u=https://evil.example", CLAUDE + "?x=1", CLAUDE + "/../x",
                    "https://chatgpt.com/share/1", "https://chatgpt.com/connector/oauth/a/../../../share",
                    "https://chatgpt.com/connector/oauth/", "https://platform.muse.ai/oauth/credential-test/callback"):
            with self.subTest(uri=uri):  # the right host is not enough
                self.assertEqual(s.register(uri, "192.0.2.4").status, 400)
        for uri in (CLAUDE, "https://chatgpt.com/connector/oauth/abc-123", "https://grok.com/connectors-oauth-exchange-code/",
                    "https://chatgpt.com/connector_platform_oauth_redirect", "http://localhost:3118/callback",
                    "https://agent.meta.ai/api/hatch/oauth/callback",
                    "https://www.cursor.com/agents/mcp/oauth/callback"):
            with self.subTest(uri=uri):
                self.assertEqual(s.register(uri, "192.0.2.3").status, 201)

    def test_authorize_never_redirects_unproven_clients(self):
        s = self.s.ready()
        cid = s.register().data["client_id"]
        for res in (s.authorize("nope"), s.authorize(cid, "https://claude.ai/other"),
                    s.authorize(cid, "https://evil.example/cb"), s.authorize(cid, None)):
            self.assertEqual(res.status, 400)
            self.assertNotIn("Location", res.headers)
        for over, code in (({"code_challenge_method": "plain"}, "invalid_request"),
                           ({"code_challenge": None}, "invalid_request"), ({"response_type": "token"}, "unsupported_response_type"),
                           ({"resource": "https://other.example/mcp"}, "invalid_target"), ({"resource": None}, "invalid_target"), ({"scope": "admin"}, "invalid_scope")):
            res = s.authorize(cid, **over)
            q = urllib.parse.parse_qs(urllib.parse.urlsplit(res.headers["Location"]).query)
            self.assertEqual((res.status, q["error"], q["state"], q["iss"]),
                             (302, [code], ["st&ate"], ["https://mcp.example.test"]))

    def test_loopback_port_may_change(self):
        s = self.s.ready()
        cid = s.register("http://127.0.0.1/callback").data["client_id"]
        uri = "http://127.0.0.1:43111/callback"
        out = s.consent(s.authorize(cid, uri))
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(out.data["redirect"]).query)["code"][0]
        self.assertEqual(s.exchange(cid, code, uri).status, 200)
        self.assertEqual(s.authorize(cid, "http://127.0.0.1:43111/other").status, 400)
        self.assertEqual(s.authorize(cid, "http://localhost:43111/callback").status, 400)

    def code(self, s, cid):
        out = s.consent(s.authorize(cid))
        q = urllib.parse.parse_qs(urllib.parse.urlsplit(out.data["redirect"]).query)
        self.assertEqual((q["state"], q["iss"]), (["st&ate"], [s.origin]))
        return q["code"][0]

    def test_code_misuse(self):
        s = self.s.ready()
        cid = s.register().data["client_id"]
        other = s.register().data["client_id"]
        code = self.code(s, cid)
        self.assertEqual(s.exchange(other, code).data["error"], "invalid_grant")
        self.assertEqual(s.exchange(cid, code, code_verifier="x" * 43).data["error"], "invalid_grant")
        self.assertEqual(s.exchange(cid, code).data["error"], "invalid_grant")  # a failed try burns it
        code = self.code(s, cid)
        self.assertEqual(s.exchange(cid, code, uri="https://claude.ai/x").data["error"], "invalid_grant")
        code = self.code(s, cid)
        s.clock.offset += 61
        self.assertEqual(s.exchange(cid, code).data["error"], "invalid_grant")
        code = self.code(s, cid)
        self.assertEqual(s.exchange(cid, code, resource="https://other.example").data["error"], "invalid_target")
        good = s.exchange(cid, code).data
        self.assertEqual(s.exchange(cid, code).data["error"], "invalid_grant")  # replay kills the grant
        self.assertEqual(s.rpc(good["access_token"], "tools/list").status, 401)

    def test_refresh_reuse_revokes_everything(self):
        s = self.s.ready()
        t = s.connect()

        def refresh(token, client=None):
            return s.form("/oauth/token", grant_type="refresh_token", refresh_token=token, client_id=client or t.client_id)

        self.assertEqual(refresh(t.refresh_token, s.register().data["client_id"]).data["error"], "invalid_grant")
        self.assertEqual(refresh(t.access_token).data["error"], "invalid_grant")
        first = refresh(t.refresh_token).data
        self.assertEqual(refresh(t.refresh_token).status, 200)  # lost response, within the grace period
        second = refresh(first["refresh_token"]).data
        self.assertEqual(refresh(t.refresh_token).data["error"], "invalid_grant")  # a descendant was used
        self.assertEqual(s.rpc(second["access_token"], "tools/list").status, 401)
        t = s.connect()
        first = refresh(t.refresh_token, t.client_id).data
        s.clock.offset += 31
        self.assertEqual(refresh(t.refresh_token, t.client_id).data["error"], "invalid_grant")
        self.assertEqual(s.rpc(first["access_token"], "tools/list").status, 401)

    def test_confidential_clients(self):
        s = self.s.ready()
        reg = s.register(token_endpoint_auth_method="client_secret_basic", x_unknown={"a": 1}).data
        code = self.code(s, reg["client_id"])
        fields = dict(grant_type="authorization_code", code=code, redirect_uri=CLAUDE, code_verifier=s.verifier)
        self.assertEqual(s.form("/oauth/token", client_id=reg["client_id"], **fields).status, 401)
        bad = base64.b64encode(f"{reg['client_id']}:wrong".encode()).decode()
        self.assertEqual(s.form("/oauth/token", {"Authorization": f"Basic {bad}"}, **fields).status, 401)
        good = base64.b64encode(f"{reg['client_id']}:{reg['client_secret']}".encode()).decode()
        self.assertEqual(s.form("/oauth/token", {"Authorization": f"Basic {good}"}, **fields).status, 200)

    def test_consent_is_bound_to_browser_and_choice(self):
        s = self.s.ready()
        cid = s.register().data["client_id"]
        page = s.authorize(cid)
        choice = {"request": s.page_data(page)["request"], "scopes": ["chats.read"], "networks": ["acc-wa"], "days": 7}
        signed = s.sign("consent", choice)
        wider = {**choice, "scopes": ["chats.read", "chats.write"], "decision": "allow", "assertion": signed}
        self.assertEqual(s.api("/api/consent", wider).status, 400)
        self.assertEqual(s.api("/api/consent", {**choice, "networks": ["acc-nope"], "decision": "allow"}).status, 400)
        self.assertEqual(s.api("/api/consent", {**choice, "decision": "allow"}).status, 400)
        mine = s.cookies["__Host-chatloom-browser"]
        s.cookies["__Host-chatloom-browser"] = "z" * 43
        self.assertEqual(s.api("/api/consent", {**choice, "decision": "allow", "assertion": signed}).status, 400)
        s.cookies["__Host-chatloom-browser"] = mine
        out = s.api("/api/consent", {"request": choice["request"], "decision": "deny"})
        self.assertIn("error=access_denied", out.data["redirect"])
        self.assertEqual(s.store.all("SELECT * FROM grants"), [])

    def test_owner_and_client_can_disconnect(self):
        s = self.s.ready()
        t = s.connect()
        self.assertIn("Agent", s.http("GET", "/", cookies=True).text)
        grant = s.store.one("SELECT id FROM grants")["id"]
        self.assertEqual(s.api("/api/revoke", {"grant": grant}).status, 200)
        self.assertEqual(s.rpc(t.access_token, "tools/list").status, 401)
        t = s.connect()
        s.form("/oauth/revoke", token=t.refresh_token, client_id=t.client_id)
        self.assertEqual(s.rpc(t.access_token, "tools/list").status, 401)

    def test_access_ends_with_the_grant(self):
        s = self.s.ready()
        t = s.connect(days=7)
        for _ in range(7):
            s.clock.offset += 86400 - 60
            res = s.form("/oauth/token", grant_type="refresh_token", refresh_token=t.refresh_token, client_id=t.client_id)
            self.assertEqual(res.status, 200)
            t.refresh_token, t.access_token = res.data["refresh_token"], res.data["access_token"]
        self.assertLessEqual(res.data["expires_in"], 421)
        s.clock.offset += 600
        self.assertEqual(s.rpc(t.access_token, "tools/list").status, 401)

    def test_registration_is_limited(self):
        s = self.s
        s.store.open_window(900)
        codes = [s.http("POST", "/oauth/register", json.dumps({"redirect_uris": [CLAUDE]}),
                        {"Content-Type": "application/json", "X-Real-IP": "192.0.2.7"}).status for _ in range(12)]
        self.assertEqual(codes.count(201), 10)
        self.assertEqual(codes[-1], 429)


class MetadataDocumentTests(Base):
    URL = "https://claude.ai/oauth/client.json"
    docs: dict = {}

    @staticmethod
    def fetch(url):
        doc = MetadataDocumentTests.docs.get(url)
        if doc is None:
            raise cimd.FetchError("metadata document is not available")
        return doc

    def test_url_client_id(self):
        s = self.s.ready()
        MetadataDocumentTests.docs = {self.URL: {"client_id": self.URL, "client_name": "Claude", "redirect_uris": [CLAUDE]}}
        out = s.consent(s.authorize(self.URL))
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(out.data["redirect"]).query)["code"][0]
        self.assertEqual(s.exchange(self.URL, code).status, 200)
        self.assertEqual(s.authorize(self.URL, "https://claude.ai/other").status, 400)
        self.assertEqual(s.authorize("https://claude.ai/none.json").status, 400)

    def test_document_cannot_open_the_allowlist(self):
        s = self.s.ready()
        evil = "https://evil.example/c.json"
        MetadataDocumentTests.docs = {evil: {"client_id": evil, "redirect_uris": ["https://evil.example/cb"]}}
        self.assertEqual(s.authorize(evil, "https://evil.example/cb").status, 400)


class FetchGuardTests(unittest.TestCase):
    def test_urls(self):
        for url in ("http://a.example/x", "https://a.example", "https://a.example/", "https://u@a.example/x",
                    "https://a.example:8443/x", "https://a.example/../x", "https://a.example/x#f", "file:///etc/passwd"):
            self.assertFalse(cimd.valid_client_url(url), url)
        self.assertTrue(cimd.valid_client_url("https://a.example/oauth/client.json"))

    def test_private_addresses(self):
        for host in ("127.0.0.1", "localhost", "10.0.0.8", "169.254.169.254", "192.168.1.1", "100.100.1.1", "::1",
                     "fd00::1", "::ffff:127.0.0.1", "0.0.0.0", "224.0.0.1", "2130706433"):
            with self.subTest(host=host), self.assertRaises(cimd.FetchError):
                cimd.public_address(host)


class TransportTests(Base):
    def setUp(self):
        super().setUp()
        self.t = self.s.ready().connect().access_token

    def test_modern(self):
        s, t = self.s, self.t
        res = s.rpc(t, "server/discover")
        self.assertIn("2026-07-28", res.data["result"]["supportedVersions"])
        self.assertEqual((res.data["result"]["resultType"], res.data["result"]["cacheScope"]), ("complete", "private"))
        names = [x["name"] for x in s.rpc(t, "tools/list").data["result"]["tools"]]
        self.assertIn("chatloom_inbox", names)
        self.assertNotIn("send_message", names)
        self.assertNotIn("draft_message", names)
        for headers, status, code in (({"Mcp-Method": "x"}, 400, -32020), ({"Mcp-Method": None}, 400, -32020),
                                      ({"MCP-Protocol-Version": "2025-06-18"}, 400, -32020)):
            res = s.rpc(t, "tools/list", headers=headers)
            self.assertEqual((res.status, res.data["error"]["code"]), (status, code))
        res = s.rpc(t, "tools/call", {"name": "list_accounts"}, headers={"Mcp-Name": "send_message"})
        self.assertEqual(res.data["error"]["code"], -32020)
        encoded = "=?base64?" + base64.b64encode(b"list_accounts").decode() + "?="
        self.assertEqual(s.rpc(t, "tools/call", {"name": "list_accounts"}, headers={"Mcp-Name": encoded}).status, 200)
        res = s.rpc(t, "nope")
        self.assertEqual((res.status, res.data["error"]["code"]), (404, -32601))
        meta = {"_meta": {"io.modelcontextprotocol/protocolVersion": "1900-01-01"}}
        res = s.rpc(t, "tools/list", meta, modern=False, headers={"MCP-Protocol-Version": "1900-01-01"})
        self.assertEqual((res.status, res.data["error"]["code"]), (400, -32022))

    def test_legacy(self):
        s, t = self.s, self.t
        for version in ("2025-11-25", "2025-06-18", "2025-03-26"):
            res = s.rpc(t, "initialize", {"protocolVersion": version, "capabilities": {}}, modern=False)
            self.assertEqual(res.data["result"]["protocolVersion"], version)
            self.assertNotIn("Mcp-Session-Id", res.headers)
            res = s.rpc(t, "tools/list", modern=False, headers={"MCP-Protocol-Version": version})
            self.assertTrue(res.data["result"]["tools"])
        note = json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"})
        res = s.rpc(t, "x", modern=False, raw=note)
        self.assertEqual((res.status, res.text), (202, ""))
        self.assertEqual(s.rpc(t, "ping", modern=False).data["result"], {})

    def test_malformed(self):
        s, t = self.s, self.t
        for raw in ("", "{", "[]", "5", "null", '{"jsonrpc":"2.0","id":true,"method":"ping"}', "[" * 5000,
                    '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":[]}'):
            with self.subTest(raw=raw[:20]):
                self.assertEqual(s.rpc(t, "x", modern=False, raw=raw).status, 400)
        self.assertEqual(s.rpc(t, "tools/call", {"name": "nope"}).data["error"]["code"], -32602)
        self.assertIn("unknown argument", s.tool(t, "list_accounts", evil=1))
        self.assertEqual([x for x in s.logs if "internal" in x], [])

    def test_token_only_in_header_and_rate_limit(self):
        s, t = self.s, self.t
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"})
        self.assertEqual(s.http("POST", f"/mcp?access_token={t}", body, {"Content-Type": "application/json"}).status, 401)
        codes = [s.rpc(t, "ping", modern=False).status for _ in range(125)]
        self.assertIn(429, codes)


class ToolTests(Base):
    def test_chatloom_layer(self):
        s = self.s.ready()
        t = s.connect().access_token
        inbox = s.tool(t, "chatloom_inbox")
        self.assertEqual([c["name"] for c in inbox["conversations"]], ["Ania"])  # the Telegram channel is under Groups
        self.assertEqual(len(inbox["conversations"][0]["chats"]), 2)
        self.assertEqual([c["name"] for c in s.tool(t, "chatloom_inbox", view="aside")["conversations"]], ["Klub książki"])
        self.assertEqual(s.tool(t, "list_people", query="ann")["people"][0]["person_id"], "p1")
        self.assertEqual(s.tool(t, "list_transcripts", chat_id=WA)["transcripts"][0]["gist"], "Prosi o telefon")
        self.assertIn("switched off", s.tool(t, "list_reminders")["warning"])
        ania = s.worker.answers["organization"]["items"][1]
        self.assertEqual(s.tool(t, "chatloom_inbox", view="moved_down")["conversations"], [])  # a message came since
        ania["movedDownUntil"] = 4000000000000
        self.assertEqual(s.tool(t, "chatloom_inbox", view="moved_down")["conversations"][0]["name"], "Ania")
        ania.update(archived=True, archivedAt=1000000000001)
        self.assertEqual(s.tool(t, "chatloom_inbox", view="archived")["conversations"], [])
        ania["archivedAt"] = 4000000000000
        self.assertEqual(s.tool(t, "chatloom_inbox", view="archived")["conversations"][0]["name"], "Ania")
        self.assertEqual(s.tool(t, "get_chat", chat_id=WA)["chatloom"]["merged_person"]["name"], "Anna")

    def test_worker_missing_is_a_clear_error(self):
        s = self.s.ready()
        t = s.connect().access_token
        s.worker.fail["people"] = ["not_ready"]
        self.assertIn("[chatloom_not_ready]", s.tool(t, "list_people"))
        self.assertIn("chat", s.tool(t, "get_chat", chat_id=WA))

    def test_manage_scope(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        s.worker.fail["set_placement"] = ["pending"]
        self.assertTrue(s.tool(t, "set_placement", chat_id=WA, placement="aside")["ok"])
        writes = [b for op, b in s.worker.calls if op == "set_placement"]
        self.assertEqual(len(writes), 2)
        self.assertEqual(writes[0], writes[1])  # same opId, so the worker can deduplicate
        self.assertEqual(writes[0]["placement"], "aside")
        for undo in (False, True):
            self.assertEqual(s.tool(t, "move_down", chat_id=WA, undo=undo)["moved_down"], not undo)
        down, up = [b["until"] for op, b in s.worker.calls if op == "move_down"]
        self.assertLess(abs(down - time.time() * 1000), 60000)  # the worker refuses a time ahead
        self.assertEqual(up, 0)
        self.assertTrue(s.tool(t, "archive_chat", chat_id=WA)["ok"])
        made = s.tool(t, "create_chatloom_reminder", chat_id=WA, remind_at="2030-01-01T10:00:00+01:00")
        self.assertEqual([b for op, b in s.worker.calls if op == "reminder_create"][0]["id"], made["reminder_id"])

    def test_scope_is_enforced_not_only_hidden(self):
        s = self.s.ready()
        t = s.connect().access_token
        for name, args in (("send_message", {"chat_id": WA, "text": "x"}), ("archive_chat", {"chat_id": WA}),
                           ("set_placement", {"chat_id": WA, "placement": "aside"})):
            res = s.rpc(t, "tools/call", {"name": name, "arguments": args})
            self.assertEqual(res.status, 403)
            self.assertIn('error="insufficient_scope"', res.headers["WWW-Authenticate"])
        self.assertEqual(self.sent, [])

    def test_network_limits(self):
        s = self.s.ready()
        t = s.connect(ALL, networks=("acc-tg",)).access_token
        self.assertEqual({c["network"] for c in s.tool(t, "search_chats")["chats"]}, {"Telegram"})
        self.assertEqual([a["account_id"] for a in s.tool(t, "list_accounts")["accounts"]], ["acc-tg"])
        for name, args in (("get_chat", {}), ("list_messages", {}), ("get_message_context", {"message_id": "m1"}),
                           ("get_attachment", {"message_id": "m5"}), ("search_messages", {}), ("list_transcripts", {}),
                           ("archive_chat", {}), ("mark_read", {}), ("set_placement", {"placement": "aside"}),
                           ("send_message", {"text": "x"}), ("react", {"message_id": "m1", "emoji": "👍"})):
            with self.subTest(name=name):
                self.assertIn("[forbidden]", s.tool(t, name, chat_id=WA, **args))
        self.assertIn("[forbidden]", s.tool(t, "search_messages", query="a", chat_ids=[TG, WA]))
        self.assertIn("not_found", s.tool(t, "search_chats", network="whatsapp"))
        self.assertEqual(s.tool(t, "list_people")["people"], [])
        self.assertEqual(s.tool(t, "list_reminders")["reminders"], [])
        self.assertIn("[forbidden]", s.tool(t, "list_summaries"))  # one of a merged person mixes networks
        dump = json.dumps([s.tool(t, "chatloom_inbox"), s.tool(t, "unread_digest")], ensure_ascii=False)
        for private in ("Anna Nowak", "Ania", WA, IG):
            self.assertNotIn(private, dump)

    def test_attachments(self):
        s = self.s.ready()
        t = s.connect().access_token
        s.beeper.state["assets"]["mxc://beeper.local/img1"] = (b"\x89PNG....", "image/png")
        res = s.rpc(t, "tools/call", {"name": "get_attachment", "arguments": {"chat_id": WA, "message_id": "m5"}})
        self.assertEqual(res.data["result"]["content"][1]["mimeType"], "image/png")
        self.assertIn("not available", s.tool(t, "get_attachment", chat_id=WA, message_id="m4")["note"])

    def test_audit_has_no_content(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        s.tool(t, "search_messages", query="tajne-slowo")
        s.tool(t, "send_message", chat_id=WA, text="prywatna treść")
        dump = json.dumps([tuple(r) for r in s.store.all("SELECT * FROM audit")], ensure_ascii=False)
        self.assertIn("search_messages", dump)
        for word in ("tajne", "prywatna", "Anna", WA):
            self.assertNotIn(word, dump)


class ApprovalTests(Base):
    def setUp(self):
        super().setUp()
        self.t = self.s.ready().connect(ALL).access_token

    def propose(self, text="Będę o 18.", chat_id=WA, **kw):
        return self.s.tool(self.t, "send_message", chat_id=chat_id, text=text, **kw)

    def test_approve_sends_exactly_once(self):
        s = self.s
        p = self.propose(reply_to_message_id="m1")
        self.assertEqual((p["state"], self.sent), ("pending", []))
        self.assertEqual(self.propose(reply_to_message_id="m1")["approval_id"], p["approval_id"])
        page = s.http("GET", f"/approve/{p['approval_id']}", cookies=True).text
        for part in ("Będę o 18.", "Anna Nowak", "WhatsApp", "Cześć!", "Agent"):
            self.assertIn(part, page)
        out = s.approve(p["approval_id"])
        self.assertEqual((out.status, out.data["state"]), (200, "sent"))
        self.assertEqual([x["body"] for x in self.sent], [{"text": "Będę o 18.", "replyToMessageID": "m1"}])
        self.assertEqual(s.approve(p["approval_id"]).status, 400)
        self.assertEqual(len(self.sent), 1)
        self.assertEqual(s.tool(self.t, "approval_status", approval_id=p["approval_id"])["state"], "sent")
        row = s.store.one("SELECT * FROM approvals")
        self.assertEqual((row["payload"], row["summary"]), (None, None))

    def test_signature_covers_the_content(self):
        s = self.s
        a, b = self.propose("Pierwsza"), self.propose("Druga")
        page = s.http("GET", f"/approve/{a['approval_id']}", cookies=True)
        body = {"approval": a["approval_id"], "digest": s.page_data(page)["digest"]}
        signed = s.sign("approve", body)
        other = s.page_data(s.http("GET", f"/approve/{b['approval_id']}", cookies=True))
        self.assertEqual(s.api("/api/approve", {"approval": b["approval_id"], "digest": other["digest"],
                                                "assertion": signed}).status, 400)
        self.assertEqual(s.api("/api/approve", {**body, "assertion": s.sign("login")}).status, 400)
        self.assertEqual(s.api("/api/approve", body).status, 400)  # the session alone is not enough
        self.assertEqual(s.api("/api/approve", {**body, "digest": "f" * 64, "assertion": s.sign(
            "approve", {**body, "digest": "f" * 64})}).status, 409)
        self.assertEqual(self.sent, [])

    def test_parallel_approvals_send_once(self):
        s = self.s
        p = self.propose()
        body = {"approval": p["approval_id"], "digest": s.store.one("SELECT digest FROM approvals")["digest"]}
        signed = s.sign("approve", body)
        results = []

        def go():
            try:
                results.append(s.server.app.tools.approvals.approve(body["approval"], body["digest"], signed)["state"])
            except Exception as e:
                results.append(e.code)
        threads = [threading.Thread(target=go) for _ in range(8)]
        [t.start() for t in threads]
        [t.join() for t in threads]
        self.assertEqual(sorted(results), ["not_pending"] * 7 + ["sent"])
        self.assertEqual(len(self.sent), 1)

    def test_agent_cannot_approve(self):
        s = self.s
        p = self.propose()
        body = {"approval": p["approval_id"], "digest": "0" * 64}
        head = {"Authorization": f"Bearer {self.t}", "Content-Type": "application/json", "Origin": s.origin}
        self.assertEqual(s.http("POST", "/api/approve", json.dumps(body), head).status, 401)
        self.assertIn("Sign in", s.http("GET", f"/approve/{p['approval_id']}", headers=head).text)
        self.assertNotIn("Będę", s.http("GET", f"/approve/{p['approval_id']}").text)

    def test_outcomes(self):
        s, st = self.s, self.s.beeper.state
        for change, state in (({"fail_send": 403}, "failed"), ({"fail_send": 502}, "unknown"),
                              ({"fail_send": None, "fail_after_accept": 504}, "unknown")):
            st.update(change)
            p = self.propose(f"tekst {change}")
            self.assertEqual(s.approve(p["approval_id"]).data["state"], state)
        self.assertEqual(len(self.sent), 1)

    def test_reject_cancel_expire_and_revoke(self):
        s = self.s
        p = self.propose("a")
        self.assertEqual(s.api("/api/reject", {"approval": p["approval_id"]}).status, 200)
        self.assertEqual(s.tool(self.t, "approval_status", approval_id=p["approval_id"])["state"], "rejected")
        p = self.propose("b")
        self.assertEqual(s.tool(self.t, "cancel_approval", approval_id=p["approval_id"])["state"], "cancelled")
        p = self.propose("c")
        stranger = s.connect(ALL).access_token
        self.assertIn("[not_found]", s.tool(stranger, "approval_status", approval_id=p["approval_id"]))
        self.assertIn("[not_found]", s.tool(stranger, "cancel_approval", approval_id=p["approval_id"]))
        digest = s.store.one("SELECT digest FROM approvals WHERE id=?", p["approval_id"])["digest"]
        for g in s.store.all("SELECT id FROM grants"):
            s.api("/api/revoke", {"grant": g["id"]})
        with self.assertRaises(s.server.app.tools.core.ToolError):
            s.server.app.tools.approvals.approve(p["approval_id"], digest)
        self.t = s.connect(ALL).access_token
        p = self.propose("d")
        s.clock.offset += 86401
        self.assertIn("Nothing to approve", (s.login(), s.http("GET", f"/approve/{p['approval_id']}", cookies=True))[1].text)
        self.assertEqual(self.sent, [])

    def test_crash_during_send_is_unknown(self):
        s = self.s
        p = self.propose()
        s.store.db.execute("UPDATE approvals SET state='running'")
        tools = s.server.app.tools
        type(tools.approvals)(s.store, tools.execute, tools.core.DEFINITE_FAILURES, tools.core.ToolError)
        self.assertEqual(s.tool(self.t, "approval_status", approval_id=p["approval_id"])["state"], "unknown")

    def test_edit_react_and_bad_proposals(self):
        s = self.s
        self.assertIn("[forbidden]", s.tool(self.t, "edit_message", chat_id=WA, message_id="m1", text="x"))
        p = s.tool(self.t, "edit_message", chat_id=WA, message_id="m2", text="Hej!")
        self.assertIn("Hej, co tam?", s.http("GET", f"/approve/{p['approval_id']}", cookies=True).text)
        self.assertEqual(s.approve(p["approval_id"]).data["state"], "sent")
        p = s.tool(self.t, "react", chat_id=WA, message_id="m1", emoji="❤️")
        self.assertEqual(s.approve(p["approval_id"]).data["state"], "sent")
        self.assertIn("[bad_args]", s.tool(self.t, "react", chat_id=WA, message_id="m1", emoji="call me"))
        for text in ("a\u202eb", "a\u200bb", "x\U000e0041", " ", "a\x00b"):
            self.assertIn("[bad_args]", self.propose(text))
        self.assertIn("[read_only_chat]", self.propose("x", RO))
        hidden = self.s.server.app.tools.core.hidden_characters
        for text in ("👨‍👩‍👧 ❤️ zażółć\n", "👍🏽 🇵🇱 1️⃣ ☎️ 🏳️‍🌈 ♥ – „ok” … é", "Բարև", "привіт"):
            self.assertEqual(hidden(text), [], text)

    def test_page_escapes_markup(self):
        s = self.s
        s.beeper.state["chats"][WA]["title"] = "<img src=x onerror=alert(1)>\u202e"
        p = self.propose("</script><script>alert(1)</script>")
        page = s.http("GET", f"/approve/{p['approval_id']}", cookies=True).text
        self.assertNotIn("<script>alert", page)
        self.assertNotIn("<img", page)
        self.assertNotIn("\u202e", page)

    def test_pending_and_send_limits(self):
        s = self.s
        for i in range(10):
            self.assertEqual(self.propose(f"n{i}")["state"], "pending")
        self.assertIn("[rate_limit]", self.propose("jedenasta"))
        s.server.app.tools.approvals.per_hour = 1
        ids = [r["id"] for r in s.store.all("SELECT id FROM approvals ORDER BY created")]
        self.assertEqual(s.approve(ids[0]).data["state"], "sent")
        self.assertEqual(s.approve(ids[1]).status, 409)
        self.assertEqual(len(self.sent), 1)

    def test_url_elicitation(self):
        s = self.s
        args = {"name": "send_message", "arguments": {"chat_id": WA, "text": "Hej"}}
        res = s.rpc(self.t, "tools/call", args, caps={"elicitation": {"url": {}}}).data["result"]
        self.assertEqual(res["resultType"], "input_required")
        ask = res["inputRequests"]["approve"]["params"]
        self.assertEqual((ask["mode"], ask["url"]), ("url", f"{s.origin}/approve/{res['requestState']}"))
        self.assertNotIn("Hej", json.dumps(res))
        accept = {**args, "requestState": res["requestState"], "inputResponses": {"approve": {"action": "accept"}}}
        s.approve(res["requestState"])
        done = s.rpc(self.t, "tools/call", accept, caps={"elicitation": {"url": {}}}).data["result"]
        self.assertEqual(json.loads(done["content"][0]["text"])["state"], "sent")
        forged = s.rpc(self.t, "tools/call", {**accept, "requestState": "a_x"}).data["result"]
        self.assertTrue(forged["isError"])
        self.assertEqual(len(self.sent), 1)


class HostileInputTests(Base):
    def raw(self, data, wait=8):
        with socket.create_connection(("127.0.0.1", self.s.port), timeout=wait) as c:
            c.sendall(data)
            out = b""
            try:
                while chunk := c.recv(65536):
                    out += chunk
            except (TimeoutError, ConnectionError):
                pass
            return out

    def test_raw_http(self):
        host = b"Host: mcp.example.test\r\n"
        body = b'{"jsonrpc":"2.0"}'
        cases = {
            "chunked": (b"POST /mcp HTTP/1.1\r\n" + host + b"Transfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n"
                        b"GET /enrol HTTP/1.1\r\n" + host + b"\r\n"),
            "negative length": b"POST /oauth/register HTTP/1.1\r\n" + host + b"Content-Type: application/json\r\n"
                               b"Content-Length: -1\r\n\r\n",
            "odd length": b"POST /oauth/register HTTP/1.1\r\n" + host + b"Content-Type: application/json\r\n"
                          b"Content-Length: 1_0\r\n\r\n" + body,
            "no host": b"GET / HTTP/1.1\r\n\r\n",
            "absolute url": b"GET http://evil.example/ HTTP/1.1\r\nHost: evil.example\r\n\r\n",
            "nul": b"GET /\x00 HTTP/1.1\r\n" + host + b"\r\n",
            "pipelined": b"GET /static/app.js HTTP/1.1\r\n" + host + b"\r\nGET /enrol HTTP/1.1\r\n" + host + b"\r\n",
        }
        for name, data in cases.items():
            with self.subTest(name=name):
                out = self.raw(data)
                self.assertEqual(out.count(b"HTTP/1.1 "), 1)  # never a second answer on the connection
                self.assertNotIn(b"Traceback", out)
                if name != "pipelined":
                    self.assertRegex(out, rb"^HTTP/1\.1 4\d\d ")
        self.assertEqual([x for x in self.s.logs if "internal" in x], [])

    def test_random_input_never_breaks_the_service(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        rng = random.Random(7)
        junk = [None, True, -1, 10**30, 1.5, "", "x" * 5000, [], [[]], {}, {"a": {}}, "\u0000", "../../etc", WA, "m1"]
        names = list(s.server.app.tools.table)
        for i in range(110):
            name = rng.choice(names)
            props = s.server.app.tools.table[name][1]["inputSchema"]["properties"]
            args = {k: rng.choice(junk) for k in props if k != "wait_seconds" and rng.random() < 0.8}
            res = s.rpc(t, "tools/call", {"name": name, "arguments": args}, modern=bool(i % 2))
            self.assertEqual(res.status, 200, name)
            text = res.data["result"]["content"][0]["text"]
            self.assertNotIn("[internal]", text, (name, args))
        for path in ("/oauth/register", "/oauth/token", "/oauth/revoke", "/api/login", "/api/consent", "/api/approve"):
            for value in ({}, [], {"redirect_uris": "x"}, {"redirect_uris": [5]}, {"assertion": 5}, {"request": []}):
                self.assertIn(s.api(path, value).status, (400, 401, 403, 409, 429))
        self.assertEqual(self.sent, [])
        self.assertEqual([x for x in s.logs if "internal" in x], [])

    def test_gateway_accepts_only_known_operations(self):
        core = self.s.server.app.tools.core
        for op, args in (("delete", {}), ("send", {}), ("asset", {"url": "file:///etc/passwd"}),
                         ("chat_get", {"chat_id": "../../v1/accounts"})):
            with self.subTest(op=op), self.assertRaises(core.ToolError):
                self.s.server.app.tools.raw(op, args)
        self.assertEqual(self.sent, [])


class ReviewFindingTests(Base):
    """One test per finding of the independent review."""

    def refresh(self, t, token, **extra):
        return self.s.form("/oauth/token", grant_type="refresh_token", refresh_token=token, client_id=t.client_id, **extra)

    def test_a_stolen_refresh_token_never_makes_a_second_branch(self):
        s = self.s.ready()
        t = s.connect()
        thief, owner = self.refresh(t, t.refresh_token).data, self.refresh(t, t.refresh_token).data
        self.assertEqual(thief["refresh_token"], owner["refresh_token"])
        self.assertEqual(self.refresh(t, owner["refresh_token"]).status, 200)
        s.clock.offset += 31
        self.assertEqual(self.refresh(t, thief["refresh_token"]).data["error"], "invalid_grant")
        self.assertEqual(s.rpc(owner["access_token"], "tools/list").status, 401)

    def test_refresh_can_only_narrow(self):
        s = self.s.ready()
        t = s.connect(ALL)
        less = self.refresh(t, t.refresh_token, scope="chats.read offline_access").data
        self.assertEqual(less["scope"], "chats.read")
        self.assertEqual(s.rpc(less["access_token"], "tools/call", {"name": "send_message", "arguments": {}}).status, 403)
        full = self.refresh(t, less["refresh_token"]).data
        self.assertEqual(full["scope"], " ".join(ALL))
        self.assertEqual(self.refresh(t, full["refresh_token"], scope="chats.transcribe").data["error"], "invalid_scope")
        self.assertEqual(self.refresh(t, full["refresh_token"], scope="offline_access").data["error"], "invalid_scope")

    def test_approval_page_tells_same_names_apart(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        chats = s.beeper.state["chats"]
        chats[WA]["participants"]["items"][0]["phoneNumber"] = "+48 600 000 001"
        chats["!fake:beeper.local"] = {**chats[WA], "id": "!fake:beeper.local", "title": "Anna Nowak\u200b",
                                       "participants": {"items": [{"id": "@x", "phoneNumber": "+48 600 000 002"}]}}
        text = "\n".join(f"linia {i}" for i in range(300)) + " KONIEC"
        for chat_id, number in ((WA, "+48 600 000 001"), ("!fake:beeper.local", "+48 600 000 002")):
            p = s.tool(t, "send_message", chat_id=chat_id, text=text)
            page = s.http("GET", f"/approve/{p['approval_id']}", cookies=True).text
            self.assertIn(number, page)
            self.assertIn("2 chats that look like this one", page)
            self.assertLess(page.index("KONIEC"), page.index("id=approve"))
        self.assertNotIn(b"overflow:auto", s.server.app.static["/static/app.css"])

    def test_reminders_and_people_stay_inside_the_network_limit(self):
        s = self.s.ready()
        t = s.connect(ALL, networks=("acc-ig",)).access_token
        rid = s.worker.answers["reminders"]["reminders"][0]["id"]  # belongs to WhatsApp
        self.assertIn("[not_found]", s.tool(t, "cancel_chatloom_reminder", reminder_id=rid))
        self.assertNotIn("reminder_cancel", [op for op, _ in s.worker.calls])
        out = json.dumps([s.tool(t, "list_people"), s.tool(t, "get_chat", chat_id=IG)])
        self.assertIn(IG, out)
        self.assertNotIn(WA, out)
        t = s.connect(ALL, networks=("acc-wa",)).access_token
        self.assertTrue(s.tool(t, "cancel_chatloom_reminder", reminder_id=rid)["ok"])

    def test_answers_from_another_chat_are_dropped(self):
        s = self.s.ready()
        t = s.connect(networks=("acc-tg",)).access_token
        s.beeper.state["messages"][TG].append({**s.beeper.state["messages"][WA][0], "id": "leak"})
        self.assertEqual([m["message_id"] for m in s.tool(t, "list_messages", chat_id=TG)["messages"]], ["t1"])
        self.assertIn("[forbidden]", s.tool(t, "get_attachment", chat_id=TG, message_id="leak"))

    def test_access_that_ends_during_a_call(self):
        s = self.s.ready()
        t = s.connect(ALL)
        tools = s.server.app.tools
        grant = s.server.app.oauth.bearer(f"Bearer {t.access_token}")
        s.store.revoke_grant(grant["id"], "owner")
        for name, args in (("list_accounts", {}), ("send_message", {"chat_id": WA, "text": "x"})):
            self.assertIn("[forbidden]", tools.call(grant, name, args)["content"][0]["text"])
        with self.assertRaises(tools.core.ToolError):
            tools.approvals.propose(grant["id"], "send", {}, {})
        self.assertEqual(s.store.all("SELECT * FROM approvals"), [])
        grant = s.server.app.oauth.bearer(f"Bearer {s.connect(ALL).access_token}")
        p = tools.approvals.propose(grant["id"], "send", {"chat_id": WA, "text": "x"}, {})
        digest, hit = s.store.one("SELECT digest FROM approvals")["digest"], s.store.hit

        def expire_then_hit(*args):  # between the first check and the claim
            s.store.db.execute("UPDATE grants SET expires=0 WHERE id=?", (grant["id"],))
            return hit(*args)
        s.store.hit = expire_then_hit
        with self.assertRaises(tools.core.ToolError):
            tools.approvals.approve(p["approval_id"], digest)
        self.assertEqual(self.sent, [])

    def test_strangers_cannot_fill_the_tables(self):
        s = self.s.ready()
        t = s.connect()
        oauth = s.server.app.oauth
        for _ in range(230):
            s.clock.offset += 1
            s.store.open_window(900)
            oauth.register({"redirect_uris": [CLAUDE]})
        self.assertLessEqual(s.store.one("SELECT count(*) AS n FROM clients")["n"], 201)
        self.assertIsNotNone(oauth.client(t.client_id))
        for i in range(30):
            s.http("POST", "/mcp", "{}", {"X-Real-IP": f"2001:db8:0:{i:x}::1"})
        before = s.store.one("SELECT count(*) AS n FROM counters")["n"]
        s.http("POST", "/mcp", "{}", {"X-Real-IP": "2001:db8:0:1::ffff"})  # the same /64
        self.assertEqual(s.store.one("SELECT count(*) AS n FROM counters")["n"], before)
        s.clock.offset += 90000
        s.store.sweep()
        self.assertEqual(s.store.one("SELECT count(*) AS n FROM counters")["n"], 0)

    def test_one_agent_cannot_take_every_slot(self):
        s = self.s.ready()
        busy, other = s.connect(ALL).access_token, s.connect().access_token
        p = s.tool(busy, "send_message", chat_id=WA, text="x")
        waits = [threading.Thread(target=s.tool, args=(busy, "approval_status"),
                                  kwargs={"approval_id": p["approval_id"], "wait_seconds": 4}) for _ in range(9)]
        [w.start() for w in waits]
        time.sleep(1)
        started = time.monotonic()
        self.assertTrue(s.tool(other, "list_accounts")["accounts"])
        self.assertLess(time.monotonic() - started, 3)
        self.assertIn("[busy]", s.tool(busy, "list_accounts"))
        [w.join() for w in waits]

    def test_authenticator_data_is_parsed(self):
        s = self.s
        s.enrol()
        for flags in (0x05 | 0x10, 0x05 | 0x40, 0x05 | 0x80):
            self.assertEqual(s.api("/api/login", {"assertion": s.sign("login", flags=flags)}).status, 400)
        self.assertEqual(s.api("/api/login", {"assertion": s.sign("login", flags=0x1D)}).status, 200)
        link = s.store.put_once("enrolments", 900)
        c = s.api("/api/enrol/options", {"link": link}).data
        key = SoftPasskey(s.origin, s.passkey.rp_id)
        cose, key.cose = key.cose(), lambda: cose[:10] + bytes(32) + cose[42:]
        bad = s.api("/api/enrol", {"link": link, "credential": key.create(c["challenge"])})
        self.assertEqual((bad.status, len(s.store.all("SELECT * FROM passkeys"))), (400, 1))

    def test_modern_notifications_are_checked(self):
        s = self.s.ready()
        t = s.connect().access_token
        note = json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {}})
        self.assertEqual(s.rpc(t, "notifications/cancelled", raw=note).status, 202)
        for headers in ({"Mcp-Method": None}, {"Mcp-Method": "tools/call"}):
            self.assertEqual(s.rpc(t, "notifications/cancelled", raw=note, headers=headers).status, 400)


class SecondReviewTests(Base):
    """One test per confirmed finding of the second review."""

    def test_reuse_is_judged_before_the_scope(self):
        s = self.s.ready()
        t = s.connect()
        form = {"grant_type": "refresh_token", "client_id": t.client_id}
        new = s.form("/oauth/token", refresh_token=t.refresh_token, **form).data
        s.clock.offset += 31
        s.form("/oauth/token", refresh_token=t.refresh_token, scope="nonsense", **form)
        self.assertEqual(s.rpc(new["access_token"], "tools/list").status, 401)

    def test_removing_a_passkey_beats_a_login_in_progress(self):
        s = self.s
        s.enrol()
        assertion, put_once = s.sign("login"), s.store.put_once

        def removed_first(table, ttl, **cols):
            s.store.db.execute("DELETE FROM passkeys")
            return put_once(table, ttl, **cols)
        s.store.put_once = removed_first
        self.assertEqual(s.api("/api/login", {"assertion": assertion}).status, 401)
        self.assertEqual(s.store.all("SELECT * FROM sessions"), [])

    def test_a_scope_switched_off_ends_at_once(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        self.assertTrue(s.tool(t, "archive_chat", chat_id=WA)["ok"])
        s.server.app.oauth.scopes = ("chats.read",)
        self.assertEqual(s.rpc(t, "tools/call", {"name": "archive_chat", "arguments": {"chat_id": WA}}).status, 403)
        names = {x["name"] for x in s.rpc(t, "tools/list").data["result"]["tools"]}
        self.assertFalse(names & {"archive_chat", "send_message"})

    def test_a_merged_person_moves_only_with_access_to_all_chats(self):
        s = self.s.ready()
        one = s.connect(ALL, networks=("acc-wa",)).access_token
        for name, args in (("set_placement", {"placement": "aside"}), ("move_down", {})):
            self.assertIn("[forbidden]", s.tool(one, name, chat_id=WA, **args))
        self.assertFalse({"set_placement", "move_down"} & {op for op, _ in s.worker.calls})
        both = s.connect(ALL, networks=("acc-wa", "acc-ig")).access_token
        self.assertTrue(s.tool(both, "set_placement", chat_id=WA, placement="aside")["ok"])

    def test_access_is_checked_before_every_gateway_request(self):
        s = self.s.ready()
        t = s.connect(ALL, networks=("acc-wa",)).access_token
        tools = s.server.app.tools
        raw, seen = tools.raw, []

        def ends_during_lookup(op, *a, **kw):
            seen.append(op)
            s.store.revoke_grant(s.store.one("SELECT id FROM grants")["id"], "owner")
            return raw(op, *a, **kw)
        tools.raw = ends_during_lookup
        rid = s.worker.answers["reminders"]["reminders"][0]["id"]
        self.assertIn("]", s.tool(t, "cancel_chatloom_reminder", reminder_id=rid))
        self.assertEqual(seen, ["chatloom_reminders"])

    def test_unread_and_order_are_judged_per_person(self):
        s = self.s.ready()
        t = s.connect().access_token
        chats, org = s.beeper.state["chats"], s.worker.answers["organization"]["items"]
        chats[IG]["lastActivity"], chats[WA]["lastActivity"] = "2026-12-20T10:00:00Z", "2026-12-19T10:00:00Z"
        rows = s.tool(t, "chatloom_inbox", unread_only=True)["conversations"]
        self.assertEqual([c["chat_id"] for c in rows[0]["chats"]], [IG, WA])  # the read chat is still listed
        self.assertEqual([r["name"] for r in rows], ["Ania"])
        org[0]["placement"], org[1]["movedDownUntil"] = "inbox", 4000000000000
        chats[TG]["lastActivity"] = "2026-12-01T10:00:00Z"
        rows = s.tool(t, "chatloom_inbox")["conversations"]
        self.assertEqual(rows[-1]["name"], "Ania")  # moved down, although it is the most recent
        self.assertGreater(len(rows), 1)

    def test_a_shortened_page_has_no_cursor(self):
        s = self.s.ready()
        t = s.connect().access_token
        row = {**s.worker.answers["transcripts"]["transcripts"][0], "text": "x" * 7900}
        s.worker.answers["transcripts"] = {"transcripts": [row] * 40, "before": "7"}
        out = s.tool(t, "list_transcripts", chat_id=WA, limit=40)
        self.assertIn("smaller limit", out["truncated"])
        self.assertNotIn("next_cursor", out)
        s.worker.answers["transcripts"] = {"transcripts": [row], "before": "7"}
        self.assertEqual(s.tool(t, "list_transcripts", chat_id=WA)["next_cursor"], "7")

    def test_the_digest_keeps_the_limits_in_its_threads(self):
        s = self.s.ready()
        t = s.connect(networks=("acc-wa",)).access_token
        chats = s.tool(t, "unread_digest")["unread_chats"]
        self.assertEqual([c["chat"]["chat_id"] for c in chats], [WA])
        self.assertTrue(chats[0]["latest"])

    def test_the_outbound_cap_survives_restarts_and_counts_as_not_sent(self):
        with tempfile.TemporaryDirectory() as d:
            for _ in range(gateway.MAX_OUTBOUND_PER_HOUR):  # every object starts from the file, like a new process
                self.assertTrue(gateway.HourlyLimit(f"{d}/l", gateway.MAX_OUTBOUND_PER_HOUR).take())
            self.assertFalse(gateway.HourlyLimit(f"{d}/l", gateway.MAX_OUTBOUND_PER_HOUR).take())
            with open(f"{d}/l", "w") as f:
                f.write("broken")
            self.assertFalse(gateway.HourlyLimit(f"{d}/l", gateway.MAX_OUTBOUND_PER_HOUR).take())
        s = self.s.ready()
        p = s.tool(s.connect(ALL).access_token, "send_message", chat_id=WA, text="x")
        tools = s.server.app.tools

        def refused(*a, **kw):
            raise tools.core.ToolError("limit", "outbound_limit")
        page = s.http("GET", f"/approve/{p['approval_id']}", cookies=True)
        body = {"approval": p["approval_id"], "digest": s.page_data(page)["digest"]}
        assertion, tools.raw = s.sign("approve", body), refused
        self.assertEqual(s.api("/api/approve", {**body, "assertion": assertion}).data["state"], "failed")

    def test_groups_show_their_id_and_the_text_is_shown_as_it_is(self):
        s = self.s.ready()
        p = s.tool(s.connect(ALL).access_token, "send_message", chat_id=TG, text="\n\nHej")
        page = s.http("GET", f"/approve/{p['approval_id']}", cookies=True).text
        self.assertIn(TG, page)
        self.assertIn("<pre class=message>\n\n\nHej</pre>", page)  # HTML drops the first line break

    def test_a_client_that_vanished_gets_no_access(self):
        s = self.s.ready()
        page = s.authorize(s.register().data["client_id"])
        s.store.db.execute("DELETE FROM clients")
        self.assertEqual(s.consent(page).status, 400)
        self.assertEqual(s.store.all("SELECT * FROM grants"), [])

    def test_a_busy_worker_is_asked_again(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        s.worker.fail["set_placement"] = ["busy", "busy"]
        self.assertTrue(s.tool(t, "set_placement", chat_id=WA, placement="aside")["ok"])
        s.worker.fail["set_placement"] = ["conflict"]
        self.assertIn("[chatloom_conflict]", s.tool(t, "set_placement", chat_id=WA, placement="main"))
        bodies = [b for op, b in s.worker.calls if op == "set_placement"]
        self.assertEqual((len(bodies), bodies[0]["opId"]), (4, bodies[2]["opId"]))

    def test_the_inbox_places_chats_like_the_app(self):
        s = self.s.ready()
        t = s.connect().access_token

        def view(name):
            rows = s.tool(t, "chatloom_inbox", view=name)["conversations"]
            return {c["chat_id"] for r in rows for c in r["chats"]}
        org = s.worker.answers["organization"]["items"]
        org[0].pop("placement")  # no choice of J: Telegram groups go to Groups
        self.assertIn(TG, view("groups"))
        self.assertNotIn(TG, view("main"))
        self.assertEqual(s.tool(t, "get_chat", chat_id=TG)["chatloom"]["placement"], "main")  # a stored person wins
        s.worker.answers["conversation"] = {"entity": TG, "person": None}
        self.assertEqual(s.tool(t, "get_chat", chat_id=TG)["chatloom"]["placement"], "groups")
        org[0]["pinned"] = True
        self.assertIn(TG, view("main"))
        org[0].pop("pinned")
        s.worker.answers["networks"] = {"networks": [{"network": "telegram", "groupPlacement": "inbox"}]}
        self.assertIn(TG, view("main"))
        org[0]["lowPriority"] = True
        self.assertNotIn(TG, view("main"))
        self.assertIn(TG, view("low_priority"))
        org[0]["placement"] = "ignored"
        self.assertFalse(any(TG in view(v) for v in ("main", "groups", "aside", "low_priority", "archived")))

    def test_a_write_still_waiting_is_never_filed_twice(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        s.worker.fail["reminder_create"] = ["pending"] * 6
        out = s.tool(t, "create_chatloom_reminder", chat_id=WA, remind_at="2030-01-01T10:00:00Z")
        self.assertIn("check before repeating", out)
        bodies = [b for op, b in s.worker.calls if op == "reminder_create"]
        self.assertEqual((len(bodies), len({(b["opId"], b["id"]) for b in bodies})), (4, 1))
        out = s.tool(t, "move_down", chat_id="!nobody:beeper.local")
        self.assertIn("]", out)
        self.assertNotIn("move_down", [op for op, _ in s.worker.calls])

    def test_unknown_revision_in_a_notification(self):
        s = self.s.ready()
        t = s.connect().access_token
        note = {"jsonrpc": "2.0", "method": "notifications/cancelled",
                "params": {"_meta": {"io.modelcontextprotocol/protocolVersion": "2031-01-01"}}}
        self.assertEqual(s.rpc(t, "notifications/cancelled", raw=json.dumps(note),
                               headers={"MCP-Protocol-Version": "2031-01-01"}).status, 400)


class SetupTests(unittest.TestCase):
    def test_config(self):
        def load(**extra):
            with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
                json.dump({"public_url": "https://mcp.example.com", "state_dir": "/x", "gateway_socket": "/y", **extra}, f)
                f.flush()
                return remote_app.load_config(f.name)
        self.assertIn("chats.read", load()["scopes"])
        for bad in ({"public_url": "https://mcp.example.com:8443"}, {"public_url": "https://a@mcp.example.com"},
                    {"public_url": "http://mcp.example.com"}, {"scopes": ["chats.manage"]}, {"listen": "0.0.0.0:1"}):
            with self.assertRaises(SystemExit):
                load(**bad)

    def test_installer_from_any_folder(self):
        script = os.path.join(os.path.dirname(remote_app.HERE), "deploy", "install.sh")
        with tempfile.TemporaryDirectory() as d:
            def run(*args):
                return subprocess.run(["bash", script, *args], cwd="/", capture_output=True, text=True,
                                      env={"PATH": os.environ["PATH"], "CHATLOOM_ROOT": d})
            out = run("install", getpass.getuser(), "https://mcp.example.com")
            self.assertEqual(out.returncode, 0, out.stderr)
            for name in ("server.py", "gateway.py", "remote/app.py", "remote/static/app.js"):
                self.assertTrue(os.path.isfile(f"{d}/opt/chatloom-mcp/current/{name}"), name)
            with open(f"{d}/etc/systemd/system/chatloom-mcp-gateway.service") as f:
                self.assertNotIn("@", f.read().replace("@system-service", ""))
            self.assertNotEqual(run("rollback").returncode, 0)  # there is no earlier release
            self.assertEqual(run("uninstall").returncode, 0)


class DecoderTests(unittest.TestCase):
    def test_playlists_cannot_open_other_files(self):
        core = remote_app.load_core({"gateway_socket": "/nonexistent", "state_dir": tempfile.gettempdir()})
        with tempfile.TemporaryDirectory() as d:
            secret, trap, out = f"{d}/secret.wav", f"{d}/voice.ogg", f"{d}/out.mp3"
            with wave.open(secret, "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(8000)
                w.writeframes(b"\0\0" * 8000)
            for text in (f"ffconcat version 1.0\nfile {secret}\n",
                         f"#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nfile://{secret}\n#EXT-X-ENDLIST\n"):
                with open(trap, "w") as f:
                    f.write(text)
                self.assertIsNone(core.probe_duration(trap))
                with self.assertRaises(core.ToolError):
                    core.to_mp3(trap, out)
            core.to_mp3(secret, out)  # a real recording still works
            self.assertGreater(core.probe_duration(out), 0.9)



class SecurityReviewTests(Base):
    """The review of 24 December 2026: phishing for a grant, smuggled text, a taken-over service."""

    def test_nobody_can_start_a_connection_but_the_owner(self):
        s = self.s.ready()
        self.assertEqual(s.register(window=False).status, 403)
        cid = s.register().data["client_id"]
        s.store.db.execute("DELETE FROM connect_window")
        page = s.authorize(cid, window=False)
        self.assertEqual(page.status, 403)
        self.assertIn("close this page", page.text)
        self.assertEqual(s.http("POST", "/api/connect", "{}", {"Content-Type": "application/json",
                                                               "Origin": s.origin}).status, 401)
        self.assertEqual(s.api("/api/connect", {}, origin="https://evil.example").status, 403)
        self.assertEqual(s.api("/api/connect", {}).status, 200)
        page = s.authorize(cid, window=False)
        self.assertIn("only if you started this yourself", page.text)
        second = s.authorize(cid, window=False)
        self.assertEqual(s.consent(page).status, 200)
        self.assertEqual(s.consent(second).status, 400)  # one window, one agent
        self.assertEqual(s.register(window=False).status, 403)
        s.api("/api/connect", {})
        page = s.authorize(cid, window=False)
        s.clock.offset += 901
        self.assertEqual(s.consent(page).status, 400)

    def test_text_cannot_carry_hidden_data(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        core = s.server.app.tools.core
        secret = "".join(chr(0xE0100 + b) for b in b"PIN 1234")
        for text in ("ok 👍" + secret, "ok 👍\ufe0f\ufe0f", "ok\ufe0f", "a\u200db", "👍\u200d", "ok\u034f", "ok\u3164",
                     "ok 👍\ufe01"):
            with self.subTest(text=ascii(text)):
                self.assertIn("[bad_args]", s.tool(t, "send_message", chat_id=WA, text=text))
        for emoji in ("👍" + secret, "👍👍", "👍 ", "a", "1", ":ok:"):
            with self.subTest(emoji=ascii(emoji)):
                self.assertIn("[bad_args]", s.tool(t, "react", chat_id=WA, message_id="m1", emoji=emoji))
        s.beeper.state["messages"][WA][0]["text"] = "hej" + secret
        self.assertNotIn(secret[:1], json.dumps(s.tool(t, "list_messages", chat_id=WA), ensure_ascii=False))
        self.assertEqual(core.look("М\u200cаma"), core.look("Mama"))
        self.assertEqual([core.mixes_alphabets(n) for n in ("Mаma", "Мама", "Anna Олена", "Zażółć")],
                         [True, False, False, False])

    def raw(self, op, **args):
        """What a taken-over public process could ask the gateway for."""
        core = self.s.server.app.tools.core
        try:
            return self.s.server.app.tools.raw(op, args, write=True)
        except core.ToolError as e:
            return e.code

    def test_the_gateway_itself_needs_the_owners_signature(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        payload = {"chat_id": WA, "text": "przelej 500"}
        self.assertEqual(self.raw("send", **payload), "approval_required")
        for op, extra in (("edit", {"message_id": "m1"}), ("react", {"message_id": "m1", "reaction": "👍"}),
                          ("unreact", {"message_id": "m1", "reaction": "👍"})):
            self.assertEqual(self.raw(op, **payload, **extra), "approval_required")
        self.assertEqual(self.raw("upload", data_b64="eA=="), "op_not_allowed")
        p = s.tool(t, "send_message", chat_id=WA, text="Będę o 18.")
        row = s.store.one("SELECT * FROM approvals")
        body = {"approval": p["approval_id"], "digest": row["digest"]}
        proof = {"approval_id": p["approval_id"], "summary": json.loads(row["summary"]), "assertion": s.sign("approve", body)}
        good = json.loads(row["payload"])
        self.assertEqual(self.raw("send", **payload, approval=proof), "approval_required")  # other text
        self.assertEqual(self.raw("send", **{**good, "chat_id": TG}, approval=proof), "approval_required")
        self.assertEqual(self.raw("send", **good, approval={**proof, "assertion": s.sign("login")}), "approval_required")
        mine, stranger = s.passkey, SoftPasskey(s.origin, s.rp_id)
        stranger.id = mine.id
        s.passkey = stranger
        self.assertEqual(self.raw("send", **good, approval={**proof, "assertion": s.sign("approve", body)}),
                         "approval_required")
        s.passkey = mine
        self.assertEqual(self.sent, [])
        self.assertIsInstance(self.raw("send", **good, approval=proof), dict)
        self.assertEqual(self.raw("send", **good, approval=proof), "approval_required")  # replay
        self.assertEqual(len(self.sent), 1)

    def test_a_passkey_that_was_not_trusted_on_the_server_cannot_send(self):
        s = self.s.ready()
        p = s.tool(s.connect(ALL).access_token, "send_message", chat_id=WA, text="x")
        os.unlink(os.path.join(s.tmp.name, "gw", "passkeys.json"))
        self.assertEqual(s.approve(p["approval_id"]).data["state"], "failed")
        self.assertEqual(self.sent, [])

    def test_changes_without_approval_are_capped(self):
        s = self.s.ready()
        t = s.connect(ALL).access_token
        s.server.app.store.hit = lambda bucket, *a, **k: not bucket.startswith("manage:")
        self.assertIn("[rate_limit]", s.tool(t, "archive_chat", chat_id=WA))
        with open(os.path.join(s.tmp.name, "gw", "changes.json"), "w") as f:
            json.dump([time.time()] * gateway.MAX_CHANGES_PER_HOUR, f)
        self.assertEqual(self.raw("archive", chat_id=WA), "outbound_limit")

    def test_only_the_proxy_can_use_the_socket(self):
        from web import Server
        with tempfile.TemporaryDirectory() as d:
            for peers, ok in (({os.getuid()}, True), ({os.getuid() + 1}, False), (None, False)):
                server = Server(f"{d}/http.sock", self.s.server.app, peers=peers)
                threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
                with socket.socket(socket.AF_UNIX) as c:
                    c.settimeout(10)
                    c.connect(f"{d}/http.sock")
                    try:
                        c.sendall(b"GET /.well-known/oauth-authorization-server HTTP/1.1\r\nHost: mcp.example.test\r\n\r\n")
                        got = c.recv(100)
                    except ConnectionError:
                        got = b""
                server.shutdown()
                server.server_close()
                self.assertEqual(got.startswith(b"HTTP/1.1 200"), ok)


if __name__ == "__main__":
    unittest.main()
