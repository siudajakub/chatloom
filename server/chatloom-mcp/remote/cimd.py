"""Fetch an OAuth Client ID Metadata Document without becoming an SSRF proxy.

HTTPS on port 443 only, every resolved address must be public, the connection
goes to the address that was checked (no second DNS lookup), redirects are not
followed, and size and time are bounded.
"""
from __future__ import annotations

import http.client
import ipaddress
import json
import socket
import ssl
import time
import urllib.parse

MAX_BODY = 16 * 1024
TIMEOUT = 5


class FetchError(Exception):
    pass


def valid_client_url(url: str) -> bool:
    if not isinstance(url, str) or len(url) > 512 or any(ord(c) <= 32 or ord(c) > 126 for c in url):
        return False
    try:
        parts = urllib.parse.urlsplit(url)
        port = parts.port
    except ValueError:
        return False
    segments = parts.path.split("/")
    return (parts.scheme == "https" and bool(parts.hostname) and port in (None, 443)
            and parts.username is None and parts.password is None and not parts.fragment
            and "#" not in url and "\\" not in url and parts.path not in ("", "/")
            and "." not in segments and ".." not in segments)


def public_address(host: str) -> str:
    try:
        infos = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError):
        raise FetchError("host does not resolve")
    found = [info[4][0] for info in infos]
    for addr in found:
        ip = ipaddress.ip_address(addr.split("%")[0])
        mapped = getattr(ip, "ipv4_mapped", None) or getattr(ip, "sixtofour", None)
        if not ip.is_global or ip.is_multicast or (mapped and not mapped.is_global):
            raise FetchError("host is not public")
    if not found:
        raise FetchError("host does not resolve")
    return found[0]


class _Pinned(http.client.HTTPSConnection):
    def __init__(self, host: str, address: str):
        super().__init__(host, 443, timeout=TIMEOUT, context=ssl.create_default_context())
        self.address = address

    def connect(self):
        raw = socket.create_connection((self.address, 443), TIMEOUT)
        self.sock = self._context.wrap_socket(raw, server_hostname=self.host)


def fetch(url: str) -> dict:
    if not valid_client_url(url):
        raise FetchError("client_id is not an acceptable https URL")
    parts = urllib.parse.urlsplit(url)
    conn = _Pinned(parts.hostname, public_address(parts.hostname))
    try:
        target = parts.path + (f"?{parts.query}" if parts.query else "")
        conn.request("GET", target, headers={"Accept": "application/json", "User-Agent": "mcp-client-metadata"})
        resp = conn.getresponse()
        if resp.status != 200:
            raise FetchError("metadata document is not available")
        raw, deadline = b"", time.monotonic() + 2 * TIMEOUT
        while len(raw) <= MAX_BODY and (chunk := resp.read1(16384)):
            raw += chunk
            if time.monotonic() > deadline:
                raise FetchError("metadata document is not available")
    except (OSError, http.client.HTTPException):
        raise FetchError("metadata document is not available")
    finally:
        conn.close()
    if len(raw) > MAX_BODY:
        raise FetchError("metadata document is too large")
    try:
        doc = json.loads(raw)
    except ValueError:
        raise FetchError("metadata document is not JSON")
    if not isinstance(doc, dict) or doc.get("client_id") != url:
        raise FetchError("client_id does not match its document")
    return doc
