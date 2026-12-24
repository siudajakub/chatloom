# Watch ↔ phone protocol, version 1

The phone is the only Matrix client. The watch sends requests; the phone's Dart
isolate answers from its own session. Fixtures in `wear/fixtures/*.json` are
parsed by both the Kotlin and the Dart tests: change them together.

## Transport (Wearable Data Layer)

Both apps: applicationId `pl.personal.chat`, same signing certificate.
Capabilities: `chatloom_phone`, `chatloom_watch`.

| Path | Client | Direction | Body |
|---|---|---|---|
| `/chatloom/v1/req` | Message | watch → phone | request |
| `/chatloom/v1/res` | Message | phone → watch | response |
| `/chatloom/v1/event` | Message | phone → watch | event |
| `/chatloom/v1/inbox` | DataItem, key `b` | phone → watch | `inbox` result, filter `main`, first 20 |
| `/chatloom/v1/voice/<actionId>` | Channel | watch → phone | recorded file, then the `sendVoice` request |
| `/chatloom/v1/media/<requestId>` | Channel | phone → watch | file for a `media` request |

Both channels carry an 8-byte big-endian length, then the file. A broken
channel can look like a normal end of stream, so a file shorter than its length
is discarded; a cut-off voice message is never sent. If the voice file does not
arrive, the phone answers `not_ready`: nothing was sent and a retry is safe.

Bodies are one byte (`0` plain, `1` gzip) and then UTF-8 JSON, at most 95 KB in
total. The Kotlin side of each app wraps and unwraps; Dart sees JSON text.

Request `{"v":1,"id":"<uuid>","method":"…","secure":true,"params":{…}}`.
`secure` is `KeyguardManager.isDeviceSecure` on the watch, sent every time.
Response `{"v":1,"id":"…","ok":true,"result":{…}}` or
`{"v":1,"id":"…","ok":false,"error":"<code>"}`.

Error codes: `disabled`, `signed_out`, `not_ready`, `content_hidden`, `not_found`,
`not_allowed`, `needs_review` (trust question: open the phone), `unsupported`,
`too_large`, `timeout`, `bad_request`, `internal`. No error carries message text,
names or identifiers. The watch adds its own `phone_unreachable`, `no_phone_app`.

`account` is an opaque hash of the signed-in account, never its Matrix ID. The
phone puts it in `hello`; the watch sends it as `params.account` with every method
except `hello` and `subscribe`. If it is missing or not the phone's current account, or nobody is signed in,
the phone answers `signed_out` and does nothing. On `signed_out`, or a `hello`
with another `account`, the watch deletes all chats, unsent messages and
recordings and starts again with `hello`. `not_ready` stays a passing state (the
client is still starting) and deletes nothing. The published inbox carries
`account` too; the watch never merges it with rows of another account.

Unknown fields are ignored; unknown enum values map to a safe default
(`kind: other`). Times are epoch milliseconds (UTC).

## Privacy

If the phone has an app lock and the watch is not `secure`, the phone answers
every content or action method with `content_hidden`, and the published inbox has
`hidden:true`, `unread`, and no chats. An unreadable lock state counts as locked.
The phone remembers the last `secure` value per node; unknown counts as not secure.
The phone checks this again right before a result leaves it (response, event, media
channel): a lock set, or the feature switched off, while a request was running
turns the answer into `content_hidden` or `disabled`, and no file is sent.
When the watch gets a published inbox and its own `secure` differs from the value
it last reported, it sends `hello` at once.
When content becomes hidden, the watch also drops what is on screen: open
pictures, playback and decoded images.
`glance:false` (the phone's "Show sender and message preview" is off): the app on
the watch may show content, but the tile shows only the number of unread chats.
Absent means true.
View-once media never leaves the phone. Chats with `ephemeral:true` are never
written to the watch's disk, their voice messages included: those play from memory. Play services stores the published inbox on disk, so there
an ephemeral chat has an empty `preview` and no `previewSender`. Nothing from this protocol is logged except method,
error code, size and duration.

## Methods

`actionId`: `[A-Za-z0-9_-]{8,64}`, made once per user action and reused on every
retry, also after `failed`. `sent` is final: the phone repeats the stored result.
The request `id` may repeat on a retry: never dedupe or cache by it.
Any other state or an error may be retried with the same `actionId`; the phone
reuses the same Matrix transaction id, so a retry never makes a second message.
The watch stores an action before it sends it; if that fails, nothing is sent.

`markRead` with `messageId` means "shown up to here": the phone sends a receipt
only if its own settings send one automatically (in incognito it sends nothing and
still answers ok). Without `messageId` it is the explicit "Mark as read" action,
the same as on a phone row; in incognito its receipt is always private.

| Method | Params | Result |
|---|---|---|
| `hello` | `appVersion` | `protocol`, `account`, `accent` `#RRGGBB`, `bubbleTop`, `bubbleBottom`, `quickReplies[]`, `reactions[]`, `hidden`, `unread` |
| `inbox` | `filter` `main\|aside\|requests\|unread\|all`, `query?`, `offset`, `limit`≤30 | `account`, `hidden`, `glance`, `unread`, `updatedAt`, `chats[]`, `hasMore` |
| `messages` | `chatId`, `before?` (cursor), `limit`≤30 | `chat`, `messages[]` oldest first, `cursor?`, `hasMore`, `reactions[]` |
| `sendText` | `chatId`, `text`, `actionId`, `replyTo?` | `state` |
| `sendVoice` | `chatId`, `actionId`, `durationMs`, `waveform[]` 0–1024 ≤100 | `state` |
| `react` | `chatId`, `messageId`, `key`, `remove`, `actionId` | – |
| `vote` | `chatId`, `messageId`, `optionIds[]`, `actionId` | – |
| `markRead` | `chatId`, `messageId?` (newest shown) | – |
| `markUnread` | `chatId` | – |
| `mute` | `chatId`, `muted`, `until?` | – |
| `pin`, `archive` | `chatId`, `value` | – |
| `remind` | `chatId`, `dueAt`, `actionId` | – |
| `transcribe` | `chatId`, `messageId` | `transcript` (explicit tap only; may cost money) |
| `image` | `ref`, `px`≤480 | `data` base64 JPEG/PNG/WebP, ≤60 KB decoded |
| `media` | `chatId`, `messageId` | `mime`; the file arrives on `/media/<request id>` |
| `subscribe` | `chatId?` | – ; for 90 s the phone reports changes, runs one catch-up if idle |

`state`: `sent`, `queued` (stored, still sending), `unconfirmed` (may have been
sent; never resend under a new `actionId`), `failed`, `cancelled` (the user
deleted the unsent message on the phone; final, the watch drops it).

The phone may need 25 s to start and 24 s to answer, so the watch waits 52 s for
an ordinary request.

Event: `{"v":1,"type":"inbox"}`, `{"v":1,"type":"chat","chatId":"…"}`.

### Chat
`id` (opaque; a merged person is one chat), `title`, `avatar?` (image ref),
`networks[]` (`whatsapp`, `messenger`, …; `matrix` for none), `group`, `preview`,
`previewSender?`, `ts`, `unread`, `markedUnread`, `muted`, `pinned`, `canSend`,
`sendVia?` (network used for the next message), `voice` `opus|aac|none`, `ephemeral`,
`link?` (complete deep link for "open on phone", passed on unchanged; absent: only
open the app).

### Message
`id`, `sender`, `own`, `ts`, `kind`
`text|voice|image|video|round|sticker|poll|call|file|location|deleted|notice|other`,
`text` (already a readable label for non-text kinds), `edited`, `network?` (merged
chats), `replyTo?` `{sender,text}`, `reactions[]` `{key,count,own}`,
`actionId?` (own message sent from a watch; the only thing that ties it to a
pending send, never text or time),
`status` `sent|sending|failed|unconfirmed|read` (own only), `canReact`, `canReply`,
`media?` `{ref?,w,h,durationMs,playable}`, `transcript?`
`{state: none|pending|done|failed, text?, gist?, canRequest}`,
`poll?` `{question, closed, multi, options[]:{id,text,votes,own}}`.

Text is cut at 4000 characters with `truncated:true`.

## Phone platform channel `pl.personal.chat/wear`

Native → Dart: `request` `{nodeId, json}` → JSON response text. For `sendVoice`
the native side drops any `filePath` sent by the watch and adds its own, inside
the app's `cacheDir`, once the channel file is complete. Dart deletes the file
after `sent` or `queued`; the native side sweeps leftovers after an hour.

Dart → native:
- `ready`: requests before it are buffered, 25 s limit.
- `publishInbox {json, urgent}`: replaces the DataItem even when no watch is
  connected (also with a hidden, empty inbox when the feature is off, the content
  must be hidden or the account signs out). `urgent` (a missing value means true)
  wakes the watch at once. Otherwise Play services may hold the item back for up to
  30 minutes, for the watch's battery. Dart sends true for every inbox with
  `hidden:true`, for switching off, a sign-out or a changed account, and for a
  change that a glance at the tile or the complication shows soon; false for the
  rest. An item replaces the one before it that has not left yet, so a hidden inbox
  is urgent every time, also when only its `unread` differs.
- `event {json, nodeIds}`: only to those nodes.
- `sendFile {nodeId, requestId, path}`: completes when the file was read
  completely (Dart then deletes its copy), throws on failure.
- `shrinkImage {bytes, maxPx, maxBytes}` → bytes.
- `nodes` → `[{id, name, nearby}]`: every paired node with the watch app, also
  unreachable ones, because a published inbox reaches them later.
