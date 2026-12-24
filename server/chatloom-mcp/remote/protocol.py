"""MCP over Streamable HTTP, stateless: revision 2026-07-28 and the older handshake revisions.

Every POST is answered with one JSON object. There are no sessions, streams or
server-initiated requests, so there is nothing to hijack or resume.
"""
from __future__ import annotations

import base64
import binascii
import json

try:
    from .tools import INSTRUCTIONS
except ImportError:
    from tools import INSTRUCTIONS

MODERN = ("2026-07-28",)
LEGACY = ("2025-11-25", "2025-06-18", "2025-03-26")
META = "io.modelcontextprotocol/"
HEADER_MISMATCH, UNSUPPORTED_VERSION = -32020, -32022
URL_CAPABLE = "url"


class Reply(Exception):
    def __init__(self, status: int, body: dict | None = None, scope: str | None = None):
        super().__init__(status)
        self.status, self.body, self.scope = status, body, scope


def error(msg_id, code: int, message: str, data=None) -> dict:
    err = {"code": code, "message": message}
    if data is not None:
        err["data"] = data
    return {"jsonrpc": "2.0", "id": msg_id, "error": err}


def decode_header(value: str | None) -> str | None:
    if value and value.startswith("=?base64?") and value.endswith("?="):
        try:
            return base64.b64decode(value[9:-2], validate=True).decode()
        except (binascii.Error, UnicodeDecodeError, ValueError):
            return None
    return value


class Protocol:
    def __init__(self, tools, version: str):
        self.tools = tools
        self.info = {"name": "chatloom", "title": "ChatLoom", "version": version}

    def handle(self, grant, headers, raw: bytes) -> Reply:
        try:
            msg = json.loads(raw)
        except (ValueError, RecursionError):
            return Reply(400, error(None, -32700, "parse error"))
        if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0":
            return Reply(400, error(None, -32600, "expected one JSON-RPC message"))
        msg_id, method = msg.get("id"), msg.get("method")
        if not isinstance(method, str):
            if "result" in msg or "error" in msg:  # we never ask the client anything
                return Reply(202)
            return Reply(400, error(None, -32600, "invalid request"))
        notification = "id" not in msg
        if not notification and isinstance(msg_id, bool) or not notification and not isinstance(msg_id, (str, int)):
            return Reply(400, error(None, -32600, "invalid id"))
        params = msg.get("params", {})
        if not isinstance(params, dict):
            return Reply(400, error(msg_id, -32602, "params must be an object"))
        meta = params.get("_meta")
        claimed = meta.get(META + "protocolVersion") if isinstance(meta, dict) else None
        header = headers.get("MCP-Protocol-Version")
        if notification:
            if (claimed is not None or header in MODERN) \
                    and (header != (claimed or header) or headers.get("Mcp-Method") != method):
                return Reply(400, error(None, HEADER_MISMATCH, "headers do not match the notification"))
            if claimed is not None and claimed not in MODERN:
                return Reply(400, error(None, UNSUPPORTED_VERSION, "Unsupported protocol version"))
            return Reply(202)
        try:
            if claimed is not None or header in MODERN:
                return self._modern(grant, headers, header, claimed, meta or {}, msg_id, method, params)
            return self._legacy(grant, header, msg_id, method, params)
        except Reply as r:
            return r

    # ------------------------------------------------------------------ 2026-07-28

    def _modern(self, grant, headers, header, claimed, meta, msg_id, method, params) -> Reply:
        if header != claimed:
            return Reply(400, error(msg_id, HEADER_MISMATCH, "MCP-Protocol-Version does not match the request"))
        if claimed not in MODERN:
            return Reply(400, error(msg_id, UNSUPPORTED_VERSION, "Unsupported protocol version",
                                    {"supported": [*MODERN, *LEGACY], "requested": str(claimed)[:40]}))
        caps = meta.get(META + "clientCapabilities")
        if not isinstance(caps, dict):
            return Reply(400, error(msg_id, -32602, "clientCapabilities is required in _meta"))
        if headers.get("Mcp-Method") != method:
            return Reply(400, error(msg_id, HEADER_MISMATCH, "Mcp-Method does not match the request"))
        if method == "tools/call" and decode_header(headers.get("Mcp-Name")) != params.get("name"):
            return Reply(400, error(msg_id, HEADER_MISMATCH, "Mcp-Name does not match the request"))

        def done(result: dict, cache: bool = False) -> Reply:
            result = {"resultType": "complete", **result, "_meta": {META + "serverInfo": self.info}}
            if cache:  # the catalog depends on the grant, so shared caches must not keep it
                result.update(ttlMs=300_000, cacheScope="private")
            return Reply(200, {"jsonrpc": "2.0", "id": msg_id, "result": result})

        if method == "server/discover":
            return done({"supportedVersions": [*MODERN, *LEGACY], "capabilities": {"tools": {}},
                         "instructions": INSTRUCTIONS}, cache=True)
        if method == "tools/list":
            return done({"tools": self.tools.catalog(grant["scopes"].split())}, cache=True)
        if method == "tools/call":
            state = params.get("requestState")
            if state is not None:  # the client opened the approval page and came back
                return done(self._resume(grant, params, state))
            result = self._call(grant, msg_id, params)
            modes = caps.get("elicitation")
            if isinstance(modes, dict) and URL_CAPABLE in modes:
                asked = self._approval_link(result)
                if asked:
                    return Reply(200, {"jsonrpc": "2.0", "id": msg_id, "result": {
                        **asked, "_meta": {META + "serverInfo": self.info}}})
            return done(result)
        return Reply(404, error(msg_id, -32601, f"method not found: {method[:64]}"))

    def _approval_link(self, result: dict) -> dict | None:
        """Turn a pending proposal into a URL elicitation: the client shows the link, not the model."""
        if result.get("isError"):
            return None
        try:
            data = json.loads(result["content"][0]["text"])
        except (KeyError, IndexError, ValueError):
            return None
        if not isinstance(data, dict) or data.get("state") != "pending" or "approve_at" not in data:
            return None
        return {"resultType": "input_required", "requestState": data["approval_id"], "inputRequests": {"approve": {
            "method": "elicitation/create", "params": {
                "mode": "url", "url": data["approve_at"],
                "message": "Review the exact text and recipient, then approve with your passkey."}}}}

    def _resume(self, grant, params: dict, state) -> dict:
        """``requestState`` is only a lookup key, checked against this grant; it approves nothing."""
        if not isinstance(state, str) or len(state) > 64 or self.tools.scope_of(params.get("name")) != "chats.write":
            return self.tools.failure("bad_args", "unknown requestState")
        if "chats.write" not in grant["scopes"].split():
            return self.tools.failure("forbidden", "no write access")
        responses = params.get("inputResponses")
        answer = responses.get("approve") if isinstance(responses, dict) else None
        accepted = isinstance(answer, dict) and answer.get("action") == "accept"
        return self.tools.call(grant, "approval_status",
                               {"approval_id": state, "wait_seconds": 25 if accepted else 0})

    # ------------------------------------------------------------------ handshake revisions

    def _legacy(self, grant, header, msg_id, method, params) -> Reply:
        def done(result: dict) -> Reply:
            return Reply(200, {"jsonrpc": "2.0", "id": msg_id, "result": result})

        if method == "initialize":
            asked = params.get("protocolVersion")
            return done({"protocolVersion": asked if asked in LEGACY else LEGACY[0],
                         "capabilities": {"tools": {"listChanged": False}}, "serverInfo": self.info,
                         "instructions": INSTRUCTIONS})
        if header is not None and header not in LEGACY:
            return Reply(400, error(msg_id, UNSUPPORTED_VERSION, "Unsupported protocol version",
                                    {"supported": [*MODERN, *LEGACY], "requested": header[:40]}))
        if method == "ping":
            return done({})
        if method == "tools/list":
            return done({"tools": self.tools.catalog(grant["scopes"].split())})
        if method == "tools/call":
            return done(self._call(grant, msg_id, params))
        # A modern client probing with server/discover must see a 4xx only if we were legacy-only;
        # here it lacks the required metadata, which is a client error in every revision.
        return Reply(200, error(msg_id, -32601, f"method not found: {method[:64]}"))

    def _call(self, grant, msg_id, params: dict) -> dict:
        name, arguments = params.get("name"), params.get("arguments")
        scope = self.tools.scope_of(name)
        if scope is None:
            raise Reply(200, error(msg_id, -32602, f"unknown tool: {str(name)[:64]}"))
        if scope not in grant["scopes"].split():
            raise Reply(403, error(msg_id, -32602, "this connection was not given that permission"), scope=scope)
        if arguments is None:
            arguments = {}
        if not isinstance(arguments, dict):
            raise Reply(200, error(msg_id, -32602, "arguments must be an object"))
        return self.tools.call(grant, name, arguments)
