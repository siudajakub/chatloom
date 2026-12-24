Upstream Matrix Dart SDK commit: 355bf1d2d471ef2ab578d83a14a684cea7c07a1c
Local patch (2026-11-08): required image compression errors in Room.sendFileEvent propagate before upload, rather than silently sending the original. Optional thumbnail failures remain independent. Regression: application test/personal/sdk_send_file_event_test.dart (no upload after required resizer failure, same-transaction retry). No transport or encryption changes.
Local patch (2026-11-08): optional Client.attachmentCacheGeneration snapshots the application's cache generation before attachment I/O. Event.downloadAndDecryptAttachment checks the generation and account/database context before storing or delivering bytes, including scanner-managed downloads. Clear cache cannot be undone by a late SDK automatic cache store. Application PersonalPrivacy.bind installs the hook; other SDK consumers retain default behavior. Regressions: test/personal/client_download_content_test.dart (ordinary GET and encrypted scanner POST).
Local patch (2026-10-23): room preview refresh rechecks event types after decryption and pages past encrypted bridge status reports. Sync repairs cached or newly decrypted non-preview last events. Concurrent refreshes share one request and cannot overwrite a newer live send. Delivery events remain in the timeline; transport and cryptography are unchanged. Regression: app `test/personal/room_preview_recovery_test.dart`.
Local patch: timeline database pagination excludes unsynced local echoes from its synced-ID offset, preventing a missing first event on the next page. Regression: real SQL database fixture in app `test/notion/content_history_controller_test.dart`.
Local patch: application clients opt in to cancellable exponential sync retry delays with `syncErrorMaxTimeoutSec = 60`; the SDK default preserves the fixed base interval for the worker and other consumers. Push `oneShotSync`, foreground resume and explicit retries bypass the timer; background disable/dispose cancels it. Successful sync clears the failure count. No push registration, notification eligibility, presence policy or cryptographic changes. Regression: app `test/personal/resource_optimization_test.dart`.
Local patch: sanitize log events before buffering/printing; cap log buffer.
Transport and cryptography remain upstream.
Local patch (2026-10-30): a recreated room-preview placeholder keeps the previous last event's time instead of the batch's first (reaction/state) event or now(), so receipt/typing-only updates and gappy syncs no longer move a chat with a pending or failing preview refresh to the top of the inbox. An edit that becomes `Room.lastEvent` stores the edited message's time under the unsigned key `lastEventOriginalTsKey` (persisted with the room's last event; the timeline copy is untouched). Regression: app `test/personal/inbox_activity_order_test.dart`.
Local patch: attachment byte streams propagate progress callback failures through the download future and cancel the subscription. Round-video cancellation, source invalidation and size guards can no longer escape as unhandled zone errors or leave the download pending. Regressions: application `round_media_loader_test.dart` and `round_mini_player_lifecycle_test.dart`.
Local patch: bridge-aware room titles, avatars and presentation-only DM classification use bridge channel metadata and exclude declared service members. Legacy DM inference requires a complete participant count; explicit group/channel types remain groups. Native `m.direct`, merge authorization, transport and cryptography are unchanged. Regression: `test/personal/bridge_conversation_identity_test.dart` in the application graph.
Local patch: optional source-bound outgoing acceptance callback for all message/media paths; callback failures cannot alter transport result.
Local patch: optional capability authorization before outgoing content and redactions; source events retain their original room.
Local patch: explicit startup-only `preserveSessionOnInitFailure` mode retains persisted session/history/keys on local initialization failure. It requires completed local loaders, no first-sync wait and no active/soft-logged-out session; default login/register cleanup remains upstream. App `initWithRestore` opts in and requires explicit consent in code for backup restoration. Regressions: `worker/test/sdk_startup_preservation_test.dart` and app startup tests.


### 2026-10-16 — local history cursor

`Timeline` backward database pagination uses the synced ID boundary rather than
`events.length`. The real MatrixSdkDatabase regression reproduces 81 returned
records for limit 80 when SENDING exists, and demonstrates the previously skipped
synced event. Bounded ID scans also advance across missing stored rows and survive
head insertions. Rows are materialized by those captured IDs to avoid a sync
insertion between separate ID and row reads. Cursor state rolls back after a
database error. Future/fragmented/network history and decryption remain SDK paths.
Regression: app `test/notion/content_history_controller_test.dart`; before/after
logs under `artifacts/profile-content-2026-10-16` in the Personal project.

### 2026-10-18 — off-isolate `/sync` decoding

`Api.sync` (generated `api.dart`) hands the response bytes to
`matrix_api_lite/utils/sync_body_decoder.dart`. Bodies above 256 KiB run UTF-8 +
JSON + `SyncUpdate.fromJson` in `Isolate.run`; the decoded graph returns through
`Isolate.exit` without a second copy. Smaller bodies and web (conditional import,
no shared-heap isolates) decode inline exactly as upstream. HTTP status handling,
request parameters, sync processing order, database transactions, transport and
cryptography are unchanged; decode errors still fail the same `sync()` future.
Re-apply after regenerating `api.dart`. Regression: app
`test/personal/sync_body_decoder_test.dart` (inline/isolate equivalence on the
SDK sync fixture and a >256 KiB body through `MatrixApi.sync`).

### 2026-10-20 — restartable sync long-poll

`Client.restartSync({timeout})` drops a `/sync` request that is still waiting
for its response (for example a long-poll on the socket of a network that went
away after a Wi-Fi/mobile switch) and starts a new request at once. The dropped
request's late response or error is discarded unprocessed and reports no sync
status; a response already being processed is never interrupted (the call then
joins it like `oneShotSync`). The loop's completion handler only clears or
continues the loop it started, so a request dropped by `restartSync` or
`abortSync` can no longer clobber `_currentSync` or spawn a second parallel
loop, and a dropped request's failure no longer sets `_lastSyncFailed` or emits
`SyncStatus.error`. Since tokens, processing order, database transactions,
transport and cryptography are unchanged. Regression: app
`test/personal/sync_network_restart_test.dart` (plus
`test/personal/resource_optimization_test.dart`).

### 2026-10-21 — undeclared rooms of kind-declaring bridges are groups

mautrix bridgev2 writes `com.beeper.room_type.v2` only for `dm`, `group_dm`
and `space`; groups, channels and broadcasts (`RoomTypeDefault`) carry no
room type at all. The bridge-aware presentation used to fall back to member
counting for such rooms, so a Telegram channel (owner + bridge bot + channel
ghost), a hidden-member supergroup with one synced sender, a 2-member group
or a WhatsApp status broadcast with one poster showed as a DM. `Room` now
treats a bridged room without a declaration as a group when its bridge is
known to declare kinds: the bridge bot sent `com.beeper.room_features` under
the same state key (every bridgev2 portal), or the same bot sent a declaration
in another room of the client (`Room.bridgeBotsDeclaringRoomKinds`, filled in
`setState`, grows only, bot-sent declarations only). Bridges that never
declare kinds keep the complete-member-list heuristic. Presentation only:
native `m.direct`, merge authorization, transport and cryptography are
unchanged. Regression: app `test/personal/conversation_kind_networks_test.dart`
and `test/personal/merge_conversations_test.dart`.

### 2026-10-21 — `sendFileEvent`: one full-resolution decode, concurrent uploads

Two scheduling changes in `Room.sendFileEvent`, both after the local echo
exists, so they only shorten the time until the message is delivered:

- An image is shrunk (`shrinkImageMaxDimension`) first and its thumbnail is
  derived from the shrunk image. Upstream generated the thumbnail from the
  original and then shrank the original again, so a 12 MP photo was decoded
  and resampled twice on the calling isolate (the app's resizer is
  synchronous FFI after the codec decode). The files produced are the same
  kind (a ≤ shrink-size JPEG and a ≤ 800 px thumbnail with blurhash).
- The file and its thumbnail upload concurrently, and a retry inside the
  transport loop uploads only the part that is still missing (upstream
  re-uploaded the file when only the thumbnail had failed). Same requests,
  same encrypted payloads, same event content; the loop's timeout and the
  `MatrixException` handling are unchanged.

Transaction IDs, the event content, encryption (`MatrixFile.encrypt`) and
the server requests are unchanged. Regression: app
`test/personal/outgoing_media_test.dart` (send order and retries through the
app's media queue) and `test/notion/attachment_flow_test.dart`.

### 2026-10-22 — unsent files: no self-deleting bubble, copy kept until accepted

Two one-line changes on the send path of files (wave 5, lane outbox-send):

- `Event._getCachedFile` no longer calls `cancelSend()` when this device's
  copy (`cache://file/<txid>`) is missing; it returns null. Upstream deleted
  the unsent event from the database and the timeline there, so any preview,
  save, share or download of an unsent file without a copy (a round echo, a
  file above the cache's size limit, an evicted copy) made its bubble vanish
  (CC-03). `Event.sendAgain` still throws `FileNoLongerInCacheException`;
  `downloadAndDecryptAttachment` falls through to the server URL (or throws
  when there is none yet).
- `Room.sendFileEvent` deletes the cached copy and thumbnail only when
  `sendEvent` returned an event ID. `sendEvent` returns null after a failed
  final PUT (any `MatrixException` but `M_FORBIDDEN`, or the transport
  timeout); upstream deleted the copy anyway, so Retry of that file could
  never work (CC-04). The app's Retry resends such an event without its bytes
  (`OutgoingMedia.retry`).

Regression: app `test/personal/sdk_send_file_event_test.dart` (real SDK
database) and `test/personal/outgoing_media_test.dart`.

### 2026-10-22 — member list stored in one transaction

`Room.requestParticipants(cache: true)` stores the fetched members inside one
`database.transaction` instead of one autocommit per member (PF-04): one
commit instead of N on the database isolate, for the chat-open warm-up, the
trust check and the first encryption of a room without complete member
counts. Members are still set in memory first; the stored rows, the request
and encryption are unchanged. Regression: app
`test/personal/sdk_send_file_event_test.dart`.

### 2026-10-21 — memoised bridge presentation

`Room._bridgePresentation` (bridge title, avatar, partner and display-only DM
kind) was recomputed on every read: `getLocalizedDisplayname`, `avatar`,
`isDirectChatForDisplay`, `directChatMatrixIDForDisplay` and `loadHeroUsers`
each rebuilt the bridge info list, service-member set and, for bridges that
do not declare kinds, the participant list, several times per inbox row and
build (CB-19). The unchanged computation now lives in
`_computeBridgePresentation()` and its result, including "no bridge", is kept
in one nullable `_BridgePresentationMemo` per room. Invalidation:

- `setState` drops the memo for every state event (sync state/timeline/invite
  state, `postLoad`, `requestUser`, database loads), before `onRoomState`
  listeners run.
- Each read compares the inputs that change elsewhere: identity of `states`
  and of its maps for the three bridge info types,
  `com.beeper.room_features`, `io.element.functional_members`,
  `m.room.create` (`isSpace`) and `m.room.member`, plus their entry counts;
  `summary` heroes (by value) and joined/invited counts, which sync replaces
  without `setState` and tests edit in place; the `directChatMatrixID` value
  (`m.direct` account data, invite `is_direct`, membership); `client.userID`;
  and the size of the grow-only per-client set of kind-declaring bridge bots,
  which a declaration in another room changes.

Not detected: replacing an existing event object in a read `states` map, or
mutating a state event's content in place, without `setState`; the SDK does
neither. `directChatMatrixID` still runs per read (unchanged cost). User
display names are not memoised. Presentation only: native `m.direct`, merge
authorization, transport and cryptography are unchanged. Regression: memo
group in app `test/personal/bridge_conversation_identity_test.dart` (one
computation for repeated reads; invalidation through `setState`, through
`Client.handleSync` state, member, summary and `m.direct` updates, through a
declaration in another room and through direct summary/`states` edits), plus
the existing bridge presentation tests there and in
`test/personal/conversation_kind_networks_test.dart` and
`test/personal/merge_conversations_test.dart`.

### 2026-10-22 — `sendFileEvent`: no thumbnail that is the file itself

The app's image resizer (`customImageResizer`, Android and web) keeps an
animated GIF/WebP whole: it returns the original bytes at the original size.
`MatrixImageFile.generateThumbnail` accepts that as the thumbnail when the
image is within the thumbnail dimension, and `sendFileEvent` dropped a
thumbnail only when it was *larger* than the file, so a small animated image
was uploaded twice (file and identical "thumbnail"). The thumbnail is now
also dropped when it is as large as the file. The event then carries no
`thumbnail_file`/`thumbnail_url`, and receivers show the original, which is
what they displayed anyway. Regression: `test/room_test.dart`
("sendFileEvent drops a thumbnail as large as the file").

### 2026-10-22 — stable and bridge-split image packs (MSC2545)

`Room.getImagePacks` (`lib/src/utils/image_pack_extension.dart`) read only
the unstable `im.ponies.room_emotes`, `im.ponies.emote_rooms` and
`im.ponies.user_emotes`. It now also reads the stable `m.room.image_pack`
room state, `m.image_pack.rooms` and `m.image_pack` account data, which is
what mautrix bridges write when they import a pack
(`bridgev2/provisionutil/imagepack.go`). Packs larger than ~62 KB that a
bridge split into several state events (`fi.mau.combined_pack_key`,
`_index`, `_count`, display name " (part N)") are joined again under the
combined key, in part order, without the suffix; a pack whose parts have
not all arrived yet keeps the parts that have. A state key present in both
state types keeps the stable pack. Unparseable pack content is skipped
instead of throwing. New public helpers: the type constants,
`combineImagePackStates` and `roomImagePacks` (used by the app's sticker
library). Read-only: nothing is written, slugs and the usage filter are as
upstream. The app lists `m.room.image_pack` in `importantStateEvents`
(`lib/utils/client_manager.dart`). Regression: app
`test/personal/stickers/image_pack_parsing_test.dart`.

### 2026-10-23 — cancellable file sends, file name follows a resizer's format

Three small changes for the send preview (wave 6, lane `media-send`):

- `Client.fileSendCancelled` (`bool Function(String transactionId)?`,
  default null = upstream behaviour). When it returns true for a
  transaction, `Room.sendFileEvent` returns null before the encrypting echo
  update (so a deleted bubble is not shown again), rethrows an upload error
  instead of retrying it until the send timeout, and returns null instead of
  sending the event after an upload that finished meanwhile. The app sets it
  in `OutgoingMedia.send` and aborts the upload request itself
  (`UploadProgress.abort`, `http.Abortable`). Nothing is sent that would not
  have been sent upstream; transport and cryptography are unchanged.
- `Room.sendFileEvent` uploads the **shrunk** image. Upstream took
  `uploadFile` before the shrink and replaced it only when encrypting, so in
  an unencrypted room the original bytes (full size, EXIF/GPS) were uploaded
  under the shrunk `info` (found by the rename regression below).
- `MatrixImageFile.generateThumbnail` (and therefore `shrink`) names the
  resized file after the mimetype the resizer returned: a `.png` that the
  resizer re-encoded as JPEG is sent as `.jpg`, so name, bytes and
  `info.mimetype` agree. Same name when the format is unchanged.

Regressions: app `test/personal/sdk_send_file_event_test.dart` ("a PNG
re-encoded as JPEG is sent as .jpg" — also proves the shrunk file is the one
uploaded in an unencrypted room —, "a cancelled send stops its upload and
sends no event").

### 2026-10-31 — redacted thread messages lose their content; redaction capture hook

Two changes for deleted messages (deletion display and "Keep deleted
messages"):

- `Timeline._handleEventUpdate`: upstream returned early for *every*
  redacted event with a `m.relates_to.event_id` (only notifying the related
  event), so a thread message (or any `m.reference`) deleted while its chat
  was open kept its content until the next restart. Now only reactions
  (`m.annotation`) and edits (`m.replace`) take that shortcut; every other
  redacted event gets `setRedactionEvent` and its own `onChange`, after the
  related event's. Regression: `test/timeline_redaction_test.dart` (no olm,
  no database).
- `Client.onBeforeRedaction` (`Future<void> Function(RedactionCapture)?`,
  default null = upstream behaviour, nothing is read). For a live (sync
  timeline) `m.room.redaction`, `_handleRoomEvents` reads the redacted
  message from the database (or `Room.lastEvent`) and its newest stored
  `m.replace` by the same author (`Client.redactionEditScan` events back),
  and awaits the callback *before* `_updateRoomsByEventUpdate` (room
  preview), `storeEventUpdate` (database) and `onTimelineEvent` (open
  timelines) apply the redaction. Already redacted or missing messages are
  skipped; errors are logged by type only (never content);
  `RedactionCapture.toString` is redacted. The app installs it only while
  "Keep deleted messages" is on (`lib/personal/kept_messages.dart`).
  Regression: `test/redaction_capture_test.dart`.
- `Timeline.fetchAggregatedEvents(throwOnError: true)` optionally propagates
  relation HTTP/decryption failures to an explicit results presenter. The
  default remains best-effort for existing background/history callers. First
  and coalesced callers use the same handling; failed requests are evicted
  without scheduling an unobserved failed future. WhatsApp read-only polls
  use this to distinguish unavailable/partial results from no received votes.
  Regression: application `test/notion/whatsapp_rich_message_adapter_test.dart`.
- Timeline poll-response redactions preserve content-free tombstones in
  `m.reference` aggregation, including responses fetched outside timeline.events.
  Redactions are retained for the timeline's lifetime so a pending relation page
  cannot revive deleted votes, nor can disposing/re-mounting the poll widget.
  No persisted event type or encryption behavior changes. Covered by the same
  adapter suite and existing timeline redaction regression tests.

### 2026-11-26 — bounded database quick-access cache

- `Box._quickAccessCache` (`lib/src/database/sqflite_box.dart`) is an LRU
  bounded by `Box.maxCachedValues` (2000 per box, evicted with 10 % slack).
  Upstream kept every value ever read or written (events, timeline
  fragments, receipts, presences, members, sessions) until logout, so a
  desktop client left running for a day grew by hundreds of MB.
- Eviction never runs while a transaction is open or its batch is not yet
  committed (`BoxCollection._openTransactions`), so uncommitted writes and
  delete tombstones stay visible to reads exactly as before. A read that
  races a newer write keeps the newer cached value.
- Regression: `test/box_cache_bound_test.dart`.

### 2026-11-26 — bounded inbound group session cache

- `KeyManager` keeps at most `KeyManager.maxCachedInboundGroupSessions`
  (256, evicted with 10 % slack) inbound megolm sessions in memory, in
  least-recently-used order (`lib/encryption/utils/inbound_group_session_cache.dart`).
  Upstream kept every session it loaded or received until logout, each with
  its vodozemac object, key content and the replay-index map, which grows by
  one entry per decrypted message.
- Eviction drops only the in-memory copy. The database row is unchanged and
  `loadInboundGroupSession` reloads it on demand, the same state as after an
  app restart. Vodozemac sessions are Rust opaque objects freed by their
  finalizer; nothing is disposed explicitly, so a caller that still
  references an evicted session keeps a valid object.
- A session is never evicted while held: `Encryption.decryptRoomEvent` holds
  it from loading until decrypting, `decryptRoomEventSync` until its
  replay-index write has landed, and `clearOrUseOutboundGroupSession` holds
  our copy of the outbound session while `allowed_at_index` may change, and
  `setInboundGroupSession` until the new session is stored. An evicted
  session therefore always equals its database copy. Held sessions may push
  the cache briefly above the bound; the next store trims it.
- Recently evicted ids are remembered (16 × the bound). For those,
  `setInboundGroupSession` compares an incoming key with the stored copy and
  `request` counts the session as held before, exactly as if it had stayed
  in memory: a duplicate or worse key never replaces it, resets its indexes or
  queues it for backup upload again. Older evictions behave like sessions not
  loaded since the app started (upstream behavior).
- `loadInboundGroupSession` no longer overwrites a session stored or loaded
  while it was reading the database (upstream race: an older key or a second
  copy of the replay indexes could replace the newer in-memory session).
- What is stored, uploaded to key backup, forwarded or withheld is unchanged.
  Outbound sessions are not touched. `getInboundGroupSession` stays
  memory-only, so it now returns `null` for an evicted session (as upstream
  does after a restart).
- Regressions: `test/inbound_group_session_cache_test.dart` (pure Dart) and
  `test/encryption/inbound_session_eviction_test.dart` (`olm`: decryption
  after eviction, concurrent reloads, replay indexes kept, duplicate and
  better/worse keys for evicted sessions, outbound session not rotated).

### 2026-11-26 — key sets of large boxes are not cached

- `Box.getAllKeys` caches the key set only when it has at most
  `Box.maxCachedValues` keys, and `put` drops a cached set that outgrew it
  (outside transactions). Upstream pinned every key of `events` and
  `room_members` after the first `forgetRoom`/`getUsers` and grew it with
  each write. Regression: `test/box_cache_bound_test.dart`.

### 2026-12-13 — redaction capture covers history pages and redacted copies

`Client.onBeforeRedaction` (2026-10-31) only saw `m.room.redaction` events
of the live sync timeline. A deletion that reached the database another way
was never handed over, so "Keep deleted messages" missed it:

- a redaction on a history page (`EventUpdateType.history`: a sync gap that
  came back `limited` and is paged when the chat opens, a jump into history);
- the server's already redacted copy of a message (`unsigned.redacted_because`)
  that `storeEventUpdate` writes over an intact stored copy, live or paged.

`_handleRoomEvents` now also hands those over (`_captureRedactedCopy` builds
the redaction from `redacted_because`; its `redacts` must name the event).
The rest is unchanged: only a stored, intact message is read, an already
redacted one is skipped, the hook still runs before preview, database and
timelines change, and nothing is read without a hook.
`RedactionCapture.live` is true only for a redaction of the forward sync (the
app keeps the others but does not announce them). Regression:
`test/redaction_capture_test.dart` (history redaction, redacted server copy).

### 2026-12-24 — paging never leaves a silent gap; sync filter renewal

- `Room.requestHistory` drops a page when the room's `prev_batch` moved while
  it was on its way (limited sync, another reader) and calls `onSuperseded`;
  upstream stored it behind newer history. A failed transaction restores the
  in-memory cursor.
- `Timeline`: the older page continues from the stored history of now after
  such a change; a page stored by another reader is appended only when it is
  next, otherwise it stays in the database until paged; a limited sync keeps
  messages not accepted yet. Senders are looked up once, for the new page.
  New `requestStoredHistory` (local database only).
- `Client.renewChangedSyncFilter` (off by default): a stored session whose
  `syncFilter` changed gets a new filter ID after a successful sync. Offline
  or refused, the old ID stays and the next attempt waits an hour. The
  definition is stored as `sync_filter_definition` in the client box.

Regression: `test/personal/sdk_history_integrity_test.dart` (application).
