#!/usr/bin/env python3
"""ChatLoom MCP gateway: the only code that talks to Beeper Server.

Installed on the Beeper host under the Beeper account and started by sshd as
a forced command (``restrict,command="python3 -I gateway.py --mode read"``).
The devbox never sees the Beeper token. The caller writes one JSON request
line on stdin::

    {"op": "messages_list", "args": {"chat_id": "...", "cursor": null}}

and gets one JSON line back: ``{"ok": true, "result": ...}`` or
``{"ok": false, "error": "<code>", "detail": "..."}``.

``--mode read`` allows only GET-style operations (and asset fetches).
``--mode write`` additionally allows the explicit write operations below.
There is no delete, chat creation, contact enumeration or arbitrary HTTP.
Pure standard library, Python 3.10+. Read mode never calls anything but GET.
"""
from __future__ import annotations

import base64
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid

BASE = os.environ.get("CHATLOOM_GW_BASE", "http://127.0.0.1:23374")
SERVER_JSON = os.environ.get(
    "CHATLOOM_GW_SERVER_JSON", os.path.expanduser("~/.beeper/targets/server.json")
)
TOKEN_KEYS = ("accessToken", "token", "apiToken", "access_token")
MAX_REQUEST = 40 * 1024 * 1024  # 25 MiB upload as base64 plus envelope
MAX_RESPONSE = 8 * 1024 * 1024
MAX_ASSET = 25 * 1024 * 1024
MAX_TEXT = 10_000
ID_MAX = 512
ASSET_URL_RE = re.compile(r"^(mxc|localmxc)://[^\s\x00]{1,1024}$")
TOKEN_RE = re.compile(r"^[\x21-\x7e]{8,4096}$")
ISO_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?(Z|[+-]\d{2}:\d{2})$")


class GatewayError(Exception):
    def __init__(self, code: str, detail: str = ""):
        super().__init__(code)
        self.code = code
        self.detail = detail


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())


# ---------------------------------------------------------------- validation


def s_id(args: dict, key: str, required: bool = True) -> str | None:
    val = args.get(key)
    if val is None or val == "":
        if required:
            raise GatewayError("bad_args", f"{key} is required")
        return None
    if (not isinstance(val, str) or len(val) > ID_MAX or val in (".", "..")
            or any(ord(c) < 32 or ord(c) == 127 for c in val)):
        raise GatewayError("bad_args", f"{key} is not a valid id")
    return val


def s_text(args: dict, key: str, required: bool = True, limit: int = MAX_TEXT) -> str | None:
    val = args.get(key)
    if val is None:
        if required:
            raise GatewayError("bad_args", f"{key} is required")
        return None
    if not isinstance(val, str) or "\x00" in val:
        raise GatewayError("bad_args", f"{key} must be a string")
    if len(val) > limit:
        raise GatewayError("bad_args", f"{key} longer than {limit} characters")
    return val


def s_int(args: dict, key: str, default: int, low: int, high: int) -> int:
    val = args.get(key, default)
    if val is None:
        val = default
    if not isinstance(val, int) or isinstance(val, bool):
        raise GatewayError("bad_args", f"{key} must be an integer")
    return max(low, min(val, high))


def s_bool(args: dict, key: str) -> bool | None:
    val = args.get(key)
    if val is None:
        return None
    if not isinstance(val, bool):
        raise GatewayError("bad_args", f"{key} must be a boolean")
    return val


def s_choice(args: dict, key: str, choices: tuple[str, ...]) -> str | None:
    val = args.get(key)
    if val is None:
        return None
    if val not in choices:
        raise GatewayError("bad_args", f"{key} must be one of {', '.join(choices)}")
    return val


def s_iso(args: dict, key: str, required: bool = False) -> str | None:
    val = args.get(key)
    if val is None:
        if required:
            raise GatewayError("bad_args", f"{key} is required")
        return None
    if not isinstance(val, str) or not ISO_RE.match(val):
        raise GatewayError("bad_args", f"{key} must be ISO 8601 with a timezone")
    return val


def s_id_list(args: dict, key: str) -> list[str] | None:
    val = args.get(key)
    if val is None:
        return None
    if not isinstance(val, list) or len(val) > 50:
        raise GatewayError("bad_args", f"{key} must be a list of at most 50 ids")
    return [s_id({"v": v}, "v") for v in val]  # type: ignore[misc]


def q(value: str) -> str:
    return urllib.parse.quote(value, safe="")


# ---------------------------------------------------------------- transport


def token() -> str:
    try:
        with open(SERVER_JSON, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        raise GatewayError("server_json_unreadable")
    auth = data.get("auth") if isinstance(data.get("auth"), dict) else {}
    for key in TOKEN_KEYS:
        val = auth.get(key) or data.get(key)
        if isinstance(val, str) and val:
            if not TOKEN_RE.match(val):
                raise GatewayError("token_invalid")
            return val
    raise GatewayError("token_not_found")


def http(method: str, path: str, params: dict | None = None, body=None,
         raw: bool = False, limit: int = MAX_RESPONSE, content_type: str | None = None):
    pairs: list[tuple[str, str]] = []
    for k, v in (params or {}).items():
        if v is None:
            continue
        if isinstance(v, list):
            pairs.extend((f"{k}[]", str(x)) for x in v)
        elif isinstance(v, bool):
            pairs.append((k, "true" if v else "false"))
        else:
            pairs.append((k, str(v)))
    url = BASE + path + (("?" + urllib.parse.urlencode(pairs)) if pairs else "")
    headers = {"Authorization": f"Bearer {token()}", "Accept": "application/json"}
    data = None
    if body is not None:
        if isinstance(body, (bytes, bytearray)):
            data = bytes(body)
            headers["Content-Type"] = content_type or "application/octet-stream"
        else:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with OPENER.open(req, timeout=60) as resp:
            payload = resp.read(limit + 1)
            ctype = resp.headers.get("Content-Type", "")
    except urllib.error.HTTPError as e:
        detail = ""
        try:
            err = json.loads(e.read(4096) or b"{}")
            if isinstance(err, dict):
                detail = str(err.get("message") or err.get("error") or "")[:200]
        except (ValueError, OSError):
            pass
        raise GatewayError(f"http_{e.code}", detail)
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise GatewayError("beeper_unreachable", type(e).__name__)
    if len(payload) > limit:
        raise GatewayError("response_too_large")
    if raw:
        return payload, ctype
    if not payload:
        return {}
    try:
        return json.loads(payload)
    except ValueError:
        raise GatewayError("bad_upstream_json")


# ---------------------------------------------------------------- operations


def op_accounts(a):
    return http("GET", "/v1/accounts")


def op_chats_search(a):
    return http("GET", "/v1/chats/search", {
        "query": s_text(a, "query", required=False, limit=200) or None,
        "type": s_choice(a, "type", ("single", "group", "any")),
        "inbox": s_choice(a, "inbox", ("primary", "low-priority", "archive")),
        "unreadOnly": s_bool(a, "unread_only"),
        "includeMuted": s_bool(a, "include_muted"),
        "accountIDs": s_id_list(a, "account_ids"),
        "lastActivityAfter": s_iso(a, "after"),
        "lastActivityBefore": s_iso(a, "before"),
        "cursor": s_text(a, "cursor", required=False, limit=2048),
        "direction": s_choice(a, "direction", ("before", "after")),
        "limit": s_int(a, "limit", 25, 1, 200),
    })


def op_chat_get(a):
    return http("GET", f"/v1/chats/{q(s_id(a, 'chat_id'))}",
                {"maxParticipantCount": s_int(a, "max_participants", 20, 1, 500)})


def op_messages_list(a):
    return http("GET", f"/v1/chats/{q(s_id(a, 'chat_id'))}/messages", {
        "cursor": s_text(a, "cursor", required=False, limit=2048),
        "direction": s_choice(a, "direction", ("before", "after")),
    })


def op_message_get(a):
    return http("GET", f"/v1/chats/{q(s_id(a, 'chat_id'))}/messages/{q(s_id(a, 'message_id'))}")


def op_messages_search(a):
    sender = a.get("sender")
    if sender is not None:
        sender = s_id(a, "sender")
    return http("GET", "/v1/messages/search", {
        "query": s_text(a, "query", required=False, limit=200) or None,
        "chatIDs": s_id_list(a, "chat_ids"),
        "accountIDs": s_id_list(a, "account_ids"),
        "chatType": s_choice(a, "chat_type", ("single", "group")),
        "sender": sender,
        "dateAfter": s_iso(a, "after"),
        "dateBefore": s_iso(a, "before"),
        "mediaTypes": a.get("media_types") and [
            s_choice({"m": m}, "m", ("any", "video", "image", "link", "file"))
            for m in a["media_types"][:5]
        ],
        "includeMuted": s_bool(a, "include_muted"),
        "cursor": s_text(a, "cursor", required=False, limit=2048),
        "direction": s_choice(a, "direction", ("before", "after")),
        "limit": s_int(a, "limit", 20, 1, 20),
    })


def op_asset_fetch(a):
    """GET /v1/assets/serve only: no download/caching endpoint, no file paths."""
    url = a.get("url")
    if not isinstance(url, str) or not ASSET_URL_RE.match(url):
        raise GatewayError("bad_args", "url must be an mxc:// or localmxc:// URL")
    payload, ctype = http("GET", "/v1/assets/serve", {"url": url}, raw=True, limit=MAX_ASSET)
    return {
        "content_type": ctype.split(";")[0].strip() or "application/octet-stream",
        "size": len(payload),
        "data_b64": base64.b64encode(payload).decode(),
    }


# writes


def op_send(a):
    chat = s_id(a, "chat_id")
    body: dict = {}
    text = s_text(a, "text", required=False)
    if text:
        body["text"] = text
    reply = s_id(a, "reply_to_message_id", required=False)
    if reply:
        body["replyToMessageID"] = reply
    upload = s_id(a, "upload_id", required=False)
    if upload:
        att = {"uploadID": upload}
        for src, dst in (("file_name", "fileName"), ("mime_type", "mimeType")):
            val = s_text(a, src, required=False, limit=255)
            if val:
                att[dst] = val
        kind = s_choice(a, "attachment_type",
                        ("image", "video", "audio", "file", "gif", "voice-note", "sticker"))
        if kind:
            att["type"] = kind
        body["attachment"] = att
    if not body.get("text") and not body.get("attachment"):
        raise GatewayError("bad_args", "text or upload_id is required")
    return http("POST", f"/v1/chats/{q(chat)}/messages", body=body)


def op_edit(a):
    return http("PUT", f"/v1/chats/{q(s_id(a, 'chat_id'))}/messages/{q(s_id(a, 'message_id'))}",
                body={"text": s_text(a, "text")})


def _reaction(a) -> str:
    key = s_text(a, "reaction", limit=64)
    if not key.strip():
        raise GatewayError("bad_args", "reaction is empty")
    return key


def op_react(a):
    return http("POST", f"/v1/chats/{q(s_id(a, 'chat_id'))}/messages/{q(s_id(a, 'message_id'))}/reactions",
                body={"reactionKey": _reaction(a), "transactionID": str(uuid.uuid4())})


def op_unreact(a):
    return http("DELETE", f"/v1/chats/{q(s_id(a, 'chat_id'))}/messages/{q(s_id(a, 'message_id'))}"
                f"/reactions/{q(_reaction(a))}")


def op_mark_read(a):
    msg = s_id(a, "message_id", required=False)
    return http("POST", f"/v1/chats/{q(s_id(a, 'chat_id'))}/read", body={"messageID": msg} if msg else {})


def op_mark_unread(a):
    return http("POST", f"/v1/chats/{q(s_id(a, 'chat_id'))}/unread", body={})


def op_archive(a):
    archived = s_bool(a, "archived")
    return http("POST", f"/v1/chats/{q(s_id(a, 'chat_id'))}/archive",
                body={"archived": True if archived is None else archived})


def op_reminder_set(a):
    reminder = {"remindAt": s_iso(a, "remind_at", required=True)}
    dismiss = s_bool(a, "dismiss_on_incoming")
    if dismiss is not None:
        reminder["dismissOnIncomingMessage"] = dismiss
    return http("POST", f"/v1/chats/{q(s_id(a, 'chat_id'))}/reminders", body={"reminder": reminder})


def op_reminder_clear(a):
    return http("DELETE", f"/v1/chats/{q(s_id(a, 'chat_id'))}/reminders")


def op_upload(a):
    raw = a.get("data_b64")
    if not isinstance(raw, str):
        raise GatewayError("bad_args", "data_b64 is required")
    try:
        data = base64.b64decode(raw, validate=True)
    except ValueError:
        raise GatewayError("bad_args", "data_b64 is not base64")
    if not data or len(data) > MAX_ASSET:
        raise GatewayError("bad_args", "file must be 1 byte to 25 MiB")
    body = {"content": raw}
    name = s_text(a, "file_name", required=False, limit=255)
    mime = s_text(a, "mime_type", required=False, limit=127)
    if name:
        body["fileName"] = name
    if mime:
        body["mimeType"] = mime
    return http("POST", "/v1/assets/upload/base64", body=body)


READ_OPS = {
    "accounts": op_accounts,
    "chats_search": op_chats_search,
    "chat_get": op_chat_get,
    "messages_list": op_messages_list,
    "message_get": op_message_get,
    "messages_search": op_messages_search,
    "asset_fetch": op_asset_fetch,
}
WRITE_OPS = {
    "send": op_send,
    "edit": op_edit,
    "react": op_react,
    "unreact": op_unreact,
    "mark_read": op_mark_read,
    "mark_unread": op_mark_unread,
    "archive": op_archive,
    "reminder_set": op_reminder_set,
    "reminder_clear": op_reminder_clear,
    "upload": op_upload,
}


def dispatch(mode: str, request: dict) -> dict:
    if not isinstance(request, dict):
        raise GatewayError("bad_request")
    op = request.get("op")
    args = request.get("args") or {}
    if not isinstance(args, dict):
        raise GatewayError("bad_request", "args must be an object")
    ops = dict(READ_OPS)
    if mode == "write":
        ops.update(WRITE_OPS)
    if op not in ops:
        raise GatewayError("op_not_allowed", str(op)[:64])
    return ops[op](args)


def main(argv: list[str]) -> int:
    mode = "read"
    if "--mode" in argv:
        idx = argv.index("--mode")
        mode = argv[idx + 1] if idx + 1 < len(argv) else ""
    if mode not in ("read", "write"):
        print(json.dumps({"ok": False, "error": "bad_mode"}))
        return 2
    raw = sys.stdin.buffer.read(MAX_REQUEST + 1)
    try:
        if len(raw) > MAX_REQUEST:
            raise GatewayError("request_too_large")
        line = raw.decode("utf-8").strip()
        if not line:
            raise GatewayError("empty_request")
        try:
            request = json.loads(line)
        except ValueError:
            raise GatewayError("bad_request", "not JSON")
        result = dispatch(mode, request)
        sys.stdout.write(json.dumps({"ok": True, "result": result}, ensure_ascii=False) + "\n")
        return 0
    except GatewayError as e:
        sys.stdout.write(json.dumps({"ok": False, "error": e.code, "detail": e.detail}) + "\n")
        return 1
    except Exception as e:  # no traceback: it could quote request headers
        sys.stdout.write(json.dumps({"ok": False, "error": "internal", "detail": type(e).__name__}) + "\n")
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
