#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Personal Matrix event_id_only -> FCM HTTP v1 gateway. No chat content."""

from __future__ import annotations

import argparse
from collections import Counter, OrderedDict
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import hashlib
import hmac
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
import os
from pathlib import Path
import re
import secrets
import select
import signal
import socket
import sqlite3
import ssl
import stat
import threading
import time
from typing import Callable
import urllib.request
import urllib.parse

APP_ID = "pl.personal.chat"
ENDPOINT = "/_matrix/push/v1/notify"
REMINDER_ENDPOINT = "/internal/reminder"
REGISTER_ENDPOINT = "/_personal/push/v1/register"
DIAGNOSTICS_ENDPOINT = "/_personal/diagnostics/v1/upload"
# Outage alerts: the worker reports in, the phone asks (README).
WORKER_HEALTH_ENDPOINT = "/internal/health"
HEALTH_TOKEN_ENDPOINT = "/_personal/health/v1/token"
HEALTH_STATUS_ENDPOINT = "/_personal/health/v1/status"
MAX_FCM_DATA_BYTES = 3500
# Counters of requests that publish nothing are kept in memory and written at
# most this often (or by the next publish transaction, or at shutdown).
STATS_FLUSH_SECONDS = 60
# Dynamic registrations kept per OpenID-verified account; the least recently
# registered one is evicted (a phone re-enrolls after logout/login with a new
# Matrix device id, so older rows of the same account become stale).
MAX_DEVICES_PER_ACCOUNT = 8
# FCM's own upper bound for android.ttl (28 days).
MAX_FCM_TTL_SECONDS = 28 * 86400
LOG = logging.getLogger("personal-push")
PATH_NAMES = {ENDPOINT: "notify", REMINDER_ENDPOINT: "reminder", REGISTER_ENDPOINT: "register",
              DIAGNOSTICS_ENDPOINT: "diagnostics", "/healthz": "healthz",
              WORKER_HEALTH_ENDPOINT: "worker_health", HEALTH_TOKEN_ENDPOINT: "health_token",
              HEALTH_STATUS_ENDPOINT: "health_status"}
# Only fixed enum/count names ever reach logs or the stats table.
_STAT_NAME = re.compile(r"[a-z0-9_.]{1,80}")
_ENUM_VALUE = re.compile(r"[A-Za-z0-9_+./-]{1,64}")
_UA_PRODUCT = re.compile(r"([A-Za-z0-9._-]{1,32})(?:/([A-Za-z0-9._-]{1,16}))?")
# Diagnostics upload (docs/diagnostics-upload.md).
DIAG_PLATFORMS = frozenset({"android", "macos", "linux", "ios", "windows", "web", "fuchsia"})
DIAG_APP = re.compile(r"[0-9A-Za-z.+-]{1,32}")
DIAG_INSTALL = re.compile(r"[0-9a-f]{32}")
DIAG_BATCH = re.compile(r"[A-Za-z0-9_-]{22,64}")
DIAG_KIND = re.compile(r"[a-z][a-z0-9_.]{0,47}")
DIAG_KEY = re.compile(r"[a-z][a-z0-9_]{0,23}")
DIAG_STRING = re.compile(r"[A-Za-z0-9_.:+-]{0,48}")
DIAG_MAX_RECORDS = 1000
DIAG_MAX_VALUES = 16
DIAG_INT_LIMIT = 2 ** 53
DIAG_UPLOADS_PER_HOUR = 120
# Homeserver OpenID checks for diagnostics per minute, counted apart from the
# registration budget (REGISTRATION_OPENID_PER_MINUTE) so uploads never use it up.
DIAG_OPENID_PER_MINUTE = 10
REGISTRATION_OPENID_PER_MINUTE = 20
# Retry-After for a full diagnostics pool or a transient storage failure.
DIAG_RETRY_SECONDS = 30
DIAG_PRUNE_SECONDS = 3600
DIAG_BATCH_KEEP_SECONDS = 7 * 86400
# A device clock further off than this is not trusted to pick the day file.
DIAG_FUTURE_SECONDS = 2 * 86400
# Problem codes a worker may report; content-free by construction.
HEALTH_ISSUE = re.compile(r"bridge_server_signed_out|bridge_server_unreachable|matrix_sync_stalled|"
                          r"transcripts_stuck|ai_key_rejected|ai_credit_empty|reminders_stuck|"
                          r"network_signed_out:[a-z0-9_-]{1,32}")
HEALTH_MAX_ISSUES = 16
# Read-only status tokens: the least recently issued one of an account goes first.
HEALTH_TOKENS_PER_ACCOUNT = 8
HEALTH_TOKEN_SECONDS = 400 * 86400
HEALTH_TOKENS_PER_HOUR = 20
# Verified OpenID proofs: sha256(access_token) -> (owner, expiry).
PROOF_CACHE_ENTRIES = 64


class GatewayError(Exception):
    def __init__(self, status: int, code: str, retry_after: int | None = None, *, reason: str | None = None):
        self.status, self.code, self.retry_after = status, code, retry_after
        self.reason = reason
        super().__init__(code)


def ua_product(value) -> str:
    """First User-Agent product token only (e.g. Synapse/1.2); never free text."""
    if not isinstance(value, str):
        return "-"
    match = _UA_PRODUCT.match(value.strip())
    if not match:
        return "-"
    return match.group(1) + (f"/{match.group(2)}" if match.group(2) else "")


class RequestTrace:
    """Content-free per-request accounting.

    Holds only enums and counts: never tokens, nonces, Matrix IDs, IP addresses,
    bodies or header values other than the sanitized User-Agent product token.
    """

    def __init__(self, path: str, ua: str = "-"):
        self.path = path if path in PATH_NAMES.values() else "other"
        self.ua = ua if _ENUM_VALUE.fullmatch(ua or "") else "-"
        self.started = time.monotonic()
        self.status: int | None = None
        self.reason = "-"
        self.fields: dict[str, object] = {}
        self.tallies: dict[str, Counter] = {}
        self.counts: Counter = Counter()
        self._flushed: Counter = Counter()
        self.logged = False

    def field(self, name: str, value):
        if isinstance(value, bool):
            value = int(value)
        if isinstance(value, int) or (isinstance(value, str) and _ENUM_VALUE.fullmatch(value)):
            self.fields[name] = value

    def tally(self, category: str, value: str, n: int = 1):
        """Count a per-device/per-send enum, both for the log line and stats."""
        self.tallies.setdefault(category, Counter())[value] += n
        self.count(f"{category}.{value}", n)

    def count(self, name: str, n: int = 1):
        stat = f"{self.path}.{name}"
        if _STAT_NAME.fullmatch(stat):
            self.counts[stat] += n

    def finish(self, status: int, reason: str | None = None):
        # The first outcome wins; a failed reply after a processed request does
        # not rewrite what the gateway actually did.
        if self.status is not None:
            return
        self.status = status
        self.count("requests")
        self.count(f"status.{status}")
        if reason and _ENUM_VALUE.fullmatch(reason):
            self.reason = reason
            self.count(f"reason.{reason}")

    def take_pending(self) -> Counter:
        pending = self.counts - self._flushed
        self._flushed = Counter(self.counts)
        return pending

    def line(self) -> str:
        parts = [f"path={self.path}", f"status={self.status if self.status is not None else '-'}",
                 f"reason={self.reason}"]
        for name, value in self.fields.items():
            parts.append(f"{name}={value}")
        for category, values in self.tallies.items():
            present = sorted(key for key, n in values.items() if n)
            parts.append(f"{category}={'+'.join(present) if present else '-'}")
        parts.append(f"ua={self.ua}")
        parts.append(f"ms={int((time.monotonic() - self.started) * 1000)}")
        return "req " + " ".join(parts)


class ConfigError(Exception):
    def __str__(self):
        return "Invalid private push configuration"


def private_json(path: str | Path, maximum: int = 65536) -> dict:
    """Read only an explicitly selected regular owner-only file, no symlinks."""
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
            raise ConfigError()
        if info.st_uid not in (os.geteuid(), 0):
            raise ConfigError()
        with os.fdopen(fd, "rb", closefd=False) as file:
            raw = file.read(maximum + 1)
        if len(raw) > maximum:
            raise ConfigError()
        value = json.loads(raw)
        if not isinstance(value, dict):
            raise ConfigError()
        return value
    finally:
        os.close(fd)


@dataclass(frozen=True, repr=False)
class Registration:
    pushkey: str
    app_id: str
    nonce: str


@dataclass(frozen=True, repr=False)
class Config:
    project_id: str
    service_account_file: str
    registrations: tuple[Registration, ...]
    state_directory: str = "/var/lib/personal-push-gateway"
    bind: str = "127.0.0.1"
    port: int = 8088
    max_body_bytes: int = 16384
    max_devices: int = 8
    rate_per_minute: int = 120
    max_concurrency: int = 8
    request_timeout_seconds: int = 8
    provider_timeout_seconds: int = 8
    dedup_seconds: int = 86400
    max_dedup_entries: int = 20000
    # How long FCM keeps a message push or reminder wake for a phone that is
    # offline (airplane mode overnight). Count-only pushes keep COUNTS_TTL_SECONDS.
    message_ttl_seconds: int = 86400
    reminder_credential_file: str | None = None
    # Explicit operator pins: never discover or fetch a host supplied by a phone.
    registration_openid_server: str = "matrix.beeper.com"
    registration_openid_origin: str = "https://matrix.beeper.com"
    registration_allowed_users_sha256: tuple[str, ...] = ()
    # Diagnostics upload: own body cap (the other endpoints keep max_body_bytes),
    # day files kept this long and at most this many bytes in total.
    diagnostics_max_body_bytes: int = 262144
    diagnostics_retention_days: int = 30
    diagnostics_max_total_bytes: int = 500 * 1024 * 1024
    # Uploads in progress at once, apart from max_concurrency: a full pool
    # answers 503 at once and never waits for (or holds) a push slot.
    diagnostics_max_concurrency: int = 2

    @classmethod
    def load(cls, path: str | Path) -> Config:
        try:
            value = private_json(path)
            registrations = tuple(Registration(**item) for item in value.pop("registrations"))
            config = cls(registrations=registrations, **value)
            config.validate()
            return config
        except Exception:
            raise ConfigError() from None

    def validate(self):
        origin = urllib.parse.urlsplit(self.registration_openid_origin)
        if (origin.scheme != "https" or not origin.hostname or origin.username or origin.password
                or origin.path or origin.query or origin.fragment
                or not re.fullmatch(r"[a-zA-Z0-9.-]+", self.registration_openid_server)
                or len(self.registration_allowed_users_sha256) > 16
                or any(not isinstance(item, str) or not re.fullmatch(r"[a-f0-9]{64}", item)
                       for item in self.registration_allowed_users_sha256)):
            raise ConfigError()
        if self.bind not in ("127.0.0.1", "::1"):
            raise ConfigError()
        if not re.fullmatch(r"[a-z][a-z0-9-]{4,28}[a-z0-9]", self.project_id):
            raise ConfigError()
        if not Path(self.service_account_file).is_absolute() or not Path(self.state_directory).is_absolute():
            raise ConfigError()
        if self.reminder_credential_file is not None and not Path(self.reminder_credential_file).is_absolute():
            raise ConfigError()
        for name, low, high in (
            ("port", 1, 65535), ("max_body_bytes", 1024, 65536),
            ("max_devices", 1, 8), ("rate_per_minute", 1, 600),
            ("max_concurrency", 1, 16), ("request_timeout_seconds", 1, 15),
            ("provider_timeout_seconds", 1, 15), ("dedup_seconds", 60, 604800),
            ("max_dedup_entries", 100, 100000), ("message_ttl_seconds", 60, MAX_FCM_TTL_SECONDS),
            ("diagnostics_max_body_bytes", 1024, 1048576), ("diagnostics_retention_days", 1, 365),
            ("diagnostics_max_total_bytes", 1048576, 64 * 1024 ** 3), ("diagnostics_max_concurrency", 1, 8),
        ):
            val = getattr(self, name)
            if type(val) is not int or not low <= val <= high:
                raise ConfigError()
        if len(self.registrations) > 16:
            raise ConfigError()
        unique = set()
        for reg in self.registrations:
            if not isinstance(reg.pushkey, str) or not 16 <= len(reg.pushkey) <= 2048:
                raise ConfigError()
            if reg.pushkey in unique or not valid_app_id(reg.app_id):
                raise ConfigError()
            unique.add(reg.pushkey)
            if not isinstance(reg.nonce, str) or not re.fullmatch(r"[A-Za-z0-9_-]{43,128}", reg.nonce):
                raise ConfigError()


def valid_app_id(value):
    return isinstance(value, str) and len(value) <= 64 and bool(
        re.fullmatch(r"pl\.personal\.chat(?:\.[A-Za-z0-9_-]+)?", value)
    )


def count_data(value):
    if value is None:
        return {}
    if not isinstance(value, dict):
        raise GatewayError(400, "M_BAD_JSON", reason="counts")
    output = {}
    for key in ("unread", "missed_calls"):
        if key not in value:
            continue
        val = value[key]
        if type(val) is not int or not 0 <= val <= 2147483647:
            raise GatewayError(400, "M_BAD_JSON", reason="counts")
        output[key] = val
    return output


def routing_data(notification):
    """FCM v1 data values are strings; SDK accepts counts/devices JSON strings."""
    counts = count_data(notification.get("counts"))
    output = {"counts": json.dumps(counts, separators=(",", ":")), "devices": "[]"}
    event, room = notification.get("event_id"), notification.get("room_id")
    if event is not None:
        if not isinstance(event, str) or not event.startswith("$") or not 2 <= len(event.encode()) <= 512:
            raise GatewayError(400, "M_BAD_JSON", reason="event")
        if not isinstance(room, str) or not room.startswith("!") or not 2 <= len(room.encode()) <= 512:
            raise GatewayError(400, "M_BAD_JSON", reason="event")
        output.update(event_id=event, room_id=room)
    elif room is not None:
        raise GatewayError(400, "M_BAD_JSON", reason="event")
    if len(json.dumps(output, separators=(",", ":")).encode()) > MAX_FCM_DATA_BYTES:
        raise GatewayError(413, "M_TOO_LARGE", reason="too_large")
    # content, sender, sender_display_name, room_name, tweaks and pusher data are
    # never copied. No default_payload extension can bypass this allowlist.
    return output


@dataclass(frozen=True)
class PublishResult:
    status: str  # accepted | rejected | transient
    retry_after: int = 60
    # Google refused the gateway's own credentials: nothing is delivered to
    # anyone until the operator acts. Any other failure passes by itself.
    credentials: bool = False


# Per-device send states that ask the caller to retry later (503 Retry-After).
_RETRY_STATES = ("ratelimited", "inflight", "transient")


@dataclass(frozen=True, repr=False)
class NotifyRequest:
    """A validated notify request: content-free routing data and the devices
    whose registration and nonce matched. Never logged."""
    data: dict
    event: str | None
    priority: str
    authorized: dict
    rejected: list


def provider_result(status: int, body: bytes, retry_after: str | None = None):
    if 200 <= status < 300:
        return PublishResult("accepted")
    delay = 60
    if retry_after is not None and retry_after.isdigit():
        delay = max(60, min(int(retry_after), 3600))
    try:
        payload = json.loads(body)
        details = payload.get("error", {}).get("details", [])
        fcm_codes = {entry.get("errorCode") for entry in details if isinstance(entry, dict)
                     and entry.get("@type") == "type.googleapis.com/google.firebase.fcm.v1.FcmError"}
    except (ValueError, AttributeError, TypeError):
        fcm_codes = set()
    # Generic 400/403/404 may be payload/project/IAM errors. Do not revoke valid
    # pushers merely because gateway configuration/provider authentication failed.
    if "UNREGISTERED" in fcm_codes or "SENDER_ID_MISMATCH" in fcm_codes:
        return PublishResult("rejected")
    return PublishResult("transient", delay, credentials=status in (401, 403))


MAX_RESPONSE_BYTES = 65536
# The User-Agent urllib used to send: some front ends refuse requests without one.
_USER_AGENT = f"Python-urllib/{urllib.request.__version__}"
# The peer closed an idle keep-alive connection before answering the request.
# Timeouts are never in this list: they are never retried.
_STALE_CONNECTION = (ConnectionResetError, ConnectionAbortedError, BrokenPipeError, ssl.SSLEOFError)
_TLS_CONTEXT = None
_TLS_LOCK = threading.Lock()


def tls_context() -> ssl.SSLContext:
    """One verifying TLS context for all provider/identity requests.

    Built once, so the CA bundle is not reloaded for every connection (an
    SSLContext is safe to share between threads).
    """
    global _TLS_CONTEXT
    with _TLS_LOCK:
        if _TLS_CONTEXT is None:
            context = ssl.create_default_context()
            context.set_alpn_protocols(["http/1.1"])
            _TLS_CONTEXT = context
        return _TLS_CONTEXT


def _https_connection(host, port, timeout):
    return http.client.HTTPSConnection(host, port, timeout=timeout, context=tls_context())


def _idle_connection_usable(connection) -> bool:
    """An idle keep-alive socket must have nothing to read: EOF or data while
    idle means the peer closed it or sent something unexpected."""
    sock = getattr(connection, "sock", None)
    if sock is None:
        return False
    try:
        if isinstance(sock, ssl.SSLSocket) and sock.pending():
            return False
        if hasattr(select, "poll"):
            poller = select.poll()
            poller.register(sock, select.POLLIN)
            return not poller.poll(0)
        return not select.select([sock], [], [], 0)[0]
    except (OSError, ValueError):
        return False


class ConnectionPool:
    """Keep-alive HTTPS connections shared by all request threads.

    A connection serves one request at a time: it is taken out of the pool and
    put back only after its response was read completely. No proxies (plain
    http.client never reads proxy settings), no redirects (http.client never
    follows them; a 3xx is returned like any other error reply), HTTPS with the
    shared verifying context only. Keys are the few hosts this code calls (FCM,
    Google OAuth, the operator-pinned OpenID origin).
    """
    MAX_IDLE_PER_HOST = 4
    MAX_IDLE_SECONDS = 30

    def __init__(self, connect: Callable = _https_connection):
        self._connect = connect
        self._lock = threading.Lock()
        self._idle: dict[tuple[str, int], list] = {}

    def _take(self, key, timeout, *, fresh=False):
        stale = []
        connection = None
        with self._lock:
            idle = self._idle.get(key, [])
            while idle and not fresh:
                candidate, since = idle.pop()
                if time.monotonic() - since < self.MAX_IDLE_SECONDS and _idle_connection_usable(candidate):
                    connection = candidate
                    break
                stale.append(candidate)
        for candidate in stale:
            candidate.close()
        if connection is not None:
            connection.timeout = timeout
            connection.sock.settimeout(timeout)
            return connection, True
        return self._connect(key[0], key[1], timeout), False

    def _put(self, key, connection):
        with self._lock:
            idle = self._idle.setdefault(key, [])
            if len(idle) < self.MAX_IDLE_PER_HOST:
                idle.append((connection, time.monotonic()))
                return
        connection.close()

    def _discard(self, key):
        with self._lock:
            idle = self._idle.pop(key, [])
        for connection, _ in idle:
            connection.close()

    def close(self):
        with self._lock:
            idle, self._idle = self._idle, {}
        for entries in idle.values():
            for connection, _ in entries:
                connection.close()

    def request(self, url, *, method="GET", body=None, headers=None, timeout=8):
        parts = urllib.parse.urlsplit(url)
        if (parts.scheme != "https" or not parts.hostname
                or parts.username is not None or parts.password is not None):
            raise ValueError("Only HTTPS URLs are allowed")
        key = (parts.hostname, parts.port or 443)
        target = (parts.path or "/") + (f"?{parts.query}" if parts.query else "")
        names = {name.lower() for name in (headers or {})}
        request_headers = {}
        if "user-agent" not in names:
            request_headers["User-Agent"] = _USER_AGENT
        if body is not None and "content-type" not in names:
            request_headers["Content-Type"] = "application/x-www-form-urlencoded"
        request_headers.update(headers or {})
        for attempt in (1, 2):
            connection, reused = self._take(key, timeout, fresh=attempt > 1)
            keep = False
            try:
                try:
                    connection.request(method, target, body=body, headers=request_headers)
                    response = connection.getresponse()
                except _STALE_CONNECTION:
                    if not reused or attempt > 1:
                        raise
                    # The peer closed this idle connection without answering:
                    # retry once on a new connection (other idle ones of this
                    # host are dropped as well).
                    self._discard(key)
                    continue
                try:
                    data = response.read(MAX_RESPONSE_BYTES + 1)
                    complete = response.isclosed()
                finally:
                    response.close()
                oversized = len(data) > MAX_RESPONSE_BYTES
                # Only a completely read response leaves the connection reusable.
                keep = complete and not oversized and not response.will_close
                if 200 <= response.status < 300:
                    if oversized:
                        raise GatewayError(503, "M_UNAVAILABLE", 60)
                    return response.status, dict(response.headers), data
                return response.status, dict(response.headers), data[:MAX_RESPONSE_BYTES]
            finally:
                if keep:
                    self._put(key, connection)
                else:
                    connection.close()


_POOL = ConnectionPool()


def http_request(url, *, method="GET", body=None, headers=None, timeout=8):
    """HTTPS request on a shared keep-alive connection: bounded reply size,
    per-operation timeout, no proxy, no redirect."""
    return _POOL.request(url, method=method, body=body, headers=headers, timeout=timeout)


class OAuthRequest:
    """google-auth transport.Request adapter; auth never leaves Google OAuth."""
    def __init__(self, timeout):
        self.timeout = timeout

    def __call__(self, url, method="GET", body=None, headers=None, timeout=None, **kwargs):
        from google.auth.exceptions import TransportError
        if url != "https://oauth2.googleapis.com/token":
            raise TransportError("OAuth endpoint blocked")
        try:
            status, response_headers, data = http_request(url, method=method, body=body,
                headers=headers, timeout=min(timeout or self.timeout, self.timeout))
            return type("OAuthResponse", (), {"status": status, "headers": response_headers, "data": data})()
        except Exception:
            raise TransportError("OAuth transport failed") from None


COUNTS_COLLAPSE_KEY = "counts"
# A badge/read-state update is only worth its newest value and soon stale.
COUNTS_TTL_SECONDS = 3600


def is_count_only(data: dict[str, str]) -> bool:
    """A read-state/badge update: no event to show and no reminder wake."""
    return not data.get("event_id") and "personal_wake" not in data


def refused_credentials(error: Exception) -> bool:
    """Whether Google answered that the service account key is not valid, as
    opposed to an unreachable or overloaded token endpoint."""
    from google.auth.exceptions import RefreshError
    return isinstance(error, RefreshError) and not getattr(error, "retryable", False)


class FcmPublisher:
    # Default for publishers built without __init__ (tests); see Config.
    message_ttl = Config.message_ttl_seconds

    def __init__(self, config: Config):
        from google.oauth2 import service_account
        info = private_json(config.service_account_file)
        if (info.get("type") != "service_account" or info.get("project_id") != config.project_id
                or info.get("token_uri") != "https://oauth2.googleapis.com/token"
                or not isinstance(info.get("client_email"), str)
                or not info["client_email"].endswith(f"@{config.project_id}.iam.gserviceaccount.com")
                or info.get("universe_domain", "googleapis.com") != "googleapis.com"):
            raise ConfigError()
        self.credentials = service_account.Credentials.from_service_account_info(
            info, scopes=["https://www.googleapis.com/auth/firebase.messaging"])
        self.project_id = config.project_id
        self.timeout = config.provider_timeout_seconds
        self.message_ttl = config.message_ttl_seconds
        self.auth_request = OAuthRequest(self.timeout)
        self.auth_lock = threading.Lock()

    def publish(self, token: str, data: dict[str, str], priority: str):
        url = f"https://fcm.googleapis.com/v1/projects/{self.project_id}/messages:send"
        try:
            headers = {"Content-Type": "application/json"}
            with self.auth_lock:
                try:
                    self.credentials.before_request(self.auth_request, "POST", url, headers)
                except Exception as error:
                    return PublishResult("transient", credentials=refused_credentials(error))
            count_only = is_count_only(data)
            # FCM silently drops a message whose TTL ran out while the phone was
            # offline. Message pushes and reminder wakes are kept for
            # message_ttl_seconds (24 h by default), so a night in airplane mode
            # still delivers them; the phone also catches up after one push.
            ttl = COUNTS_TTL_SECONDS if count_only else self.message_ttl
            android = {"priority": priority, "ttl": f"{ttl}s", "restricted_package_name": APP_ID}
            if count_only:
                # FCM keeps only the newest message per collapse key while the
                # phone is idle or offline, so a Doze window delivers one count
                # update instead of every queued one. Message pushes and
                # reminder wakes stay non-collapsible.
                android["collapse_key"] = COUNTS_COLLAPSE_KEY
            body = {"message": {"token": token, "data": data, "android": android}}
            status, response_headers, response_body = http_request(url, method="POST",
                body=json.dumps(body, separators=(",", ":")).encode(), headers=headers, timeout=self.timeout)
            return provider_result(status, response_body, response_headers.get("Retry-After"))
        except Exception:
            return PublishResult("transient")


class Gateway:
    def __init__(self, config: Config, publisher, *, clock: Callable = time.time):
        config.validate()
        self.config, self.publisher, self.clock = config, publisher, clock
        self.registrations = {reg.pushkey: reg for reg in config.registrations}
        self.invalid_tokens = set()
        self.lock = threading.RLock()
        # Dedup digests of sends handed to the provider and not yet recorded;
        # `settled` (on the global lock) wakes requests waiting for them.
        self.inflight: set[str] = set()
        self.settled = threading.Condition(self.lock)
        self.registration_attempts = []
        # Verified OpenID proofs (diagnostics only): sha256(token) -> (owner, expiry).
        self.proof_lock = threading.Lock()
        self.proof_cache: "OrderedDict[str, tuple[str, float]]" = OrderedDict()
        # Diagnostics uploads never take the global lock: one lock of their own
        # serializes the idempotency check, the day-file appends and pruning.
        self.diag_lock = threading.Lock()
        self.diag_uploads: dict[str, list[float]] = {}  # owner digest -> upload times
        self.diag_last_prune = None
        self.diag_slots = threading.BoundedSemaphore(config.diagnostics_max_concurrency)
        self.diag_openid_attempts = []  # guarded by proof_lock, never by the global lock
        self.rate = {}  # only SHA-256 digests of registered tokens, bounded by config
        # Counters not yet written to the stats table (refused, unauthorized or
        # malformed requests). Never holds anything but fixed enum names.
        self.pending_lock = threading.Lock()
        self.pending: Counter = Counter()
        self.last_flush = clock()
        self.reminder_token = None
        if config.reminder_credential_file is not None:
            token = private_json(config.reminder_credential_file).get("token")
            if not isinstance(token, str) or not re.fullmatch(r"[A-Za-z0-9_-]{43,128}", token):
                raise ConfigError()
            self.reminder_token = token
        state = Path(config.state_directory)
        state.mkdir(mode=0o700, parents=True, exist_ok=True)
        if state.stat().st_mode & 0o077:
            raise ConfigError()
        self.db_path = state / "push_state.sqlite"
        with self.database() as db:
            db.execute("CREATE TABLE IF NOT EXISTS accepted (digest TEXT PRIMARY KEY, expires REAL NOT NULL)")
            db.execute("CREATE TABLE IF NOT EXISTS invalid (digest TEXT PRIMARY KEY)")
            db.execute("CREATE TABLE IF NOT EXISTS registrations (owner TEXT NOT NULL, app_id TEXT NOT NULL, "
                       "pushkey TEXT NOT NULL UNIQUE, nonce TEXT NOT NULL, PRIMARY KEY (owner, app_id))")
            # Content-free counters: fixed enum names, counts and last-update time.
            db.execute("CREATE TABLE IF NOT EXISTS stats (name TEXT PRIMARY KEY, n INTEGER NOT NULL, last REAL NOT NULL)")
            db.execute("CREATE TABLE IF NOT EXISTS diag_batches (batch TEXT PRIMARY KEY, stored INT, dropped INT, received INT)")
            self.invalid_tokens = {r[0] for r in db.execute("SELECT digest FROM invalid")}
            # Outage alerts: the last word of the worker, since when FCM refuses
            # the gateway's credentials, and hashed status tokens.
            db.execute("CREATE TABLE IF NOT EXISTS health (name TEXT PRIMARY KEY, value TEXT NOT NULL)")
            db.execute("CREATE TABLE IF NOT EXISTS health_tokens (digest TEXT PRIMARY KEY, owner TEXT NOT NULL, "
                       "created REAL NOT NULL)")
            health = {name: json.loads(value) for name, value in db.execute("SELECT name, value FROM health")}
            # Replaced, never mutated: status answers read them without a lock
            # and never open the database, whoever asks.
            self.health_tokens = {digest: (owner, created) for digest, owner, created in
                                  db.execute("SELECT digest, owner, created FROM health_tokens")}
        self.started_at = int(clock())
        self.worker_health = health.get("worker", {"seenAt": None, "issues": []})
        self.push_failing_since = health.get("push_failing_since")
        self.health_lock = threading.Lock()
        self.health_mints: dict[str, list[float]] = {}  # owner digest -> issue times
        with self.database() as db:
            # Only register() writes registrations; the snapshot is replaced (never
            # mutated) after each committed change, so classification needs no lock.
            self.active = self.active_registrations(db)
        self.db_path.chmod(0o600)

    # -- content-free accounting -------------------------------------------------

    def note_busy(self):
        with self.pending_lock:
            self.pending["server.busy"] += 1

    def write_stats(self, db, trace: RequestTrace | None):
        """Add the trace's and all deferred counters inside the caller's transaction."""
        pending = trace.take_pending() if trace is not None else Counter()
        with self.pending_lock:
            pending.update(self.pending)
            self.pending = Counter()
            self.last_flush = self.clock()
        now = self.clock()
        for name, n in sorted(pending.items()):
            if n > 0 and _STAT_NAME.fullmatch(name):
                db.execute("INSERT INTO stats (name, n, last) VALUES (?, ?, ?) ON CONFLICT(name) "
                           "DO UPDATE SET n = n + excluded.n, last = excluded.last", (name, n, now))

    def flush(self, trace: RequestTrace | None):
        """Write counters now; only for requests that already passed authentication."""
        if trace is not None and not (trace.counts - trace._flushed):
            return
        try:
            with self.lock, self.database() as db:
                self.write_stats(db, trace)
        except Exception:
            LOG.error("stats_write_failed")

    def defer(self, trace: RequestTrace | None):
        """Keep counters of a request that wrote nothing in memory.

        Refused, unauthorized and malformed requests never take the global lock
        or open the database themselves: their counters join the next publish
        transaction or a flush at most every STATS_FLUSH_SECONDS.
        """
        if trace is not None:
            pending = trace.take_pending()
            if pending:
                with self.pending_lock:
                    self.pending.update(pending)
        self.maybe_flush()

    def maybe_flush(self):
        """Periodic best-effort flush; never waits for the global lock."""
        with self.pending_lock:
            if not self.pending or self.clock() - self.last_flush < STATS_FLUSH_SECONDS:
                return
        if not self.lock.acquire(blocking=False):
            return  # an in-flight publish writes them in its transaction
        try:
            self._write_pending()
        finally:
            self.lock.release()

    def flush_pending(self, timeout: float = 5):
        """Best effort at shutdown (and in tests): write deferred counters now."""
        if not self.lock.acquire(timeout=timeout):
            LOG.error("stats_write_failed")
            return
        try:
            self._write_pending()
        finally:
            self.lock.release()

    def _write_pending(self):
        with self.pending_lock:
            if not self.pending:
                return
        try:
            with self.database() as db:
                self.write_stats(db, None)
        except Exception:
            LOG.error("stats_write_failed")

    @staticmethod
    def _failed(trace: RequestTrace, error: GatewayError):
        trace.finish(error.status, error.reason or error.code.lower())

    # -- registration -----------------------------------------------------------

    def register(self, packet, trace: RequestTrace | None = None):
        trace = trace if trace is not None else RequestTrace("register")
        try:
            result = self._register(packet, trace)
        except GatewayError as error:
            self._failed(trace, error)
            self.defer(trace)
            raise
        trace.finish(200, "registered")
        self.flush(trace)
        return result

    def _register(self, packet, trace):
        if not self.config.registration_allowed_users_sha256:
            raise GatewayError(503, "M_REGISTRATION_DISABLED", 300, reason="disabled")
        if (not isinstance(packet, dict) or set(packet) != {
                "app_id", "pushkey", "nonce", "account_sha256", "openid"}):
            raise GatewayError(400, "M_BAD_JSON", reason="envelope")
        reg = Registration(packet["pushkey"], packet["app_id"], packet["nonce"])
        if (not valid_app_id(reg.app_id) or not reg.app_id.startswith(APP_ID + ".")
                or not isinstance(reg.pushkey, str) or not 16 <= len(reg.pushkey) <= 2048
                or not isinstance(reg.nonce, str) or not re.fullmatch(r"[A-Za-z0-9_-]{43,128}", reg.nonce)):
            raise GatewayError(400, "M_BAD_JSON", reason="registration")
        owner = packet["account_sha256"]
        if not isinstance(owner, str) or owner not in self.config.registration_allowed_users_sha256:
            raise GatewayError(403, "M_FORBIDDEN", reason="account")
        self._verify_openid(owner, packet["openid"])
        token_digest = hashlib.sha256(reg.pushkey.encode()).hexdigest()
        with self.lock:
            with self.database() as db:
                active, cleared = self._store_registration(db, owner, reg, token_digest, trace)
            # Published only after the commit succeeded.
            self.active = active
            if cleared or token_digest in self.invalid_tokens:
                # The app has just proved it holds this token: an earlier FCM
                # UNREGISTERED/SENDER_ID_MISMATCH no longer applies.
                self.invalid_tokens.discard(token_digest)
                trace.count("invalid_cleared")
        return {"registered": True}

    def _verify_openid(self, owner, proof, *, diagnostics=False):
        """Check a Matrix OpenID proof for `owner` (an allowed account digest)
        on the operator-pinned origin. For `diagnostics`, a token verified
        before is trusted again until its own expiry (at most 1 h) without
        asking the homeserver (only its SHA-256 is kept, in memory), and
        homeserver checks count against a budget of their own: uploads can
        never use up registration's."""
        if (not isinstance(proof, dict) or set(proof) != {"access_token", "matrix_server_name", "token_type", "expires_in"}
                or proof.get("matrix_server_name") != self.config.registration_openid_server
                or proof.get("token_type") != "Bearer"
                or type(proof.get("expires_in")) is not int or not 1 <= proof["expires_in"] <= 3600
                or not isinstance(proof.get("access_token"), str)
                or not 1 <= len(proof["access_token"]) <= 4096):
            raise GatewayError(403, "M_FORBIDDEN", reason="proof")
        digest = hashlib.sha256(proof["access_token"].encode()).hexdigest() if diagnostics else None
        if digest is not None:
            with self.proof_lock:
                entry = self.proof_cache.get(digest)
                if entry is not None and self.clock() < entry[1]:
                    if entry[0] != owner:
                        raise GatewayError(403, "M_FORBIDDEN", reason="openid_subject")
                    return "cached"
                if entry is not None:
                    del self.proof_cache[digest]
        # Bounded budget even when a caller forges proxy/client headers; one
        # per endpoint family, so random diagnostics proofs cannot lock out
        # registration.
        if diagnostics:
            lock, name, limit = self.proof_lock, "diag_openid_attempts", DIAG_OPENID_PER_MINUTE
        else:
            lock, name, limit = self.lock, "registration_attempts", REGISTRATION_OPENID_PER_MINUTE
        with lock:
            now = self.clock()
            attempts = [at for at in getattr(self, name) if now - at < 60]
            if len(attempts) >= limit:
                setattr(self, name, attempts)
                raise GatewayError(429, "M_LIMIT_EXCEEDED", 60, reason="rate_limited")
            attempts.append(now)
            setattr(self, name, attempts)
        try:
            status, _, raw = http_request(self.config.registration_openid_origin
                + "/_matrix/federation/v1/openid/userinfo?"
                + urllib.parse.urlencode({"access_token": proof["access_token"]}),
                timeout=self.config.provider_timeout_seconds)
            if status in (401, 403):
                raise GatewayError(403, "M_FORBIDDEN", reason="openid_rejected")
            if status != 200:
                raise GatewayError(503, "M_UNAVAILABLE", 60, reason="openid_unavailable")
            identity = json.loads(raw)
            subject = identity.get("sub") if isinstance(identity, dict) else None
            if (not isinstance(subject, str) or not subject.startswith("@")
                    or hashlib.sha256(subject.encode()).hexdigest() != owner):
                raise GatewayError(403, "M_FORBIDDEN", reason="openid_subject")
        except GatewayError:
            raise
        except Exception:
            raise GatewayError(503, "M_UNAVAILABLE", 60, reason="openid_unavailable") from None
        if digest is not None:
            with self.proof_lock:
                self.proof_cache[digest] = (owner, self.clock() + proof["expires_in"])
                self.proof_cache.move_to_end(digest)
                while len(self.proof_cache) > PROOF_CACHE_ENTRIES:
                    self.proof_cache.popitem(last=False)
        return "verified"

    def _store_registration(self, db, owner, reg, token_digest, trace):
        previous = db.execute("SELECT owner, app_id FROM registrations WHERE pushkey = ?", (reg.pushkey,)).fetchone()
        if previous is not None and previous[0] != owner:
            # Another account can never claim a registered token.
            raise GatewayError(409, "M_CONFLICT", reason="conflict")
        if reg.pushkey in self.registrations:
            static = self.registrations[reg.pushkey]
            if static.app_id != reg.app_id:
                raise GatewayError(409, "M_CONFLICT", reason="conflict")
        if previous is not None and previous[1] != reg.app_id:
            # Same verified account, new Matrix device id (logout/login): move
            # the token to the new app id in this transaction.
            db.execute("DELETE FROM registrations WHERE pushkey = ?", (reg.pushkey,))
            trace.count("moved")
        existing = db.execute("SELECT 1 FROM registrations WHERE owner = ? AND app_id = ?", (owner, reg.app_id)).fetchone()
        if not existing:
            count = db.execute("SELECT COUNT(*) FROM registrations WHERE owner = ?", (owner,)).fetchone()[0]
            excess = count - MAX_DEVICES_PER_ACCOUNT + 1
            if excess > 0:
                db.execute("DELETE FROM registrations WHERE rowid IN (SELECT rowid FROM registrations "
                           "WHERE owner = ? ORDER BY rowid ASC LIMIT ?)", (owner, excess))
                trace.count("evicted", excess)
        # One transaction replaces a rotated token; retries are idempotent.
        # Delete + insert gives the row a new (highest) rowid, so rowid order is
        # "least recently registered first" without a schema change (an older
        # gateway version still works with this database after a rollback).
        db.execute("DELETE FROM registrations WHERE owner = ? AND app_id = ?", (owner, reg.app_id))
        db.execute("INSERT INTO registrations VALUES (?, ?, ?, ?)", (owner, reg.app_id, reg.pushkey, reg.nonce))
        trace.count("replaced" if existing else "added")
        # Same transaction: a verified registration lifts the token's blacklist.
        cleared = db.execute("DELETE FROM invalid WHERE digest = ?", (token_digest,)).rowcount > 0
        return self.active_registrations(db), cleared

    def active_registrations(self, db):
        rows = db.execute("SELECT owner, app_id, pushkey, nonce FROM registrations").fetchall()
        # An enrolled app supersedes its legacy static registration, including
        # after account revocation. Never resurrect an old token on restart.
        enrolled_apps = {row[1] for row in rows}
        registrations = {key: reg for key, reg in self.registrations.items() if reg.app_id not in enrolled_apps}
        for owner, app_id, pushkey, nonce in rows:
            if owner in self.config.registration_allowed_users_sha256:
                registrations[pushkey] = Registration(pushkey, app_id, nonce)
        return registrations

    @contextmanager
    def database(self):
        db = sqlite3.connect(self.db_path, timeout=2)
        try:
            with db:
                yield db
        finally:
            db.close()

    # -- diagnostics upload -------------------------------------------------------

    def diagnostics(self, packet, trace: RequestTrace | None = None):
        trace = trace if trace is not None else RequestTrace("diagnostics")
        try:
            result = self._diagnostics(packet, trace)
        except GatewayError as error:
            self._failed(trace, error)
            self.defer(trace)
            raise
        # Counters join the next flush: an upload never takes the global lock
        # for its own accounting.
        self.defer(trace)
        return result

    def _diagnostics(self, packet, trace):
        if not self.config.registration_allowed_users_sha256:
            raise GatewayError(503, "M_REGISTRATION_DISABLED", 300, reason="disabled")
        if (not isinstance(packet, dict)
                or set(packet) != {"account_sha256", "openid", "device", "batch", "records"}):
            raise GatewayError(400, "M_BAD_JSON", reason="envelope")
        device = packet["device"]
        if (not isinstance(device, dict) or set(device) != {"platform", "app", "install"}
                or device["platform"] not in DIAG_PLATFORMS
                or not isinstance(device["app"], str) or not DIAG_APP.fullmatch(device["app"])
                or not isinstance(device["install"], str) or not DIAG_INSTALL.fullmatch(device["install"])):
            raise GatewayError(400, "M_BAD_JSON", reason="device")
        batch = packet["batch"]
        if not isinstance(batch, str) or not DIAG_BATCH.fullmatch(batch):
            raise GatewayError(400, "M_BAD_JSON", reason="batch")
        records = packet["records"]
        if not isinstance(records, list) or len(records) > DIAG_MAX_RECORDS:
            raise GatewayError(400, "M_BAD_JSON", reason="records")
        trace.field("records", len(records))
        trace.field("platform", device["platform"])
        owner = packet["account_sha256"]
        if not isinstance(owner, str) or owner not in self.config.registration_allowed_users_sha256:
            raise GatewayError(403, "M_FORBIDDEN", reason="account")
        trace.field("proof", self._verify_openid(owner, packet["openid"], diagnostics=True))
        now = self.clock()
        with self.diag_lock:
            # Per verified account, after the proof: nobody else can use it up.
            recent = [at for at in self.diag_uploads.get(owner, []) if now - at < 3600]
            if len(recent) >= DIAG_UPLOADS_PER_HOUR:
                self.diag_uploads[owner] = recent
                retry = max(1, int(3600 - (now - recent[0])) + 1)
                raise GatewayError(429, "M_LIMIT_EXCEEDED", retry, reason="account_rate")
            recent.append(now)
            self.diag_uploads[owner] = recent
            try:
                return self._diag_store(device, batch, records, now, trace)
            except (sqlite3.Error, OSError):
                # Transient (database locked, disk full, I/O): the client keeps
                # the batch and retries; the failed attempt does not count
                # against the account's hourly limit.
                if now in recent:
                    recent.remove(now)
                raise GatewayError(503, "M_UNAVAILABLE", DIAG_RETRY_SECONDS, reason="storage") from None

    def _diag_store(self, device, batch, records, now, trace):
        """Under diag_lock: idempotency check, day-file appends, batch row and
        hourly retention."""
        with self.database() as db:
            known = db.execute("SELECT stored, dropped FROM diag_batches WHERE batch = ?", (batch,)).fetchone()
        if known is not None:
            trace.field("stored", known[0])
            trace.field("dropped", known[1])
            trace.finish(200, "duplicate")
            return {"stored": known[0], "dropped": known[1]}
        received = int(now * 1000)
        lines: dict[str, list[str]] = {}
        dropped = 0
        for record in records:
            clean = diag_record(record)
            if clean is None:
                dropped += 1
                continue
            clean["rt"] = received
            clean["p"] = device["platform"]
            day = diag_day(clean["t"], now, self.config.diagnostics_retention_days)
            lines.setdefault(day, []).append(json.dumps(clean, separators=(",", ":"), sort_keys=True))
        stored = sum(len(day_lines) for day_lines in lines.values())
        root = self._diag_root()
        if lines:
            directory = root / device["install"]
            _private_dir(directory)
            for day, day_lines in sorted(lines.items()):
                _append_private(directory / f"{day}.jsonl", "".join(line + "\n" for line in day_lines))
        self._diag_device(root, device, received)
        with self.database() as db:
            db.execute("INSERT OR IGNORE INTO diag_batches VALUES (?, ?, ?, ?)",
                       (batch, stored, dropped, received))
        trace.field("stored", stored)
        trace.field("dropped", dropped)
        if dropped:
            trace.count("records.dropped", dropped)
        if stored:
            trace.count("records.stored", stored)
        if self.diag_last_prune is None or now - self.diag_last_prune >= DIAG_PRUNE_SECONDS:
            self.diag_last_prune = now
            try:
                trace.field("pruned", self._diag_prune(root, now))
            except (sqlite3.Error, OSError):
                # The batch is stored: a failed cleanup is retried next hour
                # and never turns a stored upload into an error.
                trace.count("prune_failed")
        trace.finish(200, "stored")
        return {"stored": stored, "dropped": dropped}

    def _diag_root(self) -> Path:
        root = Path(self.config.state_directory) / "diagnostics"
        _private_dir(root)
        return root

    def _diag_device(self, root: Path, device, received: int):
        """devices.json: install -> platform, app version, first and last seen (ms)."""
        path = root / "devices.json"
        devices = _read_devices(path)
        entry = devices.get(device["install"])
        first = entry.get("first") if isinstance(entry, dict) and type(entry.get("first")) is int else received
        devices[device["install"]] = {"platform": device["platform"], "app": device["app"],
                                      "first": first, "last": received}
        _write_private_json(path, devices)

    def _diag_prune(self, root: Path, now: float) -> int:
        """Delete day files past retention, then the oldest days over the total
        cap; forget idempotency keys after a week. Returns files removed."""
        cutoff = (datetime.fromtimestamp(now, timezone.utc).date()
                  - timedelta(days=self.config.diagnostics_retention_days)).isoformat()
        files = []
        removed = 0
        for directory in root.iterdir():
            if not directory.is_dir() or directory.is_symlink() or not DIAG_INSTALL.fullmatch(directory.name):
                continue
            for path in directory.iterdir():
                if not re.fullmatch(r"\d{4}-\d{2}-\d{2}\.jsonl", path.name) or path.is_symlink():
                    continue
                day = path.name[:10]
                if day < cutoff:
                    path.unlink(missing_ok=True)
                    removed += 1
                    continue
                files.append((day, directory.name, path, path.stat().st_size))
        total = sum(size for *_, size in files)
        for day, _, path, size in sorted(files):
            if total <= self.config.diagnostics_max_total_bytes:
                break
            path.unlink(missing_ok=True)
            removed += 1
            total -= size
        for directory in root.iterdir():
            if directory.is_dir() and not directory.is_symlink() and DIAG_INSTALL.fullmatch(directory.name):
                try:
                    directory.rmdir()  # only when empty
                except OSError:
                    pass
        path = root / "devices.json"
        devices = _read_devices(path)
        keep_ms = int((now - self.config.diagnostics_retention_days * 86400) * 1000)
        kept = {install: entry for install, entry in devices.items()
                if isinstance(entry, dict) and type(entry.get("last")) is int and entry["last"] >= keep_ms}
        if kept != devices:
            _write_private_json(path, kept)
        with self.database() as db:
            db.execute("DELETE FROM diag_batches WHERE received < ?", (int((now - DIAG_BATCH_KEEP_SECONDS) * 1000),))
        return removed

    # -- Matrix push gateway ----------------------------------------------------

    def notify(self, packet, trace: RequestTrace | None = None):
        trace = trace if trace is not None else RequestTrace("notify")
        try:
            # Validation and device classification touch neither the global lock
            # nor the database: an unauthenticated caller cannot serialize or
            # write anything.
            request = self._classify(packet, self.active, trace)
        except GatewayError as error:
            self._failed(trace, error)
            self.defer(trace)
            raise
        if not request.authorized:
            result = {"rejected": list(dict.fromkeys(request.rejected))}
            trace.finish(200, "ok" if not result["rejected"] else "rejected_devices")
            self.defer(trace)
            return result
        return self._publish(request, trace)

    def _classify(self, packet, registrations, trace) -> "NotifyRequest":
        if not isinstance(packet, dict) or not isinstance(packet.get("notification"), dict):
            raise GatewayError(400, "M_BAD_JSON", reason="envelope")
        notification = packet["notification"]
        data = routing_data(notification)
        devices = notification.get("devices")
        if not isinstance(devices, list) or len(devices) > self.config.max_devices:
            raise GatewayError(400, "M_BAD_JSON", reason="devices")
        event = data.get("event_id")
        priority_hint = notification.get("prio", "high")
        trace.field("devices", len(devices))
        trace.field("event", bool(event))
        trace.count("kind.event" if event else "kind.counts")
        authorized: dict[str, Registration] = {}
        rejected = []
        skipped = 0
        unknown = mismatch = 0
        for device in devices:
            if not isinstance(device, dict) or not isinstance(device.get("pushkey"), str):
                raise GatewayError(400, "M_BAD_JSON", reason="devices")
            key = device["pushkey"]
            if not 1 <= len(key) <= 2048:
                raise GatewayError(400, "M_BAD_JSON", reason="devices")
        for device in devices:
            key = device["pushkey"]
            reg = registrations.get(key)
            if reg is None:
                unknown += 1
                rejected.append(key)
                continue
            if device.get("app_id") != reg.app_id:
                mismatch += 1
                rejected.append(key)
                continue
            extra = device.get("data")
            extra = extra if isinstance(extra, dict) else {}
            requested = extra.get("format")
            trace.tally("format", "ok" if requested == "event_id_only" else "missing" if requested is None else "other")
            nonce = extra.get("gateway_nonce")
            if not isinstance(nonce, str) or not nonce:
                nonce_state = "missing"
            elif hmac.compare_digest(nonce.encode(), reg.nonce.encode()):
                nonce_state = "ok"
            else:
                nonce_state = "mismatch"
            trace.tally("nonce", nonce_state)
            if nonce_state != "ok":
                # A per-device problem must never stall the homeserver's queue:
                # no error status (which causes back-off) and no rejection (which
                # deletes the pusher). Nothing is published for this device.
                skipped += 1
                continue
            # A format mismatch with a valid nonce still publishes: routing_data
            # never copies content, so the FCM payload is identical either way.
            authorized.setdefault(key, reg)
        trace.field("authorized", len(authorized))
        trace.field("skipped", skipped)
        trace.field("unknown", unknown)
        trace.field("appid_mismatch", mismatch)
        if unknown:
            trace.count("device.unknown", unknown)
        if mismatch:
            trace.count("device.appid_mismatch", mismatch)
        if skipped:
            trace.count("device.skipped", skipped)
        priority = "high" if event and priority_hint == "high" else "normal"
        if authorized:
            trace.field("prio", priority)
            # Normal-priority FCM waits for Doze maintenance windows and cannot
            # start the phone's short foreground service: count how often the
            # homeserver asks for it.
            trace.count(f"prio.{priority}")
        return NotifyRequest(data, event, priority, authorized, rejected)

    def _publish(self, request: "NotifyRequest", trace):
        data, event = request.data, request.event
        targets = []
        for key, reg in request.authorized.items():
            digest = hashlib.sha256(json.dumps([key, data.get("room_id"), event],
                separators=(",", ":")).encode()).hexdigest() if event else None
            targets.append((key, digest, lambda key=key, reg=reg: self.active.get(key) == reg))

        def conclude(outcomes):
            retry = max((after for _, state, after in outcomes if state in _RETRY_STATES), default=None)
            if retry:
                # FCM-accepted dedup rows and counters are already kept in this
                # transaction; invalid tokens stay rejected on the retry.
                raise GatewayError(503, "M_UNAVAILABLE", retry, reason="fcm_retry")
            rejected = list(request.rejected) + [
                key for key, state, _ in outcomes if state in ("invalid_token", "rejected")]
            result = {"rejected": list(dict.fromkeys(rejected))}
            return result, "ok" if not result["rejected"] else "rejected_devices"

        return self._dispatch(trace, targets, data, request.priority, conclude)

    # -- provider sends -----------------------------------------------------------

    def _dispatch(self, trace, targets, payload, priority, conclude):
        """Publish `payload` to (pushkey, dedup digest, still-current check) targets.

        The global lock covers bookkeeping only, never provider I/O. Under the
        lock each device is classified (changed, invalid token, dedup, rate
        limit) and its send is reserved as in flight; the lock is released for
        the provider calls; then the outcomes, the reply (`conclude`) and the
        counters are committed in one transaction and the reservations end. A
        repeat of a send still in flight waits for its outcome, so concurrent
        identical notifications cause one provider call per device.
        """
        outcomes = [None] * len(targets)
        sends = []
        result = failure = None
        released = False
        deadline = time.monotonic() + 2 * self.config.provider_timeout_seconds
        try:
            with self.lock:
                now = self.clock()
                with self.database() as db:
                    db.execute("DELETE FROM accepted WHERE expires <= ?", (now,))
                    # Never wait for another send inside a write transaction:
                    # that sender needs the database to record its outcome.
                    db.commit()
                    # One global order: requests naming the same devices in a
                    # different order never wait for each other in a cycle.
                    for index in sorted(range(len(targets)), key=lambda i: targets[i][1] or ""):
                        key, digest, current = targets[index]
                        token_digest = hashlib.sha256(key.encode()).hexdigest()
                        state = self._reserve(db, token_digest, digest, current, now, deadline)
                        if state == "send":
                            sends.append((index, key, token_digest, digest))
                        else:
                            outcomes[index] = (key, state, 60)
            sends.sort()
            results = []
            for _, key, _, _ in sends:
                try:
                    results.append(self.publisher.publish(key, dict(payload), priority))
                except Exception:
                    results.append(PublishResult("transient"))
            with self.lock:
                try:
                    with self.database() as db:
                        for (index, key, token_digest, digest), outcome in zip(sends, results):
                            status = outcome.status if outcome.status in ("accepted", "rejected") else "transient"
                            if status == "rejected":
                                self.invalid_tokens.add(token_digest)
                                db.execute("INSERT OR IGNORE INTO invalid VALUES (?)", (token_digest,))
                            elif status == "accepted" and digest:
                                db.execute("INSERT OR REPLACE INTO accepted VALUES (?, ?)",
                                    (digest, now + self.config.dedup_seconds))
                                db.execute("DELETE FROM accepted WHERE digest IN ("
                                    "SELECT digest FROM accepted ORDER BY expires DESC, digest DESC LIMIT -1 OFFSET ?)",
                                    (self.config.max_dedup_entries,))
                            outcomes[index] = (key, status, outcome.retry_after)
                        self._note_credentials(db, results, trace)
                        for _, state, _ in outcomes:
                            if state == "changed":
                                # Rotated or replaced while this request waited.
                                trace.count("device.changed")
                            else:
                                trace.tally("fcm", state)
                        try:
                            result, reason = conclude(outcomes)
                        except GatewayError as error:
                            failure = error
                            self._failed(trace, error)
                        else:
                            trace.finish(200, reason)
                        self.write_stats(db, trace)
                finally:
                    self._release(sends)
                    released = True
        finally:
            if sends and not released:
                with self.lock:
                    self._release(sends)
        if failure is not None:
            raise failure
        return result

    def _note_credentials(self, db, results, trace):
        """Under the global lock: since when Google refuses the gateway itself.
        An answer about a device proves the credentials work; an overloaded or
        unreachable provider proves nothing."""
        if any(outcome.status in ("accepted", "rejected") for outcome in results):
            if self.push_failing_since is not None:
                db.execute("DELETE FROM health WHERE name = 'push_failing_since'")
                self.push_failing_since = None
        elif any(outcome.credentials for outcome in results):
            trace.count("fcm.credentials")
            if self.push_failing_since is None:
                self.push_failing_since = int(self.clock())
                db.execute("INSERT OR REPLACE INTO health VALUES ('push_failing_since', ?)",
                           (json.dumps(self.push_failing_since),))

    def _reserve(self, db, token_digest, digest, current, now, deadline):
        """Under the global lock: classify one device; "send" reserves its send."""
        while True:
            if not current():
                return "changed"
            if token_digest in self.invalid_tokens:
                return "invalid_token"
            if digest is None:
                break
            # fetchall() ends the statement: no read lock is kept while waiting.
            if db.execute("SELECT 1 FROM accepted WHERE digest = ?", (digest,)).fetchall():
                return "dedup"
            if digest not in self.inflight:
                break
            # The same device/event is with the provider right now: wait for its
            # outcome (accepted -> dedup, failed -> this request sends).
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return "inflight"
            self.settled.wait(remaining)
        minute = int(now // 60)
        old_minute, old_count = self.rate.get(token_digest, (minute, 0))
        count = old_count if old_minute == minute else 0
        if count >= self.config.rate_per_minute:
            return "ratelimited"
        self.rate[token_digest] = (minute, count + 1)
        if digest is not None:
            self.inflight.add(digest)
        return "send"

    def _release(self, sends):
        """Under the global lock: end in-flight reservations, wake waiters."""
        for _, _, _, digest in sends:
            if digest is not None:
                self.inflight.discard(digest)
        self.settled.notify_all()

    # -- worker reminder relay ------------------------------------------------------

    def reminder(self, packet, authorization, peer, trace: RequestTrace | None = None):
        trace = trace if trace is not None else RequestTrace("reminder")
        try:
            hint = self._reminder_hint(packet, authorization, peer)
        except GatewayError as error:
            self._failed(trace, error)
            self.defer(trace)
            raise
        return self._reminder(hint, trace)

    def _authorize_worker(self, authorization, peer):
        if self.reminder_token is None:
            raise GatewayError(404, "M_UNRECOGNIZED", reason="disabled")
        if peer not in ("127.0.0.1", "::1"):
            raise GatewayError(403, "M_FORBIDDEN", reason="peer")
        expected = f"Bearer {self.reminder_token}"
        if not isinstance(authorization, str) or not hmac.compare_digest(authorization.encode(), expected.encode()):
            raise GatewayError(403, "M_FORBIDDEN", reason="auth")

    def _reminder_hint(self, packet, authorization, peer):
        self._authorize_worker(authorization, peer)
        if not isinstance(packet, dict) or set(packet) != {"hintId", "emittedAt"}:
            raise GatewayError(400, "M_BAD_JSON", reason="envelope")
        hint = packet["hintId"]
        if not isinstance(hint, str) or not re.fullmatch(r"[a-f0-9]{64}", hint):
            raise GatewayError(400, "M_BAD_JSON", reason="hint")
        try:
            stamp = packet["emittedAt"]
            if not isinstance(stamp, str) or len(stamp) > 40:
                raise ValueError()
            parsed = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
            if parsed.tzinfo is None or parsed.utcoffset() != timedelta(0):
                raise ValueError()
        except (TypeError, ValueError):
            raise GatewayError(400, "M_BAD_JSON", reason="emitted_at") from None
        # No permanent age expiry: a worker may retain a due hint while devices
        # are being configured. emittedAt is validated but never logged/stored.
        return hint

    def _reminder(self, hint, trace):
        # Every active device of every allowed account: the relay credential is
        # not bound to one account (see README). The wake is content-free.
        with self.lock:
            tokens = [key for key in self.active
                      if hashlib.sha256(key.encode()).hexdigest() not in self.invalid_tokens]
        trace.field("devices", len(tokens))
        if not tokens:
            error = GatewayError(503, "M_NO_DEVICES", 300, reason="no_devices")
            self._failed(trace, error)
            self.flush(trace)
            raise error
        targets = [(key, hashlib.sha256(json.dumps(["reminder", key, hint], separators=(",", ":")).encode()).hexdigest(),
                    lambda key=key: key in self.active) for key in tokens]

        def conclude(outcomes):
            retry = max((after for _, state, after in outcomes if state in _RETRY_STATES), default=None)
            if retry:
                raise GatewayError(503, "M_UNAVAILABLE", retry, reason="fcm_retry")
            if not any(state in ("accepted", "dedup") for _, state, _ in outcomes):
                raise GatewayError(503, "M_NO_DEVICES", 300, reason="no_valid_devices")
            return {"accepted": True, "state": "fcm_accepted"}, "ok"

        return self._dispatch(trace, targets, {"personal_wake": "reminder"}, "high", conclude)

    # -- outage alerts --------------------------------------------------------------

    def report_worker(self, packet, authorization, peer, trace):
        """The worker's loop turns, and these problems last (codes and times)."""
        self._authorize_worker(authorization, peer)
        now = int(self.clock())
        if (not isinstance(packet, dict) or set(packet) != {"v", "issues"} or type(packet["v"]) is not int
                or packet["v"] != 1 or not isinstance(packet["issues"], list)
                or len(packet["issues"]) > HEALTH_MAX_ISSUES):
            raise GatewayError(400, "M_BAD_JSON", reason="envelope")
        for issue in packet["issues"]:
            if (not isinstance(issue, dict) or set(issue) != {"code", "since"}
                    or not isinstance(issue["code"], str) or not HEALTH_ISSUE.fullmatch(issue["code"])
                    or type(issue["since"]) is not int or not 0 < issue["since"] <= now + 300):
                raise GatewayError(400, "M_BAD_JSON", reason="issue")
        trace.field("issues", len(packet["issues"]))
        with self.health_lock:
            self.worker_health = {"seenAt": now, "issues": packet["issues"]}
            try:
                with self.database() as db:
                    db.execute("INSERT OR REPLACE INTO health VALUES ('worker', ?)",
                               (json.dumps(self.worker_health, separators=(",", ":")),))
            except sqlite3.Error:
                # Kept in memory; only a restart right now would forget it.
                trace.count("storage")
        return {}

    def issue_health_token(self, packet, trace):
        """A read-only token for `health_status`, for a verified account. Only
        its SHA-256 is kept."""
        if not self.config.registration_allowed_users_sha256:
            raise GatewayError(503, "M_REGISTRATION_DISABLED", 300, reason="disabled")
        if not isinstance(packet, dict) or set(packet) != {"account_sha256", "openid"}:
            raise GatewayError(400, "M_BAD_JSON", reason="envelope")
        owner = packet["account_sha256"]
        if not isinstance(owner, str) or owner not in self.config.registration_allowed_users_sha256:
            raise GatewayError(403, "M_FORBIDDEN", reason="account")
        trace.field("proof", self._verify_openid(owner, packet["openid"], diagnostics=True))
        now = self.clock()
        token = secrets.token_urlsafe(32)
        with self.health_lock:
            recent = [at for at in self.health_mints.get(owner, []) if now - at < 3600]
            if len(recent) >= HEALTH_TOKENS_PER_HOUR:
                raise GatewayError(429, "M_LIMIT_EXCEEDED", 3600, reason="account_rate")
            try:
                with self.database() as db:
                    db.execute("DELETE FROM health_tokens WHERE created <= ?", (now - HEALTH_TOKEN_SECONDS,))
                    db.execute("INSERT INTO health_tokens VALUES (?, ?, ?)",
                               (hashlib.sha256(token.encode()).hexdigest(), owner, now))
                    db.execute("DELETE FROM health_tokens WHERE rowid IN (SELECT rowid FROM health_tokens "
                               "WHERE owner = ? ORDER BY rowid DESC LIMIT -1 OFFSET ?)",
                               (owner, HEALTH_TOKENS_PER_ACCOUNT))
                    rows = db.execute("SELECT digest, owner, created FROM health_tokens").fetchall()
            except sqlite3.Error:
                raise GatewayError(503, "M_UNAVAILABLE", 60, reason="storage") from None
            self.health_mints[owner] = recent + [now]
            self.health_tokens = {digest: (holder, created) for digest, holder, created in rows}
        return {"token": token}

    def health_status(self, authorization):
        token = authorization[7:] if isinstance(authorization, str) and authorization.startswith("Bearer ") else ""
        now = self.clock()
        owner, created = self.health_tokens.get(
            hashlib.sha256(token.encode(errors="replace")).hexdigest(), (None, 0))
        if owner not in self.config.registration_allowed_users_sha256 or now - created >= HEALTH_TOKEN_SECONDS:
            raise GatewayError(401, "M_UNKNOWN_TOKEN", reason="token")
        return {"v": 1, "now": int(now), "startedAt": self.started_at, "worker": self.worker_health,
                "push": {"failingSince": self.push_failing_since}}



def diag_record(record):
    """A validated copy of one diagnostics record, or None (never logged)."""
    if not isinstance(record, dict) or not {"t", "k"} <= set(record) or not set(record) <= {"t", "k", "v"}:
        return None
    stamp, kind = record["t"], record["k"]
    if type(stamp) is not int or not 0 <= stamp <= DIAG_INT_LIMIT:
        return None
    if not isinstance(kind, str) or not DIAG_KIND.fullmatch(kind):
        return None
    clean = {"t": stamp, "k": kind}
    if "v" in record:
        values = record["v"]
        if not isinstance(values, dict) or len(values) > DIAG_MAX_VALUES:
            return None
        for key, value in values.items():
            if not isinstance(key, str) or not DIAG_KEY.fullmatch(key):
                return None
            if isinstance(value, bool):
                continue
            if type(value) is int:
                if not -DIAG_INT_LIMIT <= value <= DIAG_INT_LIMIT:
                    return None
                continue
            if isinstance(value, str) and DIAG_STRING.fullmatch(value):
                continue
            return None
        clean["v"] = dict(values)
    return clean


def diag_day(stamp_ms: int, now: float, retention_days: int) -> str:
    """UTC day file of a record; an absurd device clock uses the receive day."""
    seconds = stamp_ms / 1000
    if seconds > now + DIAG_FUTURE_SECONDS or seconds < now - retention_days * 86400:
        seconds = now
    return datetime.fromtimestamp(seconds, timezone.utc).date().isoformat()


def _private_dir(path: Path):
    if path.is_symlink():
        raise OSError("diagnostics path is a symlink")
    path.mkdir(mode=0o700, exist_ok=True)
    if stat.S_IMODE(path.stat().st_mode) != 0o700:
        path.chmod(0o700)


def _append_private(path: Path, text: str):
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        if stat.S_IMODE(os.fstat(fd).st_mode) != 0o600:
            os.fchmod(fd, 0o600)
        data = text.encode()
        while data:
            data = data[os.write(fd, data):]
    finally:
        os.close(fd)


def _read_devices(path: Path) -> dict:
    try:
        with open(path, "rb") as file:
            value = json.loads(file.read(4 * 1024 * 1024))
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def _write_private_json(path: Path, value):
    temporary = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        with os.fdopen(fd, "wb", closefd=False) as file:
            file.write(json.dumps(value, separators=(",", ":"), sort_keys=True).encode())
            file.flush()
            os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(temporary, path)


def read_stats(state_directory: str | Path) -> dict:
    """Read-only operator view: counters and table sizes, never secrets or IDs."""
    path = Path(state_directory) / "push_state.sqlite"
    report = {"stats": {}, "tables": {}, "hints": []}
    if not path.is_file():
        report["hints"].append("no_state_database")
        return report
    # mode=ro never creates, migrates or locks the live database for writing.
    db = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)
    try:
        tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        for table in ("registrations", "invalid", "accepted"):
            if table in tables:
                report["tables"][table] = db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0]
        if "health" in tables and db.execute("SELECT 1 FROM health WHERE name = 'push_failing_since'").fetchone():
            report["hints"].append("fcm_refuses_gateway_credentials")
        if "stats" in tables:
            for name, n, last in db.execute("SELECT name, n, last FROM stats ORDER BY name"):
                report["stats"][name] = {
                    "n": n, "last": datetime.fromtimestamp(last, timezone.utc).isoformat(timespec="seconds")}
    finally:
        db.close()
    stats = {name: value["n"] for name, value in report["stats"].items()}
    def total(prefix):
        return sum(n for name, n in stats.items() if name.startswith(prefix))
    if not stats:
        report["hints"].append("no_counters_yet")
    if not total("notify.requests"):
        report["hints"].append("no_notify_requests_since_stats_enabled")
    if total("notify.status.4"):
        report["hints"].append("notify_requests_refused_check_reasons")
    if total("notify.nonce.missing") or total("notify.nonce.mismatch"):
        report["hints"].append("pusher_nonce_problem_reregister_phone")
    if total("notify.format.other") or total("notify.format.missing"):
        # The homeserver sends full notifications (content) to the gateway; the
        # gateway still forwards only ids, but the pusher should be re-set up.
        report["hints"].append("pusher_format_not_event_id_only")
    if total("notify.device.unknown") or total("notify.device.appid_mismatch"):
        report["hints"].append("unregistered_pusher_reregister_phone")
    if total("notify.fcm.transient") or total("notify.fcm.ratelimited") or total("notify.fcm.inflight"):
        report["hints"].append("fcm_retries_seen")
    if total("notify.fcm.accepted"):
        report["hints"].append("fcm_accepted_check_phone_diagnostics")
    if total("notify.prio.normal"):
        report["hints"].append("normal_priority_pushes_may_wait_for_doze")
    return report


class Handler(BaseHTTPRequestHandler):
    server_version = "PersonalPush"
    sys_version = ""

    def log_message(self, *_):
        pass

    def reply(self, status, value, retry_after=None):
        encoded = json.dumps(value, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(encoded)))
        if retry_after is not None:
            self.send_header("Retry-After", str(retry_after))
        self.end_headers()
        self.wfile.write(encoded)

    def trace(self):
        path = getattr(self, "path", "")
        headers = getattr(self, "headers", None)
        return RequestTrace(PATH_NAMES.get(path, "other"),
                            ua_product(headers.get("User-Agent") if headers is not None else None))

    def respond(self, trace, status, value, retry_after=None, reason=None):
        # Exactly one content-free line per request (enums, counts, UA product,
        # ms), written before the reply so it is never lost to a disconnect.
        trace.finish(status, reason)
        if not trace.logged:
            trace.logged = True
            LOG.info(trace.line())
        self.reply(status, value, retry_after)

    def finish_trace(self, trace):
        if not trace.logged:
            trace.logged = True
            LOG.info(trace.line())
        # Whatever the request did not write itself stays in memory; the reply
        # is already sent and this never waits for the global lock.
        self.server.gateway.defer(trace)

    def do_GET(self):
        trace = self.trace()
        try:
            if self.path == "/healthz":
                self.respond(trace, 200, {"ready": True}, reason="ok")
            elif self.path == HEALTH_STATUS_ENDPOINT:
                try:
                    result = self.server.gateway.health_status(self.headers.get("Authorization"))
                except GatewayError as error:
                    self.respond(trace, error.status, {"errcode": error.code}, reason=error.reason)
                else:
                    self.respond(trace, 200, result, reason="ok")
            else:
                status = 405 if self.path == ENDPOINT else 404
                self.respond(trace, status, {"errcode": "M_UNRECOGNIZED"},
                             reason="method" if status == 405 else "unknown_path")
        finally:
            self.finish_trace(trace)

    def do_POST(self):
        trace = self.trace()
        diag_slot = False
        try:
            if self.path not in (ENDPOINT, REMINDER_ENDPOINT, REGISTER_ENDPOINT, DIAGNOSTICS_ENDPOINT,
                                 WORKER_HEALTH_ENDPOINT, HEALTH_TOKEN_ENDPOINT):
                raise GatewayError(404, "M_UNRECOGNIZED", reason="unknown_path")
            config = self.server.gateway.config
            if self.path == DIAGNOSTICS_ENDPOINT:
                # Own small pool: a full one answers at once, and a running
                # upload (body read, OpenID check) hands back its push slot.
                if not self.server.gateway.diag_slots.acquire(blocking=False):
                    raise GatewayError(503, "M_UNAVAILABLE", DIAG_RETRY_SECONDS, reason="diag_busy")
                diag_slot = True
                release = getattr(self.server, "release_slot", None)
                if release is not None:
                    release()
            # Each path has its own cap: only the diagnostics upload is large.
            cap = config.diagnostics_max_body_bytes if self.path == DIAGNOSTICS_ENDPOINT else config.max_body_bytes
            if self.headers.get("Transfer-Encoding") is not None:
                raise GatewayError(400, "M_BAD_JSON", reason="te")
            length = self.headers.get("Content-Length")
            if length is None or not length.isdigit():
                raise GatewayError(411, "M_BAD_JSON", reason="no_length")
            if not 1 <= int(length) <= cap:
                raise GatewayError(413, "M_TOO_LARGE", reason="too_large")
            if self.headers.get("Content-Type", "").split(";")[0].lower() != "application/json":
                raise GatewayError(415, "M_BAD_JSON", reason="content_type")
            body = self.rfile.read(int(length))
            if len(body) != int(length):
                raise GatewayError(400, "M_BAD_JSON", reason="short_body")
            try:
                packet = json.loads(body)
            except (ValueError, UnicodeError):
                raise GatewayError(400, "M_BAD_JSON", reason="bad_json") from None
            if self.path == REGISTER_ENDPOINT:
                result = self.server.gateway.register(packet, trace)
            elif self.path == DIAGNOSTICS_ENDPOINT:
                result = self.server.gateway.diagnostics(packet, trace)
            elif self.path == REMINDER_ENDPOINT:
                result = self.server.gateway.reminder(packet, self.headers.get("Authorization"),
                                                      self.client_address[0], trace)
            elif self.path == WORKER_HEALTH_ENDPOINT:
                result = self.server.gateway.report_worker(packet, self.headers.get("Authorization"),
                                                           self.client_address[0], trace)
                # One a minute: counted, but not a journal line each.
                trace.logged = True
            elif self.path == HEALTH_TOKEN_ENDPOINT:
                result = self.server.gateway.issue_health_token(packet, trace)
            else:
                result = self.server.gateway.notify(packet, trace)
            self.respond(trace, 200, result)
        except GatewayError as error:
            self.respond(trace, error.status, {"errcode": error.code}, error.retry_after,
                         reason=error.reason or error.code.lower())
        except (OSError, ValueError):
            self.respond(trace, 503, {"errcode": "M_UNAVAILABLE"}, 60, reason="io")
        except Exception:
            LOG.error("request_failed")
            self.respond(trace, 503, {"errcode": "M_UNAVAILABLE"}, 60, reason="internal")
        finally:
            if diag_slot:
                self.server.gateway.diag_slots.release()
            self.finish_trace(trace)

    def do_PUT(self):
        trace = self.trace()
        status = 405 if self.path == ENDPOINT else 404
        try:
            self.respond(trace, status, {"errcode": "M_UNRECOGNIZED"},
                         reason="method" if status == 405 else "unknown_path")
        finally:
            self.finish_trace(trace)

    do_DELETE = do_PUT
    do_OPTIONS = do_PUT
    do_PATCH = do_PUT
    do_HEAD = do_PUT
    do_TRACE = do_PUT

    def send_error(self, code, message=None, explain=None):
        # BaseHTTPRequestHandler otherwise emits HTML containing request data.
        path = getattr(self, "path", "")
        status = (405 if path == ENDPOINT else 404) if code == 501 else code
        trace = RequestTrace(PATH_NAMES.get(path, "other"))
        try:
            self.respond(trace, status, {"errcode": "M_UNRECOGNIZED" if code == 501 else "M_BAD_JSON"},
                         reason="method" if code == 501 else "malformed")
        finally:
            self.finish_trace(trace)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 16

    def __init__(self, gateway, address=None):
        self.gateway = gateway
        self.slots = threading.BoundedSemaphore(gateway.config.max_concurrency)
        # Whether the current request thread still holds its slot (see release_slot).
        self.held = threading.local()
        if gateway.config.bind == "::1":
            self.address_family = socket.AF_INET6
        if address is not None and address[0] not in ("127.0.0.1", "::1"):
            raise ConfigError()
        super().__init__(address or (gateway.config.bind, gateway.config.port), Handler)

    def get_request(self):
        socket_, address = super().get_request()
        socket_.settimeout(self.gateway.config.request_timeout_seconds)
        return socket_, address

    def process_request(self, request, address):
        if not self.slots.acquire(blocking=False):
            LOG.info("req path=- status=503 reason=busy")
            self.gateway.note_busy()
            try:
                request.sendall(b"HTTP/1.0 503 Service Unavailable\r\nContent-Length: 0\r\nRetry-After: 60\r\n\r\n")
            finally:
                self.shutdown_request(request)
            return
        try:
            super().process_request(request, address)
        except Exception:
            self.slots.release()
            raise

    def process_request_thread(self, request, address):
        self.held.slot = True
        try:
            super().process_request_thread(request, address)
        finally:
            self.release_slot()

    def release_slot(self):
        """Give the calling request thread's push slot back early (diagnostics
        runs on its own pool); safe to call more than once."""
        if getattr(self.held, "slot", False):
            self.held.slot = False
            self.slots.release()

    def service_actions(self):
        # Runs between polls of serve_forever: periodic flush of deferred
        # counters even when no further request arrives.
        super().service_actions()
        self.gateway.maybe_flush()

    def handle_error(self, request, address):
        LOG.error("connection_failed")


def _interrupt(*_):
    raise KeyboardInterrupt()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True, help="Owner-only private configuration file")
    parser.add_argument("--check", action="store_true", help="Validate local files without provider calls")
    parser.add_argument("--stats", action="store_true",
                        help="Print content-free counters as JSON (read-only; no provider or network request)")
    args = parser.parse_args()
    os.umask(0o077)
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    for name in ("google", "urllib3", "requests"):
        logging.getLogger(name).setLevel(logging.CRITICAL)
    try:
        config = Config.load(args.config)
        if args.stats:
            print(json.dumps(read_stats(config.state_directory), indent=2, sort_keys=True))
            return
        publisher = FcmPublisher(config)
        if args.check:
            print("Private configuration validated; no provider request made")
            return
        gateway = Gateway(config, publisher)
        # systemd stops with SIGTERM: leave serve_forever and write deferred
        # counters (best effort) before exiting.
        signal.signal(signal.SIGTERM, _interrupt)
        try:
            with Server(gateway) as server:
                LOG.info("gateway_ready_loopback")
                server.serve_forever()
        finally:
            gateway.flush_pending()
            _POOL.close()
    except KeyboardInterrupt:
        pass
    except Exception:
        LOG.error("gateway_setup_failed")
        raise SystemExit(1) from None


if __name__ == "__main__":
    main()
