# ChatLoom on Wear OS

The watch app (`wear/`) shows your chats and answers them through the phone.
It holds no account, no keys and no message database: the phone stays the only
Matrix client. The phone must be on and online; it does not have to be next to
the watch when the watch has Wi-Fi or LTE.

`wear/PROTOCOL.md` is the contract between both apps, and its fixtures in
`wear/fixtures/` are parsed by the Kotlin and the Dart tests.

## How it works

```
watch app (Kotlin, Compose)
  │  Wearable Data Layer: requests, events, files, the published inbox
phone, native side (android/…/wear)      starts the shared Flutter engine
  │  platform channel pl.personal.chat/wear
phone, Dart side (lib/personal/wear)     WatchBridge
  │
the running Matrix client, encrypted store, outbox
```

| File in `lib/personal/wear/` | Purpose |
|---|---|
| `watch_bridge.dart` | One instance per isolate: answers requests, decides what may be shown, publishes the inbox, reports live changes |
| `watch_requests.dart` | The content and action methods |
| `watch_chats.dart`, `watch_messages.dart`, `watch_history.dart` | Chats, messages and pages by the phone's own rules |
| `watch_actions.dart` | One tap is one action, also when repeated |
| `watch_account.dart` | Whose chats the watch gets, and the name it knows that account by |
| `watch_protocol.dart`, `watch_transport.dart`, `watch_settings.dart` | Message format, platform channel, settings |

The bridge is installed next to `BackgroundPush`, in a push wake as well as in
the open app, and follows the switch between them. It opens no second engine or
client and starts no sync loop: a request that needs fresh data runs one
catch-up when the app is idle. Until a watch has talked to the phone there are
no listeners and no platform calls besides `ready`.

### Accounts

The watch knows an account by an opaque name: a keyed hash of its Matrix ID with
a random key that stays on this phone. `hello`, `inbox` and the published inbox
carry it, and every request except `hello` and `subscribe` names the account it
is about. If that is not the phone's current account, or nobody is signed in,
the phone does nothing and answers `signed_out`, and the watch deletes what it
has. `signed_out` therefore needs certainty: while an account is still opening,
or cannot be opened, the answer is `not_ready`.

The current account is the one open in the app. Without the app it is the one the
watch already has. Records of actions and unsent messages are kept per account,
and a send always goes out from the client its request was checked against.

### Sending

Every send, reaction, vote and reminder carries an `actionId` made once per tap.
The phone derives the Matrix transaction id from it and keeps a small record of
finished actions in the encrypted local store (ids, method, room, sent event,
time and result; no text, no names). A repeated request joins the running one, returns
the stored result, or tries again under the same transaction, so a lost answer
never becomes a second message. A retry also stays in the chat of its first
attempt when a merged person's routing has changed since. The answer is `sent`
only after the server confirmed the message; an unclear outcome is
`unconfirmed`.

An unsent message deleted on the phone stays deleted: a later repeat is answered
with `cancelled` and sends nothing. An action that never started is sent as usual.

Own messages that came from a watch carry the `actionId`, taken from the
transaction id or, when the server no longer returns it, from the record. The
watch ties a pending message to the sent one by this alone.

Before sending the phone checks what its composer checks: permission, the
network's limits and, in encrypted chats, whether a device needs a trust review
(`needs_review`: open the phone).

## Privacy

- With an app lock on the phone, only a watch that has its own screen lock gets
  names and text. Any other watch gets the number of unread chats. An app lock
  that cannot be read counts as set, and an unknown watch as one without a lock.
- These rules are checked when a request starts and again right before anything
  leaves: an answer, an event, a file, or a message to be sent. If the app lock
  was set, the feature switched off or the account changed meanwhile, the answer
  is the refusal, no file is sent, and a decrypted copy made for it is deleted.
  A message already on its way to the server is not taken back.
- The published inbox (tile, complication, offline list) is stored by Play
  services. It is hidden while the app lock is on unless every known and paired
  watch has a screen lock, when the feature is switched off, and after signing
  out. Signing out and changing the account always replace it. Chats with
  disappearing messages keep their row there without a preview.
- With "Show sender and message preview" off in Settings › Notifications the tile
  shows only the number of unread chats (`glance: false`). The app on the watch
  still shows them.
- Messages removed for you are never sent. Deleted messages, kept copies and
  messages that cannot be decrypted read as on the phone.
- View-once and timed media never leave the phone, neither as a picture nor as a
  file. Pictures are requested by an opaque reference to a chat or message that
  the phone checks again; the watch cannot name an address.
- Receipts follow the phone. In incognito, reading on the watch sends nothing,
  and "Mark as read" sends a private receipt only. Playing a voice message on
  the watch never reports it as played.
- A transcript is only requested by a tap on the watch, with the limits of the
  phone. Opening a chat there never starts one.
- Logs hold the method, the error code, sizes and times.

## Settings

Settings › Watch on the Android phone: on or off, the paired watches with
ChatLoom, what the app lock means for them, and the quick replies.

## Tests

```sh
flutter test test/personal/wear test/personal/outbox_action_test.dart \
  test/utils/app_deep_link_test.dart test/notion/watch_settings_test.dart
cd wear && ./gradlew :app:testDebugUnitTest
```

They run offline on fictional data. The real Data Layer, Play services and a
watch are not covered by them.
