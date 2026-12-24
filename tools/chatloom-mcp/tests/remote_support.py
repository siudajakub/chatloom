"""Helpers for the remote MCP tests: a software passkey, a fake worker and a running service."""
from __future__ import annotations

import base64
import hashlib
import http.client
import json
import os
import secrets
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler
from types import SimpleNamespace

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path[:0] = [os.path.join(ROOT, "remote"), HERE]
sys.path.append(ROOT)  # gateway.py

import app as remote_app  # noqa: E402
import mock_beeper  # noqa: E402
from cryptography.hazmat.primitives import hashes  # noqa: E402
from cryptography.hazmat.primitives.asymmetric import ec  # noqa: E402
from store import Store  # noqa: E402

CLAUDE = "https://claude.ai/api/mcp/auth_callback"


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64u(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


class SoftPasskey:
    def __init__(self, origin: str, rp_id: str):
        self.key, self.id, self.count = ec.generate_private_key(ec.SECP256R1()), secrets.token_bytes(16), 0
        self.origin, self.rp_id = origin, rp_id

    def _client(self, kind, challenge, origin=None):
        return json.dumps({"type": kind, "challenge": challenge, "origin": origin or self.origin,
                           "crossOrigin": False}).encode()

    def _auth(self, flags, extra=b"", rp_id=None):
        self.count += 1
        return hashlib.sha256((rp_id or self.rp_id).encode()).digest() + bytes([flags]) \
            + self.count.to_bytes(4, "big") + extra

    def cose(self):
        n = self.key.public_key().public_numbers()
        return bytes.fromhex("a5010203262001215820") + n.x.to_bytes(32, "big") + bytes.fromhex("225820") \
            + n.y.to_bytes(32, "big")

    def create(self, challenge):
        auth = self._auth(0x45, b"\0" * 16 + len(self.id).to_bytes(2, "big") + self.id + self.cose())
        return {"id": b64u(self.id), "clientDataJSON": b64u(self._client("webauthn.create", challenge)),
                "authenticatorData": b64u(auth)}

    def get(self, challenge, flags=0x05, origin=None, rp_id=None, key=None):
        client, auth = self._client("webauthn.get", challenge, origin), self._auth(flags, rp_id=rp_id)
        sig = (key or self.key).sign(auth + hashlib.sha256(client).digest(), ec.ECDSA(hashes.SHA256()))
        return {"id": b64u(self.id), "clientDataJSON": b64u(client), "authenticatorData": b64u(auth),
                "signature": b64u(sig)}


class FakeWorker(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def __init__(self, path):
        self.calls, self.fail, self.answers = [], {}, {
            "organization": {"items": [{"entity": "!tg1:beeper.local", "placement": "aside"},
                                       {"entity": "person:p1", "placement": "inbox", "nickname": "Ania",
                                        "movedDownUntil": 1000000000001}], "after": None},
            "people": {"people": [{"id": "p1", "name": "Anna", "defaultRoomId": "!wa1:beeper.local",
                                   "roomIds": ["!wa1:beeper.local", "!ig1:beeper.local"]}], "after": None},
            "conversation": {"entity": "person:p1", "placement": "inbox", "person": {
                "id": "p1", "name": "Anna", "roomIds": ["!wa1:beeper.local", "!ig1:beeper.local"]}},
            "transcripts": {"transcripts": [{"roomId": "!wa1:beeper.local", "eventId": "$e", "state": "done",
                                             "text": "Cześć, oddzwoń", "gist": "Prosi o telefon", "durationMs": 2100,
                                             "sentAt": 1797757380000}], "before": None},
            "summaries": {"summaries": [{"id": "s", "roomId": "!tg1:beeper.local", "kind": "summary",
                                         "state": "done", "text": "Piątek"}]},
            "reminders": {"reminders": [{"id": "11111111-1111-4111-8111-111111111111", "roomId": "!wa1:beeper.local",
                                         "dueAt": 4000000000000, "revision": 1}]},
            "scheduled": {"scheduled": [{"id": "x", "roomId": "!tg1:beeper.local", "dueAt": 4000000000000,
                                         "text": "Hej", "state": "waiting"}], "sendsEnabled": False}}

        outer = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def address_string(self):
                return "unix"

            def do_POST(self):
                op = self.path.removeprefix("/v1/")
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                outer.calls.append((op, body))
                errors = outer.fail.get(op) or []
                out = {"ok": False, "error": errors.pop(0)} if errors else \
                    {"ok": True, "result": outer.answers.get(op, {"revision": 2, "changed": True, "duplicate": False})}
                raw = json.dumps(out).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        super().__init__(path, H)


class Clock:
    def __init__(self):
        self.offset = 0.0

    def __call__(self):
        return time.time() + self.offset


class Service:
    """The real HTTP server, gateway daemon and store; only Beeper and the worker are fake."""

    def __init__(self, fetch=None, **config):
        self.tmp = tempfile.TemporaryDirectory(prefix="chatloom-remote-")
        d = self.tmp.name
        self.beeper = mock_beeper.MockBeeper().__enter__()
        server_json = os.path.join(d, "server.json")
        with open(server_json, "w") as f:
            json.dump({"auth": {"accessToken": mock_beeper.TOKEN}}, f)
        self.worker = FakeWorker(os.path.join(d, "w.sock"))
        threading.Thread(target=self.worker.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        sock = os.path.join(d, "g.sock")
        self.gateway = subprocess.Popen(
            [sys.executable, os.path.join(ROOT, "gateway.py"), "--serve", sock, "--allow-uid", str(os.getuid()),
             "--state-dir", os.path.join(d, "gw")],
            env={"PATH": os.environ["PATH"], "CHATLOOM_GW_SERVER_JSON": server_json,
                 "CHATLOOM_GW_BASE": self.beeper.base,
                 "CHATLOOM_GW_WORKER_SOCKET": os.path.join(d, "w.sock")})
        for _ in range(200):
            if os.path.exists(sock):
                break
            if self.gateway.poll() is not None:
                raise RuntimeError("the gateway did not start")
            time.sleep(0.05)
        self.clock = Clock()
        cfg = {"public_url": "https://mcp.example.test", "state_dir": d, "gateway_socket": sock,
               "address": ("127.0.0.1", 0), "rp_id": "mcp.example.test",
               "callbacks": remote_app.CALLBACKS, "scopes": [s for s in remote_app.SCOPES if
                                                                       s != "chats.transcribe"], **config}
        self.origin = cfg["public_url"]
        self.host = urllib.parse.urlsplit(self.origin).netloc
        self.store = Store(os.path.join(d, "remote.sqlite"), self.clock)
        self.server = remote_app.build(cfg, self.store, fetch)
        self.logs = []
        self.server.app.log = self.logs.append
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.rp_id = cfg["rp_id"]
        self.passkey = SoftPasskey(self.origin, self.rp_id)
        self.cookies: dict[str, str] = {}

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.worker.shutdown()
        self.worker.server_close()
        self.gateway.terminate()
        self.gateway.wait(5)
        self.beeper.__exit__()
        self.store.db.close()
        self.tmp.cleanup()

    # -------------------------------------------------------------- HTTP

    def http(self, method, path, body=None, headers=None, cookies=False, host=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=40)
        head = {"Host": host or self.host, **(headers or {})}
        if cookies and self.cookies:
            head["Cookie"] = "; ".join(f"{k}={v}" for k, v in self.cookies.items())
        conn.request(method, path, body=body, headers=head)
        res = conn.getresponse()
        raw = res.read()
        for line in res.headers.get_all("Set-Cookie") or []:
            name, _, value = line.split(";")[0].partition("=")
            if cookies:
                self.cookies[name] = value
        conn.close()
        try:
            data = json.loads(raw) if raw else None
        except ValueError:
            data = raw.decode()
        return SimpleNamespace(status=res.status, headers=res.headers, data=data, text=raw.decode("utf-8", "replace"))

    def api(self, path, body, origin=None, cookies=True):
        return self.http("POST", path, json.dumps(body), {"Content-Type": "application/json",
                                                          "Origin": origin or self.origin}, cookies=cookies)

    def form(self, path, headers=None, **fields):
        return self.http("POST", path, urllib.parse.urlencode(fields),
                         {"Content-Type": "application/x-www-form-urlencoded", **(headers or {})})

    # -------------------------------------------------------------- owner

    def enrol(self):
        link = self.store.put_once("enrolments", 900)
        c = self.api("/api/enrol/options", {"link": link}).data
        out = self.api("/api/enrol", {"link": link, "label": "Test", "credential": self.passkey.create(c["challenge"])})
        self.trust()
        return out

    def trust(self):
        """What install.sh trust does."""
        os.makedirs(os.path.join(self.tmp.name, "gw"), mode=0o700, exist_ok=True)
        with open(os.path.join(self.tmp.name, "gw", "passkeys.json"), "w") as f:
            json.dump({"origin": self.origin, "rp_id": self.rp_id, "keys": {
                r["id"]: b64u(r["public_key"]) for r in self.store.all("SELECT * FROM passkeys")}}, f)

    def sign(self, purpose, extra=None, **kw):
        c = self.api("/api/challenge", {"purpose": purpose, **(extra or {})})
        return self.passkey.get(c.data["challenge"], **kw) if c.status == 200 else None

    def login(self):
        return self.api("/api/login", {"assertion": self.sign("login")})

    def ready(self):
        assert self.enrol().status == 200 and self.login().status == 200
        return self

    # -------------------------------------------------------------- agent

    def register(self, uri=CLAUDE, ip="192.0.2.1", window=True, **extra):
        if window:
            self.store.open_window(900)
        return self.http("POST", "/oauth/register", json.dumps({"client_name": "Agent", "redirect_uris": [uri], **extra}),
                         {"Content-Type": "application/json", "X-Real-IP": ip})

    def authorize(self, client_id, uri=CLAUDE, verifier=None, window=True, **over):
        if window:
            self.store.open_window(900)
        self.verifier = verifier or secrets.token_urlsafe(48)
        q = {"client_id": client_id, "redirect_uri": uri, "response_type": "code", "state": "st&ate",
             "code_challenge": b64u(hashlib.sha256(self.verifier.encode()).digest()), "code_challenge_method": "S256",
             "resource": self.origin + "/mcp", **over}
        q = {k: v for k, v in q.items() if v is not None}
        return self.http("GET", "/oauth/authorize?" + urllib.parse.urlencode(q), cookies=True)

    @staticmethod
    def page_data(page):
        return json.loads(page.text.split('id="data">')[1].split("</script>")[0])

    def consent(self, page, scopes=("chats.read",), networks=("acc-wa", "acc-ig", "acc-tg"), days=30):
        choice = {"request": self.page_data(page)["request"], "scopes": list(scopes), "networks": list(networks),
                  "days": days}
        return self.api("/api/consent", {**choice, "decision": "allow", "assertion": self.sign("consent", choice)})

    def exchange(self, client_id, code, uri=CLAUDE, **over):
        fields = {"grant_type": "authorization_code", "client_id": client_id, "code": code, "redirect_uri": uri,
                  "code_verifier": self.verifier, "resource": self.origin + "/mcp", **over}
        return self.form("/oauth/token", **{k: v for k, v in fields.items() if v is not None})

    def connect(self, scopes=("chats.read",), networks=("acc-wa", "acc-ig", "acc-tg"), days=30):
        client_id = self.register().data["client_id"]
        out = self.consent(self.authorize(client_id), scopes, networks, days)
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(out.data["redirect"]).query)["code"][0]
        tokens = self.exchange(client_id, code).data
        return SimpleNamespace(client_id=client_id, code=code, **tokens)

    def rpc(self, token, method, params=None, modern=True, caps=None, headers=None, raw=None, msg_id=1):
        params = dict(params or {})
        head = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
        if token:
            head["Authorization"] = f"Bearer {token}"
        if modern:
            params["_meta"] = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
                               "io.modelcontextprotocol/clientCapabilities": caps or {}}
            head.update({"MCP-Protocol-Version": "2026-07-28", "Mcp-Method": method})
            if "name" in params:
                head["Mcp-Name"] = params["name"]
        head.update(headers or {})
        head = {k: v for k, v in head.items() if v is not None}
        body = raw if raw is not None else json.dumps({"jsonrpc": "2.0", "id": msg_id, "method": method, "params": params})
        return self.http("POST", "/mcp", body, head)

    def tool(self, token, name, modern=True, **arguments):
        res = self.rpc(token, "tools/call", {"name": name, "arguments": arguments}, modern=modern)
        result = res.data.get("result") if isinstance(res.data, dict) else None
        if result is None:
            return res
        text = result["content"][0]["text"]
        return text if result.get("isError") else json.loads(text)

    def approve(self, approval_id):
        page = self.http("GET", f"/approve/{approval_id}", cookies=True)
        body = {"approval": approval_id, "digest": self.page_data(page).get("digest")}
        return self.api("/api/approve", {**body, "assertion": self.sign("approve", body)})
