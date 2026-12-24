# Diagnostics log and upload

ChatLoom keeps a small, identifier-free log of sync, push and private-sync
timings on every device. It survives restarts and goes automatically to the
owner's own push gateway. The owner can then debug "messages arrive late"
or "a change did not reach my other device" from the server without asking
anyone to reproduce anything.

## Privacy rule

A record contains only code-defined labels, numbers, booleans and short
enum strings. It never contains Matrix IDs (`@`, `!`, `$`, `#`), event or
room IDs, display names, message text, URLs, tokens, keys or file names.
Exception runtime types are allowed (`TimeoutException`). The client
validates every record before writing it. The gateway validates it again
and drops anything that does not match.

## Record (one JSON object per line)

```json
{"t": 1765101234567, "k": "sync.ok", "v": {"kind": "poll", "wait": 30012, "db": 41, "after": 3}}
```

| Field | Type | Rule |
|---|---|---|
| `t` | int | device wall clock, ms since epoch |
| `k` | string | kind, `^[a-z][a-z0-9_.]{0,47}$` |
| `v` | object, optional | at most 16 keys `^[a-z][a-z0-9_]{0,23}$`; values int (−2^53..2^53), bool, or string `^[A-Za-z0-9_.:+-]{0,48}$` |

Any other top-level key, a nested object or a longer string invalidates the record.

### Kinds the client writes

| Kind | Values |
|---|---|
| `app.start` | `cold` bool, `headless` bool (push wake without UI) |
| `app.state` | `s` (resumed, inactive, hidden, paused, detached) |
| `net.change` | `s` (wifi, mobile, none, other) |
| `sync.ok` | `kind` (initial, catchup, poll), `idle`, `wait`, `db`, `after`, `rooms`, `events` (ms or counts), `loop_off` bool, `retry` bool |
| `sync.fail` | `kind`, `ms`, `err` (exception type) |
| `sync.stall` | `phase` (waiting, processing, cleaningup), `ms`, `kind`: a phase that is still running after 20 s (a long-poll's wait: 20 s after its server timeout), written once per sync |
| `sync.restart` | `reason` (push, resume, network, stall), `phase` that was dropped |
| `push.recv` | `on_screen` bool, `local` bool (event already in the store) |
| `push.to_sync` | `ms`, `on_screen` bool |
| `push.after_sync` | `ms` |
| `push.never` | `on_screen` bool: no sync delivered the pushed event within 15 min |
| `op.staged`, `op.published`, `op.acked`, `op.unconfirmed`, `op.reissued`, `op.conflict`, `op.rejected` | `op` (operation kind, e.g. `metadata.put`), `ns` (entity namespace before the first `:`, e.g. `moved-down`, `org`; `-` when it is not a short lowercase label), `ms` (age since staging), `code` (the worker's error code, `rejected` only). `op.unconfirmed` is written once per operation |
| `meta.remote` | `ns`: a value from another device was applied here |
| `worker.trust` | `ignored` bool: the worker heartbeat lists this device as untrusted |
| `media.fail` | `net` (network label), `type` (image, video, sticker, other), `err` (exception type), `status` (HTTP status, server errors only): a photo or video that could not be loaded, was retried or (`MediaDownloadDeferred`) was held back by Data saver; once per message and error |
| `diag.upload` | `n`, `ms`, `status` (int HTTP status or 0 for a network error) |

New kinds need a line in this table.

## On the device

- Files: `<application support>/diagnostics/YYYY-MM-DD.jsonl`, append-only.
  Days older than 7 and anything over 2 MB (oldest first) are deleted.
- Records are buffered in memory. The buffer is flushed every 30 s, at 50
  records, when the app goes to the background, and at the end of a
  headless push wake. One queued writer; all I/O errors are swallowed.
- Before appending, a day file whose last byte is not `\n` (a process
  killed mid-write) gets a `\n` first; the torn line stays one unreadable
  line that the uploader skips.
- The upload offset of every day file (file name → byte offset) lives in
  SharedPreferences. Every day file is read to its end, oldest first, so
  records that land in an earlier day after the clock moved back are still
  uploaded.
- The log never touches the private (SQLCipher) database and never blocks sync.

## Upload

`POST <gateway>/_personal/diagnostics/v1/upload`, `Content-Type: application/json`

```json
{
  "account_sha256": "<sha256 hex of the Matrix user ID>",
  "openid": {"access_token": "…", "matrix_server_name": "…", "token_type": "Bearer", "expires_in": 3600},
  "device": {"platform": "android", "app": "1.0.0+123", "install": "<32 hex, random per install>"},
  "batch": "<random 22–64 chars [A-Za-z0-9_-], idempotency key>",
  "records": [ … at most 1000 … ]
}
```

- Body at most 262144 bytes.
- `account_sha256` and `openid` follow the same rules as registration. The
  gateway checks the proof once and then trusts the token's SHA-256 for its
  `expires_in` (max 1 h).
- Reply `200 {"stored": n, "dropped": m}`. The same `batch` sent again
  returns the earlier counts without storing anything twice.
- `429` (at most 120 uploads per account per hour) and `503` carry
  `Retry-After` (seconds or an HTTP date).
- Client handling (every attempt logs `diag.upload` with its status):
  - `2xx`: sent, next chunk.
  - `400` and `413` (and a body the client finds over the limit): final
    for that batch; it is skipped and the run stops.
  - Anything else (no answer = status 0, any `5xx`, `429`, `401`/`403`,
    which can be a passing OpenID problem, other `4xx`): the batch and its
    `batch` id are kept and the run stops. The next attempt waits for
    `Retry-After` when given (at most 1 h), otherwise 60 s doubling per
    consecutive failure up to 1 h. A success, `400` or `413` resets it.
  - `401`/`403` also drop the cached OpenID token. A batch that is still
    answered `401`/`403` more than 24 h after its first `401`/`403` is
    dropped at that answer, so a lasting proof problem cannot wedge the log.
- The OpenID token is cached per account until `expires_in` − 60 s.
- `device.platform` is one of android, macos, linux, ios, windows, web,
  fuchsia; any other value is not sent (the records wait). `device.app`
  must match `^[0-9A-Za-z.+-]{1,32}$` (the gateway answers `400` otherwise);
  the client sanitises it before sending: characters outside
  `[0-9A-Za-z.+-]` become `.`, at most 32 characters, `0` when empty.
- The client uploads at start, every 10 min while on screen, and when the
  app goes to the background. A push wake does not upload.
- Settings → Advanced → Performance → Diagnostics: on by default when the
  build has a gateway (a ChatLoom gateway entered by hand under Developer
  settings can be switched on, https only). Off means nothing is recorded
  or sent. Shows records kept, last upload and its result, with Send now
  and Clear.

## On the server

- `<state_directory>/diagnostics/<install>/YYYY-MM-DD.jsonl`, one line per
  record with `rt` (gateway receive time, ms) and `p` (platform) added. Kept
  30 days, 500 MB total at most (oldest days first).
- `<state_directory>/diagnostics/devices.json`: install → platform, app
  version, first and last seen.
- `server/push-gateway/diagnostics_report.py --since 24h [--install …] [--kind …]`
  prints a merged timeline per device plus summaries: push→sync p50/p90/max,
  sync phases p50/p90/max, stalls and failures, and op lifecycle per namespace
  (staged → acked, unconfirmed, rejected).

## Worker

The worker writes one content-free journald line per journal operation it
receives: the outcome (`accepted`, `conflict`, `rejected:<code>`,
`untrusted`, `undecryptable`, `bad_schema`, `unknown_kind`, `duplicate`), the
op kind, the entity namespace and the first 8 hex chars of
`sha256(device_id)`. These lines join the device timeline in the report.
