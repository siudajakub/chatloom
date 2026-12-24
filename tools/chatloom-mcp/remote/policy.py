"""What one grant may touch. Every gateway call of a remote request passes here.

Tools are written against a plain ``gateway(op, args)``; the network limits J
chose on the consent page are enforced below them, in one place, so a new or
buggy tool cannot widen a grant.
"""
from __future__ import annotations

import contextvars

WRITE_OPS_BY_SCOPE = {
    "chats.manage": {"mark_read", "mark_unread", "archive", "reminder_set", "reminder_clear",
                     "chatloom_set_placement", "chatloom_move_down", "chatloom_reminder_create",
                     "chatloom_reminder_cancel"},
}
CHAT_CACHE_MAX = 5000


class Policy:
    """``networks`` is the set of allowed account ids, or None for all of them."""

    def __init__(self, call, error, scopes, networks, cache: dict):
        self.raw, self.error = call, error
        self.scopes, self.networks = frozenset(scopes), networks
        self.cache = cache

    def account_of(self, chat_id: str) -> str | None:
        if chat_id not in self.cache:
            chat = self.raw("chat_get", {"chat_id": chat_id, "max_participants": 1}) or {}
            if len(self.cache) >= CHAT_CACHE_MAX:
                self.cache.clear()
            self.cache[chat_id] = chat.get("accountID")
        return self.cache[chat_id]

    def allowed(self, chat_id) -> bool:
        if self.networks is None:
            return True
        if not isinstance(chat_id, str):
            return False
        try:
            return self.account_of(chat_id) in self.networks
        except Exception:
            return False

    def _every_network(self) -> bool:
        accounts = self.raw("accounts") or []
        accounts = accounts.get("items") or [] if isinstance(accounts, dict) else accounts
        return {a.get("accountID") for a in accounts if isinstance(a, dict)} <= self.networks

    def _need(self, chat_id) -> None:
        if not self.allowed(chat_id):
            raise self.error("this connection has no access to that chat", "forbidden")

    def __call__(self, op: str, args: dict | None = None, write: bool = False, timeout: int = 60):
        args = dict(args or {})
        if write and op not in ("chats_search", "message_get", "chat_get", "messages_list"):
            allowed = set().union(*(WRITE_OPS_BY_SCOPE.get(s, set()) for s in self.scopes))
            if op not in allowed:  # sends, edits and reactions run only from an approval
                raise self.error(f"{op} needs J's approval", "forbidden")
        if self.networks is not None:
            if op in ("chats_search", "messages_search"):
                asked = args.get("account_ids")
                ids = sorted(self.networks if asked is None else self.networks & set(asked))
                if not ids:
                    raise self.error("this connection has no access to that network", "forbidden")
                args["account_ids"] = ids
                for chat_id in args.get("chat_ids") or []:
                    self._need(chat_id)
            elif op == "chatloom_summaries":
                if args.get("chat_id") is not None:
                    self._need(args["chat_id"])
                if not self._every_network():  # one of a merged person mixes networks but names only one chat
                    raise self.error("summaries can mix networks, so they need access to all of them", "forbidden")
            elif args.get("chat_id") is not None:
                self._need(args["chat_id"])
                if op in ("chatloom_set_placement", "chatloom_move_down"):  # moves every chat of a merged person
                    person = (self.raw("chatloom_conversation", {"chat_id": args["chat_id"]}) or {}).get("person") or {}
                    if not all(self.allowed(r) for r in person.get("roomIds") or []):
                        raise self.error("this person also has chats on a network this connection cannot access",
                                         "forbidden")
            elif op == "chatloom_reminder_cancel":
                known = (self.raw("chatloom_reminders") or {}).get("reminders") or []
                if not any(r.get("id") == args.get("id") and self.allowed(r.get("roomId")) for r in known):
                    raise self.error("unknown reminder", "not_found")
        result = self.raw(op, args, write=write, timeout=timeout)
        return result if self.networks is None else self._filter(op, args, result)

    def _filter(self, op: str, args: dict, result):
        """Second check on what came back, in case an upstream filter is ignored."""
        if op == "accounts":
            items = result.get("items") if isinstance(result, dict) else result
            return [a for a in items or [] if isinstance(a, dict) and a.get("accountID") in self.networks]
        if not isinstance(result, dict):
            return result
        if op in ("chats_search", "messages_search"):
            items = [i for i in result.get("items") or [] if isinstance(i, dict)
                     and i.get("accountID") in self.networks]
            out = {**result, "items": items}
            if isinstance(result.get("chats"), dict):
                out["chats"] = {k: c for k, c in result["chats"].items()
                                if isinstance(c, dict) and c.get("accountID") in self.networks}
            return out
        if op == "chatloom_people":
            people = [self._person(p) for p in result.get("people") or []]
            return {**result, "people": [p for p in people if p]}
        if op == "chatloom_conversation":
            return {**result, "person": self._person(result.get("person"))}
        if op in ("chatloom_transcripts", "chatloom_summaries", "chatloom_reminders", "chatloom_scheduled"):
            key = op.removeprefix("chatloom_")
            return {**result, key: [i for i in result.get(key) or [] if self.allowed(i.get("roomId"))]}
        if op == "message_get" and not self.allowed(result.get("chatID", args.get("chat_id"))):
            raise self.error("this connection has no access to that chat", "forbidden")
        if op == "messages_list":  # a cursor from another chat must not open that chat
            return {**result, "items": [m for m in result.get("items") or [] if isinstance(m, dict)
                                        and self.allowed(m.get("chatID", args.get("chat_id")))]}
        return result

    def _person(self, person) -> dict | None:
        """A merged person without the chats of networks this grant cannot see."""
        rooms = [r for r in (person or {}).get("roomIds") or [] if self.allowed(r)]
        if not rooms:
            return None
        default = person.get("defaultRoomId")
        return {**person, "roomIds": rooms, "defaultRoomId": default if default in rooms else None}


CURRENT = contextvars.ContextVar("chatloom_request", default=(None, None))


class Current:
    """Policy and grant of the running request; without one, nothing is allowed. A tool that works
    in several threads hands them a copy of its context."""

    policy = property(lambda self: CURRENT.get()[0])
    grant = property(lambda self: CURRENT.get()[1])

    @staticmethod
    def set(policy, grant):
        return CURRENT.set((policy, grant))

    @staticmethod
    def reset(token) -> None:
        CURRENT.reset(token)
