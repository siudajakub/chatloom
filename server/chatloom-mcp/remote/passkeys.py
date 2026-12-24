"""WebAuthn verification for one owner (ES256 only, user verification required).

The browser hands over the SPKI public key and raw authenticator data through
``getPublicKey()`` and ``getAuthenticatorData()``, so no CBOR parsing is needed.
Attestation is not used: enrolment is authorised by a one-time link created on
the server, not by the authenticator model.

A challenge is ``random || sha256(subject)``: the signature covers the exact
thing J approved (a login, a consent, or one message to one chat).
"""
from __future__ import annotations

import base64
import binascii
import hashlib
import hmac
import json

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat, load_der_public_key

CHALLENGE_TTL = 300
USER_PRESENT, USER_VERIFIED, BACKUP_ELIGIBLE, BACKED_UP, HAS_CREDENTIAL, HAS_EXTENSIONS = 1, 4, 8, 16, 64, 128
# CTAP2 canonical CBOR of an ES256 key: {1: 2, 3: -7, -1: 1, -2: x, -3: y}
COSE_X, COSE_Y = bytes.fromhex("a5010203262001215820"), bytes.fromhex("225820")


class PasskeyError(Exception):
    pass


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64u(text, limit: int = 8192) -> bytes:
    if not isinstance(text, str) or not text or len(text) > limit:
        raise PasskeyError("bad encoding")
    try:
        return base64.b64decode(text + "=" * (-len(text) % 4), altchars=b"-_", validate=True)
    except (binascii.Error, ValueError):
        raise PasskeyError("bad encoding")


def client_data(raw: bytes, kind: str, origin: str) -> bytes:
    """The challenge the browser signed for, after checking the ceremony and the origin."""
    try:
        data = json.loads(raw)
    except ValueError:
        raise PasskeyError("bad client data")
    if not isinstance(data, dict) or data.get("type") != kind:
        raise PasskeyError("wrong ceremony")
    if data.get("origin") != origin or data.get("crossOrigin") is True:
        raise PasskeyError("wrong origin")
    return unb64u(data.get("challenge"))


def bound_to(purpose: str, subject: str) -> bytes:
    return hashlib.sha256(f"{purpose}\0{subject}".encode()).digest()


def auth_data(raw: bytes, rp_id: str) -> tuple[int, int]:
    if len(raw) < 37 or not hmac.compare_digest(raw[:32], hashlib.sha256(rp_id.encode()).digest()):
        raise PasskeyError("wrong relying party")
    flags = raw[32]
    if not flags & USER_PRESENT or not flags & USER_VERIFIED:
        raise PasskeyError("user verification is required")
    if flags & BACKED_UP and not flags & BACKUP_ELIGIBLE:
        raise PasskeyError("inconsistent passkey flags")
    return flags, int.from_bytes(raw[33:37], "big")


def load_key(spki: bytes) -> ec.EllipticCurvePublicKey:
    try:
        key = load_der_public_key(spki)
    except Exception:
        raise PasskeyError("unreadable public key")
    if not isinstance(key, ec.EllipticCurvePublicKey) or not isinstance(key.curve, ec.SECP256R1):
        raise PasskeyError("only ES256 passkeys are accepted")
    return key


def check_signature(body: dict, spki: bytes, rp_id: str) -> int:
    """Verify one assertion and return the authenticator's counter."""
    auth = unb64u(body.get("authenticatorData"))
    flags, count = auth_data(auth, rp_id)
    if flags & HAS_CREDENTIAL or (len(auth) > 37) != bool(flags & HAS_EXTENSIONS):
        raise PasskeyError("malformed authenticator data")
    try:
        load_key(spki).verify(unb64u(body.get("signature")),
                              auth + hashlib.sha256(unb64u(body.get("clientDataJSON"))).digest(),
                              ec.ECDSA(hashes.SHA256()))
    except InvalidSignature:
        raise PasskeyError("bad signature")
    return count


class Passkeys:
    def __init__(self, store, origin: str, rp_id: str):
        self.store, self.origin, self.rp_id = store, origin, rp_id

    def challenge(self, purpose: str, subject: str) -> str:
        value = self.store.put_once("challenges", CHALLENGE_TTL, purpose=purpose, subject=subject)
        return b64u(value.encode() + bound_to(purpose, subject))

    def _client_data(self, raw: bytes, kind: str, purpose: str, subject: str) -> None:
        signed = client_data(raw, kind, self.origin)
        value, bound = signed[:-32], signed[-32:]
        try:
            row = self.store.take("challenges", value.decode("ascii"))
        except UnicodeDecodeError:
            raise PasskeyError("bad challenge")
        if row is None or row["purpose"] != purpose or row["subject"] != subject \
                or not hmac.compare_digest(bound, bound_to(purpose, subject)):
            raise PasskeyError("challenge expired or does not match")

    def register(self, body: dict, subject: str, label: str) -> str:
        self._client_data(unb64u(body.get("clientDataJSON")), "webauthn.create", "enrol", subject)
        auth = unb64u(body.get("authenticatorData"))
        flags, count = auth_data(auth, self.rp_id)
        cred_id = unb64u(body.get("id"), 2048)
        if not flags & HAS_CREDENTIAL or len(auth) < 55:
            raise PasskeyError("no credential in response")
        size = int.from_bytes(auth[53:55], "big")
        if auth[55:55 + size] != cred_id:
            raise PasskeyError("credential id mismatch")
        cose = auth[55 + size:]
        if len(cose) < 77 or cose[:10] != COSE_X or cose[42:45] != COSE_Y \
                or (len(cose) > 77) != bool(flags & HAS_EXTENSIONS):
            raise PasskeyError("only ES256 passkeys are accepted")
        try:  # the key the authenticator reported, not one the page sent separately
            point = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), b"\x04" + cose[10:42] + cose[45:77])
        except ValueError:
            raise PasskeyError("unreadable public key")
        spki = point.public_bytes(Encoding.DER, PublicFormat.SubjectPublicKeyInfo)
        with self.store.tx() as db:
            if db.execute("SELECT 1 FROM passkeys WHERE id=?", (b64u(cred_id),)).fetchone():
                raise PasskeyError("already registered")
            db.execute("INSERT INTO passkeys(id,public_key,sign_count,label,created) VALUES(?,?,?,?,?)",
                       (b64u(cred_id), spki, count, label[:60] or "Passkey", self.store.clock()))
        self.store.audit("passkey_added")
        return b64u(cred_id)

    def verify(self, body, purpose: str, subject: str) -> str:
        if not isinstance(body, dict):
            raise PasskeyError("bad request")
        raw_client = unb64u(body.get("clientDataJSON"))
        self._client_data(raw_client, "webauthn.get", purpose, subject)
        row = self.store.one("SELECT * FROM passkeys WHERE id=?", b64u(unb64u(body.get("id"), 2048)))
        if row is None:
            raise PasskeyError("unknown passkey")
        count = check_signature(body, row["public_key"], self.rp_id)
        with self.store.tx() as db:
            stored = db.execute("SELECT sign_count FROM passkeys WHERE id=?", (row["id"],)).fetchone()
            if stored is None or ((count or stored["sign_count"]) and count <= stored["sign_count"]):
                raise PasskeyError("passkey counter went backwards")
            db.execute("UPDATE passkeys SET sign_count=?, last_used=? WHERE id=?",
                       (count, self.store.clock(), row["id"]))
        return row["id"]
