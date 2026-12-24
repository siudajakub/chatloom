#!/usr/bin/env python3
"""ChatLoom remote MCP: start the service or manage it on the server.

  app.py --config FILE serve
  app.py --config FILE enrol-link        one-time link (15 min) to add a passkey
  app.py --config FILE status            agents, passkeys, waiting proposals
  app.py --config FILE revoke ID|all     disconnect agents
  app.py --config FILE remove-passkey ID also ends every browser session
  app.py --config FILE trusted-keys      public keys for install.sh trust
  app.py --config FILE audit [N]         last N events; never message text

See REMOTE.md. Run with ``python3 -I``.
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import os
import pwd
import signal
import sys
import threading
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # -I drops the script folder; the modules live next to this file

from oauth import SCOPES, OAuth  # noqa: E402
from passkeys import Passkeys, b64u  # noqa: E402
from store import Store  # noqa: E402

# Only these addresses can ever receive an authorization code. "/*" stands for one path segment.
# Loopback is allowed for CLI clients.
CALLBACKS = ["https://claude.ai/api/mcp/auth_callback", "https://claude.com/api/mcp/auth_callback",
             "https://chatgpt.com/connector_platform_oauth_redirect", "https://chatgpt.com/connector/oauth/*",
             "https://grok.com/connectors-oauth-exchange-code/", "https://www.cursor.com/agents/mcp/oauth/callback",
             "https://agent.meta.ai/api/hatch/oauth/callback", "https://muse.ai/api/hatch/oauth/callback"]
KEYS = {"public_url", "listen", "proxy_user", "state_dir", "gateway_socket", "callbacks", "static_clients",
        "openrouter_key_file", "scopes", "timezone", "sends_per_hour", "sends_per_day"}


def load_config(path: str) -> dict:
    with open(path, encoding="utf-8") as f:
        cfg = json.load(f)
    unknown = set(cfg) - KEYS
    if unknown:
        raise SystemExit(f"unknown config key: {sorted(unknown)[0]}")
    url = urllib.parse.urlsplit(cfg["public_url"])
    dev = url.scheme == "http" and url.hostname == "localhost"
    if (url.scheme != "https" and not dev) or not url.hostname or url.path or url.query or url.fragment \
            or (url.port is not None and not dev) or url.username is not None or cfg["public_url"] != cfg["public_url"].lower():
        raise SystemExit("public_url must be a lower-case https origin without a port or path")
    listen = cfg.get("listen", "127.0.0.1:8790")
    host, _, port = listen.rpartition(":")
    if listen.startswith("unix:/"):
        cfg["address"] = listen.removeprefix("unix:")
        if not cfg.get("proxy_user"):
            raise SystemExit("proxy_user must name the account of the reverse proxy")
    elif host == "127.0.0.1":
        cfg["address"] = (host, int(port))
    else:
        raise SystemExit("listen must be a unix: socket or on 127.0.0.1; a TLS reverse proxy goes in front")
    cfg["rp_id"] = url.hostname
    cfg.setdefault("callbacks", CALLBACKS)
    cfg["db"] = os.path.join(cfg["state_dir"], "remote.sqlite")
    scopes = cfg.setdefault("scopes", [s for s in SCOPES if s != "chats.transcribe" or cfg.get("openrouter_key_file")])
    if not set(scopes) <= set(SCOPES):
        raise SystemExit("unknown scope in config")
    if "chats.read" not in scopes:
        raise SystemExit("scopes must include chats.read")
    return cfg


def load_core(cfg: dict):
    """The stdio server module holds the shared tools; it reads its settings from the environment."""
    os.environ.update({
        "CHATLOOM_MCP_GATEWAY_SOCKET": cfg["gateway_socket"],
        "CHATLOOM_MCP_STATE": os.path.join(cfg["state_dir"], "tools"),
        "CHATLOOM_MCP_MEDIA_DIR": os.path.join(cfg["state_dir"], "media"),
        "CHATLOOM_MCP_TZ": cfg.get("timezone", "Europe/Warsaw"),
        "CHATLOOM_MCP_OPENROUTER_KEY_FILE": cfg.get("openrouter_key_file", "/nonexistent")})
    for folder in (os.path.dirname(HERE), HERE):
        path = os.path.join(folder, "server.py")
        if os.path.exists(path):
            spec = importlib.util.spec_from_file_location("chatloom_core", path)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            return module
    raise SystemExit("server.py is missing")


def build(cfg: dict, store=None, fetch=None):
    from protocol import Protocol
    from tools import RemoteTools
    from web import App, Server

    core = load_core(cfg)
    store = store or Store(cfg["db"])
    extra = {"fetch": fetch} if fetch else {}
    oauth = OAuth(store, cfg["public_url"], cfg["callbacks"], cfg.get("static_clients", ()),
                  scopes=[s for s in SCOPES if s in cfg["scopes"]], **extra)
    tools = RemoteTools(core, store, cfg["public_url"], "chats.transcribe" in cfg["scopes"],
                        {"per_hour": cfg.get("sends_per_hour", 20), "per_day": cfg.get("sends_per_day", 100)})
    app = App(store, oauth, Passkeys(store, cfg["public_url"], cfg["rp_id"]), tools,
              Protocol(tools, core.VERSION), cfg["public_url"], core.tz())
    peers = {pwd.getpwnam(cfg["proxy_user"]).pw_uid} if cfg.get("proxy_user") else None
    return Server(cfg["address"], app, peers=peers)


def serve(cfg: dict) -> int:
    server = build(cfg)
    stop = threading.Event()

    def sweeper():
        while not stop.wait(300):
            try:
                server.app.store.sweep()
            except Exception as e:
                server.app.log(f"sweep failed: {type(e).__name__}")

    threading.Thread(target=sweeper, daemon=True).start()
    signal.signal(signal.SIGTERM, lambda *_: threading.Thread(target=server.shutdown).start())
    server.serve_forever(poll_interval=0.5)
    stop.set()
    server.server_close()
    return 0


def stamp(ts) -> str:
    return dt.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M") if ts else "never"


def admin(cfg: dict, args) -> int:
    store = Store(cfg["db"])
    if args.command == "enrol-link":
        link = store.put_once("enrolments", 900)
        store.audit("enrol_link_created")
        print("Open on the device that will approve (valid 15 minutes, one use):")
        print(f"{cfg['public_url']}/enrol#{link}")
    elif args.command == "trusted-keys":
        rows = store.all("SELECT id, public_key FROM passkeys ORDER BY created")
        print(json.dumps({"origin": cfg["public_url"], "rp_id": cfg["rp_id"],
                          "keys": {r["id"]: b64u(r["public_key"]) for r in rows}}, indent=1))
    elif args.command == "status":
        for g in store.all("SELECT * FROM grants WHERE revoked IS NULL AND expires>?", store.clock()):
            print(f"agent   {g['id']}  {g['client_name']!r}  {g['scopes']}  until {stamp(g['expires'])}  "
                  f"last used {stamp(g['last_used'])}")
        for p in store.all("SELECT * FROM passkeys"):
            print(f"passkey {p['id'][:16]}  {p['label']!r}  added {stamp(p['created'])}  last used {stamp(p['last_used'])}")
        waiting = store.one("SELECT count(*) AS n FROM approvals WHERE state='pending'")["n"]
        print(f"waiting proposals: {waiting}")
    elif args.command == "revoke":
        rows = store.all("SELECT id FROM grants WHERE revoked IS NULL AND (id=? OR ?='all')", args.id, args.id)
        for g in rows:
            store.revoke_grant(g["id"], "operator")
        print(f"disconnected: {len(rows)}")
    elif args.command == "remove-passkey":
        if len(args.id) < 8:
            raise SystemExit("give at least 8 characters of the passkey id")
        with store.tx() as db:
            n = db.execute("DELETE FROM passkeys WHERE substr(id,1,?)=?", (len(args.id), args.id)).rowcount
            db.execute("DELETE FROM sessions")
        store.audit("passkey_removed", count=n)
        print(f"removed: {n}")
    elif args.command == "audit":
        for a in reversed(store.all("SELECT * FROM audit ORDER BY id DESC LIMIT ?", args.n)):
            print(stamp(a["ts"]), a["event"], a["grant_id"] or "-", a["detail"])
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="ChatLoom remote MCP")
    parser.add_argument("--config", required=True)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("serve", "enrol-link", "status", "trusted-keys"):
        sub.add_parser(name)
    for name in ("revoke", "remove-passkey"):
        sub.add_parser(name).add_argument("id")
    sub.add_parser("audit").add_argument("n", nargs="?", type=int, default=50)
    args = parser.parse_args()
    cfg = load_config(args.config)
    return serve(cfg) if args.command == "serve" else admin(cfg, args)


if __name__ == "__main__":
    sys.exit(main())
