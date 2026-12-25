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

After a sign-out the published inbox is `{"hidden":true,"signedOut":true}` plus
`updatedAt`, without `account`. The watch then deletes the account completely, as
for `signed_out`, also with its app closed. Any other hidden inbox keeps unsent
messages.

`updatedAt` of an inbox never goes back: the phone uses max(now, last + 1) and
keeps the last value across processes, whatever its clock does. The watch ignores
a published inbox that is older than the newest it has seen, also after a sign-out or
a restart. A time more than 10 minutes ahead of the watch's own clock does not count,
so that a wrong clock cannot lock the watch out.

Unknown fields are ignored; unknown enum values map to a safe default
(`kind: other`). Times are epoch milliseconds (UTC).

## Privacy

If the phone has an app lock and the watch is not `secure`, the phone answers
every content or action method with `content_hidden`, and the published inbox has
`hidden:true`, `unread`, and no chats. An unreadable lock state counts as locked.
The phone remembers the last `secure` value per node; unknown counts as not secure.
The phone checks this again right before a result leaves it (response, event, media
channel): a lock set, or the feature switched off, while a request was running
turns the answer into `content_hidden` or `disabled`, and no file is sent. Media
transfers that were asked for earlier are refused and their channels closed at once
(`revokeMedia`). The watch checks its own lock again before it keeps or shows an
image or a recording that has just arrived.
When the watch gets a published inbox and its own `secure` differs from the value
it last reported, it sends `hello` at once.
Known limit: a watch without a lock that is out of reach keeps what it was allowed
to show until it hears from the phone again. An item that was published while it
still had a lock does not count as allowed: the watch empties itself when its lock
goes, and then asks the phone instead of showing the item.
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
retry, also after `failed`. The same `remind` (chat and `dueAt`) after an unknown
result is a retry. `sent` is final: the phone repeats the stored result.
The request `id` may repeat on a retry: never dedupe or cache by it, except for
`suggest` (below).
Any other state or an error may be retried with the same `actionId`; the phone
reuses the same Matrix transaction id, so a retry never makes a second message.
The watch stores an action before it sends it; if that fails, nothing is sent.

`replyTo` is the `id` of a message in `chatId`. The phone answers in the room,
network and thread of that message, and sends a recording in the format that
network needs. If the message cannot be found, text and voice fail alike; they
never go to another chat or network. The watch records a voice reply in
`message.voice ?? chat.voice`; with `none` it offers none for that message. The phone
answers `unsupported`, before anything is shown or sent, when a recording surely does
not fit the network. That is final for this recording: the watch shows it as not sent
and offers no retry.

`route` is the `Chat.route` that was on the screen when the user confirmed, for a
recording the one it was started with. The watch stores it with the message and sends
the same one on every try, also after a restart. An action that is already bound to a
room stays there. Otherwise the phone sends to that route if it still belongs to the
chat and can take messages; if not, it answers `not_allowed` and sends nothing, never
to another network. A recording's format is checked against that room. Without `route`
the phone chooses, as for a chat that is not merged. With `replyTo` the message
decides: the watch sends no `route`, and the phone ignores one.

`markRead` with `messageId` means "shown up to here": the phone sends a receipt
only if its own settings send one automatically (in incognito it sends nothing and
still answers ok). Without `messageId` it is the explicit "Mark as read" action,
the same as on a phone row; in incognito its receipt is always private.

| Method | Params | Result |
|---|---|---|
| `hello` | `appVersion` | `protocol`, `account`, `accent` `#RRGGBB`, `bubbleTop`, `bubbleBottom`, `quickReplies[]`, `reactions[]`, `suggestions?`, `hidden`, `unread` |
| `inbox` | `filter` `main\|aside\|requests\|unread\|all`, `query?`, `offset`, `limit`≤30 | `account`, `hidden`, `glance`, `unread`, `updatedAt`, `chats[]`, `hasMore`, `rev?` |
| `messages` | `chatId`, `before?` (cursor), `limit`≤30 | `chat`, `messages[]` oldest first, `cursor?`, `hasMore`, `reactions[]`, `rev?` |
| `sendText` | `chatId`, `text`, `actionId`, `replyTo?`, `route?` | `state` |
| `sendVoice` | `chatId`, `actionId`, `durationMs`, `waveform[]` 0–1024 ≤100, `replyTo?`, `route?` | `state` |
| `react` | `chatId`, `messageId`, `key`, `remove`, `actionId` | – |
| `vote` | `chatId`, `messageId`, `optionIds[]`, `actionId` | – |
| `markRead` | `chatId`, `messageId?` (newest shown) | – |
| `markUnread` | `chatId` | – |
| `mute` | `chatId`, `muted`, `until?` | – |
| `pin`, `archive` | `chatId`, `value` | – |
| `remind` | `chatId`, `dueAt`, `actionId` | – |
| `transcribe` | `chatId`, `messageId` | `transcript` (explicit tap only; may cost money) |
| `suggest` | `chatId`, `replyTo?`, `avoid?[]` ≤12 texts | `suggestions[]` 1–3 texts ≤400 characters (explicit tap only; costs money) |
| `image` | `ref`, `px`≤480 | `data` base64 JPEG/PNG/WebP, ≤60 KB decoded |
| `media` | `chatId`, `messageId` | `mime`; the file arrives on `/media/<request id>` |
| `subscribe` | `chatId?` | `rev?`; for 90 s the phone reports changes, runs one catch-up if idle |

`suggest` asks the AI for replies to a chat. The phone sends its newest messages
encrypted to the user's own server; nothing is stored, and the watch sends a chosen
text only after its review screen. `hello.suggestions` says whether the feature exists:
`true`, `false`, or absent (an older phone app, or `hidden`), which counts as `false`.
A chat where it is not allowed has `suggest:false`, in `inbox`, `messages` and the
published inbox alike. `replyTo` is the message the user chose to answer; the watch
leaves it out when that message exists only on the watch. `avoid` holds suggestions
already shown, at most 12, so that the next ones differ. The privacy rule is checked before the paid
request and again before the answer. Errors: `content_hidden`; `not_allowed`
(switched off here, disappearing messages, nothing to answer); `not_ready` (server
not connected or busy, for example with an earlier request for this chat; the user
may try again); `timeout`; `internal`. The watch never repeats a request by itself,
and waits 52 s as for any other. If the transport repeats one, with the same `id`
within two minutes, the phone gives the first answer again and pays once. A new tap
is a new `id`.

`state`: `sent`, `queued` (stored, still sending), `unconfirmed` (may have been
sent; never resend under a new `actionId`), `failed`, `cancelled` (the user
deleted the unsent message on the phone; final, the watch drops it).

`rev` is an opaque string for one chat (`messages`, `subscribe` with `chatId`) or for
the list (`inbox`, `subscribe` without). It changes with every change that the phone
would report as an event for it, and with every new phone process. The phone takes
it before it reads the content. When a renewed subscription answers with another
`rev` than the content on the screen came with, an event was missed and the watch
loads again. Equal: nothing is fetched. Missing: unknown, ignored.

The phone may need 25 s to start and 24 s to answer, so the watch waits 52 s for
an ordinary request.

Event: `{"v":1,"type":"inbox"}`, `{"v":1,"type":"chat","chatId":"…"}`.

### Chat
`id` (opaque; a merged person is one chat), `title`, `avatar?` (image ref),
`networks[]` (`whatsapp`, `messenger`, …; `matrix` for none), `group`, `preview`,
`previewSender?`, `ts`, `unread`, `markedUnread`, `muted`, `pinned`, `canSend`,
`sendVia?` (network used for the next message), `route?` (opaque: the room a new message
would go to now; only for a merged chat with `canSend`; treated like `chatId`, never
logged), `voice` `opus|aac|none`, `ephemeral`,
`suggest?` (`false`: no reply suggestions here; absent: allowed),
`link?` (complete deep link for "open on phone", passed on unchanged; absent: only
open the app).

### Message
`id`, `sender`, `own`, `ts`, `kind`
`text|voice|image|video|round|sticker|poll|call|file|location|deleted|notice|other`,
`text` (already a readable label for non-text kinds), `edited`, `network?` (merged
chats), `replyTo?` `{sender,text}`, `reactions[]` `{key,count,own}`,
`voice?` `opus|aac|none` (recording format of this message's network; only in merged
chats and only when it differs from `Chat.voice`; an unknown value counts as absent),
`actionId?` (own message sent from a watch; the only thing that ties it to a
pending send, never text or time),
`status` `sent|sending|failed|unconfirmed|read` (own only; on the watch also
`waiting`, see below), `canReact`, `canReply`,
`media?` `{ref?,w,h,durationMs,playable}`, `transcript?`
`{state: none|pending|done|failed, text?, gist?, canRequest}` (`gist`: the
summary of a longer note, else its one-line gist),
`poll?` `{question, closed, multi, options[]:{id,text,votes,own}}`.

Text is cut at 4000 characters with `truncated:true`.

`status` `waiting` exists only on the watch, for its own pending messages, and never
on the wire: the message has certainly not left the watch and goes out by itself, in
order and with its `actionId`, when the phone is back, also with the app closed.
After 24 hours it becomes `failed`. `unconfirmed` (it may have arrived) is never
repeated without the user. A `not_ready` answer to a send is repeated twice, 5 s apart.
The text of a disappearing chat is only in memory: when the system ends the watch app,
such a waiting message is lost. `canRetry:false`, on the watch only too, marks a
recording that the phone answered with `unsupported`. `replyToId`, on the watch only,
is the `id` of the message that a pending message answers.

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
- `revokeMedia`: every media transfer that was asked for before this call is refused
  and its open channel closed. Dart calls it at once, waiting for nothing, when the app
  lock is set, the account changes, someone signs out or the feature is switched off.
- `event {json, nodeIds}`: only to those nodes.
- `sendFile {nodeId, requestId, path}`: completes when the file was read
  completely (Dart then deletes its copy), throws on failure.
- `shrinkImage {bytes, maxPx, maxBytes}` → bytes.
- `nodes` → `[{id, name, nearby}]`: every paired node with the watch app, also
  unreachable ones, because a published inbox reaches them later.
