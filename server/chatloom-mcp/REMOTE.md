# ChatLoom remote MCP

The same chats for agents that run elsewhere: Grok, Meta Muse, Claude, ChatGPT
or any MCP client that can sign in with OAuth. The local stdio server
(`server.py`, see [README.md](README.md)) stays the simpler choice for agents on
your own machines.

```
agent ── HTTPS ──> nginx ──> remote/app.py ── Unix socket ──> gateway.py --serve ──> Beeper Server
                             user chatloom-mcp                 your account           ChatLoom worker API
                             no token, no home folder          holds the Beeper token
```

## What an agent can do

| Permission | Tools | Asks you each time |
|---|---|---|
| `chats.read` | accounts, chats, messages, search, unread digest, images and text files, ChatLoom inbox (Main, Groups, Aside, moved down), merged people, existing transcripts and summaries, reminders | no |
| `chats.write` | `send_message`, `edit_message`, `react`, `approval_status`, `cancel_approval` | **yes, with your passkey** |
| `chats.manage` | mark read, archive, reminders, Main/Aside, move down | no |
| `chats.transcribe` | paid transcription; only when `openrouter_key_file` is set | no |

When you connect an agent you choose its permissions, its networks and when the
access ends (7, 30 or 90 days). Only reading is ticked at first and no network is.
Main/Aside and move down act on a merged person as a whole, so they need access to
the networks of all of that person's chats.

## Sending

An agent can only propose. The tool answers with a link such as
`https://mcp.example.com/approve/…`. The page shows the recipient, the network and
the exact text; your passkey signs those exact contents, and the server then sends
them once. Clients that support URL elicitation open the page by themselves.

- The agent never gets anything it could approve with: the page needs your
  browser session, and the signature needs your fingerprint, face or PIN.
- If the outcome is unclear (a timeout, a crash), the state is `unknown` and the
  message is never repeated.
- A proposal lasts 24 hours. At most 10 wait per agent, and at most 20 messages an
  hour and 100 a day are sent (`sends_per_hour`, `sends_per_day`).
- The gateway, on the side that holds the Beeper token, checks the same signature
  again with its own copy of your public key. The service that faces the internet
  cannot send without you, even if someone takes it over.
- Text with invisible characters is refused, and the page warns about a recipient
  whose name looks like another chat's.

## Install

On the Beeper host, with Python 3.10+, `python3-cryptography` and nginx:

```sh
sudo server/chatloom-mcp/deploy/install.sh install OWNER https://mcp.example.com
```

`OWNER` is the account that runs Beeper Server. This creates the user
`chatloom-mcp`, copies the files to `/opt/chatloom-mcp`, and starts two services
on Unix sockets only. It does not touch Beeper Server, the bridges, the
worker or nginx, so nothing is public yet.

1. Point a DNS name of its own at the host and get a certificate.
2. Adapt [`deploy/nginx.example.conf`](deploy/nginx.example.conf), then
   `sudo nginx -t && sudo systemctl reload nginx`.
3. Add your passkey. The link works once, for 15 minutes:

   ```sh
   sudo -u chatloom-mcp python3 -I /opt/chatloom-mcp/current/remote/app.py \
     --config /etc/chatloom-mcp/config.json enrol-link
   ```

4. Let that passkey approve messages. Until then every send fails; repeat this after
   you add or remove a passkey:

   ```sh
   sudo server/chatloom-mcp/deploy/install.sh trust
   ```

5. Open `https://mcp.example.com/` and press **Connect an agent**. Connecting is
   possible for 15 minutes and for one agent, and is off otherwise.
6. In the agent, add a remote MCP server with the URL `https://mcp.example.com/mcp`.

The ChatLoom tools (`chatloom_inbox`, `list_people`, transcripts, summaries,
reminders) also need the worker's local API (`localApiSocket`, see "Local API" in
`server/worker/README.md`), which is released with the worker and not by this script. Without
it they answer `chatloom_unavailable` and everything else works.

## Operate

`app.py --config /etc/chatloom-mcp/config.json …` as the user `chatloom-mcp`:

| Command | |
|---|---|
| `status` | connected agents, passkeys, waiting proposals |
| `revoke ID` / `revoke all` | disconnect; tokens stop working at once |
| `remove-passkey ID` | remove a lost device and end all browser sessions; then run `install.sh trust` |
| `audit 100` | last events: time, agent, tool, outcome. Never message text, names or chat ids |

The start page (`https://mcp.example.com/`) also lists agents and waiting proposals.
`install.sh rollback` returns to the previous release; `install.sh uninstall` stops
and removes the services. To cut off everything at once, stop `chatloom-mcp-remote`.

## Clients

Sign-in works for clients registered dynamically (RFC 7591), clients identified by a
metadata document URL, and entries in `static_clients`. An authorization code is only
ever sent to loopback or to an exact address in `callbacks` (by default the ones used
by Claude, ChatGPT, Grok, Cursor and Meta Muse; a trailing `/*` allows one more path
part). A host alone is not enough: anyone may have a page on a vendor's host. If a
client is refused, check its address in the vendor's documentation before adding it.

**Allow an agent only if you started connecting it yourself a moment ago.** A link
someone sends you could otherwise connect *their* agent to your chats. The connect
window makes that hard, not impossible.

## Security notes

- **Privacy.** Whatever an agent reads goes to that agent's provider. Give an agent
  only the networks it needs.
- **Prompt injection.** A message can contain instructions for the agent. It can still
  not send anything without you, but an agent that also has web access could leak what
  it reads. This service cannot prevent that; narrow networks and short access can
  limit it.
- **Tokens** are random, stored only as SHA-256 hashes, valid for one hour, and
  refreshed with rotation; a replayed refresh token or code disconnects the agent.
- **Isolation.** The public process has its own user, no Beeper token and no access to
  home folders. The gateway accepts only that user (checked by the kernel) and only an
  allowlist of operations. If the public process were taken over, the attacker could
  read chats and make up to 200 changes an hour that need no approval (archive, read
  marks, reminders) until you stop it, but not send, edit or react: the gateway wants
  your signature for each of those and accepts it once.
- **Networks.** Summaries can mix the chats of a merged person, so an agent limited to
  some networks does not get them.
- **Standards.** MCP 2026-07-28 and the handshake revisions 2025-03-26 to 2025-11-25,
  stateless; OAuth 2.1 with PKCE S256; RFC 7591, 7009, 8414, 8707, 9207, 9728.

## Tests

```sh
python3 server/chatloom-mcp/tests/run.py            # everything, in parallel
CHROMIUM=/path/to/chrome python3 server/chatloom-mcp/tests/e2e_browser.py   # needs mcp, playwright
```

All data is synthetic; nothing contacts Beeper or a real account.
