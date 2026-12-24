"""SQLite state of the remote ChatLoom MCP: clients, grants, tokens, passkeys, approvals.

Every bearer secret (codes, tokens, cookies, enrolment links) is stored only as
a SHA-256 digest of a 256-bit random value. Message text exists here only in a
pending approval and is erased when that approval is decided or expires.
"""
from __future__ import annotations

import hashlib
import json
import os
import secrets
import sqlite3
import threading
import time
from contextlib import contextmanager

SCHEMA = """
CREATE TABLE IF NOT EXISTS clients(
  id TEXT PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, redirect_uris TEXT NOT NULL,
  auth_method TEXT NOT NULL, secret_hash TEXT, created REAL NOT NULL, last_used REAL NOT NULL);
CREATE TABLE IF NOT EXISTS grants(
  id TEXT PRIMARY KEY, client_id TEXT NOT NULL, client_name TEXT NOT NULL, scopes TEXT NOT NULL,
  networks TEXT, resource TEXT NOT NULL, created REAL NOT NULL, expires REAL NOT NULL,
  last_used REAL, revoked REAL, revoke_reason TEXT);
CREATE TABLE IF NOT EXISTS codes(
  hash TEXT PRIMARY KEY, grant_id TEXT NOT NULL, client_id TEXT NOT NULL, redirect_uri TEXT NOT NULL,
  challenge TEXT NOT NULL, resource TEXT NOT NULL, expires REAL NOT NULL, used REAL);
CREATE TABLE IF NOT EXISTS tokens(
  hash TEXT PRIMARY KEY, kind TEXT NOT NULL, grant_id TEXT NOT NULL, expires REAL NOT NULL,
  rotated REAL, scopes TEXT);
CREATE INDEX IF NOT EXISTS tokens_grant ON tokens(grant_id);
CREATE TABLE IF NOT EXISTS passkeys(
  id TEXT PRIMARY KEY, public_key BLOB NOT NULL, sign_count INTEGER NOT NULL, label TEXT NOT NULL,
  created REAL NOT NULL, last_used REAL);
CREATE TABLE IF NOT EXISTS challenges(
  hash TEXT PRIMARY KEY, purpose TEXT NOT NULL, subject TEXT NOT NULL, expires REAL NOT NULL);
CREATE TABLE IF NOT EXISTS sessions(hash TEXT PRIMARY KEY, expires REAL NOT NULL);
CREATE TABLE IF NOT EXISTS enrolments(hash TEXT PRIMARY KEY, expires REAL NOT NULL);
CREATE TABLE IF NOT EXISTS auth_requests(
  hash TEXT PRIMARY KEY, params TEXT NOT NULL, browser TEXT NOT NULL, expires REAL NOT NULL);
CREATE TABLE IF NOT EXISTS approvals(
  id TEXT PRIMARY KEY, grant_id TEXT NOT NULL, action TEXT NOT NULL, payload TEXT, summary TEXT,
  digest TEXT NOT NULL, state TEXT NOT NULL, created REAL NOT NULL, expires REAL NOT NULL,
  decided REAL, result TEXT);
CREATE INDEX IF NOT EXISTS approvals_state ON approvals(state, created);
CREATE TABLE IF NOT EXISTS audit(
  id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, event TEXT NOT NULL, grant_id TEXT,
  detail TEXT);
CREATE TABLE IF NOT EXISTS counters(
  bucket TEXT NOT NULL, slot INTEGER NOT NULL, n REAL NOT NULL, expires REAL NOT NULL,
  PRIMARY KEY(bucket, slot));
CREATE INDEX IF NOT EXISTS counters_expires ON counters(expires);
CREATE TABLE IF NOT EXISTS connect_window(only INTEGER PRIMARY KEY CHECK(only=1), expires REAL NOT NULL);
CREATE TABLE IF NOT EXISTS keys(name TEXT PRIMARY KEY, value BLOB NOT NULL);
"""


def digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def new_secret(prefix: str = "") -> str:
    return prefix + secrets.token_urlsafe(32)


class Store:
    def __init__(self, path: str, clock=time.time):
        self.clock = clock
        self.lock = threading.RLock()
        if path != ":memory:":
            folder = os.path.dirname(os.path.abspath(path))
            os.makedirs(folder, mode=0o700, exist_ok=True)
            os.close(os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600))
            os.chmod(path, 0o600)
        self.db = sqlite3.connect(path, check_same_thread=False, isolation_level=None, timeout=10)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA secure_delete=ON")
        self.db.executescript(SCHEMA)

    @contextmanager
    def tx(self):
        """One serialised write transaction; everything read inside it is current."""
        with self.lock:
            self.db.execute("BEGIN IMMEDIATE")
            try:
                yield self.db
            except BaseException:
                self.db.execute("ROLLBACK")
                raise
            self.db.execute("COMMIT")

    def one(self, sql: str, *args):
        with self.lock:
            return self.db.execute(sql, args).fetchone()

    def all(self, sql: str, *args):
        with self.lock:
            return self.db.execute(sql, args).fetchall()

    # ------------------------------------------------------------- audit and limits

    def audit(self, event: str, grant_id: str | None = None, **detail) -> None:
        """Metadata only: never message text, names, tokens or chat titles."""
        with self.lock:
            self.db.execute("INSERT INTO audit(ts,event,grant_id,detail) VALUES(?,?,?,?)",
                            (self.clock(), event, grant_id, json.dumps(detail, sort_keys=True)))

    def hit(self, bucket: str, limit: float, window: int, amount: float = 1) -> bool:
        """Fixed-window counter in the database, so a restart does not reset a limit."""
        slot = int(self.clock() // window)
        with self.tx() as db:
            row = db.execute("SELECT n FROM counters WHERE bucket=? AND slot=?", (bucket, slot)).fetchone()
            used = row["n"] if row else 0
            if used + amount > limit:
                return False
            db.execute("INSERT INTO counters(bucket,slot,n,expires) VALUES(?,?,?,?) "
                       "ON CONFLICT(bucket,slot) DO UPDATE SET n=n+excluded.n", (bucket, slot, amount, (slot + 1) * window))
        return True

    # ------------------------------------------------------------- one-time values

    def put_once(self, table: str, ttl: float, **cols) -> str:
        assert table in ("challenges", "sessions", "enrolments", "auth_requests")
        value = new_secret()
        names = ["hash", "expires", *cols]
        with self.lock:
            self.db.execute(f"INSERT INTO {table}({','.join(names)}) VALUES({','.join('?' * len(names))})",
                            (digest(value), self.clock() + ttl, *cols.values()))
        return value

    def peek(self, table: str, value: str):
        assert table in ("sessions", "enrolments", "auth_requests")
        return self.one(f"SELECT * FROM {table} WHERE hash=? AND expires>?", digest(value), self.clock())

    def take(self, table: str, value: str):
        """Return and delete an unexpired row; a second caller gets None."""
        assert table in ("challenges", "sessions", "enrolments", "auth_requests")
        with self.tx() as db:
            row = db.execute(f"SELECT * FROM {table} WHERE hash=?", (digest(value),)).fetchone()
            if row is None:
                return None
            db.execute(f"DELETE FROM {table} WHERE hash=?", (row["hash"],))
            return row if row["expires"] > self.clock() else None

    def open_window(self, ttl: float) -> None:
        """J is about to connect one agent. Outside this window nobody can even ask."""
        with self.lock:
            self.db.execute("INSERT OR REPLACE INTO connect_window VALUES(1,?)", (self.clock() + ttl,))

    def window(self, db=None) -> float | None:
        with self.lock:
            row = (db or self.db).execute("SELECT expires FROM connect_window WHERE expires>?",
                                          (self.clock(),)).fetchone()
        return row["expires"] if row else None

    def key(self, name: str) -> bytes:
        """A random secret of this installation, made on first use."""
        with self.tx() as db:
            db.execute("INSERT OR IGNORE INTO keys VALUES(?,?)", (name, secrets.token_bytes(32)))
            return db.execute("SELECT value FROM keys WHERE name=?", (name,)).fetchone()[0]

    def grant_live(self, grant_id: str, db=None) -> bool:
        with self.lock:
            return (db or self.db).execute("SELECT 1 FROM grants WHERE id=? AND revoked IS NULL AND expires>?",
                                           (grant_id, self.clock())).fetchone() is not None

    def revoke_grant(self, grant_id: str, reason: str) -> None:
        with self.tx() as db:
            now = self.clock()
            changed = db.execute("UPDATE grants SET revoked=?, revoke_reason=? WHERE id=? AND revoked IS NULL",
                                 (now, reason, grant_id)).rowcount
            db.execute("DELETE FROM tokens WHERE grant_id=?", (grant_id,))
            db.execute("DELETE FROM codes WHERE grant_id=?", (grant_id,))
            db.execute("UPDATE approvals SET state='cancelled', payload=NULL, summary=NULL, decided=? "
                       "WHERE grant_id=? AND state='pending'", (now, grant_id))
            if changed:
                db.execute("INSERT INTO audit(ts,event,grant_id,detail) VALUES(?,?,?,?)",
                           (now, "grant_revoked", grant_id, json.dumps({"reason": reason})))

    def sweep(self) -> None:
        now = self.clock()
        with self.tx() as db:
            for table in ("challenges", "sessions", "enrolments", "auth_requests", "codes"):
                db.execute(f"DELETE FROM {table} WHERE expires<?", (now - 60,))
            db.execute("DELETE FROM tokens WHERE expires<?", (now - 60,))
            db.execute("DELETE FROM counters WHERE expires<?", (now,))
            db.execute("UPDATE approvals SET state='expired', payload=NULL, summary=NULL, decided=? "
                       "WHERE state='pending' AND expires<=?", (now, now))
            db.execute("DELETE FROM approvals WHERE state!='pending' AND created<?", (now - 30 * 86400,))
            db.execute("DELETE FROM audit WHERE ts<?", (now - 180 * 86400,))
            # self-registered clients nobody approved must not accumulate
            db.execute("DELETE FROM clients WHERE kind!='static' AND last_used<? AND id NOT IN "
                       "(SELECT client_id FROM grants WHERE revoked IS NULL AND expires>?)", (now - 86400, now))
