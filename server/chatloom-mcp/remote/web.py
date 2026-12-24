"""HTTP surface of the remote MCP: OAuth endpoints, /mcp, and J's own pages.

Runs behind a TLS reverse proxy on loopback. Pages that show anything about J
need a passkey session; every decision needs a fresh passkey signature over
exactly that decision.
"""
from __future__ import annotations

import datetime as dt
import html
import ipaddress
import json
import os
import re
import socket
import struct
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    from .cimd import FetchError
    from .oauth import SCOPES, WINDOW_TTL, OAuthError, RedirectableError
    from .passkeys import PasskeyError, b64u
    from .store import digest, new_secret
except ImportError:
    from cimd import FetchError
    from oauth import SCOPES, WINDOW_TTL, OAuthError, RedirectableError
    from passkeys import PasskeyError, b64u
    from store import digest, new_secret

SESSION_TTL = 12 * 3600
ENROL_TTL = 900
DAYS = (7, 30, 90)
SESSION, BROWSER = "__Host-chatloom", "__Host-chatloom-browser"
MAX_MCP, MAX_FORM = 256 * 1024, 32 * 1024
STATIC = {"/static/app.js": "text/javascript; charset=utf-8", "/static/app.css": "text/css; charset=utf-8"}
CSP = ("default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; "
       "form-action 'none'; frame-ancestors 'none'")
ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")


class Refuse(Exception):
    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status, self.message = status, message


class App:
    """Everything a request needs, wired once at start."""

    def __init__(self, store, oauth, passkeys, tools, protocol, public_url: str, tz=None, log=None):
        self.store, self.oauth, self.passkeys = store, oauth, passkeys
        self.tools, self.protocol, self.public_url, self.tz = tools, protocol, public_url, tz
        self.host = urllib.parse.urlsplit(public_url).netloc
        self.origins = {public_url} | set(oauth.agent_origins)
        self.log = log or (lambda line: print(line, file=sys.stderr, flush=True))
        folder = os.path.join(os.path.dirname(os.path.abspath(__file__)), "static")
        self.static = {}
        for path in STATIC:
            with open(os.path.join(folder, os.path.basename(path)), "rb") as f:
                self.static[path] = f.read()

    def when(self, ts: float) -> str:
        return dt.datetime.fromtimestamp(ts, self.tz or dt.timezone.utc).strftime("%d %b %Y, %H:%M")


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64

    def __init__(self, address, app: App, max_connections: int = 64, peers: set[int] | None = None):
        """``address`` is a Unix socket path, where only the accounts in ``peers`` may connect, or
        a loopback address, which any local account could also take over while the service is down."""
        self.app, self.peers = app, peers
        self.slots = threading.BoundedSemaphore(max_connections)
        if isinstance(address, str):
            self.address_family = socket.AF_UNIX
        super().__init__(address, Handler)

    def server_bind(self):
        if self.address_family == socket.AF_UNIX:
            if os.path.exists(self.server_address):
                os.unlink(self.server_address)
            self.socket.bind(self.server_address)
            os.chmod(self.server_address, 0o666)  # who may connect is decided by peer credentials
        else:
            super().server_bind()

    def verify_request(self, request, client_address):
        if self.address_family != socket.AF_UNIX:
            return True
        cred = request.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        return struct.unpack("3i", cred)[1] in (self.peers or ())

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        self.app.log(f"connection error: {type(sys.exc_info()[1]).__name__}")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 20
    server_version, sys_version = "chatloom", ""

    @property
    def app(self) -> App:
        return self.server.app

    def log_message(self, *args):  # request lines can hold codes and state
        pass

    # ------------------------------------------------------------------ plumbing

    def reply(self, status: int, body: bytes = b"", ctype: str = "application/json", headers=()) -> None:
        self.send_response(status)
        if body or status not in (202, 204):
            self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Connection", "close")
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        self.close_connection = True

    def json(self, status: int, data, headers=()) -> None:
        self.reply(status, json.dumps(data, ensure_ascii=False).encode(), headers=headers)

    def page(self, status: int, title: str, body: str, data: dict | None = None, headers=()) -> None:
        blob = json.dumps(data or {}).replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026")
        text = (f'<!doctype html><html lang="en"><head><meta charset="utf-8"><title>{html.escape(title)}</title>'
                '<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">'
                '<meta name="robots" content="noindex"><link rel="stylesheet" href="/static/app.css"></head>'
                f'<body><main>{body}<p id="status" role="status" aria-live="polite"></p></main>'
                f'<script type="application/json" id="data">{blob}</script>'
                '<script src="/static/app.js"></script></body></html>')
        self.reply(status, text.encode(), "text/html; charset=utf-8",
                   [("Content-Security-Policy", CSP), ("X-Frame-Options", "DENY"),
                    ("Cross-Origin-Opener-Policy", "same-origin"), *headers])

    def body(self, limit: int) -> bytes:
        if self.headers.get("Transfer-Encoding"):
            raise Refuse(411, "a Content-Length is required")
        try:
            size = int(self.headers.get("Content-Length", ""))
        except ValueError:
            raise Refuse(411, "a Content-Length is required")
        if not 0 <= size <= limit:
            raise Refuse(413, "the request is too large")
        raw = self.rfile.read(size)
        if len(raw) != size:
            raise Refuse(400, "the request is incomplete")
        return raw

    def body_json(self) -> dict:
        if self.headers.get("Content-Type", "").split(";")[0].strip().lower() != "application/json":
            raise Refuse(415, "expected application/json")
        try:
            data = json.loads(self.body(MAX_FORM))
        except (ValueError, RecursionError):
            raise Refuse(400, "expected JSON")
        if not isinstance(data, dict):
            raise Refuse(400, "expected a JSON object")
        return data

    def body_form(self) -> dict[str, str]:
        if self.headers.get("Content-Type", "").split(";")[0].strip().lower() != "application/x-www-form-urlencoded":
            raise OAuthError("invalid_request", "expected a form")
        try:
            pairs = urllib.parse.parse_qsl(self.body(MAX_FORM).decode("ascii"), keep_blank_values=True,
                                           max_num_fields=30)
        except ValueError:
            raise OAuthError("invalid_request", "unreadable form")
        form = dict(pairs)
        if len(form) != len(pairs):
            raise OAuthError("invalid_request", "a parameter is repeated")
        return form

    def cookie(self, name: str) -> str | None:
        for part in self.headers.get("Cookie", "").split(";"):
            key, _, value = part.strip().partition("=")
            if key == name and 20 <= len(value) <= 128:
                return value
        return None

    @staticmethod
    def set_cookie(name: str, value: str, age: int) -> tuple[str, str]:
        return ("Set-Cookie", f"{name}={value}; Path=/; Max-Age={age}; Secure; HttpOnly; SameSite=Lax")

    def signed_in(self) -> bool:
        value = self.cookie(SESSION)
        return bool(value) and self.app.store.peek("sessions", value) is not None

    def limit(self, bucket: str, per_ip: int, window: int, overall: int | None = None) -> None:
        """X-Real-IP is set by our own reverse proxy, the only one that can connect."""
        ip = self.headers.get("X-Real-IP") or "local"
        if ":" in ip:  # one IPv6 customer holds a whole /64
            try:
                ip = str(ipaddress.ip_network((ip, 64), strict=False))
            except ValueError:
                pass
        ip = digest(ip)[:16]
        if not self.app.store.hit(f"{bucket}:{ip}", per_ip, window) \
                or (overall and not self.app.store.hit(bucket, overall, window)):
            raise Refuse(429, "too many requests; try again later")

    # ------------------------------------------------------------------ routing

    def do_GET(self):
        self.route(self.get)

    do_HEAD = do_GET

    def do_POST(self):
        self.route(self.post)

    def do_DELETE(self):
        self.route(lambda path: self.json(405, {"error": "method not allowed"}, [("Allow", "POST")]))

    def route(self, fn) -> None:
        try:
            if self.headers.get("Host") != self.app.host:
                raise Refuse(421, "unknown host")
            fn(urllib.parse.urlsplit(self.path).path)
        except Refuse as e:
            self.json(e.status, {"error": e.message})
        except OAuthError as e:
            headers = [("WWW-Authenticate", 'Basic realm="oauth"')] if e.status == 401 else []
            self.json(e.status, {"error": e.code, "error_description": e.description or e.code}, headers)
        except PasskeyError as e:
            self.json(400, {"error": f"Passkey check failed: {e}."})
        except self.app.tools.core.ToolError as e:
            self.json(409, {"error": str(e)[:300]})
        except (ConnectionError, TimeoutError):
            self.close_connection = True
        except Exception as e:  # never a traceback: it could quote secrets
            self.app.log(f"internal error: {type(e).__name__}")
            self.json(500, {"error": "internal error"})

    def get(self, path: str) -> None:
        app = self.app
        if path in ("/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"):
            return self.json(200, app.oauth.resource_metadata(), [("Access-Control-Allow-Origin", "*")])
        if path == "/.well-known/oauth-authorization-server":
            return self.json(200, app.oauth.server_metadata(), [("Access-Control-Allow-Origin", "*")])
        if path == "/mcp":
            return self.json(405, {"error": "use POST"}, [("Allow", "POST")])
        if path in STATIC:
            return self.reply(200, app.static[path], STATIC[path])
        if path == "/oauth/authorize":
            return self.authorize()
        if path == "/enrol":
            return self.page(200, "Add a passkey", "<h1>Add a passkey</h1><p class=muted>It will approve what "
                             "agents may read and every message they want to send.</p>"
                             "<div class=actions><button id=enrol class=primary>Add passkey</button></div>",
                             {"enrol": True})
        if path == "/" or path.startswith("/approve/"):
            if not self.signed_in():
                return self.login()
            return self.dashboard() if path == "/" else self.approval(path.removeprefix("/approve/"))
        self.json(404, {"error": "not found"})

    def post(self, path: str) -> None:
        app = self.app
        if path == "/mcp":
            return self.mcp()
        if path == "/oauth/register":
            self.limit("register", 10, 3600, 60)
            return self.json(201, app.oauth.register(self.body_json()))
        if path == "/oauth/token":
            self.limit("token", 60, 60)
            return self.json(200, app.oauth.token(self.body_form(), self.headers.get("Authorization")))
        if path == "/oauth/revoke":
            self.limit("token", 60, 60)
            app.oauth.revoke(self.body_form(), self.headers.get("Authorization"))
            return self.json(200, {})
        api = {"/api/challenge": self.api_challenge, "/api/login": self.api_login, "/api/logout": self.api_logout,
               "/api/enrol/options": self.api_enrol_options, "/api/enrol": self.api_enrol,
               "/api/consent": self.api_consent, "/api/approve": self.api_approve, "/api/reject": self.api_reject,
               "/api/revoke": self.api_revoke, "/api/connect": self.api_connect}.get(path)
        if api is None:
            return self.json(404, {"error": "not found"})
        if self.headers.get("Origin") != app.public_url:  # browsers always send it on POST
            raise Refuse(403, "wrong origin")
        self.limit("api", 60, 60)
        body = self.body_json()
        if path not in ("/api/challenge", "/api/login", "/api/enrol/options", "/api/enrol") and not self.signed_in():
            raise Refuse(401, "Your session ended. Reload the page and sign in again.")
        api(body)

    # ------------------------------------------------------------------ MCP

    def mcp(self) -> None:
        app = self.app
        origin = self.headers.get("Origin")
        if origin is not None and origin not in app.origins:
            raise Refuse(403, "origin not allowed")
        grant = app.oauth.bearer(self.headers.get("Authorization"))
        meta = f'resource_metadata="{app.public_url}/.well-known/oauth-protected-resource/mcp"'
        if grant is None:
            presented = ', error="invalid_token"' if self.headers.get("Authorization") else ""
            self.limit("unauthorized", 60, 60)
            return self.json(401, {"error": "authorization required"},
                             [("WWW-Authenticate", f'Bearer {meta}, scope="{" ".join(app.oauth.scopes)}"{presented}')])
        if not app.store.hit(f"mcp:{grant['id']}", 120, 60):
            return self.json(429, {"error": "rate limit"}, [("Retry-After", "30")])
        if self.headers.get("Content-Type", "").split(";")[0].strip().lower() != "application/json":
            raise Refuse(415, "expected application/json")
        out = app.protocol.handle(grant, self.headers, self.body(MAX_MCP))
        headers = []
        if out.scope:
            headers = [("WWW-Authenticate", f'Bearer error="insufficient_scope", scope="{grant["scopes"]} '
                                            f'{out.scope}", {meta}')]
        if out.body is None:
            return self.reply(out.status, headers=headers)
        self.json(out.status, out.body, headers)

    # ------------------------------------------------------------------ pages

    def login(self) -> None:
        self.page(200, "Sign in to ChatLoom", "<h1>Sign in to ChatLoom</h1><p class=muted>Use the passkey you added "
                  "on this device.</p><div class=actions><button id=login class=primary>Sign in with passkey</button>"
                  "</div>")

    def authorize(self) -> None:
        self.limit("authorize", 30, 60)
        if not self.signed_in():  # same URL again after the login, with the session cookie
            return self.login()
        if self.app.store.window() is None:
            return self.page(403, "Connecting is off", "<h1>Connecting is off</h1><p class=warn>If a link or a message "
                             "brought you here, close this page. Someone may be trying to read your chats.</p>"
                             "<p>If you are adding an agent yourself, <a href='/'>open ChatLoom</a>, press Connect an "
                             "agent, then start again from the agent.</p>")
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query, keep_blank_values=True,
                                      max_num_fields=30)
        browser, app = self.cookie(BROWSER) or new_secret(), self.app
        try:
            ref, params = app.oauth.begin(query, browser)
        except RedirectableError as e:
            url = app.oauth.answer({"redirect_uri": e.redirect_uri, "state": e.state}, error=e.code,
                                   error_description=e.description)
            return self.reply(302, headers=[("Location", url)])
        except (OAuthError, FetchError) as e:
            why = html.escape(getattr(e, "description", "") or str(e))
            return self.page(400, "Can't connect this agent", f"<h1>Can't connect this agent</h1><p>{why}.</p>"
                             "<p class=muted>Nothing was shared.</p>")
        host = html.escape(urllib.parse.urlsplit(params["redirect_uri"]).hostname or "")
        name = html.escape(params["client_name"])
        local = host in ("127.0.0.1", "localhost", "::1")
        where = ("<p>Access goes to a program on the computer this browser runs on.</p>" if local else
                 f"<p>Access goes to an account at <span class=host>{host}</span>.</p>")
        where += ("<p class=warn>Continue only if you started this yourself in your own account, just now. If a link "
                  "or a message brought you here, choose Don't allow.</p>")
        scopes = "".join(
            f'<label class=row><input type=checkbox name=scope value="{s}"{" checked" if s == "chats.read" else ""}'
            f'{" disabled" if s == "chats.read" else ""}><span>{html.escape(SCOPES[s])}</span></label>'
            for s in params["scopes"])
        networks = "".join(f'<label class=row><input type=checkbox name=network value="{html.escape(n["id"])}">'
                           f'<span>{html.escape(n["name"])}</span></label>' for n in app.tools.networks())
        days = "".join(f'<option value={d}{" selected" if d == 30 else ""}>{d} days</option>' for d in DAYS)
        self.page(200, "Connect an agent", f"<h1>Connect {name} to your chats?</h1>{where}"
                  "<p class='muted small'>The name is what the program calls itself. The agent's provider can see "
                  "everything the agent reads.</p>"
                  f"<h2>Permissions</h2><div class=card>{scopes}</div>"
                  f"<div class=line><h2>Networks</h2><button id=all class=plain>Select all</button></div>"
                  f"<div class=card>{networks}</div><h2><label for=days>Access ends after</label></h2>"
                  f"<select id=days>{days}</select>"
                  "<div class=actions><button id=deny>Don't allow</button>"
                  "<button id=allow class=primary>Allow with passkey</button></div>",
                  {"request": ref}, [self.set_cookie(BROWSER, browser, 3600)])

    def describe(self, item: dict) -> str:
        """One proposal, from the same stored content that the passkey signs."""
        s = item["summary"]
        to = s["to"]
        title = {"send": "Send this message?", "edit": "Change this message?", "react": "Add this reaction?",
                 "unreact": "Remove this reaction?"}[item["action"]]
        group = to.get("type") != "single"
        people = f"{to['people']} people" if group and to.get("people") else to.get("handle")
        detail = " · ".join(html.escape(str(x)) for x in (to.get("network"), "Group" if group else "", people) if x)
        names = "" if not to.get("names") or to["names"] == [to["title"]] \
            else f"<div class='muted small'>{html.escape(', '.join(to['names']))}{' and others' if group else ''}</div>"
        if not to.get("handle"):  # nothing else tells two chats with one name apart
            names += f"<div class='muted small'>Chat ID: <span class=host>{html.escape(to['chat_id'])}</span></div>"
        if to.get("same_name"):
            names += (f"<p class='warn small'>You have {to['same_name'] + 1} chats that look like this one on this "
                      "network. Check that this is the right one.</p>")
        if to.get("mixed_name"):
            names += ("<p class='warn small'>This name mixes letters of different alphabets, a way to imitate someone "
                      "else. Check that this is the right chat.</p>")
        quote = ""
        for key, label in (("reply_to", "Reply to"), ("original", "Message now")):
            if key in s:
                quote += (f"<div class=quote><div class=muted>{label}: {html.escape(str(s[key]['sender'] or ''))}"
                          f", {html.escape(str(s[key]['time'] or ''))}</div>{html.escape(s[key]['text'])}</div>")
        return (f"<h1>{title}</h1><p class=muted>Proposed by {html.escape(item['client'])}, "
                f"{self.app.when(item['created'])}.</p>"
                f"<div class=card><div class='muted small'>To</div><div class=to>{html.escape(to['title'])}</div>"
                f"<div class='muted small'>{detail}</div>{names}</div>"
                f"<div class=card>{quote}<pre class=message>\n{html.escape(s['text'])}</pre></div>")

    def approval(self, approval_id: str) -> None:
        item = next((i for i in self.app.tools.approvals.pending() if i["id"] == approval_id), None)
        if item is None:
            return self.page(404, "Nothing to approve", "<h1>Nothing to approve</h1><p class=muted>This proposal was "
                             "already decided, withdrawn or has expired.</p><p><a href='/'>All proposals</a></p>")
        verb = {"send": "Send", "edit": "Change", "react": "Add", "unreact": "Remove"}[item["action"]]
        self.page(200, "Approve", self.describe(item) + "<div class=actions><button id=reject>Reject</button>"
                  f"<button id=approve class=primary>{verb} with passkey</button></div>",
                  {"approval": item["id"], "digest": item["digest"]})

    def dashboard(self) -> None:
        app = self.app
        pending = "".join(
            f"<div class=card><div class=line><div><div class=to>{html.escape(i['summary']['to']['title'])}</div>"
            f"<div class='muted small'>{html.escape(str(i['summary']['to'].get('network') or ''))} · "
            f"{html.escape(i['client'])}</div></div><a href='/approve/{i['id']}'>Review</a></div></div>"
            for i in app.tools.approvals.pending()) or "<p class=muted>No proposals are waiting.</p>"
        now = app.store.clock()
        grants = "".join(
            f"<div class=card><div class=line><div><strong>{html.escape(g['client_name'])}</strong>"
            f"<div class='muted small'>{html.escape(', '.join(s.removeprefix('chats.') for s in g['scopes'].split()))}"
            f" · until {app.when(g['expires'])}<br>Last used: {app.when(g['last_used']) if g['last_used'] else 'never'}"
            f"</div></div><button class=plain data-revoke='{g['id']}'>Disconnect</button></div></div>"
            for g in app.store.all("SELECT * FROM grants WHERE revoked IS NULL AND expires>? ORDER BY created DESC", now)
        ) or "<p class=muted>No agents are connected.</p>"
        until = app.store.window()
        connect = (f"<p class=muted>Waiting for one agent until {app.when(until)}. Add {html.escape(app.public_url)}/mcp "
                   "in the agent now.</p>" if until else
                   "<div class=actions><button id=connect>Connect an agent</button></div>")
        self.page(200, "ChatLoom agents", f"<div class=line><h1>Agents</h1><button id=logout class=plain>Sign out"
                  f"</button></div><h2>Waiting for you</h2>{pending}<h2>Connected</h2>{grants}{connect}")

    # ------------------------------------------------------------------ J's actions

    def _consent_choice(self, body: dict) -> tuple[dict, list, list | None, int, str]:
        app = self.app
        params = app.oauth.pending(body.get("request"), self.cookie(BROWSER) or "")
        scopes, networks, days = body.get("scopes"), body.get("networks"), body.get("days")
        known = {n["id"] for n in app.tools.networks()}
        if not isinstance(scopes, list) or not all(isinstance(s, str) for s in scopes) \
                or not isinstance(networks, list) or not networks or not all(isinstance(n, str) for n in networks) \
                or not set(networks) <= known or days not in DAYS:
            raise Refuse(400, "Choose the permissions, at least one network and a period.")
        scopes = [s for s in params["scopes"] if s in scopes or s == "chats.read"]
        networks = sorted(set(networks))
        return params, scopes, networks, days, app.oauth.consent_subject(params, scopes, networks, days)

    def _approval_subject(self, body: dict) -> str:
        approval, content = body.get("approval"), body.get("digest")
        if not isinstance(approval, str) or not ID_RE.match(approval) \
                or not isinstance(content, str) or not ID_RE.match(content):
            raise Refuse(400, "bad request")
        return self.app.tools.approvals.subject(approval, content)

    def api_challenge(self, body: dict) -> None:
        app, purpose, allow = self.app, body.get("purpose"), []
        if purpose == "login":
            subject = "owner"
        else:
            if not self.signed_in():
                raise Refuse(401, "Your session ended. Reload the page and sign in again.")
            allow = [r["id"] for r in app.store.all("SELECT id FROM passkeys")]
            if purpose == "consent":
                subject = self._consent_choice(body)[4]
            elif purpose == "approve":
                subject = self._approval_subject(body)
            else:
                raise Refuse(400, "bad request")
        self.json(200, {"challenge": app.passkeys.challenge(purpose, subject), "rpId": app.passkeys.rp_id,
                        "allow": allow})

    def api_login(self, body: dict) -> None:
        app = self.app
        passkey = app.passkeys.verify(body.get("assertion"), "login", "owner")
        value = app.store.put_once("sessions", SESSION_TTL)
        if app.store.one("SELECT 1 FROM passkeys WHERE id=?", passkey) is None:  # removed while signing in
            app.store.take("sessions", value)
            raise Refuse(401, "This passkey was removed.")
        app.store.audit("login")
        self.json(200, {}, [self.set_cookie(SESSION, value, SESSION_TTL)])

    def api_logout(self, body: dict) -> None:
        self.app.store.take("sessions", self.cookie(SESSION) or "")
        self.json(200, {}, [self.set_cookie(SESSION, "", 0)])

    def api_enrol_options(self, body: dict) -> None:
        app, link = self.app, body.get("link")
        if not isinstance(link, str) or app.store.peek("enrolments", link) is None:
            raise Refuse(403, "This link expired or was used. Create a new one on the server.")
        self.json(200, {"challenge": app.passkeys.challenge("enrol", digest(link)), "rpId": app.passkeys.rp_id,
                        "userId": b64u(b"chatloom-owner"),
                        "exclude": [r["id"] for r in app.store.all("SELECT id FROM passkeys")]})

    def api_enrol(self, body: dict) -> None:
        app, link, credential = self.app, body.get("link"), body.get("credential")
        if not isinstance(link, str) or not isinstance(credential, dict) \
                or app.store.take("enrolments", link) is None:
            raise Refuse(403, "This link expired or was used. Create a new one on the server.")
        label = body.get("label")
        app.passkeys.register(credential, digest(link), label if isinstance(label, str) else "Passkey")
        self.json(200, {})

    def api_consent(self, body: dict) -> None:
        app, browser = self.app, self.cookie(BROWSER) or ""
        if body.get("decision") == "deny":
            return self.json(200, {"redirect": app.oauth.deny(body.get("request"), browser)})
        _, scopes, networks, days, subject = self._consent_choice(body)
        app.passkeys.verify(body.get("assertion"), "consent", subject)
        self.json(200, {"redirect": app.oauth.grant(body["request"], browser, scopes, networks, days)})

    def api_approve(self, body: dict) -> None:
        subject = self._approval_subject(body)
        self.app.passkeys.verify(body.get("assertion"), "approve", subject)
        self.json(200, self.app.tools.approvals.approve(body["approval"], body["digest"], body["assertion"]))

    def api_reject(self, body: dict) -> None:
        if not self.app.tools.approvals.reject(str(body.get("approval") or "")):
            raise Refuse(409, "This proposal was already decided or has expired.")
        self.json(200, {})

    def api_connect(self, body: dict) -> None:
        self.app.store.open_window(WINDOW_TTL)
        self.app.store.audit("connect_window_opened")
        self.json(200, {})

    def api_revoke(self, body: dict) -> None:
        self.app.store.revoke_grant(str(body.get("grant") or ""), "owner")
        self.json(200, {})
