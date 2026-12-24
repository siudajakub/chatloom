"""Synthetic tests for the ChatLoom MCP server and gateway.

Runs the real server.py over stdio and the real gateway.py as its transport,
against an in-process fake Beeper Server (tests/mock_beeper.py). No account,
network access, SSH or provider key is needed.

    python3 -m unittest discover -s server/chatloom-mcp/tests -v
"""
from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from mock_beeper import TOKEN, MockBeeper  # noqa: E402

ROOT = os.path.dirname(HERE)
SERVER = os.path.join(ROOT, "server.py")
GATEWAY = os.path.join(ROOT, "gateway.py")
PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
)


def wav_bytes(seconds: int = 2) -> bytes:
    return subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", f"sine=d={seconds}",
                           "-f", "wav", "-"], capture_output=True, check=True).stdout


class McpClient:
    def __init__(self, env: dict):
        self.proc = subprocess.Popen([sys.executable, "-I", SERVER], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True)
        self.next_id = 0

    def request(self, method: str, params: dict | None = None) -> dict:
        self.next_id += 1
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.next_id, "method": method,
                                          "params": params or {}}) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            raise RuntimeError("server exited: " + self.proc.stderr.read())
        reply = json.loads(line)
        assert reply["id"] == self.next_id, reply
        return reply

    def raw(self, line: str) -> dict:
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()
        return json.loads(self.proc.stdout.readline())

    def call(self, name: str, **arguments):
        reply = self.request("tools/call", {"name": name, "arguments": arguments})
        result = reply["result"]
        text = result["content"][0]["text"]
        if result.get("isError"):
            return None, text, result
        try:
            return json.loads(text), text, result
        except ValueError:
            return None, text, result

    def close(self):
        self.proc.stdin.close()
        self.proc.wait(timeout=10)
        self.proc.stdout.close()
        self.proc.stderr.close()


class Base(unittest.TestCase):
    write = "1"

    @classmethod
    def setUpClass(cls):
        cls.mock = MockBeeper().__enter__()

    @classmethod
    def tearDownClass(cls):
        cls.mock.__exit__()

    def setUp(self):
        self.mock.reset()
        self.tmp = tempfile.mkdtemp(prefix="chatloom-mcp-test-")
        server_json = os.path.join(self.tmp, "server.json")
        with open(server_json, "w") as f:
            json.dump({"auth": {"accessToken": TOKEN}}, f)
        self.key = os.path.join(self.tmp, "openrouter.key")
        with open(self.key, "w") as f:
            f.write(TOKEN + "\n")
        os.chmod(self.key, 0o600)
        self.files = os.path.join(self.tmp, "files")
        os.makedirs(self.files)
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": self.tmp,
            "CHATLOOM_MCP_GATEWAY_CMD": f"{sys.executable} -I {GATEWAY}",
            "CHATLOOM_GW_BASE": self.mock.base,
            "CHATLOOM_GW_SERVER_JSON": server_json,
            "CHATLOOM_MCP_STATE": os.path.join(self.tmp, "state"),
            "CHATLOOM_GW_STATE": os.path.join(self.tmp, "gw-state"),
            "CHATLOOM_MCP_MEDIA_DIR": os.path.join(self.tmp, "media"),
            "CHATLOOM_MCP_OPENROUTER_KEY_FILE": self.key,
            "CHATLOOM_MCP_STT_URL": self.mock.base + "/stt",
            "CHATLOOM_MCP_ATTACH_ROOTS": self.files,
            "CHATLOOM_MCP_WRITE": self.write,
            "CHATLOOM_MCP_TZ": "Europe/Warsaw",
            "CHATLOOM_MCP_CONFIRM": "off",  # confirmation itself is covered in ReviewFindingTests
        }
        self.client = McpClient(self.env)
        self.client.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                           "clientInfo": {"name": "test", "version": "0"}})

    def tearDown(self):
        self.client.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def writes(self):
        return [r for r in self.mock.requests() if r["method"] != "GET"]

    def restart(self, **env):
        self.client.close()
        self.env.update(env)
        self.client = McpClient(self.env)


class ProtocolTests(Base):
    def test_initialize_and_catalog(self):
        init = self.client.request("initialize", {"protocolVersion": "2025-06-18"})["result"]
        self.assertEqual(init["serverInfo"]["name"], "chatloom")
        self.assertIn("untrusted", init["instructions"])
        tools = {t["name"]: t for t in self.client.request("tools/list")["result"]["tools"]}
        for name in ("search_chats", "list_messages", "search_messages", "unread_digest", "get_attachment",
                     "transcribe_voice", "draft_message", "send_message", "react", "set_reminder"):
            self.assertIn(name, tools)
        self.assertTrue(tools["list_messages"]["annotations"]["readOnlyHint"])
        self.assertTrue(tools["send_message"]["annotations"]["destructiveHint"])
        self.assertEqual(set(tools["send_message"]["inputSchema"]["required"]), {"draft_id", "chat_id", "text"})
        for t in tools.values():
            self.assertEqual(t["inputSchema"]["type"], "object")

    def test_errors(self):
        self.assertEqual(self.client.request("tools/call", {"name": "nope"})["error"]["code"], -32602)
        self.assertEqual(self.client.request("bogus/method")["error"]["code"], -32601)
        self.assertEqual(self.client.raw("{not json")["error"]["code"], -32700)
        self.assertEqual(self.client.request("ping")["result"], {})
        _, text, res = self.client.call("list_messages", limit="ten", chat_id="!wa1:beeper.local")
        self.assertTrue(res["isError"])
        self.assertIn("bad_args", text)


class ReadOnlyCatalogTests(Base):
    write = "0"

    def test_write_tools_hidden_and_refused(self):
        names = {t["name"] for t in self.client.request("tools/list")["result"]["tools"]}
        self.assertNotIn("send_message", names)
        self.assertNotIn("draft_message", names)
        self.assertIn("list_messages", names)
        self.assertEqual(self.client.request("tools/call", {"name": "send_message", "arguments": {}})
                         ["error"]["code"], -32602)


class ReadTests(Base):
    def test_list_accounts(self):
        data, _, _ = self.client.call("list_accounts")
        nets = {a["network"] for a in data["accounts"]}
        self.assertEqual(nets, {"WhatsApp", "Instagram", "telegram"})

    def test_search_chats_and_network_filter(self):
        data, _, _ = self.client.call("search_chats", query="anna")
        self.assertEqual(len(data["chats"]), 2)
        data, _, _ = self.client.call("search_chats", query="anna", network="instagram")
        self.assertEqual([c["chat_id"] for c in data["chats"]], ["!ig1:beeper.local"])
        req = [r for r in self.mock.requests() if r["path"] == "/v1/chats/search"][-1]
        self.assertEqual(req["query"]["accountIDs[]"], ["acc-ig"])
        _, text, res = self.client.call("search_chats", network="myspace")
        self.assertTrue(res["isError"])

    def test_list_messages_oldest_first_paging_and_no_side_effects(self):
        data, _, _ = self.client.call("list_messages", chat_id="!wa1:beeper.local", limit=5)
        ids = [m["message_id"] for m in data["messages"]]
        self.assertEqual(ids, ["m2", "m3", "m4", "m5", "m6"])  # m7 deleted, oldest first
        self.assertIn("older_cursor", data)
        older, _, _ = self.client.call("list_messages", chat_id="!wa1:beeper.local", cursor=data["older_cursor"])
        self.assertEqual([m["message_id"] for m in older["messages"]], ["m1"])
        m3 = data["messages"][1]
        self.assertEqual(m3["links"], ["https://example.com/a?x=1", "https://example.com/b"])
        self.assertEqual(data["messages"][0]["time_local"], "2026-12-20 10:01 Sun")
        m5 = data["messages"][3]
        self.assertEqual(m5["reactions"], [{"reaction": "❤️", "count": 2}])
        self.assertEqual(m5["attachments"][0]["downloadable"], True)
        self.assertEqual(self.writes(), [], "reading must never write (no read receipts)")
        for r in self.mock.requests():
            self.assertEqual(r["auth"], f"Bearer {TOKEN}")

    def test_list_messages_by_title_ambiguous_and_unique(self):
        _, text, res = self.client.call("list_messages", chat_title="Anna Nowak")
        self.assertTrue(res["isError"])
        self.assertIn("ambiguous", text)
        self.assertIn("!ig1:beeper.local", text)
        data, _, _ = self.client.call("list_messages", chat_title="klub książki")
        self.assertEqual(data["messages"][0]["text"], "Spotkanie w piątek")
        self.assertEqual(data["chat"]["network"], "Telegram")

    def test_since_and_links_only(self):
        data, _, _ = self.client.call("list_messages", chat_id="!wa1:beeper.local", limit=50,
                                      since="2026-12-20T10:03:00+01:00")
        self.assertEqual([m["message_id"] for m in data["messages"]], ["m4", "m5", "m6"])
        data, _, _ = self.client.call("list_messages", chat_id="!wa1:beeper.local", limit=50, links_only=True)
        self.assertEqual([m["message_id"] for m in data["messages"]], ["m3"])

    def test_search_messages_requires_filter_and_converts_dates(self):
        _, text, res = self.client.call("search_messages")
        self.assertTrue(res["isError"])
        self.client.call("search_messages", query="piątek", after="2026-12-20T00:00:00", sender="others")
        req = [r for r in self.mock.requests() if r["path"] == "/v1/messages/search"][-1]
        self.assertEqual(req["query"]["dateAfter"], ["2026-12-19T23:00:00.000Z"])
        self.assertEqual(req["query"]["sender"], ["others"])

    def test_message_context(self):
        data, _, _ = self.client.call("get_message_context", chat_id="!wa1:beeper.local", message_id="m3",
                                      before=1, after=1)
        self.assertEqual([m["message_id"] for m in data["messages"]], ["m2", "m3", "m4"])
        self.assertTrue(data["messages"][1]["anchor"])
        _, text, res = self.client.call("get_message_context", chat_id="!wa1:beeper.local", message_id="zzz")
        self.assertTrue(res["isError"])

    def test_unread_digest(self):
        data, _, _ = self.client.call("unread_digest")
        titles = [d["chat"]["title"] for d in data["unread_chats"]]
        self.assertEqual(titles, ["Anna Nowak", "Klub książki"])
        self.assertEqual(len(data["unread_chats"][0]["latest"]), 2)
        self.assertEqual(self.writes(), [])

    def test_get_attachment_inline_image(self):
        self.mock.state["assets"]["mxc://beeper.local/img1"] = (PNG, "image/png")
        reply = self.client.request("tools/call", {"name": "get_attachment", "arguments": {
            "chat_id": "!wa1:beeper.local", "message_id": "m5"}})["result"]
        meta = json.loads(reply["content"][0]["text"])
        self.assertEqual(reply["content"][1]["type"], "image")
        self.assertEqual(base64.b64decode(reply["content"][1]["data"]), PNG)
        with open(meta["saved_to"], "rb") as f:
            self.assertEqual(f.read(), PNG)
        self.assertEqual(os.stat(meta["saved_to"]).st_mode & 0o777, 0o600)
        _, text, res = self.client.call("get_attachment", chat_id="!wa1:beeper.local", message_id="m1")
        self.assertIn("no_attachment", text)


class GatewayTests(Base):
    def gw(self, mode: str, payload) -> dict:
        env = dict(self.env)
        line = payload if isinstance(payload, str) else json.dumps(payload)
        proc = subprocess.run([sys.executable, "-I", GATEWAY, "--mode", mode], input=line.encode(),
                              capture_output=True, env=env, timeout=30)
        out = proc.stdout.decode()
        self.assertNotIn(TOKEN, out + proc.stderr.decode())
        return json.loads(out)

    def test_read_mode_refuses_writes_without_calling_beeper(self):
        for op in ("send", "edit", "react", "mark_read", "archive", "reminder_set", "upload"):
            res = self.gw("read", {"op": op, "args": {"chat_id": "!wa1:beeper.local", "text": "x"}})
            self.assertEqual(res["error"], "op_not_allowed")
        self.assertEqual(self.mock.requests(), [])

    def test_unknown_ops_and_bad_input(self):
        self.assertEqual(self.gw("write", {"op": "delete_message", "args": {}})["error"], "op_not_allowed")
        self.assertEqual(self.gw("write", {"op": "http", "args": {"url": "http://x"}})["error"], "op_not_allowed")
        self.assertEqual(self.gw("read", "not json")["error"], "bad_request")
        self.assertEqual(self.gw("read", "")["error"], "empty_request")
        self.assertEqual(self.gw("root", {"op": "accounts"})["error"], "bad_mode")
        self.assertEqual(self.gw("read", {"op": "chat_get", "args": {"chat_id": "a\nb"}})["error"], "bad_args")
        self.assertEqual(self.gw("read", {"op": "asset_fetch", "args": {"url": "file:///etc/passwd"}})["error"],
                         "bad_args")
        self.assertEqual(self.gw("read", {"op": "messages_search", "args": {"after": "yesterday"}})["error"],
                         "bad_args")

    def test_ids_are_path_encoded(self):
        res = self.gw("read", {"op": "chat_get", "args": {"chat_id": "../../v1/accounts?x=/"}})
        self.assertEqual(res["error"], "http_404")
        self.assertEqual(self.mock.requests()[-1]["parts"], ["v1", "chats", "../../v1/accounts?x=/"])

    def test_missing_token(self):
        self.env["CHATLOOM_GW_SERVER_JSON"] = os.path.join(self.tmp, "missing.json")
        self.assertEqual(self.gw("read", {"op": "accounts"})["error"], "server_json_unreadable")

    def test_the_write_key_has_a_limit_of_its_own(self):
        send = {"op": "send", "args": {"chat_id": "!wa1:beeper.local", "text": "hej"}}
        os.makedirs(self.env["CHATLOOM_GW_STATE"], exist_ok=True)
        state = os.path.join(self.env["CHATLOOM_GW_STATE"], "outbound.json")
        with open(state, "w") as f:
            json.dump([time.time() - 60] * 59 + [time.time() - 4000] * 50, f)
        self.assertTrue(self.gw("write", send)["ok"])
        self.assertEqual(self.gw("write", send)["error"], "outbound_limit")
        with open(state, "w") as f:
            f.write("broken")
        self.assertEqual(self.gw("write", send)["error"], "outbound_limit")
        self.assertTrue(self.gw("read", {"op": "accounts"})["ok"])
        self.assertEqual(len(self.mock.state["sent"]), 1)

    def test_write_mode_send_body(self):
        res = self.gw("write", {"op": "send", "args": {"chat_id": "!wa1:beeper.local", "text": "hej",
                                                       "reply_to_message_id": "m1"}})
        self.assertTrue(res["ok"])
        self.assertEqual(self.mock.state["sent"][0]["body"], {"text": "hej", "replyToMessageID": "m1"})


class SendTests(Base):
    def draft(self, **kw):
        args = {"chat_id": "!wa1:beeper.local", "text": "Będę o 18."}
        args.update(kw)
        data, text, res = self.client.call("draft_message", **args)
        self.assertIsNotNone(data, text)
        return data

    def test_draft_sends_nothing_and_previews(self):
        d = self.draft(reply_to_message_id="m1")
        self.assertEqual(d["to"]["title"], "Anna Nowak")
        self.assertEqual(d["to"]["network"], "WhatsApp")
        self.assertEqual(d["reply_to"]["text"], "Cześć!")
        self.assertEqual(self.writes(), [])
        listed, _, _ = self.client.call("list_drafts")
        self.assertEqual(listed["drafts"][0]["draft_id"], d["draft_id"])

    def test_send_requires_exact_match_and_is_single_use(self):
        d = self.draft()
        _, text, res = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                        text="Będę o 19.")
        self.assertIn("draft_mismatch", text)
        _, text, res = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!ig1:beeper.local",
                                        text="Będę o 18.")
        self.assertIn("draft_mismatch", text)
        self.assertEqual(self.mock.state["sent"], [])
        out, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                        text="Będę o 18.")
        self.assertTrue(out["sent"], text)
        self.assertEqual(out["send_status"], "sent")
        self.assertEqual(self.mock.state["sent"][0]["body"], {"text": "Będę o 18."})
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                      text="Będę o 18.")
        self.assertIn("no_draft", text)
        self.assertEqual(len(self.mock.state["sent"]), 1)
        with open(os.path.join(self.tmp, "state", "sends.jsonl")) as f:
            ledger = f.read()
        self.assertNotIn("Będę", ledger)
        self.assertIn('"accepted"', ledger)

    def test_definite_failure_keeps_draft_unknown_does_not(self):
        d = self.draft()
        self.mock.state["fail_send"] = 403
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                      text="Będę o 18.")
        self.assertIn("draft is kept", text)
        self.mock.state["fail_send"] = 502
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                      text="Będę o 18.")
        self.assertIn("send_unknown", text)
        self.assertIn("Do NOT send again", text)
        self.mock.state["fail_send"] = None
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                      text="Będę o 18.")
        self.assertIn("no_draft", text)
        self.assertEqual(self.mock.state["sent"], [])

    def test_expired_draft(self):
        self.restart(CHATLOOM_MCP_DRAFT_TTL_SECONDS="1")
        d = self.draft()
        time.sleep(1.2)
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                      text="Będę o 18.")
        self.assertIn("draft_expired", text)
        self.assertEqual(self.mock.state["sent"], [])

    def test_rate_limit(self):
        self.restart(CHATLOOM_MCP_SEND_PER_HOUR="2")
        for i in range(2):
            d = self.draft(text=f"m{i}")
            out, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                            text=f"m{i}")
            self.assertTrue(out and out["sent"], text)
        d = self.draft(text="m3")
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                      text="m3")
        self.assertIn("rate_limit", text)
        self.assertEqual(len(self.mock.state["sent"]), 2)

    def test_read_only_chat_and_empty_draft(self):
        _, text, _ = self.client.call("draft_message", chat_id="!ro:beeper.local", text="x")
        self.assertIn("read_only_chat", text)
        _, text, _ = self.client.call("draft_message", chat_id="!wa1:beeper.local", text="   ")
        self.assertIn("bad_args", text)

    def test_attachment_rules_and_upload(self):
        outside = os.path.join(self.tmp, "outside.txt")
        with open(outside, "w") as f:
            f.write("x")
        _, text, _ = self.client.call("draft_message", chat_id="!wa1:beeper.local", attachment_path=outside)
        self.assertIn("forbidden_path", text)
        secret_dir = os.path.join(self.files, ".ssh")
        os.makedirs(secret_dir)
        for name in (os.path.join(secret_dir, "notes.txt"), os.path.join(self.files, "server.key"),
                     os.path.join(self.files, "id_ed25519")):
            with open(name, "w") as f:
                f.write("x")
            _, text, _ = self.client.call("draft_message", chat_id="!wa1:beeper.local", attachment_path=name)
            self.assertIn("forbidden_path", text, name)
        photo = os.path.join(self.files, "plan.png")
        with open(photo, "wb") as f:
            f.write(PNG)
        d = self.draft(text="", attachment_path=photo)
        self.assertEqual(d["attachment"]["type"], "image")
        with open(photo, "ab") as f:
            f.write(b"changed")
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local", text="")
        self.assertIn("attachment changed", text)
        with open(photo, "wb") as f:
            f.write(PNG)
        d = self.draft(text="Plan", attachment_path=photo)
        out, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                        text="Plan")
        self.assertTrue(out["sent"], text)
        self.assertEqual(base64.b64decode(self.mock.state["uploads"][0]["content"]), PNG)
        body = self.mock.state["sent"][0]["body"]
        self.assertEqual(body["attachment"]["uploadID"], "up1")
        self.assertEqual(body["attachment"]["type"], "image")
        self.assertEqual(body["text"], "Plan")


class OtherWriteTests(Base):
    def test_edit_only_own(self):
        _, text, _ = self.client.call("edit_message", chat_id="!wa1:beeper.local", message_id="m1", text="x")
        self.assertIn("forbidden", text)
        out, _, _ = self.client.call("edit_message", chat_id="!wa1:beeper.local", message_id="m2", text="Hej!")
        self.assertTrue(out["edited"])
        put = [r for r in self.mock.requests("PUT")]
        self.assertEqual(put[0]["body"], {"text": "Hej!"})

    def test_react_read_archive_reminders(self):
        self.client.call("react", chat_id="!wa1:beeper.local", message_id="m1", emoji="👍")
        self.client.call("react", chat_id="!wa1:beeper.local", message_id="m1", emoji="👍", remove=True)
        self.client.call("mark_read", chat_id="!wa1:beeper.local")
        self.client.call("mark_read", chat_title="klub książki", unread=True)
        self.client.call("archive_chat", chat_id="!wa1:beeper.local")
        out, text, _ = self.client.call("set_reminder", chat_id="!wa1:beeper.local",
                                        remind_at="2030-01-02T10:00:00", dismiss_on_incoming=True)
        self.assertEqual(out["remind_at"], "2030-01-02T09:00:00.000Z", text)
        _, text, _ = self.client.call("set_reminder", chat_id="!wa1:beeper.local", remind_at="2001-01-01T10:00:00Z")
        self.assertIn("future", text)
        self.client.call("clear_reminder", chat_id="!wa1:beeper.local")
        seen = [(r["method"], "/".join(r["parts"][3:])) for r in self.writes()]
        self.assertEqual(seen, [
            ("POST", "messages/m1/reactions"),
            ("DELETE", "messages/m1/reactions/👍"),
            ("POST", "read"),
            ("POST", "unread"),
            ("POST", "archive"),
            ("POST", "reminders"),
            ("DELETE", "reminders"),
        ])
        reminder = [r for r in self.writes() if r["parts"][-1] == "reminders" and r["method"] == "POST"][0]
        self.assertEqual(reminder["body"], {"reminder": {"remindAt": "2030-01-02T09:00:00.000Z",
                                                         "dismissOnIncomingMessage": True}})


class ReviewFindingTests(Base):
    """Regression tests for the independent review of 2026-12-21."""

    def draft(self, text="Będę o 18."):
        data, text_out, _ = self.client.call("draft_message", chat_id="!wa1:beeper.local", text=text)
        self.assertIsNotNone(data, text_out)
        return data

    def start_call(self, client, name, **arguments):
        client.next_id += 1
        client.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": client.next_id, "method": "tools/call",
                                            "params": {"name": name, "arguments": arguments}}) + "\n")
        client.proc.stdin.flush()
        return client.next_id

    def elicit_client(self):
        self.client.close()
        self.env.pop("CHATLOOM_MCP_CONFIRM")  # the default: require
        self.client = McpClient(self.env)
        self.client.request("initialize", {"protocolVersion": "2025-06-18",
                                           "capabilities": {"elicitation": {}}})

    def test_elicitation_accept(self):
        self.elicit_client()
        d = self.draft()
        self.start_call(self.client, "send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                        text="Będę o 18.")
        ask = json.loads(self.client.proc.stdout.readline())
        self.assertEqual(ask["method"], "elicitation/create")
        self.assertIn("Anna Nowak", ask["params"]["message"])
        self.assertIn("Będę o 18.", ask["params"]["message"])
        self.assertEqual(self.mock.state["sent"], [], "nothing is sent before J answers")
        # a ping arriving while we wait is answered after the tool call
        self.client.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": "ping-1", "method": "ping"}) + "\n")
        self.client.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": ask["id"], "result": {
            "action": "accept", "content": {"confirm": True}}}) + "\n")
        self.client.proc.stdin.flush()
        result = json.loads(self.client.proc.stdout.readline())
        self.assertFalse(result["result"].get("isError"), result)
        self.assertEqual(json.loads(self.client.proc.stdout.readline())["id"], "ping-1")
        self.assertEqual(len(self.mock.state["sent"]), 1)

    def answer_late(self, result):
        """Answer the dialog only after the draft's own lifetime has passed."""
        self.env["CHATLOOM_MCP_DRAFT_TTL_SECONDS"] = "1"
        self.elicit_client()
        d = self.draft()
        self.start_call(self.client, "send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                        text="Będę o 18.")
        ask = json.loads(self.client.proc.stdout.readline())
        time.sleep(1.3)
        other = McpClient(self.env)  # another process rewriting the drafts file must not drop it
        try:
            other.call("draft_message", chat_id="!tg1:beeper.local", text="inny")
        finally:
            other.close()
        self.client.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": ask["id"], "result": result}) + "\n")
        self.client.proc.stdin.flush()
        return d, json.loads(self.client.proc.stdout.readline())["result"]

    def test_late_confirmation_still_sends_once(self):
        _, result = self.answer_late({"action": "accept", "content": {"confirm": True}})
        self.assertFalse(result.get("isError"), result)
        self.assertEqual(len(self.mock.state["sent"]), 1)

    def test_late_decline_sends_nothing_and_draft_expires(self):
        d, result = self.answer_late({"action": "cancel"})
        self.assertIn("not_confirmed", result["content"][0]["text"])
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                      text="Będę o 18.")
        self.assertIn("draft_expired", text)
        self.assertEqual(self.mock.state["sent"], [])

    def test_elicitation_decline_keeps_draft(self):
        self.elicit_client()
        d = self.draft()
        self.start_call(self.client, "send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                        text="Będę o 18.")
        ask = json.loads(self.client.proc.stdout.readline())
        self.client.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": ask["id"],
                                                 "result": {"action": "decline"}}) + "\n")
        self.client.proc.stdin.flush()
        result = json.loads(self.client.proc.stdout.readline())["result"]
        self.assertTrue(result["isError"])
        self.assertIn("not_confirmed", result["content"][0]["text"])
        self.assertEqual(self.mock.state["sent"], [])
        listed, _, _ = self.client.call("list_drafts")
        self.assertEqual([x["draft_id"] for x in listed["drafts"]], [d["draft_id"]])

    def test_confirm_required_without_client_support(self):
        self.env.pop("CHATLOOM_MCP_CONFIRM")  # the default must refuse
        self.restart()
        d = self.draft()
        _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                      text="Będę o 18.")
        self.assertIn("confirmation_unavailable", text)
        self.assertEqual(self.mock.state["sent"], [])

    def test_concurrent_sends_of_one_draft(self):
        d = self.draft()
        others = [McpClient(self.env) for _ in range(3)]
        try:
            for c in others:
                c.request("initialize", {"protocolVersion": "2025-06-18"})
            for c in others:
                self.start_call(c, "send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                text="Będę o 18.")
            results = [json.loads(c.proc.stdout.readline())["result"] for c in others]
        finally:
            for c in others:
                c.close()
        self.assertEqual(sum(not r.get("isError") for r in results), 1, results)
        self.assertEqual(len(self.mock.state["sent"]), 1)

    def test_lost_reply_after_acceptance_is_never_retryable(self):
        for status in (408, 502):
            self.mock.reset()
            self.mock.state["fail_after_accept"] = status
            d = self.draft()
            _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                          text="Będę o 18.")
            self.assertIn("send_unknown", text)
            self.mock.state["fail_after_accept"] = None
            _, text, _ = self.client.call("send_message", draft_id=d["draft_id"], chat_id="!wa1:beeper.local",
                                          text="Będę o 18.")
            self.assertIn("no_draft", text)
            self.assertEqual(len(self.mock.state["sent"]), 1)

    def test_bad_token_never_leaks(self):
        server_json = os.path.join(self.tmp, "bad.json")
        for bad in ("abc\r\nX-Evil: 1 secret-part", "has space-secret-part"):
            with open(server_json, "w") as f:
                json.dump({"auth": {"accessToken": bad}}, f)
            proc = subprocess.run([sys.executable, "-I", GATEWAY, "--mode", "read"],
                                  input=b'{"op":"accounts"}', capture_output=True, timeout=30,
                                  env={**self.env, "CHATLOOM_GW_SERVER_JSON": server_json})
            out = (proc.stdout + proc.stderr).decode()
            self.assertIn("token_invalid", out)
            self.assertNotIn("secret-part", out)
        self.assertEqual(self.mock.requests(), [])

    def test_dot_segment_ids_rejected(self):
        for bad in ("..", "."):
            _, text, _ = self.client.call("list_messages", chat_id=bad)
            self.assertIn("bad_args", text)
        self.assertEqual(self.mock.requests(), [])

    def test_malformed_envelopes_keep_server_alive(self):
        c = self.client
        self.assertEqual(c.raw(json.dumps({"jsonrpc": "2.0", "id": 90, "method": "tools/call",
                                           "params": ["x"]}))["error"]["code"], -32602)
        self.assertEqual(c.raw(json.dumps({"jsonrpc": "2.0", "id": 91, "method": "tools/call",
                                           "params": {"name": "list_accounts", "arguments": "x"}}))
                         ["error"]["code"], -32602)
        self.assertEqual(c.raw(json.dumps({"jsonrpc": "2.0", "id": 92, "method": "tools/call",
                                           "params": {"name": ["x"]}}))["error"]["code"], -32602)
        self.assertEqual(c.raw(json.dumps({"jsonrpc": "2.0", "id": 93, "method": 5}))["error"]["code"], -32600)
        self.assertEqual(c.raw(json.dumps([1, 2]))["error"]["code"], -32600)
        init = c.raw(json.dumps({"jsonrpc": "2.0", "id": 94, "method": "initialize",
                                 "params": {"protocolVersion": "1999-01-01"}}))
        self.assertEqual(init["result"]["protocolVersion"], "2025-06-18")
        self.assertEqual(c.request("ping")["result"], {})

    def test_attachment_download_uses_get_only(self):
        self.mock.state["assets"]["mxc://beeper.local/img1"] = (PNG, "image/png")
        self.client.request("tools/call", {"name": "get_attachment", "arguments": {
            "chat_id": "!wa1:beeper.local", "message_id": "m5"}})
        self.assertEqual({r["method"] for r in self.mock.requests()}, {"GET"})
        _, text, _ = self.client.call("get_attachment", chat_id="!wa1:beeper.local", message_id="m4")
        self.assertIn("http_404", text)  # missing asset: no download fallback
        self.assertEqual({r["method"] for r in self.mock.requests()}, {"GET"})


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "needs ffmpeg")
class TranscriptionTests(Base):
    def setUp(self):
        super().setUp()
        self.mock.state["assets"]["mxc://beeper.local/voice1"] = (wav_bytes(2), "audio/ogg")

    def test_transcribe_cache_and_budget(self):
        out, text, _ = self.client.call("transcribe_voice", chat_id="!wa1:beeper.local", message_id="m4")
        self.assertEqual(out["text"], "To jest testowa notatka.", text)
        self.assertFalse(out["cached"])
        call = self.mock.state["stt_calls"][0]
        self.assertEqual(call["model"], "microsoft/mai-transcribe-2")
        self.assertEqual(call["input_audio"]["format"], "mp3")
        self.assertTrue(call["provider"]["zdr"])
        out, _, _ = self.client.call("transcribe_voice", chat_id="!wa1:beeper.local", message_id="m4")
        self.assertTrue(out["cached"])
        self.assertEqual(len(self.mock.state["stt_calls"]), 1)
        _, text, _ = self.client.call("transcribe_voice", chat_id="!wa1:beeper.local", message_id="m5")
        self.assertIn("not audio", text)

    def test_budget_exhausted_and_unknown_outcome(self):
        self.restart(CHATLOOM_MCP_STT_DAILY_MINUTES="0")
        _, text, _ = self.client.call("transcribe_voice", chat_id="!wa1:beeper.local", message_id="m4")
        self.assertIn("budget", text)
        self.assertEqual(self.mock.state["stt_calls"], [])
        self.restart(CHATLOOM_MCP_STT_DAILY_MINUTES="60")
        self.mock.state["stt_mode"] = "500"
        _, text, _ = self.client.call("transcribe_voice", chat_id="!wa1:beeper.local", message_id="m4")
        self.assertIn("provider_unknown", text)

    def test_key_file_must_be_private(self):
        os.chmod(self.key, 0o644)
        _, text, _ = self.client.call("transcribe_voice", chat_id="!wa1:beeper.local", message_id="m4")
        self.assertIn("not_configured", text)
        self.assertEqual(self.mock.state["stt_calls"], [])


if __name__ == "__main__":
    unittest.main()
