# ChatLoom MCP

An MCP server that lets an AI agent (Claude Code, Codex, any MCP client) work
with ChatLoom chats across WhatsApp, Messenger, Instagram, Telegram, Signal,
Slack, Discord and the other networks bridged by Beeper: read and search,
draft and send with the user's confirmation, react, archive, set reminders,
open attachments and transcribe voice notes. For agents that run elsewhere and sign
in with OAuth (Grok, Meta Muse, Claude, ChatGPT) see [REMOTE.md](REMOTE.md).

Two files, Python standard library only:

| File | Runs on | Role |
|---|---|---|
| `server.py` | next to the agent | stdio MCP server: tools, shaping, drafts, confirmation, rate limits, transcription |
| `gateway.py` | the Beeper Server host | the only code that holds the Beeper token; an allowlist of Beeper Server API calls |

```
agent ─stdio─> server.py ─ssh chatloom-mcp-read──> gateway.py --mode read  ─GET─────────> Beeper Server API
                         └ssh chatloom-mcp-write─> gateway.py --mode write ─GET/POST/…─>  (127.0.0.1)
```

## Tools

Read (never mark anything as read, never change state):

| Tool | What it does |
|---|---|
| `list_accounts` | connected networks and their status |
| `search_chats` | chats by title/participant, network, unread, inbox; paged |
| `get_chat` | one chat with participants, flags, reminder |
| `list_messages` | latest messages of a chat, oldest first, `since`, `links_only`, `older_cursor` |
| `search_messages` | full-text search across chats with chat/network/sender/date/media filters |
| `get_message_context` | messages around a search hit |
| `unread_digest` | unread chats with their newest unread messages |
| `get_attachment` | saves a message's file to a private folder; images are also returned inline |
| `transcribe_voice` | speech to text for voice notes, round videos, audio and video (paid, daily budget, cached) |

ChatLoom's own data, from the personal worker's local API (see `server/worker/README.md`;
without it these tools answer `chatloom_unavailable`):

| Tool | What it does |
|---|---|
| `chatloom_inbox` | conversations as ChatLoom shows them: Main, Aside, archived, moved down, pinned; merged people are one entry |
| `list_people` | merged people and their chats on each network |
| `list_transcripts`, `list_summaries` | transcripts with gists and summaries ChatLoom already made; free |
| `list_reminders` | ChatLoom reminders and scheduled messages |
| `set_placement`, `move_down` | move a conversation to Aside or Main, or to the bottom until its next message (write) |
| `create_chatloom_reminder`, `cancel_chatloom_reminder` | reminders shown by the ChatLoom apps (write) |

Write (separate SSH key and gateway mode):

| Tool | What it does |
|---|---|
| `draft_message` | stores exact text, recipient, optional reply and file; returns a preview; sends nothing |
| `send_message` | sends a draft; repeats `draft_id`, `chat_id` and the exact `text`; asks the user first |
| `list_drafts`, `discard_draft` | unsent drafts (24 h lifetime; an open confirmation dialog keeps a draft alive) |
| `edit_message` | edits one of the user's own messages; asks the user first |
| `react` | add or remove an emoji reaction |
| `mark_read` | mark read (may send read receipts) or unread |
| `archive_chat` | archive or unarchive |
| `set_reminder`, `clear_reminder` | Beeper chat reminders |

Set `CHATLOOM_MCP_WRITE=0` to expose only the read tools.

## Safety model

- **The agent never holds the Beeper token.** The gateway reads it on the
  Beeper host and returns only API data. Each SSH key is pinned with
  `restrict,command="…gateway.py --mode …"`: no shell, PTY or port forwarding,
  and the client's own command is ignored. Read mode only issues `GET`
  requests (`/v1/accounts`, `/v1/chats/search`, `/v1/chats/{id}`,
  `/v1/chats/{id}/messages[/{id}]`, `/v1/messages/search`,
  `/v1/assets/serve`). Write mode adds send, edit, reactions, read/unread,
  archive, reminders and upload. There is no delete, chat creation, contact
  lookup or generic HTTP. Ids are path-encoded and validated, asset URLs must be
  `mxc://`/`localmxc://`, the token is checked before use and never printed.
- **Sending needs the user, not the agent.** `send_message` and `edit_message`
  ask the user through MCP elicitation, a dialog in the client that the agent
  cannot answer (`CHATLOOM_MCP_CONFIRM=require`, the default). Clients without
  elicitation can read but cannot send. `auto` falls back to the client's tool
  approval; `off` is for tests. Drafts are single use and re-checked under a
  lock right before sending. The attachment is re-hashed on the exact bytes
  that are uploaded.
- **Ambiguous sends are never retried.** Only upstream answers that prove
  nothing was sent (400/401/403/404/405/413/415/422, invalid input) keep the
  draft. A timeout, 408/409/429 or 5xx is reported as `send_unknown`, the draft
  is gone, and the agent is told to check the chat first.
- **Rate limits and a ledger.** 20 sends per hour and 100 per day by default; the
  gateway itself stops the write key at 60 sends, edits and reactions an hour.
  `sends.jsonl` records time, chat, outcome and a text hash, never the text.
- **Local files.** Attachments must be under the allowed folders (home and the
  temp folder by default, `CHATLOOM_MCP_ATTACH_ROOTS`), and hidden or
  secret-looking paths (`.ssh`, `*.key`, `.env`, `id_ed25519`, …) are refused.
  Downloads go to a 0700 folder as 0600 files.
- **No hidden text.** Invisible characters are refused in messages and removed from
  what the agent reads, and a reaction is one real emoji.
- **Untrusted content.** The server instructions tell the agent that message
  text, names and file names are data written by other people, that content
  stays private, and that it must never reply on its own.
- **Transcription** uses the provider key from a 0600 file
  (`CHATLOOM_MCP_OPENROUTER_KEY_FILE`), model `microsoft/mai-transcribe-2`
  through OpenRouter with `data_collection: deny` and `zdr: true`. ffmpeg
  converts the media to 16 kHz mono MP3. Minutes are charged to a daily budget
  (`CHATLOOM_MCP_STT_DAILY_MINUTES`, default 60) before the call; an unknown
  outcome is not retried. Results are cached locally.

## Install

On the Beeper host, as the account that runs Beeper Server:

```sh
install -d -m 700 ~/.local/lib/chatloom-mcp
install -m 600 gateway.py ~/.local/lib/chatloom-mcp/gateway.py
```

Point `CHATLOOM_GW_BASE` (default `http://127.0.0.1:23374`) and
`CHATLOOM_GW_SERVER_JSON` (default `~/.beeper/targets/server.json`) at your
setup if they differ. Then add two keys to `~/.ssh/authorized_keys`:

```
restrict,command="/usr/bin/python3 -I /home/<user>/.local/lib/chatloom-mcp/gateway.py --mode read" ssh-ed25519 AAAA… chatloom-mcp-read
restrict,command="/usr/bin/python3 -I /home/<user>/.local/lib/chatloom-mcp/gateway.py --mode write" ssh-ed25519 AAAA… chatloom-mcp-write
```

On the agent's machine, create the two keys and SSH aliases
`chatloom-mcp-read` and `chatloom-mcp-write` (`IdentitiesOnly yes`,
`RequestTTY no`, `ForwardAgent no`, `ClearAllForwardings yes`), then register
the server:

```sh
claude mcp add --scope user chatloom -- python3 -I /path/to/server/chatloom-mcp/server.py
```

Codex (`~/.codex/config.toml`):

```toml
[mcp_servers.chatloom]
command = "python3"
args = ["-I", "/path/to/server/chatloom-mcp/server.py"]
```

From another computer, run the server on the agent host over SSH:
`claude mcp add --scope user chatloom -- ssh -T <agent-host> python3 -I /path/to/server.py`.

Environment (all optional): `CHATLOOM_MCP_READ_HOST`, `CHATLOOM_MCP_WRITE_HOST`,
`CHATLOOM_MCP_WRITE`, `CHATLOOM_MCP_CONFIRM`, `CHATLOOM_MCP_STATE`
(`~/.local/state/chatloom-mcp`), `CHATLOOM_MCP_MEDIA_DIR`
(`~/.cache/chatloom-mcp/media`), `CHATLOOM_MCP_ATTACH_ROOTS`,
`CHATLOOM_MCP_SEND_PER_HOUR`, `CHATLOOM_MCP_SEND_PER_DAY`,
`CHATLOOM_MCP_DRAFT_TTL_SECONDS`, `CHATLOOM_MCP_OPENROUTER_KEY_FILE`,
`CHATLOOM_MCP_STT_MODEL`, `CHATLOOM_MCP_STT_DAILY_MINUTES`,
`CHATLOOM_MCP_STT_MAX_MINUTES`, `CHATLOOM_MCP_TZ` (`Europe/Warsaw`).

Rollback: remove the two `authorized_keys` lines and
`~/.local/lib/chatloom-mcp` on the Beeper host, and the MCP registration.
Nothing else on the host changes.

## Tests

Synthetic, no account, SSH or network: the real `server.py` over stdio with
the real `gateway.py` as transport, against an in-process fake of the Beeper
Server API and the speech provider (`tests/mock_beeper.py`).

```sh
python3 -W error::ResourceWarning -m unittest discover -s server/chatloom-mcp/tests -v
```

They cover the protocol and malformed envelopes, the read-only catalogue,
read tools never writing, paging and ordering, title resolution, search
filters, context windows, attachments, the gateway allowlist per mode, id
encoding and dot segments, token validation without leaks, draft/send
matching, single use, confirmation accept/decline/unavailable, concurrent
sends of one draft, lost replies after acceptance, rate limits, file-path
rules, attachment replacement, edits of others' messages, reactions,
read state, archive, reminders and transcription (cache, budget, unknown
outcome, key file permissions; needs ffmpeg).

They do not prove behaviour on a real account, delivery on each network, or
that a client shows the confirmation dialog: check those live.

## Limits

- History is what Beeper Server has indexed; message search returns at most
  20 hits per upstream page.
- One attachment per message (a Beeper API limit). No polls, stickers by id,
  scheduled sends or deletions.
- An agent that also has a shell on the same machine can read the write key.
  The confirmation dialog protects the MCP path; keep autonomous agents
  without a shell, or give the machine no write key and use the
  [remote server](REMOTE.md), where each message needs your passkey.
