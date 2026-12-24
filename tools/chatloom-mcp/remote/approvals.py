"""Outbound actions wait here until J approves the exact content with a passkey.

The agent only files a proposal. The server, not the agent, performs it after
the passkey signature, from the row the signature covers. Single use; an
interrupted or ambiguous attempt becomes ``unknown`` and is never repeated.
"""
from __future__ import annotations

import json
import secrets
import unicodedata

try:
    from .store import digest
except ImportError:
    from store import digest

TTL = 24 * 3600
MAX_PENDING = 10
FINAL = ("sent", "rejected", "cancelled", "expired", "failed", "unknown")
EXPLAIN = {
    "pending": "Waiting for J. Do not propose it again.",
    "running": "J approved it; it is being sent now.",
    "sent": "J approved it and it was sent.",
    "rejected": "J rejected it. Do not propose it again unless J asks.",
    "cancelled": "It was cancelled and not sent.",
    "expired": "J did not decide in time; it was not sent.",
    "failed": "J approved it but it was not sent.",
    "unknown": "The outcome is unknown. Never send it again; check the chat with list_messages.",
}


def hidden_characters(text: str) -> list[str]:
    """Characters J could not see on the approval page (bidi tricks, zero width, tag characters)."""
    found = []
    for i, c in enumerate(text):
        if c in "\n\t\ufe0f" or (c == "\u200d" and 0 < i < len(text) - 1):
            continue  # emoji sequences
        if unicodedata.category(c) in ("Cc", "Cf", "Co", "Cs", "Zl", "Zp") or c in "\u115f\u1160\u3164\uffa0\u2800":
            found.append(f"U+{ord(c):04X}")
    return found


class Approvals:
    def __init__(self, store, execute, failures, error, per_hour: int = 20, per_day: int = 100):
        """``execute(action, payload) -> dict`` performs one action; ``failures`` matches the
        error codes that prove nothing was sent."""
        self.store, self.execute, self.failures, self.error = store, execute, failures, error
        self.per_hour, self.per_day = per_hour, per_day
        with store.lock:  # a crash between approval and answer: nobody knows, so nobody retries
            store.db.execute("UPDATE approvals SET state='unknown', payload=NULL, summary=NULL, decided=? "
                             "WHERE state='running'", (store.clock(),))

    def propose(self, grant_id: str, action: str, payload: dict, summary: dict) -> dict:
        self.store.sweep()
        body = json.dumps({"action": action, "payload": payload, "summary": summary}, sort_keys=True,
                          ensure_ascii=False)
        content, now = digest(body), self.store.clock()
        with self.store.tx() as db:
            if not self.store.grant_live(grant_id, db):
                raise self.error("this connection was ended", "forbidden")
            same = db.execute("SELECT * FROM approvals WHERE grant_id=? AND digest=? AND state='pending'",
                              (grant_id, content)).fetchone()
            if same:
                return self.public(same)
            if db.execute("SELECT count(*) FROM approvals WHERE grant_id=? AND state='pending'",
                          (grant_id,)).fetchone()[0] >= MAX_PENDING:
                raise self.error(f"{MAX_PENDING} proposals already wait for J", "rate_limit")
            approval_id = "a_" + secrets.token_urlsafe(16)
            db.execute("INSERT INTO approvals(id,grant_id,action,payload,summary,digest,state,created,expires) "
                       "VALUES(?,?,?,?,?,?,'pending',?,?)",
                       (approval_id, grant_id, action, json.dumps(payload, ensure_ascii=False),
                        json.dumps(summary, ensure_ascii=False), content, now, now + TTL))
        self.store.audit("proposed", grant_id, action=action, approval=approval_id)
        return self.public(self.store.one("SELECT * FROM approvals WHERE id=?", approval_id))

    @staticmethod
    def public(row) -> dict:
        out = {"approval_id": row["id"], "action": row["action"], "state": row["state"],
               "meaning": EXPLAIN[row["state"]]}
        if row["result"]:
            out["result"] = json.loads(row["result"])
        return out

    def for_grant(self, grant_id: str, approval_id: str):
        self.store.sweep()
        row = self.store.one("SELECT * FROM approvals WHERE id=? AND grant_id=?", approval_id, grant_id)
        if row is None:
            raise self.error("unknown approval_id", "not_found")
        return row

    def pending(self) -> list[dict]:
        self.store.sweep()
        rows = self.store.all("SELECT a.*, g.client_name FROM approvals a JOIN grants g ON g.id=a.grant_id "
                              "WHERE a.state='pending' ORDER BY a.created")
        return [{"id": r["id"], "action": r["action"], "client": r["client_name"], "created": r["created"],
                 "expires": r["expires"], "digest": r["digest"], "summary": json.loads(r["summary"])} for r in rows]

    @staticmethod
    def subject(approval_id: str, content: str) -> str:
        """What the passkey signs: this proposal with exactly this content."""
        return f"{approval_id}\0{content}"

    def _close(self, approval_id: str, states: tuple, new: str, result: dict | None = None):
        marks = ",".join("?" * len(states))
        keep = new == "running"
        with self.store.tx() as db:
            row = db.execute(f"SELECT * FROM approvals WHERE id=? AND state IN ({marks})",
                             (approval_id, *states)).fetchone()
            if row is None or (row["state"] == "pending" and row["expires"] <= self.store.clock()):
                return None
            if keep and not self.store.grant_live(row["grant_id"], db):
                raise self.error("the agent that proposed this no longer has access", "not_pending")
            db.execute("UPDATE approvals SET state=?, decided=?, result=?"
                       + ("" if keep else ", payload=NULL, summary=NULL") + " WHERE id=?",
                       (new, self.store.clock(), json.dumps(result) if result else None, approval_id))
        self.store.audit(new, row["grant_id"], action=row["action"], approval=approval_id)
        return row

    def reject(self, approval_id: str) -> bool:
        return self._close(approval_id, ("pending",), "rejected") is not None

    def cancel(self, grant_id: str, approval_id: str) -> dict:
        self.for_grant(grant_id, approval_id)
        self._close(approval_id, ("pending",), "cancelled")
        return self.public(self.for_grant(grant_id, approval_id))

    def approve(self, approval_id: str, content: str) -> dict:
        """Call only after the passkey signed ``subject(approval_id, content)``."""
        row = self.store.one("SELECT * FROM approvals WHERE id=?", approval_id)
        if row is None or row["state"] != "pending" or row["digest"] != content:
            raise self.error("this proposal was already decided or has expired", "not_pending")
        if not self.store.grant_live(row["grant_id"]):
            raise self.error("the agent that proposed this no longer has access", "not_pending")
        if not self.store.hit("sends-hour", self.per_hour, 3600) or not self.store.hit("sends-day", self.per_day, 86400):
            raise self.error("send limit reached; nothing was sent", "rate_limit")
        row = self._close(approval_id, ("pending",), "running")
        if row is None:
            raise self.error("this proposal was already decided or has expired", "not_pending")
        try:
            result, state = self.execute(row["action"], json.loads(row["payload"])), "sent"
        except Exception as e:
            code = getattr(e, "code", None)
            code = code if isinstance(code, str) else "internal"
            state = "failed" if self.failures.match(code) else "unknown"
            result = {"code": code}
        self._close(approval_id, ("running",), state, result)
        return self.public(self.store.one("SELECT * FROM approvals WHERE id=?", approval_id))
