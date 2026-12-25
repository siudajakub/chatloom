# Personal Matrix feature worker

This is a separate, silent Matrix device. Android/macOS keep their own Matrix transport. The worker consumes only authenticated encrypted personal journal commands from explicitly paired, verified devices. It never generates replies to contacts. Automatic transcription of new incoming voice notes, other audio, round videos and videos is opt-in twice: the synced user policy and the private operator switch `autoTranscription` (default false); see "Automatic transcription".

## Build and synthetic verification

Use Dart 3.13.3 and Rust 1.99.0 (isolated toolchains work), a C compiler, and ffmpeg (optional ffprobe). From `server/worker/`, run `bash scripts/build-native.sh`, `dart test`, then `bash scripts/native-spike.sh`. The build uses `dart build cli`, since `dart compile exe` does not bundle SQLCipher native assets.

Matrix SDK is the adjacent `app/packages/matrix` vendor, upstream commit `355bf1d2d471ef2ab578d83a14a684cea7c07a1c` with the parent application's central diagnostic sanitizer. Vodozemac Dart 0.8.0 uses Rust bindings tag 0.8.0, peeled commit `1902d5ded6a3d8c2fc120168f0e08d60d71f58b5`, locked Cargo dependencies. The bundle contains SQLCipher and the Vodozemac native library. No account is needed for the native spike.

## Media runtime without system packages

For Linux without ffmpeg/ffprobe, run `bash scripts/setup-media-runtime.sh /absolute/project/runtime`. The script creates a dedicated Python venv and downloads only the pinned `imageio-ffmpeg==0.6.0` binary wheel from PyPI. All temporary files and package caches stay in that project directory; it does not use sudo, change system packages, modify HOME, or install a global executable. The [official imageio documentation](https://github.com/imageio/imageio-ffmpeg) confirms that its wheels bundle native ffmpeg. This wheel does **not** provide ffprobe.

For development, load the generated `runtime.env` with `set -a; . /absolute/project/runtime/runtime.env; set +a`. `FFMPEG_PATH` selects the exact wheel binary and an empty `FFPROBE_PATH` explicitly uses the duration fallback. Constructor paths take precedence over these variables; otherwise names are resolved through PATH. `runtime.json` records the pinned package version, actual FFmpeg version and SHA-256 of the executable.

When ffprobe is absent, the worker decodes the selected audio with the same configured ffmpeg binary into mono 16 kHz signed 16-bit PCM and derives duration by counting complete samples in the stdout stream without retaining them. This avoids FFmpeg 6 progress timestamps that can undercount the final packet. It does not invent duration or claim that ffprobe exists. Malformed audio, failed conversion, cancellation, oversized output and process timeouts stop before any provider upload and clean the plaintext work directory. A configurable process timeout defaults to ten minutes.

Every probe, decode and conversion restricts input protocols to `file,pipe` and demuxers to `ogg,mp3,wav,mov,aac,matroska,webm,flac,avi,amr` (mov covers mp4/m4a/m4v/3gp, matroska covers mkv/webm) and decoders to audio codecs (`-codec_whitelist`); playlists and network-backed formats are rejected. Media children start without the parent's environment and receive only PATH, so provider keys, HOME and service credentials are not inherited. Tests include a disguised playlist with local HTTP canary and private-file reference, and verify zero fetches/uploads, as well as a child-environment witness. The flags follow [FFmpeg format](https://ffmpeg.org/ffmpeg-formats.html#Format-Options) and [protocol](https://ffmpeg.org/ffmpeg-protocols.html) documentation.

This filtering is not a process sandbox and does not establish safety against codec memory-corruption attacks. The current architecture uses a separate service account, systemd restrictions, protocol/demuxer limits, a clean child environment and temporary-file cleanup. Additional codec isolation is optional future hardening. `requireCodecSandbox` defaults to false; when explicitly true, transcription refuses before decoding or uploading until a sandbox is implemented, while schedules/reminders keep working. Do not treat binary availability as proof of isolation. A future implementation should bind the verified codec binary and required libraries read-only, expose only the per-job work directory, hide HOME/credentials/Matrix databases and unshare networking. On the checked VPS, `bwrap` was absent; no such isolation is claimed.

For deployment, the operator must install that verified binary into a readable, executable service location such as `/opt/personal-worker/media/ffmpeg` and set `FFMPEG_PATH` there (and `FFPROBE_PATH=`) in the service environment. The service's `ProtectHome` and dedicated account make a developer's private venv unsuitable as its deployment path. Keep the binary checksum and wheel license material with the deployed artifact. These source files and setup script do not alter the live service.

Media tests deliberately fail when no ffmpeg runtime is configured, instead of silently skipping. They cover real WAV silence, OGG Opus, missing ffprobe fallback, input over 25 MB with real splitting, oversized output rejection, process timeout, missing provider key, cancellation, paid uncertainty and cleanup, using mocked OpenAI and OpenRouter responses only.

## Enrollment and pairing

The deployment templates bound the whole service cgroup, including codec or CLI
children: the worker, offline admin and session commands use `MemoryHigh=768M`,
`MemoryMax=1536M`, `MemorySwapMax=0`, `TasksMax=128` and `CPUQuota=100%`.
Decoder, encoder and FFmpeg filter pools each use one thread. A cgroup OOM kills
the whole worker unit, preserving the normal crash-recovery and paid-uncertainty
rules instead of leaving child processes alive. The daemon limits restarts to
five starts in five minutes. These are local templates; applying limits to an
existing installation requires an authorized rollout and runtime verification.

Copy `config.example.json` into a private operational directory outside the repository; choose absolute paths. Set umask 077. Run `bundle/bin/worker enroll CONFIG` interactively as the future service account. Password, existing recovery key and the key of the configured transcription provider (OpenRouter by default, OpenAI with `"transcriptionProvider": "openai"`) are entered with terminal echo disabled; no secret is printed. Enrollment preserves any existing session and refuses reset. After an interrupted enrollment, `worker restore CONFIG` unlocks the existing session with the existing recovery key.

The credentials JSON contains `databaseCipher` (64 hexadecimal characters) and optional `openaiApiKey` and `openrouterApiKey`; the file must be mode 600. The OpenRouter key can instead be a file `openrouter_api_key` next to the credentials JSON (owner-only, printable ASCII; it wins over the JSON field), which is how the systemd deployment provides it (below). No token is copied from browsers or Beeper. Matrix session credentials are stored inside the encrypted SDK DB. Keep an independent protected copy of the database cipher before any operational migration; losing it does not authorize deleting the DB or session.

The app creates a private encrypted room with `pl.personal.client.journal.v1` state `{ "schema": 1 }`, and sends an encrypted `worker.pairing` operation. Configure that room ID and explicitly paired Android/macOS device IDs privately in `trustedDeviceIds`. The private `pairing.json` produced on enrollment contains the worker device ID for app pairing. `worker check CONFIG` verifies membership, encryption, device trust, and actual decryption of an authenticated personal event; a Verified flag alone is insufficient.

Only then start `worker run CONFIG`. The systemd unit is a deployment template; these files do not install or start a service. A worker lock protects all session commands before SDK initialization. The deployment template uses a dedicated account, encrypted state, systemd credentials, private transient storage and no access to Beeper/Hermes service secrets.

## systemd credentials preparation

Install Python 3 and `deploy/prepare_credentials.py` as `/opt/personal-worker/prepare_credentials.py` alongside the Linux bundle in an authorized deployment. Keep `/etc/personal-worker/credentials.json` root-owned mode 0600. The unit's `LoadCredential` feeds `CREDENTIALS_DIRECTORY`; `ExecStartPre` reads only that credential and creates `/run/personal-worker/credentials.json` mode 0600 inside the service-owned 0700 `RuntimeDirectory`. Set `credentialsPath` to that runtime path, as in `config.example.json`. Do not point the owner-only application validator at a systemd file exposed as 0440. Enrollment/restore outside systemd requires a separate private operational config pointing to its existing owner-only credential, since the transient copy exists only during service startup.

The OpenRouter key is a second systemd credential, `LoadCredential=openrouter_api_key:/etc/personal-worker/openrouter.key` (root-owned 0600, one line, no other content). The preparer copies it, when the unit loads it, to `/run/personal-worker/openrouter_api_key` (0600) with the same checks, and removes an earlier copy when the credential is gone. The worker reads it from the directory of `credentialsPath`. With `"transcriptionProvider": "openai"` the line can be dropped; the OpenAI key stays in the credentials JSON.

The preparer accepts regular single-link source files owned by root or the service UID, mode 0400/0440/0600 (0440 requires a service group); it refuses writable/shared directories, symlinks, unexpected owners/modes and inputs over 65536 bytes. Directory descriptors pin input/output directories; bounded reads and atomic exclusive 0600 replacements prevent partial outputs and following destination links. Every input is validated before writing any output. Failure stops `ExecStartPre` with a fixed message containing no paths or secret values. The worker's strict application validator stays unchanged.

Run both preparers' synthetic regressions from the client checkout: `rtk python3 -W error::ResourceWarning -m unittest discover -s server/push-gateway/tests -p test_prepare_credentials.py -v`. This covers 0440→0600, owner/group/mode, links/FIFO/oversize, missing inputs, repeated start, plus gateway initialization with/without the reminder relay. Linux/systemd acceptance and its exact command are not part of this repository. No preparer test proves enrollment or pairing.

## Wire contract

All commands/results use the frozen `PersonalOperation` schema 1 and custom `personalEventType`. Result operations have unique IDs per transition and increasing entity revisions. ACK/status and job changes are persisted atomically; journal publication uses a stable Matrix transaction ID and a durable outbox. Failed publication resumes with the same transaction ID on the same worker device.

* `transcript.request`: full `TranscriptionJob` JSON. Only source, ID, optional language and optional `origin` (`manual` default, `auto` for a client request made on the policy's behalf) are accepted from the caller. Language must be absent/null (automatic detection) or one of `pl`, `en`, `hy`; anything else is rejected with `invalid_language` before a job exists. Model is `gpt-transcribe`. `transcript.cancel` cancels that entity at the current revision. Results use full job JSON plus revision and accepted operation ID. Explicit re-request of a failed/unknown/cancelled job is supported with the current base revision; paid uncertainty never retries automatically.
* `schedule.create/update`: full `ScheduledSend` JSON, canonical account/room target and text or pre-uploaded encrypted media content. The worker owns state, revision, transaction ID and dispatch device. `schedule.cancel/sendNow` targets the entity with its current base revision. Results add error/event status. Initial dispatch over five minutes late pauses; a previously attempted ambiguous dispatch continues using its original transaction ID. A device change or failed verification pauses dispatch.
* `reminder.create`: `{id, conversation, dueAt, untilReply, anchorEventId}`; only these fields are stored and echoed, others are dropped. `untilReply` is an optional boolean. `anchorEventId` is an optional `$…` event ID of at most 255 characters that the app uses to show the reminded message; the worker never fetches or resolves it. `reminder.cancel` targets the current revision. `reminder.result` carries the durable reminder JSON; due results set `due: true`, so clients can display local notifications. `untilReply` means waiting for the recipient response (UI wording: Oczekiwanie na odpowiedź rozmówcy). It cancels after a newer received Message/Sticker in that source room, never on an own message, edit, reaction, redaction or journal event. History is paginated to the createdAt frontier; missing recipient keys or incomplete history keep the reminder pending as waitingKeys/waitingSync and retry without a false due alert or implicit read markers.
* `metadata.put`: direct JSON value (a single `value` wrapper is also accepted). `metadata.delete` creates a tombstone. Conflicts preserve both `existingValue` and `proposedValue`, with neither silently replacing the other.
* Refusals: a command the worker refuses (malformed, invalid, stale) gets the result kind of its own family with `state: conflict` and an `errorCode`: `metadata.put`/`metadata.delete` get `metadata.result` (`revision`, `deleted`, the stored `existingValue`, `acceptedOpId`, `errorCode`), `metadata.resync` gets `metadata.resync.result`, `summary.*` `summary.result`, `dictation.*` `dictation.result`. Before 2026-12-07 every family other than pairing, device trust, transcript and reminder fell through to `schedule.result`, which apps filed as a schedule job conflict on the metadata entity.
* `worker.heartbeat`: `healthy` (false while the worker's own Matrix sync has been failing for 15 minutes), `issues` (codes of lasting problems, see Outage alerts; absent when none), verification state, pending count and `autoTranscription: scan|off`; sent every five minutes, and on a payload change at most once a minute; clients treat it as fresh for 11 minutes. No source IDs or messages in diagnostics or heartbeat.

Automatic background work sends no typing, public/private read receipts or online presence. `syncPresence` is offline from initialization. A bound `readUpToEventId` is sent only after an explicitly authorized scheduled reply has been accepted; background audio processing and reminder scans never mark rooms read. No unconfigured Beeper Client API fallback exists. Explicitly enabled local sources use the restricted Unix-socket adapter described below.

## Local API (optional, off by default)

`localApiSocket` (a path below `/run`) makes `worker run` answer a small typed
API on a Unix socket for one trusted process on the same host, the MCP gateway.
Nothing else may open the worker's databases. `POST /v1/<op>` with a JSON object
(at most 16 KiB, 10 s, 4 connections) returns `{"ok":true,"result":…}` or
`{"ok":false,"error":"<code>"}`; times are epoch milliseconds, unknown fields
are left out and unknown request fields refused.

* Reads: `status`, `organization {after?, limit?}`, `people {after?, limit?}`,
  `networks` (stored defaults for groups),
  `conversation {roomId}`, `transcripts {roomId, limit?, before?}`,
  `transcript {roomId, eventId}`, `summaries {roomId?, limit?}`, `reminders`,
  `scheduled`. An absent `placement` means the network's default. `archived` is
  the stored switch: apps show such a chat again after a newer message.
* Writes: `set_placement {opId, roomId, placement: inbox|aside}`,
  `move_down {opId, roomId, until}` (0 undoes it), `reminder_create {opId, id,
  roomId, dueAt, untilReply?}`, `reminder_cancel {opId, id}`. `opId` and
  reminder ids are UUIDs. The daemon loop executes writes after reconciling the
  journal, as ordinary operations every device receives. No answer within 8 s is
  `pending`: repeat the request with the same `opId` to get its outcome, which is
  kept for 30 days.
* `set_placement` also unarchives, as in the apps. There is no operation to
  archive: the apps store the newest event of each source chat (`archiveSources`)
  to bring the chat back on new activity, and the worker does not know it, for
  local bridge rooms in particular. A wrong or missing marker would hide new
  messages or undo the archive at once.
* A chat in a merged person resolves to `person:<id>` with the `personal_core`
  rules, but the worker cannot check that every member is still a joined
  one-to-one chat; the apps then show the chats separately.

Access is the socket's file mode (0660) and directory only: any process of that
group can read this private state. Install
`deploy/personal-worker.service.d-local-api.conf.example` for a separate
directory; never widen `/run/personal-worker`. A failure to bind is logged and
the worker runs on without the API. Logs contain operation names and codes only.

## Journal operation log

The worker writes one content-free line to stderr (journald) per journal operation it handles:

```
Journal op <outcome> kind=<kind or -> ns=<namespace or -> dev=<8 hex or -> age=<ms or ->[ suppressed=<n>]
```

* `outcome`: `accepted`; `conflict` (stale base revision); `rejected:<code>` (refused with that error code, e.g. `rejected:invalid_command`, `rejected:not_found`); `duplicate` (op id already recorded, nothing done); `unknown_kind` (kind not on the worker's allowlist: never stored, no result); `bad_schema` (the decrypted content is not a schema-1 `PersonalOperation`: no result); `untrusted` (the megolm session is not from a pinned/approved verified device: held in memory until the trusted set changes); `undecryptable` (no room key yet: held and its key requested); `parked:<code>` (a queued result the homeserver refuses for good, `result_too_large`/`result_refused`, or that keeps failing, `publish_failed`; written when it is parked, for the result's kind).
* `kind`: the operation kind (or the result kind for `parked:*`). `ns`: the entity id up to its first `:` (`moved-down`, `org`, `summary-source`), only when it matches `^[a-z][a-z0-9-]{0,31}$`; the rest of the id is never written. `dev`: the first 8 hex chars of sha256 of the sending device id, found by the envelope's sender key (diagnostic, not authenticated); `-` when unknown. `age`: now minus the operation's `createdAt` in ms.
* Room, event and user ids, payloads and tokens never appear. `untrusted`, `undecryptable`, `unknown_kind` and `bad_schema` lines are limited to one per (outcome, dev) per minute; the next line after a quiet minute carries `suppressed=<n>`. Results and heartbeats echoed back from the journal are not logged.

## Reminder wake relay

The private journal is muted; a same-user Matrix worker cannot rely on standard Synapse pushrules because Synapse suppresses events from the recipient's own user before evaluating those rules. Encrypted reminder results therefore remain encrypted and do not add cleartext alert markers.

For closed-app delivery, optionally configure `reminderRelayUrl` as `http://127.0.0.1:8088/internal/reminder` and add `reminderRelayToken` to the protected credentials JSON. Only literal loopback HTTP, the exact path, and no userinfo/query/fragment are allowed. The worker POSTs only `{hintId, emittedAt}` using the separate Bearer credential; the identifier is a stable opaque 64-character SHA-256 value. It contains no room, person, source event ID or text. Redirects are refused.

After the homeserver accepts a due `reminder.result`, the worker commits journal ACK and wake-hint enqueue atomically. Pending hints survive restarts. The relay must deduplicate the identifier across retries; timeout/503 retains the identical hint with thirty-second default backoff and honors the relay Retry-After. Only 2xx removes it. A 2xx denotes gateway/FCM acceptance, not physical device delivery. An absent relay URL or credential leaves hints pending and heartbeat reports `reminderPush: not_configured` with their count. No live service or credential is configured by these source changes.

The app must fetch and decrypt the journal, verify the trusted worker result and deduplicate the reminder before showing a generic notification. Actual closed-app Android/macOS delivery and private-account interoperability remain device/runtime gates.

## Outage alerts and self-healing

`WorkerHealth` (`lib/src/health.dart`) turns what the worker sees into content-free codes. A code is reported once its problem has lasted long enough and disappears with the next success:

| Code | Reported after | Meaning |
|---|---|---|
| `bridge_server_signed_out` | 15 min | the local adapter gets 401 from the Beeper server: sign in there again |
| `bridge_server_unreachable` | 15 min | the local adapter does not answer or cannot read its source |
| `matrix_sync_stalled` | 15 min | no successful sync of the worker's own session |
| `transcripts_stuck` | 30 min | the oldest transcript waits and none finishes (jobs waiting for room keys and jobs older than a day do not count) |
| `reminders_stuck` | 30 min | a due reminder could not be handed to the relay |
| `ai_key_rejected`, `ai_credit_empty` | second refusal in a row | the provider answered 401 or 402 (transcripts, gists, summaries, dictation, suggestions) |
| `network_signed_out:<network>` | 15 min | a bridge keeps a login the network refuses |

The daemon loop sends them every 60 s to `POST /internal/health` of the reminder relay's gateway (same host, port and credential; no relay, no ping), and only at the end of a completed turn, so silence means the loop does not turn. The codes and start times of problems in progress are kept in the store, so a restart does not hide or restart an outage.

Network logins (`lib/src/network_logins.dart`): every 15 minutes the worker asks each bridge declared in room state for its provisioning `whoami`, through the homeserver, with its own access token (Beeper homeservers only). A failing bridge is asked less often and keeps its last state; one without this API (404) is asked every 6 hours. A sign-out made by the user removes the login from the bridge and is therefore never reported.

Self-healing: `LoopWatchdog` runs in its own isolate and ends the process with exit code 70 and the line `Worker stopped: loop_stalled` when no loop turn completed for 10 minutes; publishing a long outbox and paging a long catch-up count as progress. It also covers a hung start and a main isolate blocked in a native call. It cannot help when the whole process is stopped (SIGSTOP, cgroup freeze) or waits in the kernel on dead storage; then the ping stops and the phone reports the silence. The first sync has a deadline of 8 minutes (`first_sync_timeout`). `RestartSec=75` keeps failing starts below the unit's start limit, so systemd never gives up.

## Reply suggestions

`SuggestionJobs` (`lib/src/suggestion_jobs.dart`) answers `com.chatloom.suggest.request` device messages beside the loop. A request counts only when it came Olm-encrypted from a pinned, verified, unblocked device of the own account; anything else gets silence. It must be younger than 45 seconds and its id new; one request runs, two wait, more are refused as busy. The answer is an encrypted device message to the asking device only. No request, answer or name is stored or logged: the store keeps times and highest possible costs of the last 24 hours (budget `SuggestionLimits.dailyBudgetUsd`). The heartbeat advertises `suggestions: ready|not_configured` (an OpenRouter key) and `suggestionsVersion: 1`.

## Transcription boundaries

The worker sends audio only to the configured provider, using its private key: OpenRouter with `openai/gpt-transcribe` by default (since 2026-11-05), or OpenAI (see "Provider and model" below). It strips media metadata, converts to mono 16 kHz MP3 at 32 kbit/s (about 240 KB per minute) and splits into 15-minute chunks below 25 MB. Accepted media (shared rule `transcribableMediaKind` in personal_core): voice notes and other `m.audio`, Telegram rounds, any `m.video` and `m.file` with an `audio/*` or `video/*` type (or a known extension). GIF-style loops (`fi.mau.gif`, `fi.mau.no_audio`, loop+autoplay), images, playlists and protected/disappearing media are refused before download. FFmpeg keeps only the first audio stream (`-map 0:a:0 -vn -sn -dn`), so video is never decoded or uploaded. ffprobe reads the container and may decode a little sound, never video. It refuses files with a picture stream, because it would need a video decoder for them; FFmpeg then measures those by decoding their sound. The length in the file is its sender's claim: conversion stops 5% + 30 s past it and such a file fails with `invalid_audio_duration` before any upload; a file without an audio stream fails with `no_audio_track` before any conversion or upload (automatic jobs are then silently `cancelled`). Without ffprobe the PCM fallback reports the same code. Provider answers that prove nothing was processed (429, 502, 503, refused connection or failed DNS) are retried up to three times per chunk with 1 s/2 s backoff or `Retry-After` (max 20 s); 500, 504 and other 5xx, OpenRouter's 408 (its upstream timed out), a timeout or a dropped connection after sending remain a paid uncertainty (`unknown`) and are never retried. 401 (`openai_auth_failed`), 402 (`openai_payment_required`: no OpenRouter credits) and other 4xx (`openai_rejected`) are final. Provider codes keep the `openai_` prefix for every provider: installed apps read any `openai_` code as "Transcription service unavailable" and show the transient ones as pending. A failure after an earlier chunk was accepted is final (`openai_partial_failure`), so no chunk is paid twice. Duration and estimated cost (the selected model's price per minute) are published while processing for manual requests; manual requests have no budget cap. Automatic jobs have a per-message duration cap and a rolling 24-hour budget (below). Timeout/connection uncertainty becomes `unknown`, including crash recovery during a paid request. A user can explicitly retry, with possible additional cost. Cancellation cannot undo a charge already accepted by the provider. Temporary plaintext audio is removed on success, failure, cancel, and the next startup after a crash.

### Automatic transcription

Pipeline (2026-10-19): sources are the local index scan (every 3 s, local bridge rooms) and the worker's own Matrix sync (`MatrixLiveSources`, cloud rooms, event driven: subscribed before the first sync, so the catch-up sync after a restart is seen too; undecryptable events are re-read from the SDK store for 10 minutes). Both report identifiers, kind, declared duration, network and timestamp only. The daemon loop wakes as soon as the feed has items or a transcript finished, instead of sleeping 2 s. Up to two transcripts run in parallel (manual first, then the newest automatic message); the local adapter still serializes exports. Before download an automatic job reads declared metadata (`MediaPreflight`): a disabled kind (`auto_skipped_kind`), a declared duration above `maxSeconds`, or a declared size above 150 MiB (`auto_skipped_size`) is cancelled without fetching anything. An automatic job whose size is undeclared (older adapters) or whose metadata lookup failed runs as a small job under the 32 MiB hard cap; a stream passing it stops with `auto_skipped_size_cap` before any provider request. Memory is bounded: downloads stream with a hard byte cap (Matrix: `boundedMediaDownload` refuses a larger `Content-Length` and cancels the stream at the cap; adapter: the same per-response limit). Media declared above 32 MiB, or a manual job of unknown size, takes a single "large" slot, so at most one large file is in memory and in the tmpfs work directory at a time; every other download is capped at 32 MiB. The kind switch is re-checked after measuring, before upload. Byte-identical media (forwards, merged chats) reuses an earlier done transcript in the same language at zero cost; the SHA-256 is computed in 1 MiB slices that yield to the event loop, and dedupe entries expire after 14 days (pruned hourly, and at once when the source is redacted or the job lost its text). Transient failures (`local_source_*`, `source_unavailable`, `room_unavailable`, provider overload/unreachable) are retried with backoff 15 s, 1 min, 4 min, 16 min (four retries); clients keep showing such a job as pending (`queued` with the code) and only an exhausted or permanent failure as an error. Network errors of the Matrix media download and of the local adapter are classified as `source_unavailable` / `local_source_unavailable` instead of failing the job, a request the single-slot adapter drops unanswered (it frees its slot only after closing the previous connection, so the next request of a burst could land in that gap) is resent after 50 ms, 250 ms and 1 s, and any other unclassified error before the pre-upload gate is retried twice (15 s, 1 min) before `transcription_failed` (2026-10-26). A retry never charges the daily budget twice (the estimate is kept per job); missing keys back off up to 30 minutes instead of reloading every tick. An event the SDK stored before its room key arrived is decrypted with the keys held at each attempt (the SDK itself re-decrypts stored events only for live timelines and for to-device keys within 5 minutes, not for keys from the backup), and a received to-device room key retries key-waiting jobs at once (2026-10-21). The heartbeat adds `transcriptionMedia: 2` and `autoTranscriptionLive`; apps request videos/media files only from such a worker, and wait a grace period in cloud rooms when the worker watches its own sync. `autoTranscriptionMatrix: false` in the config keeps automatic work to local sources only. The synced policy gains `kinds` (`voice`, `round`, `video`, `audio`; absent = on).

Shared Instagram and Facebook video attachments are transcribed only when a user holds the message and selects Transcribe. The worker advertises this capability with `transcriptionMedia: 4`. Local bridge rooms also require a matching local source adapter. Both transports check the manual origin before downloading a reel. Automatic discovery continues to skip shared reels, including for older policies with the reel switch enabled. Text links alone contain no attached audio. View-once, protected, disappearing and silent media remain excluded.

Reply-quote gists (2026-11-13): when someone replies to a voice note, the app's reply quote shows "Voice message" with a cue of which note it was. After every finished transcript (manual or automatic) the worker stores `gist` on the transcript job: a transcript of at most 14 words / 100 characters is its own gist (verbatim, free); otherwise one request to OpenRouter `openai/gpt-6-luna` (the summary model since 2026-11-26; ZDR, no data collection, max 160 output tokens, never retried) writes one short sentence of at most 10 words (since 2026-12-26) in the speaker's language: the topic and its one or two most distinctive details. The paid transcript is saved as the pending result before that request, so a crash still publishes it; a failed or refused gist leaves the transcript as it is and apps quote its text instead. The gist cost (or its ceiling when the outcome is unknown) is added to the job's `estimatedCostUsd`, so automatic jobs count it in the daily budget, and a gist that would pass the budget is skipped. Identical media reuses the earlier gist; a redacted source or a new transcript drops it. Operator switch `transcriptGists` (default true; needs the OpenRouter key). Older apps ignore the field.

Briefs (2026-12-24): a transcript of more than 40 words gets its gist and a `brief` from one request to OpenRouter `openai/gpt-6-luna` (since 2026-12-26; DeepSeek 4.1 Flash before that often spent the whole output on reasoning; reasoning `low`, max 2,000 output tokens including the reasoning, ZDR, no data collection, price caps $0.10 input and $0.50 output per million tokens, up to 60,000 characters of transcript, 20 s timeout, never retried). A request refused without charge (HTTP 4xx, for example no host at that price) falls back to one plain gist request. Since 2026-12-26 the brief is a summary in prose (`prose: true`): one sentence for up to 100 words of transcript, two for up to 280, three for up to 560, then four, each with the range of the transcript words that prove it (no range when those words occur more than once); the worker drops a sentence whose quote is not in the transcript or not 3 to 16 words long, and any beyond that number. Older records hold up to five points of kind `ask`, `date`, `decision` or `info`; apps cut them to the same length. It is at most 2,000 bytes, so a result with the largest text and timing still fits one encrypted event. A bad brief never costs the gist, and neither ever costs the transcript. Any failure after an HTTP 200 (also of a gist) books the ceiling, because the answer was paid. The reported model may be a dated build of the requested one, nothing else. Shorter notes keep the gist request above. Identical media reuses the brief marked `reused`; a brief written later for such a copy is marked too (job field `reusedMedia`, not published). The command `transcript.brief` (payload `{id}`) writes the brief of an older finished transcript from the stored text, one at a time, and checks before and after the request that the message still exists: the answer is the finished job again, or a refusal (`not_found`, `brief_unavailable`, `already_exists`, `source_status_unknown`, `protected_media` (a chat already known to disappear), `brief_empty`, `brief_failed`, `paid_request_unknown`). The heartbeat field `transcriptBriefs: 1` tells apps the command is answered. Same switch, `transcriptGists`.

Incoming voice and round messages are transcribed automatically (2026-10-17). Shared reels are never transcribed (see above). It needs **both** the synced user policy and the private operator switch `"autoTranscription": true` in the worker config (default false); the worker's own scan additionally needs `localSourceSocket`. The synced policy is the private journal metadata entity `transcription-policy` (`version`, `auto`, `enabledAt`, `defaultLanguage`, `networks`, `chatOverrides`, `maxSeconds` default 480 (300 until 2026-12-24; a saved 300 without the `limits` mark is that old default and counts as 480), `dailyBudgetUsd` default 1.0). An absent policy means automatic on for incoming voice/round messages in every network; an unreadable or newer-version policy means off. A policy that was never switched on explicitly has no `enabledAt`: the worker scan then starts at the end of the index, and each app starts its own window when it first sees that policy together with a `scan` heartbeat (stored only in the device's encrypted local store, never journaled), so an upgrade never sweeps up the last 24 hours.

* Every ~10 s the daemon asks the local adapter (`POST /recent`) for identifiers of messages indexed after its private cursor (checkpoint `auto-scan`). The first scan, and the first after the policy was off, only records the current end of the index: no history sweep. Messages older than 24 hours or older than `enabledAt` are ignored, and so are messages whose timestamp is missing or unreadable (treated as too old, by the adapter and by the worker). A worker started with the switch off forgets the scan cursor, so switching it back on starts at the end of the index.
* Skipped: own messages (the app that sent one requests it itself, as an automatic job under the same limits, when the synced policy's `outgoing` is on; 2026-10-21), deleted/edited rows, disappearing or protected media (the adapter refuses `disappearingTimer` and other protective markers), anything not exportable speech media (voice, round, video, other audio), kinds switched off in the policy, chats muted or ignored in private metadata (`org:<room>`, `org:person:<group>`, `network-policy:<network>` notifications muted), per-chat "Never", disabled networks (and unknown networks once any network is disabled), and messages that already have a job of any state. Per-chat "Always" outranks network, mute and ignore rules.
* A new job uses the deterministic entity `transcript:<sha256(source key)>` (same as the app), `origin: auto`, the policy language and revision 1, and is published like any job. Manual jobs always run first.
* Before upload: a known duration above `maxSeconds`, or a rolling 24 h automatic spend at or above `dailyBudgetUsd`, records the job as `cancelled` with `auto_skipped_duration` / `auto_skipped_budget` without downloading. After local measurement (still before upload) the same limits are checked again, and a policy switched off cancels with `auto_disabled`. Nothing is uploaded in these cases. Automatic jobs do not publish a separate estimate step; the final result carries duration and cost.
* The app also asks on the policy's behalf (`origin: auto`) for a qualifying visible message without a job: immediately in cloud rooms the scan cannot see, and after a 2-minute grace period in local bridge rooms. It does so (and shows "Transcribing…") **only** while a fresh heartbeat reports `autoTranscription: scan`; with `off` or an older worker that does not report the field, the app sends nothing automatically. These requests are bound by the same limits. The worker rejects `transcript.request` with `origin: auto` (`conflict`, `auto_disabled`) unless the operator switch is on, and cancels queued automatic jobs before download (`auto_disabled`) when it runs without the switch. Workers built before this change ignore `origin`; the app-side gate is what protects them.
* Disappearing messages are never transcribed, manually or automatically: mautrix bridgev2's `com.beeper.disappearing_timer` in the message content, or as the room's state (the chat's current setting), refuses the source with `protected_media`. Anything except an explicit off (`{}`, or type `""`/`none` with no positive timer) counts as on (fail closed). The app applies the same rules before automatic requests and media prefetch.
* The heartbeat reports `autoTranscription: scan` when the operator switch is on and a source (local adapter or the Matrix sync feed) is active, otherwise `off`.

OpenAI model and price were verified against [official model documentation](https://developers.openai.com/api/docs/models/gpt-transcribe), and format/size/language fields against [file transcription documentation](https://developers.openai.com/api/docs/guides/speech-to-text), on 2026-10-04. Pricing is an estimate, not invoiced usage.

### Provider and model (2026-11-26)

The default model is now `microsoft/mai-transcribe-2` through OpenRouter: text
plus segment and word times in one request, ZDR endpoints only
(`provider.zdr: true` besides `data_collection: deny`), USD 0.10 per hour
billed (OpenRouter's catalogue price field for it is wrong; checked with
`usage.cost`). On public Polish speech (FLEURS pl, 15 sentences joined into
five ~1-minute files, 537 words, human references) it had 1.1 % WER with or
without `language`, against 2.6 % for `openai/gpt-transcribe`, 3.4 % for
`x-ai/grok-stt-2.0` (which also detected English on one Polish file), 5.4 %
for Scribe v2, 5.6 % for Voxtral Small (dropped a sentence) and 7.8 % for
Nemotron Transcribe. Its word times anchor fully; it returns about one segment
per minute, so lines take their times from words. No timing model is needed.
`x-ai/grok-stt-2.0` is selectable by name. The earlier five "Polish" samples
of 2026-10-31 turned out to be English speech, so that comparison said nothing
about Polish. A `prompt`/`keyterms` hint with participant names was accepted
but gave no measurable gain, and LLM post-correction once inserted a hinted
name nobody said; neither is used. Evidence:
`artifacts/stt-results/20261126T161305Z/` (outside the repository).
A config naming `openai/gpt-transcribe` (with Scribe timing) keeps working;
switch by setting `"transcriptionModel": "microsoft/mai-transcribe-2"` and
dropping `transcriptionTimingModel`.

### Provider and model (2026-11-05)

The primary model is `openai/gpt-transcribe` through OpenRouter. The deployment
example additionally selects `transcriptionTimingModel: "elevenlabs/scribe-v2"`.
Both requests use the same server-side OpenRouter key. GPT text is authoritative;
Scribe contributes word times only. OpenRouter exposes Scribe transcription,
not ElevenLabs' separate forced-alignment API: the worker transfers only exact
lexical matches (case/punctuation ignored) onto GPT text. A line containing an
unmatched GPT word has no word highlighting. Unreliable alignment or a failed
secondary request retains GPT text without exact timing and never repeats GPT.

The complete primary text is checkpointed privately in the encrypted ledger
before the timing request. A crash during timing resumes source validation and
publishes that text without retrying a paid provider. Cancellation and source
redaction still discard private results. Both model estimates are reserved
before upload for automatic-budget checks. Current catalogue prices are
USD 0.0045/minute for GPT and approximately USD 0.003667/minute for Scribe
(about USD 0.49/hour combined, before any billing minimums). These are estimates,
not invoice amounts. Timing uses the locally measured chunk durations. Media
deduplication separates model/timing pipelines, so old Grok results are not
reused by the GPT pipeline.

The previous default `x-ai/grok-stt-1.0` remains supported when explicitly named.
It was selected on October 31 using five Polish notes, not an English evaluation.

* **Config.** `transcriptionProvider` (`openrouter` or `openai`) and `transcriptionModel` are optional. Neither, or `openrouter` alone, selects `microsoft/mai-transcribe-2` (since 2026-11-26). `openai` alone selects direct `gpt-transcribe`. A model alone selects its provider; existing explicitly configured Grok/OpenAI models are retained. `transcriptionTimingModel` is optional and accepts only `elevenlabs/scribe-v2` paired with OpenRouter GPT; absent means no second request. Unknown names and incompatible pairs refuse startup. `autoTranscriptionReels` is ignored: shared reels are never transcribed.
* **OpenRouter request.** `POST https://openrouter.ai/api/v1/audio/transcriptions` with `Authorization: Bearer <key>` and a JSON body: `model`, `input_audio` `{data: <base64 of the MP3 chunk>, format: "mp3"}` (about 4.8 MB for a 15-minute chunk), `language` only when the job names one (`pl`, `en`, `hy`; otherwise the model detects it), `response_format: "verbose_json"`, `timestamp_granularities: ["segment", "word"]` and `provider: {"data_collection": "deny"}`, so OpenRouter routes only to endpoints that do not keep or train on the audio. Only the JSON form carries that preference, so the worker never uses OpenRouter's multipart form. The answer has `text`, `segments`, `words`, `duration` and `usage` (billed seconds and cost); the worker keeps its own pre-upload estimate as the cost, as before. Chunking (900 s), retries, paid uncertainty, the automatic duration cap and the daily budget (at the selected model's price), source deletion checks and the clean media environment are the same for both providers.
* **Key.** OpenRouter: the systemd credential `openrouter_api_key` (see "systemd credentials preparation"), or `openrouterApiKey` in the credentials JSON outside systemd. OpenAI: `openaiApiKey`. A missing key fails jobs with `openai_key_missing` before any upload. At start the worker logs one line, `Worker started: transcription <provider> <model>, key present|missing, automatic on|off`; `worker check` prints the same as `Worker check: …`. Neither ever prints the key.

### Timestamps for the live transcript (2026-11-05)

The apps show a finished transcript in time with playback in their full-screen
players. With `transcriptionTimingModel`, timestamps come from the explicit
second request described above. Without it, only a primary model that itself
returns timestamps produces an exact timing record. The timing model is never
enabled implicitly for an old private configuration.

* **Model choice.** OpenRouter GPT plus Scribe is the deployment example. Explicit Grok and direct OpenAI `whisper-1` retain their single-request timestamps. Direct `gpt-transcribe` returns text only. The automatic budget includes the optional timing model; the job contract's `model` field stays `gpt-transcribe`. `transcribe-check` reports model names and timing counts without text.
* **Format.** A done result may carry `timing` (`personal_core/lib/src/transcript_timing.dart`, version 1): `{"v":1,"segments":[…],"words":[…]}`, flat integer lists of four numbers per span (start gap and length in centiseconds, text gap and length in UTF-16 units of `text`), so the text is never duplicated. Segments are anchored where their text starts in the answer (exactly, by their first characters, or by their first letters ignoring case and punctuation) and cover the whole text; an answer with words but no segments gets one segment over the text. Words come from the top-level `words`, or from `segments[].words` when a provider nests them, and are compared with the text by their letters and digits only, ignoring case, spaces and punctuation: Grok's words carry the punctuation of its own tokens, which the text does not always have, so an exact comparison dropped every Grok word. A word may skip at most 32 letters of the text (a word the provider left out of its list), and only to the start of a word; its span covers its letters in the text. Words are kept only when every word is found in order. On five real Grok answers (2026-10-31) every word anchors (532 of 532), and each display line takes its times from its words (Grok returns one segment per chunk). Chunks after the first are shifted by the provider's measured chunk length and by their place in the joined text; a chunk without usable timestamps drops the record.
* **Size.** At most `transcriptTimingBudget` (12000) JSON bytes: words are left out first (about 10 bytes per word, so roughly 15 minutes of speech keep them), then the whole record. With the 24000-byte text budget a result stays near 38 KB, below the SDK limit after megolm.
* **Compatibility.** `timing` is optional: apps without support ignore it, apps with support estimate line times from the text and the media length when it is absent (labelled "Approximate timing"), and older workers never write it. A record that does not match the text (out of range, not covering it) is ignored. A new text without `timing` drops older timestamps in the apps' replica; a refusal (`conflict`) echoes neither text nor timestamps.
* **Privacy.** Timestamps travel inside the same encrypted journal result as the text, are reused only with that text (byte-identical media), and are erased with it: a redacted source removes `timing` from the job, the tombstone and queued results.

## Conversation summaries and questions

In the conversation menu, groups and merged chats support summaries, while
individual chats also support questions. The app selects the latest messages
or the complete history available to its Matrix session. Summaries also
accept the last N hours or days. The app resolves
edits/replies and uses existing transcripts; it does not download attachments,
start transcriptions, mark the conversation as read, or send the summary to
the group. A question (500 latest messages by default) and a summary of the
whole conversation read the newest part when the rest does not fit or cannot
be loaded; the coverage note says from which local date and time, and the
result is marked partial. Every other summary range is exact: a history gap or
a selection that is too large stops the request. Omitted media or other
unreadable content is disclosed with the result instead of being invented.

The provider key stays in the worker. Summaries use the same `openrouter_api_key`
systemd credential (or private credentials JSON `openrouterApiKey`) as speech
transcription, including when speech itself is configured for OpenAI. There is
no key in the Flutter application and no additional service endpoint. A new
worker heartbeat advertises `summary: ready|not_configured` and
`summaryVersion: 1`. Questions additionally require `summaryQuestions: 1`. A
question, up to four preceding questions and their answers (each cut to 1,500
characters) travel with the encrypted source parts.
The job manifest carries only a question flag. A catch-up additionally requires
`summaryCatchUp: 1`. It is a `summary.request` whose request carries
`purpose: catchUp`; `context: true` marks messages that were already read and
`requesterNames` (at most three) the user's display names. The result adds
`items`: `{section, text, refs}`, where a ref is a message's position in the
uploaded list, counted from 1. An older worker ignores the purpose and writes an
ordinary summary, which the app shows as text. All three tasks require an explicit
request from the user.

The app sends selected text and participant display names in authenticated,
encrypted personal-journal metadata parts under a fresh `summary:` job ID.
Each part holds at most 12,000 UTF-8 bytes. The `summary.request` and
`summary.question` manifests name the part count, total byte count and SHA-256
digest. Separate operation kinds keep questions out of older workers' summary
path if a capability heartbeat outlives a rollback. The worker checks the own
account, schema, chronological ordering, every part and the whole digest before
making a provider request. Source input is capped at 400,000 UTF-8 bytes and
10,000 included messages. The app fills at most 350,000 bytes with messages
(`SummaryUpload.maxHistoryBytes`); the rest is for the question, earlier turns
and the coverage note. The worker never shortens a source. It runs at most
one summary at a time beside its existing transcription/sync work.

Since 2026-12-24 the source also says who asks and in which local time. All
these fields are optional: `marksRequester` with `fromRequester` on messages of
the requester (decided by sender ID, never by name), `replyTo` with the sender
and at most 200 characters of the message being answered, a UTC offset in every
`timestamp`, and `requestedAt`. `replyTo` is absent when that message is not
loaded, hidden, deleted, protected or disappearing. The digest covers the bytes
as sent, and a worker ignores source fields it does not know, so new apps work
with older workers, which read the same instants as UTC. Without the fields
(older apps) the worker sends the source and describes it as before. With them
the model gets local times with the weekday and `ME (the requester)` as the
sender of the requester's messages; a participant who chose such a name is
quoted as `Participant "…"`. No heartbeat capability is needed.

Summaries of every length and gists of short voice notes (longer ones: see
Briefs above) use `openai/gpt-6-luna` (since 2026-11-26)
at provider caps of $0.10 input and $0.50 output per million tokens, with
reasoning off (`effort: none`). Questions use `deepseek/deepseek-v4.1-flash`
(since 2026-12-24) with `effort: low` at caps of $0.15 and $0.60, which kept
nine of its zero-retention endpoints eligible on that day. Both have a context
of about 1M tokens, which covers the whole source limit.
Requests require `data_collection: deny`, `zdr: true`, and
`require_parameters: true`. No temperature is sent (the ZDR endpoint of Luna
refuses it with `require_parameters`). Output is capped at 1,200/2,500/5,000
tokens for summaries and 4,000 tokens for an answer including its reasoning.
The model name in the response must contain the requested one; a release date
after it is accepted. A conservative input-byte estimate plus the
full output allowance must stay below USD 0.12 per request. Reported provider
cost is used when it is valid and within that estimate; otherwise the result
keeps the estimate. See the [public model catalogue](https://openrouter.ai/api/v1/models)
and [provider routing documentation](https://openrouter.ai/docs/features/provider-routing).

The system prompt treats chat text, names, quotes and transcripts as untrusted
data. It distinguishes proposals from confirmed decisions, keeps uncertainty
and disagreements, includes owners/deadlines only when explicit, and does not
infer attachment contents. The output language is Polish by default, with
English available. Detail levels change the intended length and structure.
There are no provider tools, URL fetching, or automatic reply actions.

Immediately before upload, the worker durably records `providerAttemptAt`.
Every request is attempted once: timeouts, a lost connection, HTTP 408/5xx and
crash recovery after that marker end `unknown`, with no automatic paid retry.
An explicit new request uses a new job ID. Cancellation is durable in the app,
can withdraw an unpublished manifest, and aborts a running worker request;
it cannot reverse a charge the provider has already accepted. Late output
cannot replace the cancelled state.

Done, failed, uncertain and cancelled jobs erase source metadata and scrub
transient source copies from command/outbox records while preserving command
IDs for replay deduplication. Tombstones clear input from app replicas, and
late input cannot restore a terminal job's source. Input uploaded without a
manifest expires after 15 minutes; a manifest still waiting for input also
fails after 15 minutes. These operations do not erase encrypted Matrix journal
history or recall data already downloaded by another authorised device.

Synthetic coverage is in `app/packages/personal_core/test/conversation_summary_test.dart`
and `server/worker/test/conversation_summary_test.dart`. Provider calls use mock HTTP
responses only. Model availability, ZDR routing, real-account history decryption
and paid output quality still need a separately authorised live check; a local
test or build does not establish those gates.

## Legacy import

`bundle/bin/migrate SOURCE.sqlite EXPLICIT_MAPPING.json CONFIG` is a dry run. `--apply` creates an independent encrypted source backup, then imports only explicitly mapped completed results into the worker's encrypted jobs and journal outbox. It never connects to Matrix/OpenAI/Beeper or sends to anyone. Stop the old consumer before live migration, and stop the new worker while applying the import.

Mapping is an array of `{ "legacy": { "chatId": "...", "messageId": "..." }, "source": SourceEventRef }`. No mapping by title, text, timestamps or guessed IDs is allowed. Unmapped rows stay unimported. The original SQLite source remains read-only. No deletion of legacy state occurs.

## Verification boundaries

Synthetic tests prove state machines, encrypted storage, cleanup, conversion, request shape, ambiguous-send retries and migration safety. Native spikes prove Linux/macOS library loading and encrypted SDK initialization. They do not prove private-account enrollment, source-history decryption, bridge delivery, provider (OpenRouter or OpenAI) account permissions, native app notifications or real-device battery behavior. Those gates require the user's controlled pairing and designated test recipient, with no key reset or browser-auth export.

A private encrypted journal can be decryptable by other authorized devices on the same Matrix account under standard SDK key sharing. Hiding it in this client's inbox does not hide it in official Beeper. Removing a device cannot recall keys or transcriptions already downloaded by that device.

Journal sender trust accepts only events decrypted with a megolm session delivered directly by a verified own device; backup-imported and forwarded sessions are refused. The worker rotates its journal outbound session at start and every 24 h so new devices catch up.

Source deletion: the worker checks fresh source-event metadata before a paid request and again before publishing its result. Unknown status (missing keys, 404 or network failure) does not prove deletion and never triggers another paid request automatically. After journal reconciliation, a bounded round-robin audit checks at most four explicitly requested transcript jobs every 30 seconds; it never sweeps room history or downloads audio. Jobs parked on an unknown status (`waitingSync` + `source_status_unknown`: the check before the download failed, or a finished transcript waits for the check before it is published) are probed first, at most four every 5 seconds (2026-10-21; before, they waited for the round-robin over every job). Confirmed redaction cancels inflight/completed jobs, publishes a durable `text:null` tombstone, and retries idempotent redactions of previous text-bearing private-journal results. Publication intents are stored before sending, so a lost ACK can still resolve the original event ID using the same transaction. This removes current server copies; it cannot recall text already downloaded/exported by another device.

Wave 5 backend fixes (2026-10-21, source only; see `docs/wave5-2026-10-21/worker-backend.md`):

* **Long transcripts.** A result whose text does not fit one journal event (the SDK refuses events above 60000 bytes after megolm encryption, about 42 KB of text or 40–45 minutes of speech) is queued as the done `transcript.result` with a preview `text` ending in ` …` plus `textParts: {count, length, sha256}`, followed by `count` events of kind `transcript.text.result` (`{id, revision, index, count, sha256, text}`, each at most 24000 JSON bytes of text; `personal_core/lib/src/transcript_parts.dart`). Apps with the matching `personal_replica` show the whole text once every slice matches the digest; older apps show the preview. Slices are text-bearing publications and are erased with the source like the result. Refusals (`state: conflict`) no longer echo the text. An oversize result queued by an older worker is split once when the store opens.
* **Publication never wedges.** `WorkerJournal.flush` parks an entry the SDK or homeserver refuses for good (`EventTooLarge`, `M_TOO_LARGE`, `M_BAD_JSON`, …) in the table `outbox_parked` with a reason code (kept, never deleted) and continues with the rest. A transient failure ends the pass only if the next entry fails too; an entry that keeps failing while later ones are accepted is parked as `publish_failed` after 8 passes and queued again hourly. `M_LIMIT_EXCEEDED` defers the next pass. The heartbeat adds `parkedResults` (a count) while any are parked. Journal publication runs on every loop cycle, even when an earlier step failed; a failing session rotation defers it for at most 10 minutes.
* **Journal work per loop.** A temporary timeline replays the journal from the checkpoint at start and after a sync gap; afterwards only new sync events are processed, once. Undecryptable journal events are held by id (at most 128, checkpoint `journal-held`, decrypted again when their room key arrives or every minute, key requests at most every 30 minutes per session) instead of pinning the checkpoint. The jobs table is read through `jobs(kind, state)` (index added; no column changes, so an older binary still runs on the same database), the heartbeat counts with SQL, and the daily budget reads an in-memory ledger.
* **Keys.** A key-waiting retry publishes only when what clients see changes; after 24 hours a job ends `keys_unavailable` (automatic jobs silently `cancelled`), and a later room key for that room queues it once more. Room keys wake only jobs of their room, at most once per job per 5 minutes; a room key is requested at most every 6 hours per session without opening a timeline.
* **Parked source checks** back off from 5 s to 30 minutes per job (no age limit); the 30-second round-robin audits only unfinished jobs and done jobs with text.
* **Reminders.** "Only if no reply" checks run beside the loop (at most two at a time, 15 s each) and never delay publication; the outcome applies only if the reminder did not change meanwhile.
* **Automatic requests** from apps never re-run an existing job (`already_exists`); rule refusals of automatic jobs (`protected_media`, `not_audio`, size, `keys_unavailable`, …) end `cancelled` without an error. A restart re-queues a transcript that never reached the provider (`providerAttemptAt` unset) instead of marking it `unknown`.
* **Room state of rooms never opened.** Bridge declarations, functional members and `com.beeper.disappearing_timer` are kept in memory from sync; state stored before is read once per room from the SDK database. Before a download the chat's disappearing setting is read from the server (cached 60 s, 512 rooms); any error refuses (`source_policy_unknown`, retried, never transcribed). The live feed labels the network and reports the owner's own bridge ghost as `outgoing`, so the policy's own-message switch applies.
* **Sync filter.** No typing, receipts or presence (`workerSyncFilter`); the stored filter id is replaced once (`sync-filter` checkpoint, `WorkerSessionClient.redefineSyncFilter`, no SDK change).
* **Local scan.** One malformed item is skipped (implausible durations and times become unknown); the cursor always advances.
* **Retention (not enabled; decision for the operator).** Nothing is deleted. Proposed: terminal jobs and `commands` older than 30 days, `outbox_parked` after 90 days, behind an explicit config switch and a dry-run count first.


## Headless deployment acceptance

`bundle/bin/worker transcribe-check /absolute/config.json [pl|en|hy] < /private/voice.ogg`
is an explicit paid probe of the exact bundled `SpeechTranscriber`. It reads at
most 64 MiB from stdin, converts OGG/Opus with the production codec pipeline,
uses the config's provider, model and key (the optional language as a job
would; without it the model detects the language), and prints only status,
provider, model, language, duration, estimated cost, transcript character
count and, when timestamps arrived, `timedSegments`/`timedWords` counts. It
does not initialize Matrix, enqueue jobs,
persist text or publish messages. Run it with a separate private state and
transient directory so it cannot contend with the daemon's session lock. Paid
uncertainty is not retried; select recordings explicitly before invoking it.

For transcription-only rollout set `allowConversationSends: false` (as in the
example). The final Matrix transport then refuses both conversation sends and
after-reply receipts before touching the session. Encrypted journal results
remain available after enrollment and pairing. The default for existing configs
which omit this field remains true, preserving scheduled-send behavior.
A successful stdin probe proves the deployed codec/provider path, not private
journal enrollment, trusted command ingestion, decryption or result delivery.


## Explicit local Beeper sources

`deploy/personal-worker-source.service` is the matching adapter template for the
existing `eouser` Beeper account and `personalworker` socket group. It confines
network access to loopback and bounds the complete adapter cgroup to 512 MiB
RAM (256 MiB pressure threshold), no swap, 32 tasks and one CPU core. Stop/OOM
cleanup includes every child in the cgroup; restart bursts are bounded to five
starts per five minutes. Check the account and private paths before installing
on another host. These limits protect other services even if a future adapter
regression leaks a process; they are not evidence that an installed unit has
these properties.

Cloud Matrix does not expose the local bridge rooms ending in `:beeper.local`.
Set `localSourceSocket` to `/run/personal-worker-source/source.sock` only when
installing `deploy/local_sources.py` under the existing Beeper service account.
The worker retains its separate verified Matrix device, SQLCipher state and
E2EE command/result journal; no Beeper API token is copied to its credentials.
The adapter has no provider key. Its socket is 0660 inside a 0750 runtime directory,
shared only with the worker group, and its service permits loopback networking.

The adapter reads the existing account's private, owner-only
`~/.beeper/targets/server.json` and talks directly to the pinned HTTP server at
`127.0.0.1:23374`. It launches no Beeper CLI, updater or child processes. The
token remains in the source service; it is never passed to the worker. Proxy
variables and redirects cannot change the destination. It checks the profile
directory and current account through `GET /v1/app/setup`, maps `(roomID,eventID)`
exactly in a read-only index database, and retrieves that exact numeric message
ID with the read-only message API. Only ordinary, single-attachment voice notes,
Telegram round videos, other videos (`video/mp4`, `webm`, `quicktime`, `3gpp`,
`3gpp2`, `x-matroska`, `x-m4v`, `x-msvideo`; not GIF/sticker) and other audio
are exportable. Rounds are classified before ordinary videos. `/recent` lists
`video`/`audio` items only when the request carries `kinds` (this worker sends
`["voice","round","video","audio"]`), so an older worker never receives a kind
it would reject. Metadata responses add declared `durationMs` and `fileSize`. Deleted, disappearing,
view-once, protected, unsupported and oversized inputs fail closed. The sole API
write is `/v1/assets/download` for the selected attachment; file results must
resolve inside Beeper's private directory. Metadata is checked again after
materialization and after transfer to the worker. Metadata responses add
`kind: voice|round`; the wire mode stays `audio` and means "approved media
bytes". This does not provide generic local schedules/reminders.

A round must be exactly one `type: video`, `mimeType: video/mp4` attachment,
not GIF/sticker/voice, `0 < fileSize <= 64 MiB`, at most 60 s (+1.5 s
tolerance) and square (±2 px) at most 640 px where the source reports
duration/size. Round evidence is an explicit boolean field in the canonical
index model; because the production field name is unverified, the adapter
honours `fi.mau.telegram.round_message`, `round_message`, `isVideoNote`,
`videoNote`, `isRoundVideo`, `roundVideo`, `isRoundMessage` and `isRound` at any
depth of the message/attachment (a false or non-boolean value refuses). Without
such a field the documented fallback applies: video/mp4 **and** measured square
<= 640 px **and** measured duration <= 60 s **and** a Telegram source (the
account fields of the indexed message, or the Telegram label of the requesting
device's room). For an explicit request the API's documented `size`/`duration`
may complete a canonical row that lacks them; restrictions are always checked
on the canonical row first. The worker accepts `video/*` only as `video/mp4`
with `kind: round` (`invalid_round_format` otherwise) and bounds round exports
to 64 MiB. Duration values above 1000 are read as milliseconds, smaller ones as
seconds (Beeper API documents seconds, Matrix uses milliseconds); the worker's
own measurement is authoritative. Verify the canonical field names read-only on
the server before relying on automatic round detection; manual and app catch-up
requests carry the Telegram label and work with the fallback.

`POST /recent` (`{accountId, cursor, sinceMs, limit <= 200}`) verifies the
account through `GET /v1/app/setup`, then reads only the index:
`SELECT … FROM mx_room_messages WHERE id > cursor ORDER BY id LIMIT n`. It
returns `{cursor, items: [{roomId, eventId, kind, durationMs, network,
timestampMs}]}` for incoming (`isSender` false, sender not the account),
not deleted/edited, exportable voice/round rows in `:beeper.local` rooms and not
older than `sinceMs` when the row has a timestamp. A null cursor returns the
current maximum ID and no items. No sender, text, media, file path or token is
returned and no message/media API is called. The worker serializes its own
requests to the single-slot adapter, so a scan or deletion audit never makes a
running export fail; a busy scan is skipped until the next interval.

One request runs at a time; overload fails immediately rather than creating
unbounded threads. API calls have a 30-second deadline and a 2 MiB JSON limit.
Audio streams in 64 KiB chunks instead of allocating a second copy of up to
250 MB. Client socket reads and writes time out after 15 seconds of inactivity.
Each read-only SQLite connection is closed explicitly, including error paths.

The worker owns and closes its underlying Matrix HTTP transport, active local
source requests and reminder-relay requests during shutdown before disposing
storage. The deployed resource limits, native session check and measured clean
shutdown are recorded in the operator's private acceptance notes.

`deploy/admin.sh inspect|pair|enqueue|verify` runs offline administration under
the worker account while the daemon is stopped. Pairing reuses an unambiguous
self-only journal or creates the same private E2EE room/account-data pointer as
the app. It pins a snapshot of the account's currently verified, valid devices;
future devices require another explicit pairing operation. Since 2026-11-13 a device
the worker already trusts can do that from the app instead: Settings ›
Advanced › Private sync lists the own devices whose commands the worker
refuses (heartbeat `untrustedDevices`) with an Approve action, which sends
`device.trust` (`entityId` `device:<id>`, payload `deviceId`). The worker
accepts it only from a trusted device, only for a device that is verified
(cross-signed) and unblocked now, keeps the approval in its store
(`trusted-devices-approved`, at most 32, also across restarts) and answers
`device.trust.result` (`device_not_verified` when refused). Commands the
device sent meanwhile are read again; the approved app re-issues its
unconfirmed metadata changes. The heartbeat advertises `deviceApproval: 1`.
An unapproved device can never approve itself; `admin.sh pair` still works. The HTTP guard
refuses non-journal sends, plaintext sends, room joins/invites and read activity.
`enqueue` accepts only the private, explicit manifest of at most three source
references, uses deterministic transaction IDs, and never retries an uncertain
paid job. `verify` fetches the accepted result events and checks fresh encrypted,
authenticated decryption against the encrypted job ledger, without printing text.
Use `session.sh enroll` to resume interrupted anonymous enrollment with the
existing cipher; an already authenticated session is reused rather than logged
in again. Existing paired state is never reset.


### Private voice-to-text drafts (dictation v1)

The composer’s separate dictation button records locally, then uploads an
**encrypted attachment to the self-only encrypted personal journal**. A trusted
`dictation.request` references that journal event, its declared size and duration.
It carries no contact, conversation target or provider override. A dedicated
single-pass `elevenlabs/scribe-v2` transcriber uses the existing OpenRouter key;
the incoming GPT + optional timing pipeline remains independent. The worker
returns `dictation.result` through the same authenticated encrypted journal.
Only an explicit composer send can publish the reviewed/edited **text** to a
conversation; the worker has no dictation conversation-send path.

- The worker advertises `dictation: ready|not_configured` and
  `dictationVersion: 1`. The app requires a fresh, healthy, verified heartbeat
  and ready private sync. Older workers keep the action unavailable until a
  compatible worker is released. A valid OpenRouter key enables this service;
  a required but unsupported codec sandbox keeps it unavailable.
- Sources must be owned, encrypted audio in the validated self-only journal,
  marked with the matching dictation id, at most 10 MiB and five minutes in
  declared recording duration. Source/command expiry is 15 minutes. FFprobe
  measures the actual duration again; the provider never receives audio above five minutes.
- Reserve the estimated cost durably before upload, with a rolling 24-hour
  dictation budget of USD 0.50. Cancelled/uncertain paid attempts retain their
  reservation. Limits are independent of incoming automatic transcription.
- Requests run serially. Cancellation survives app restart/ACK races and closes
  the active provider request. A crash after the paid-attempt marker becomes
  `paid_request_unknown`; neither worker restart nor sync replay retries it.
  A new recording/request is a new explicit paid action.
- Recheck source redaction before upload and before publishing the result.
  Missing/unknown source state fails closed. Empty or overlarge text fails
  explicitly; text is never silently truncated (JSON-encoded UTF-8 limit 24 kB).
- The app attempts source-event redaction after completion/cancellation. This
  is best-effort and cannot guarantee remote deletion after an app crash or
  network failure. Encrypted media ciphertext may remain in homeserver storage;
  private draft text is retained in the encrypted journal/replica like other
  private worker results. No plaintext file or transcript enters logs.

Offline checks: `dart test test/dictation_test.dart test/dictation_source_test.dart`
from `server/worker/`, plus core `test/dictation_replica_test.dart` and the app’s
readiness/automatic-transcription/composer dialog suites. They do not prove
live Scribe billing, homeserver E2EE, real microphone behavior or phone delivery.
Deploy the worker and release the app separately after authorization; a source
change alone does not update the running worker or installed phone.
