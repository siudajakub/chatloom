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
| `watch_published.dart`, `watch_clock.dart` | What the watches were given last, as digests, and its time, which never goes back |
| `watch_actions.dart` | One tap is one action, also when repeated |
| `watch_account.dart` | Whose chats the watch gets, and the name it knows that account by |
| `watch_protocol.dart`, `watch_transport.dart`, `watch_settings.dart` | Message format, platform channel, settings |

The bridge is installed next to `BackgroundPush`, in a push wake as well as in
the open app, and follows the switch between them. It opens no second engine or
client and starts no sync loop: a request that needs fresh data runs one
catch-up when the app is idle, and nothing keeps the process alive after the
answer. Until a watch has talked to the phone there are no listeners, timers or
reads and no platform calls besides `ready`; on other platforms the bridge does
not exist.

### Publishing and battery

Publishing the inbox can wake the radio and the watch, so a change is only
remembered at first. The phone then looks at its list in memory, at most every
15 seconds, and publishes what the last publication did not have:

| Change | When | Wakes the watch |
|---|---|---|
| What may be seen: hiding, showing again, switching off, sign-out, another account, names on the tile | at once | yes |
| The number of unread chats, or one of the two chats on the tile | at most once a minute | yes |
| Anything else: muted, ephemeral or older chats, times, pins | at most once a minute | no, Play services may take up to 30 minutes |
| Nothing visible | never | no |

- The last state is never dropped. When the process may stop before the minute
  is over (after a push, or when the app leaves the screen) it takes the next
  minute's turn early, once; after that the state goes out without waking the
  watch, and wakes it when its turn comes.
- An inbox without content always wakes the watch, and so does any change within
  a minute after what may be seen has changed: a slow item could take the place
  of one that has not left the phone yet. A list on its way to the watch is
  tried again up to five times.
- When the account changes, the chats of the old one are replaced by an empty
  list first. Those of the new one follow once they are read; if that fails, the
  watch shows no names at all.
- The time of a list (`updatedAt`) never goes back, also not in the next process
  or when the phone's clock is set. The phone stores a time up to five minutes
  ahead, so most lists need no write for it, and gives out chats only once that
  time is stored. A list without chats does not wait for it.
- A change of what may be seen goes ahead of a list that is still being read or
  sent under the old rules; that one is thrown away. Hiding waits for nothing it
  can do without: it goes out with 0 unread chats when the store is slow, and the
  number follows. If it fails it is tried again for as long as the process lives,
  after pauses that grow to ten minutes, and the next process begins with it
  before it reads any chat.
- Digests of the last publication, without names or text, survive the process, so
  a new one does not publish the same again.
- A watch with the app open does not depend on this: it hears about changes and
  asks. Changes of an open chat are reported after half a second, changes of the
  list too, and then at most every two seconds, always with the last one. The
  list, a chat and a renewed subscription carry a revision (`rev`), so that a
  watch that missed an event loads again, and any other one does not.

### Accounts

The watch knows an account by an opaque name: a keyed hash of its Matrix ID with
a random key that stays on this phone. `hello`, `inbox` and the published inbox
carry it, and every request except `hello` and `subscribe` names the account it
is about. If that is not the phone's current account, or nobody is signed in,
the phone does nothing and answers `signed_out`, and the watch deletes what it
has. `signed_out` therefore needs certainty: while an account is still opening,
or cannot be opened, the answer is `not_ready`. A sign-out also reaches a watch
that asks nothing: the published inbox then says `signedOut`.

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
attempt when a merged person's routing has changed since.

In a merged chat the watch sends back the `route` that was on its screen, so a
message goes to the network the user saw, even if the person has written on
another one meanwhile. When that chat is gone or takes no messages the answer is
`not_allowed`, and nothing goes to another network instead. A recording's format
is checked against the same chat. A reply always follows its message.

The answer is `sent` only after the server confirmed the message; an unclear
outcome is `unconfirmed`.

An unsent message deleted on the phone stays deleted: a later repeat is answered
with `cancelled` and sends nothing. This is noted before its bubble goes, apart
from the other actions, for longer than a watch keeps a message. A voice message
is checked against that note again when its turn comes and before the message
goes to the server, so one deleted while a retry was being prepared does not come
back. An action that never started is sent as usual.

A voice message can be a reply like a text: it goes to the chat, network and
thread of the message it answers, or nowhere. The phone cannot convert a
recording, so in a merged chat a message names its format (`voice`) when it is
not the one of the chat, and a recording its network refuses is `unsupported`.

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
  A file that is already being transferred is cut off.
- A message may wait behind others of the same chat, so the rules are checked once
  more when its turn comes, before every request to the server. If they no longer
  allow it, it is not sent, and one the phone already shows in the chat stays
  there with Retry. One already on its way to the server is not taken back.
  Messages written on the phone are not affected.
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
  test/personal/send_permission_test.dart test/utils/app_deep_link_test.dart \
  test/notion/watch_settings_test.dart
(cd wear && ./gradlew :app:testDebugUnitTest)
```

They run offline on fictional data. The real Data Layer, Play services and a
watch are not covered by them.
