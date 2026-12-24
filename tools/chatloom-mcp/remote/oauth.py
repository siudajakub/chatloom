"""OAuth 2.1 authorization server for exactly one owner and one resource.

Authorization code + PKCE S256 only. Opaque tokens, stored hashed, bound to the
MCP resource. Refresh tokens rotate; reuse of an old one revokes the grant.
Clients come from dynamic registration (RFC 7591), a client ID metadata
document, or the operator's config. Codes go only to the exact callback addresses
on the operator's allowlist, or to loopback for command line clients, and only
while the owner has opened the connect window.
"""
from __future__ import annotations

import base64
import binascii
import hashlib
import hmac
import json
import re
import secrets
import urllib.parse

try:
    from . import cimd
    from .store import digest, new_secret
except ImportError:  # run as a flat directory with python3 -I
    import cimd
    from store import digest, new_secret

READ, WRITE, MANAGE, TRANSCRIBE = "chats.read", "chats.write", "chats.manage", "chats.transcribe"
SCOPES = {
    READ: "Read chats, messages, attachments and ChatLoom's organisation",
    WRITE: "Propose messages, edits and reactions; each one waits for your passkey",
    MANAGE: "Archive, mark read, set reminders and move chats without asking each time",
    TRANSCRIBE: "Transcribe voice messages (paid, daily limit)",
}
OFFLINE = "offline_access"
CODE_TTL = 60
ACCESS_TTL = 3600
REFRESH_TTL = 30 * 86400
ROTATION_GRACE = 30  # a client that lost the response, or two of its processes racing
REQUEST_TTL = 600
CIMD_TTL = 86400
WINDOW_TTL = 900
MAX_UNAPPROVED = 200
LOOPBACK = ("127.0.0.1", "localhost", "::1")
VERIFIER_RE = re.compile(r"^[A-Za-z0-9._~-]{43,128}$")
CALLBACK_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
CHALLENGE_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
AUTH_METHODS = ("none", "client_secret_post", "client_secret_basic")


class OAuthError(Exception):
    def __init__(self, code: str, description: str = "", status: int = 400):
        super().__init__(code)
        self.code, self.description, self.status = code, description, status


class RedirectableError(OAuthError):
    """An authorization error that is safe to report to the validated redirect URI."""

    def __init__(self, code: str, description: str, redirect_uri: str, state: str | None):
        super().__init__(code, description)
        self.redirect_uri, self.state = redirect_uri, state


def clean_name(value, fallback: str = "Unnamed client") -> str:
    text = "".join(c for c in value if c.isprintable())[:80].strip() if isinstance(value, str) else ""
    return text or fallback


class OAuth:
    def __init__(self, store, public_url: str, callbacks: list[str], static_clients=(),
                 scopes=tuple(SCOPES), fetch=cimd.fetch):
        self.store = store
        self.refresh_key = store.key("refresh")
        self.issuer = public_url
        self.resource = public_url + "/mcp"
        self.callbacks = frozenset(c for c in callbacks if not c.endswith("/*"))
        self.callback_folders = tuple(c[:-1] for c in callbacks if c.endswith("/*"))
        self.agent_origins = frozenset("https://" + urllib.parse.urlsplit(c).netloc for c in callbacks)
        if any(not c.startswith("https://") or not urllib.parse.urlsplit(c).path.strip("/*") for c in callbacks):
            raise ValueError("a callback must be a full https address with a path")
        self.scopes = tuple(scopes)
        self.fetch = fetch
        now = store.clock()
        with store.tx() as db:
            db.execute("DELETE FROM clients WHERE kind='static'")
            for c in static_clients:
                uris = [u for u in c["redirect_uris"] if self.redirect_ok(u)]
                if len(uris) != len(c["redirect_uris"]):
                    raise ValueError("static client has a redirect URI that is not allowed")
                db.execute("INSERT INTO clients VALUES(?,?,?,?,?,?,?,?)",
                           (c["client_id"], "static", clean_name(c.get("name")), json.dumps(uris), "none",
                            None, now, now))

    # ------------------------------------------------------------------ metadata

    def server_metadata(self) -> dict:
        base = self.issuer
        return {
            "issuer": base,
            "authorization_endpoint": f"{base}/oauth/authorize",
            "token_endpoint": f"{base}/oauth/token",
            "registration_endpoint": f"{base}/oauth/register",
            "revocation_endpoint": f"{base}/oauth/revoke",
            "response_types_supported": ["code"],
            "response_modes_supported": ["query"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": list(AUTH_METHODS),
            "revocation_endpoint_auth_methods_supported": list(AUTH_METHODS),
            "scopes_supported": [*self.scopes, OFFLINE],
            "authorization_response_iss_parameter_supported": True,
            "client_id_metadata_document_supported": True,
        }

    def resource_metadata(self) -> dict:
        return {
            "resource": self.resource,
            "resource_name": "ChatLoom",
            "authorization_servers": [self.issuer],
            "scopes_supported": list(self.scopes),
            "bearer_methods_supported": ["header"],
        }

    # ------------------------------------------------------------------ clients

    def redirect_ok(self, uri) -> bool:
        """An allowlisted callback, or http on loopback. The host alone proves nothing: agent
        vendors serve pages of other users and redirects on the same host."""
        if not isinstance(uri, str) or len(uri) > 1024 or any(ord(c) <= 32 or ord(c) > 126 for c in uri):
            return False
        try:
            parts = urllib.parse.urlsplit(uri)
            _, host = parts.port, (parts.hostname or "").lower()
        except ValueError:
            return False
        if "#" in uri or "\\" in uri or parts.username is not None or parts.password is not None:
            return False
        if parts.scheme == "http":
            return host in LOOPBACK
        return uri in self.callbacks or any(
            uri.startswith(f) and CALLBACK_ID_RE.match(uri[len(f):]) for f in self.callback_folders)

    @staticmethod
    def redirect_matches(registered: list[str], uri: str) -> bool:
        """Exact match; on loopback only the port may differ (RFC 8252 7.3)."""
        if uri in registered:
            return True
        asked = urllib.parse.urlsplit(uri)
        if asked.scheme != "http" or (asked.hostname or "") not in LOOPBACK:
            return False
        for item in registered:
            reg = urllib.parse.urlsplit(item)
            if (reg.scheme, reg.hostname, reg.path, reg.query) == ("http", asked.hostname, asked.path, asked.query):
                return True
        return False

    def register(self, body) -> dict:
        """RFC 7591. Unknown metadata is ignored; registration alone grants nothing."""
        if self.store.window() is None:
            raise OAuthError("access_denied", "connecting is off; the owner first presses Connect an agent at "
                             + self.issuer, 403)
        if not isinstance(body, dict):
            raise OAuthError("invalid_client_metadata", "expected a JSON object")
        uris = body.get("redirect_uris")
        if not isinstance(uris, list) or not 1 <= len(uris) <= 10:
            raise OAuthError("invalid_redirect_uri", "1 to 10 redirect_uris are required")
        if not all(self.redirect_ok(u) for u in uris):
            raise OAuthError("invalid_redirect_uri", "a redirect URI is not on this server's allowlist")
        method = body.get("token_endpoint_auth_method") or "none"
        if method not in AUTH_METHODS:
            raise OAuthError("invalid_client_metadata", "unsupported token_endpoint_auth_method")
        grants = body.get("grant_types") or ["authorization_code"]
        if not isinstance(grants, list) or "authorization_code" not in grants:
            raise OAuthError("invalid_client_metadata", "authorization_code is required")
        client_id, now = "dcr_" + secrets.token_urlsafe(18), self.store.clock()
        secret = None if method == "none" else new_secret("cls_")
        with self.store.tx() as db:
            # strangers can register, so clients nobody approved only ever displace each other
            db.execute("DELETE FROM clients WHERE id IN (SELECT id FROM clients WHERE kind='dcr' AND id NOT IN "
                       "(SELECT client_id FROM grants WHERE revoked IS NULL AND expires>?) "
                       "ORDER BY last_used DESC LIMIT -1 OFFSET ?)", (now, MAX_UNAPPROVED - 1))
            db.execute("INSERT INTO clients VALUES(?,?,?,?,?,?,?,?)",
                       (client_id, "dcr", clean_name(body.get("client_name")), json.dumps(uris), method,
                        digest(secret) if secret else None, now, now))
        out = {"client_id": client_id, "client_id_issued_at": int(now), "redirect_uris": uris,
               "client_name": clean_name(body.get("client_name")), "token_endpoint_auth_method": method,
               "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
               "scope": " ".join([*self.scopes, OFFLINE])}
        if secret:
            out.update(client_secret=secret, client_secret_expires_at=0)
        return out

    def client(self, client_id, fetch: bool = False):
        if not isinstance(client_id, str) or not 1 <= len(client_id) <= 512:
            return None
        row = self.store.one("SELECT * FROM clients WHERE id=?", client_id)
        if not client_id.startswith("https://"):
            return row
        if row and (not fetch or row["created"] > self.store.clock() - CIMD_TTL):
            return row
        if not fetch:
            return None
        doc = self.fetch(client_id)
        uris = doc.get("redirect_uris")
        if not isinstance(uris, list) or not 1 <= len(uris) <= 20 or not all(isinstance(u, str) for u in uris):
            raise cimd.FetchError("metadata document has no usable redirect_uris")
        if doc.get("token_endpoint_auth_method") not in (None, "none"):
            raise cimd.FetchError("only public metadata-document clients are supported")
        now = self.store.clock()
        with self.store.tx() as db:
            db.execute("INSERT INTO clients VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET "
                       "name=excluded.name, redirect_uris=excluded.redirect_uris, created=excluded.created",
                       (client_id, "cimd", clean_name(doc.get("client_name")), json.dumps(uris), "none", None,
                        now, now))
        return self.store.one("SELECT * FROM clients WHERE id=?", client_id)

    # ------------------------------------------------------------------ authorize

    def begin(self, query: dict[str, list[str]], browser: str) -> tuple[str, dict]:
        """Validate an authorization request and park it. Until client and redirect URI are
        both proven, errors are shown on our own page and never redirected."""
        if any(len(v) != 1 for k, v in query.items() if k != "resource"):
            raise OAuthError("invalid_request", "a parameter is repeated")
        q = {k: v[0] for k, v in query.items()}
        try:
            client = self.client(q.get("client_id"), fetch=True)
        except cimd.FetchError as e:
            raise OAuthError("invalid_client", str(e))
        if client is None:
            raise OAuthError("invalid_client", "unknown client_id; remove and add the connector again")
        uri = q.get("redirect_uri")
        if not self.redirect_ok(uri) or not self.redirect_matches(json.loads(client["redirect_uris"]), uri):
            raise OAuthError("invalid_request", "the redirect URI is not allowed for this client")
        state = q.get("state")

        def fail(code, why):
            raise RedirectableError(code, why, uri, state)

        if state is not None and len(state) > 2048:
            raise RedirectableError("invalid_request", "state is too long", uri, None)
        if q.get("response_type") != "code":
            fail("unsupported_response_type", "only code is supported")
        if q.get("code_challenge_method") != "S256" or not CHALLENGE_RE.match(q.get("code_challenge") or ""):
            fail("invalid_request", "PKCE with S256 is required")
        # required (RFC 8707): it proves the agent wants this server, not one that borrowed our login page
        if not query.get("resource") or any(not self.resource_ok(r) for r in query["resource"]):
            fail("invalid_target", "the resource parameter must name this server")
        asked = (q.get("scope") or "").split()
        if not asked or set(asked) == {OFFLINE}:
            asked = list(self.scopes)
        scopes = [s for s in self.scopes if s in asked]
        if not scopes:
            fail("invalid_scope", "no supported scope was requested")
        if READ not in scopes:
            scopes.insert(0, READ)
        params = {"client_id": client["id"], "client_name": client["name"], "kind": client["kind"],
                  "redirect_uri": uri, "state": state, "challenge": q["code_challenge"], "scopes": scopes}
        ref = self.store.put_once("auth_requests", REQUEST_TTL, params=json.dumps(params), browser=digest(browser))
        return ref, params

    def resource_ok(self, value) -> bool:
        if not isinstance(value, str):
            return False
        try:
            parts = urllib.parse.urlsplit(value)
        except ValueError:
            return False
        norm = urllib.parse.urlunsplit((parts.scheme.lower(), parts.netloc.lower(), parts.path.rstrip("/"),
                                        parts.query, parts.fragment))
        return norm in (self.resource, self.issuer)

    def pending(self, ref, browser: str) -> dict:
        row = self.store.peek("auth_requests", ref) if isinstance(ref, str) and ref else None
        if row is None or not hmac.compare_digest(row["browser"], digest(browser)):
            raise OAuthError("invalid_request", "this request expired; start again from the agent")
        return json.loads(row["params"])

    @staticmethod
    def consent_subject(params: dict, scopes: list[str], networks: list[str] | None, days: int) -> str:
        """What the passkey signs: this client, this redirect, exactly these permissions."""
        return digest(json.dumps([params["client_id"], params["redirect_uri"], params["challenge"],
                                  sorted(scopes), None if networks is None else sorted(networks), days]))

    def answer(self, params: dict, **values) -> str:
        parts = urllib.parse.urlsplit(params["redirect_uri"])
        query = urllib.parse.parse_qsl(parts.query, keep_blank_values=True)
        query += [(k, v) for k, v in values.items() if v is not None]
        if params.get("state") is not None:
            query.append(("state", params["state"]))
        query.append(("iss", self.issuer))
        return urllib.parse.urlunsplit(parts._replace(query=urllib.parse.urlencode(query)))

    def deny(self, ref: str, browser: str) -> str:
        params = self.pending(ref, browser)
        if self.store.take("auth_requests", ref) is None:
            raise OAuthError("invalid_request", "already decided")
        return self.answer(params, error="access_denied")

    def grant(self, ref: str, browser: str, scopes: list[str], networks: list[str] | None, days: int) -> str:
        """Called only after the passkey signed ``consent_subject``."""
        params = self.pending(ref, browser)
        if READ not in scopes or not set(scopes) <= set(params["scopes"]):
            raise OAuthError("invalid_scope", "scopes do not match the request")
        if self.store.take("auth_requests", ref) is None:
            raise OAuthError("invalid_request", "already decided")
        grant_id, code, now = "g_" + secrets.token_urlsafe(12), new_secret(), self.store.clock()
        with self.store.tx() as db:
            if self.store.window(db) is None:
                raise OAuthError("access_denied", "Connecting was turned off. Open ChatLoom, press Connect an agent, "
                                 "and start again from the agent")
            db.execute("DELETE FROM connect_window")  # one window, one agent
            if db.execute("SELECT 1 FROM clients WHERE id=?", (params["client_id"],)).fetchone() is None:
                raise OAuthError("invalid_request", "this connection request is no longer valid; start again from the agent")
            db.execute("INSERT INTO grants(id,client_id,client_name,scopes,networks,resource,created,expires) "
                       "VALUES(?,?,?,?,?,?,?,?)",
                       (grant_id, params["client_id"], params["client_name"], " ".join(scopes),
                        None if networks is None else json.dumps(networks), self.resource, now, now + days * 86400))
            db.execute("INSERT INTO codes VALUES(?,?,?,?,?,?,?,NULL)",
                       (digest(code), grant_id, params["client_id"], params["redirect_uri"], params["challenge"],
                        self.resource, now + CODE_TTL))
            db.execute("UPDATE clients SET last_used=? WHERE id=?", (now, params["client_id"]))
        self.store.audit("grant_created", grant_id, scopes=scopes, days=days, kind=params["kind"],
                         networks="all" if networks is None else len(networks))
        return self.answer(params, code=code)

    # ------------------------------------------------------------------ token

    def _authenticate(self, form: dict[str, str], authorization: str | None):
        client_id, secret, basic = form.get("client_id"), form.get("client_secret"), False
        if authorization:
            scheme, _, blob = authorization.partition(" ")
            if scheme.lower() != "basic" or secret is not None:
                raise OAuthError("invalid_client", status=401)
            try:
                user, sep, password = base64.b64decode(blob, validate=True).decode().partition(":")
            except (binascii.Error, UnicodeDecodeError, ValueError):
                raise OAuthError("invalid_client", status=401)
            user, password = urllib.parse.unquote_plus(user), urllib.parse.unquote_plus(password)
            if not sep or (client_id is not None and client_id != user):
                raise OAuthError("invalid_client", status=401)
            client_id, secret, basic = user, password, True
        client = self.client(client_id)
        if client is None:
            raise OAuthError("invalid_client", "unknown client", 401)
        if client["auth_method"] == "none":
            if basic and secret:
                raise OAuthError("invalid_client", status=401)
            return client
        if client["auth_method"] != ("client_secret_basic" if basic else "client_secret_post") \
                or not secret or not hmac.compare_digest(client["secret_hash"], digest(secret)):
            raise OAuthError("invalid_client", status=401)
        return client

    def token(self, form: dict[str, str], authorization: str | None) -> dict:
        client = self._authenticate(form, authorization)
        if form.get("resource") is not None and not self.resource_ok(form["resource"]):
            raise OAuthError("invalid_target", "unknown resource")
        kind = form.get("grant_type")
        if kind == "authorization_code":
            return self._from_code(client, form)
        if kind == "refresh_token":
            return self._from_refresh(client, form)
        raise OAuthError("unsupported_grant_type")

    def _from_code(self, client, form) -> dict:
        code, verifier = form.get("code") or "", form.get("code_verifier") or ""
        replayed = None
        with self.store.tx() as db:
            row = db.execute("SELECT * FROM codes WHERE hash=?", (digest(code),)).fetchone()
            if row is None or row["client_id"] != client["id"]:
                raise OAuthError("invalid_grant", "unknown code")
            if row["used"] is not None:
                replayed = row["grant_id"]
            else:
                db.execute("UPDATE codes SET used=? WHERE hash=?", (self.store.clock(), row["hash"]))
        if replayed:
            self.store.revoke_grant(replayed, "code_reuse")
            raise OAuthError("invalid_grant", "the code was already used")
        expected = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        ok = (row["expires"] > self.store.clock() and form.get("redirect_uri") == row["redirect_uri"]
              and VERIFIER_RE.match(verifier) and hmac.compare_digest(expected, row["challenge"]))
        if not ok:
            self.store.revoke_grant(row["grant_id"], "code_rejected")
            raise OAuthError("invalid_grant", "the code expired or does not match this request")
        with self.store.tx() as db:
            return self._issue(db, row["grant_id"])

    def _issue(self, db, grant_id: str, refresh: str | None = None, scope: str | None = None) -> dict:
        """A new access token, with ``refresh`` or a new refresh token next to it."""
        now = self.store.clock()
        grant = db.execute("SELECT * FROM grants WHERE id=? AND revoked IS NULL AND expires>?",
                           (grant_id, now)).fetchone()
        if grant is None:
            raise OAuthError("invalid_grant", "access was revoked or expired")
        access, refresh = new_secret("cla_"), refresh or new_secret("clr_")
        access_until = min(now + ACCESS_TTL, grant["expires"])
        db.execute("INSERT INTO tokens VALUES(?,?,?,?,NULL,?)", (digest(access), "access", grant_id, access_until, scope))
        db.execute("INSERT OR IGNORE INTO tokens VALUES(?,?,?,?,NULL,NULL)",
                   (digest(refresh), "refresh", grant_id, min(now + REFRESH_TTL, grant["expires"])))
        return {"access_token": access, "token_type": "Bearer", "expires_in": int(access_until - now),
                "refresh_token": refresh, "scope": scope or grant["scopes"]}

    def _successor(self, token: str) -> str:
        """The one refresh token that follows ``token``. A client that lost the answer, or two of its
        processes racing, get the same one again, so a stolen token never opens a second lasting branch."""
        mac = hmac.new(self.refresh_key, token.encode(), hashlib.sha256).digest()
        return "clr_" + base64.urlsafe_b64encode(mac).rstrip(b"=").decode()

    def _narrowed(self, asked: str | None, granted: str) -> str | None:
        """RFC 6749 6: a refresh may ask for less, and then gets less."""
        if not asked:
            return None
        wanted = set(asked.split()) - {OFFLINE}
        if not wanted or not wanted <= set(granted.split()):
            raise OAuthError("invalid_scope")
        return " ".join(s for s in granted.split() if s in wanted)

    def _from_refresh(self, client, form) -> dict:
        now, token = self.store.clock(), form.get("refresh_token") or ""
        with self.store.tx() as db:
            row = db.execute("SELECT t.*, g.client_id, g.scopes AS granted FROM tokens t "
                             "JOIN grants g ON g.id=t.grant_id WHERE t.hash=? AND t.kind='refresh'",
                             (digest(token),)).fetchone()
            if row is None or row["client_id"] != client["id"] or row["expires"] <= now:
                raise OAuthError("invalid_grant", "the refresh token is not valid")
            successor = self._successor(token)
            used = row["rotated"] is not None and (now - row["rotated"] > ROTATION_GRACE or db.execute(
                "SELECT 1 FROM tokens WHERE hash=? AND rotated IS NOT NULL", (digest(successor),)).fetchone())
            if not used:  # reuse is judged first: a bad scope must not hide it
                scope = self._narrowed(form.get("scope"), row["granted"])
                db.execute("UPDATE tokens SET rotated=coalesce(rotated,?) WHERE hash=?", (now, row["hash"]))
                db.execute("UPDATE clients SET last_used=? WHERE id=?", (now, client["id"]))
                return self._issue(db, row["grant_id"], successor, scope)
        self.store.revoke_grant(row["grant_id"], "refresh_reuse")
        raise OAuthError("invalid_grant", "the refresh token was already used")

    def revoke(self, form: dict[str, str], authorization: str | None) -> None:
        client = self._authenticate(form, authorization)
        row = self.store.one("SELECT t.grant_id, g.client_id FROM tokens t JOIN grants g ON g.id=t.grant_id "
                             "WHERE t.hash=?", digest(form.get("token") or ""))
        if row is not None and row["client_id"] == client["id"]:
            self.store.revoke_grant(row["grant_id"], "client_revoked")

    # ------------------------------------------------------------------ resource server

    def bearer(self, header: str | None):
        """The live grant behind an access token, or None."""
        scheme, _, token = (header or "").partition(" ")
        if scheme.lower() != "bearer" or not token.startswith("cla_") or len(token) > 128:
            return None
        now = self.store.clock()
        row = self.store.one(
            "SELECT g.*, t.scopes AS narrowed FROM tokens t JOIN grants g ON g.id=t.grant_id WHERE t.hash=? AND t.kind='access' "
            "AND t.expires>? AND g.revoked IS NULL AND g.expires>? AND g.resource=?",
            digest(token), now, now, self.resource)
        if row is None:
            return None
        if (row["last_used"] or 0) < now - 60:
            with self.store.lock:
                self.store.db.execute("UPDATE grants SET last_used=? WHERE id=?", (now, row["id"]))
        # a scope the operator switched off ends at once, also for agents connected earlier
        scopes = [s for s in (row["narrowed"] or row["scopes"]).split() if s in self.scopes]
        return {**dict(row), "scopes": " ".join(scopes)}
