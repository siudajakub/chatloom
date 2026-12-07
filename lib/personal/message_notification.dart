// SPDX-License-Identifier: AGPL-3.0-or-later

/// Content and policy of message notifications, independent of the push
/// transport so it can be tested without a device.
///
/// Message text is decrypted on this device only. The gateway and FCM never
/// carry it. Lock-screen redaction relies on `NotificationVisibility.private`:
/// flutter_local_notifications 22 cannot attach a custom public version, so
/// Android shows its own placeholder ("Contents hidden") on secure lock screens
/// when the user hides sensitive content. While the app lock is configured,
/// notifications never carry names or previews at all.
library;

import 'dart:async';

import 'package:chatloom/config/app_config.dart';
import 'package:chatloom/utils/personal_secure_storage.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:matrix/matrix.dart';

const genericNotificationTitle = 'ChatLoom';
const genericNotificationBody = 'Open the app to read your message.';

/// Body of every notification while the app lock is configured.
const lockedNotificationBody = 'Open the app to read';

/// Secure-storage key of the app lock PIN (`lib/widgets/app_lock.dart`).
const appLockStorageKey = 'chat.fluffy.app_lock';

/// Test seam replacing [personalAppLockConfigured].
@visibleForTesting
Future<bool> Function()? debugAppLockConfigured;

/// Whether the app lock (PIN, optionally unlocked with biometrics) is set.
///
/// Read from secure storage on every notification, so it works in the
/// background push isolate (which already reads the database key from the
/// same storage) and follows a PIN change without a restart. Fails closed.
Future<bool> personalAppLockConfigured() {
  final override = debugAppLockConfigured;
  if (override != null) return override();
  if (!PlatformInfos.supportsAppLock) return Future.value(false);
  return appLockPinConfigured(
    () => personalSecureStorage.read(key: appLockStorageKey),
  );
}

/// Same validity rule as the lock screen (`AppLock.isActive`): at least four
/// digits. Unreadable storage counts as locked, so content is never shown by
/// accident.
@visibleForTesting
Future<bool> appLockPinConfigured(Future<String?> Function() read) async {
  try {
    final pin = await read().timeout(const Duration(seconds: 2));
    return pin != null && pin.length >= 4 && int.tryParse(pin) != null;
  } catch (_) {
    return true;
  }
}

/// Generic title used while the app lock is configured.
const messagePublicTitle = 'New message';

/// Separate Android channels so users can tune messages and reminders apart.
abstract final class PersonalNotificationChannels {
  static const messagesId = AppConfig.pushNotificationsChannelId;
  static const legacyMessagesIds = AppConfig.legacyPushNotificationsChannelIds;
  static const messagesName = 'Messages';
  static const messagesDescription = 'New messages in your chats';
  static const remindersId = AppConfig.personalRemindersChannelId;
  static const remindersName = 'Reminders';
  static const remindersDescription = 'Conversation reminders you set';

  /// Bridge bots and other service chats: shown in the shade, no sound and
  /// no pop-up (a reply the user is waiting for uses [messages]).
  static const serviceId = 'chatloom_service';
  static const serviceName = 'Network bots';
  static const serviceDescription =
      'Quiet messages from network bots, such as sign-in prompts';

  /// ChatLoom's own short two-note blip (`res/raw/chatloom_message.ogg`,
  /// made by `scripts/brand/make-notification-sound.py`; kept from resource
  /// shrinking by `res/raw/keep.xml`).
  static const messageSound = RawResourceAndroidNotificationSound(
    'chatloom_message',
  );

  /// One short, crisp buzz (Messenger-like): no delay, 120 ms on.
  static final messageVibration = Int64List.fromList(const [0, 120]);

  static final messages = AndroidNotificationChannel(
    messagesId,
    messagesName,
    description: messagesDescription,
    importance: Importance.high,
    playSound: true,
    sound: messageSound,
    enableVibration: true,
    vibrationPattern: messageVibration,
  );

  /// [messages] carrying over what the user turned down on a [legacy]
  /// message channel: a lower importance (silent, off), no sound or no
  /// vibration. Android only lets the app set these when it creates a
  /// channel, so they are copied before the old channel is deleted.
  static AndroidNotificationChannel messagesFrom(
    AndroidNotificationChannel? legacy,
  ) {
    if (legacy == null) return messages;
    final lowered =
        legacy.importance != Importance.unspecified &&
        legacy.importance.value < messages.importance.value;
    return AndroidNotificationChannel(
      messagesId,
      messagesName,
      description: messagesDescription,
      importance: lowered ? legacy.importance : messages.importance,
      playSound: legacy.playSound,
      sound: legacy.playSound ? messageSound : null,
      enableVibration: legacy.enableVibration,
      vibrationPattern: legacy.enableVibration ? messageVibration : null,
    );
  }

  static const reminders = AndroidNotificationChannel(
    remindersId,
    remindersName,
    description: remindersDescription,
    importance: Importance.high,
  );
  static const service = AndroidNotificationChannel(
    serviceId,
    serviceName,
    description: serviceDescription,
    importance: Importance.low,
    playSound: false,
    enableVibration: false,
  );

  static bool _ensured = false;

  /// Forgets that the channels were ensured in this isolate.
  @visibleForTesting
  static void debugReset() => _ensured = false;

  /// Creates the channels, or renames them in place (Android keeps the
  /// user's importance and sound choices), and migrates the old message
  /// channel: its user-lowered settings move to [messages], then it is
  /// deleted. Retried until it succeeds once per isolate (UI and push
  /// isolate alike); never throws. Idempotent: a missing legacy channel is
  /// simply skipped.
  static Future<void> ensure(FlutterLocalNotificationsPlugin plugin) async {
    if (_ensured) return;
    try {
      final android = plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      if (android == null) return;
      List<AndroidNotificationChannel>? existing;
      try {
        existing = await android.getNotificationChannels();
      } catch (_) {
        // Unknown: create the channels, migrate on the next call.
      }
      final legacy = existing
          ?.where((channel) => legacyMessagesIds.contains(channel.id))
          .toList();
      await android.createNotificationChannel(
        messagesFrom(legacy?.firstOrNull),
      );
      await android.createNotificationChannel(reminders);
      await android.createNotificationChannel(service);
      if (legacy == null) return;
      for (final channel in legacy) {
        await android.deleteNotificationChannel(channelId: channel.id);
      }
      _ensured = true;
    } catch (_) {
      // The channel is also created with these settings by the first show().
    }
  }
}

/// Title and body of one message notification.
class MessageNotificationText {
  final String title;
  final String body;

  /// Sender and preview are shown (MessagingStyle); otherwise generic text.
  final bool detailed;
  const MessageNotificationText(this.title, this.body, {this.detailed = false});
}

/// [preview] is null when the content is unavailable on this device
/// (undecryptable, redacted). Previews off keep the fully generic text;
/// [locked] (app lock configured) shows no sender, chat or preview at all.
MessageNotificationText messageNotificationText({
  required bool previews,
  required String? chatName,
  required String? senderName,
  required String? preview,
  required bool group,
  bool test = false,
  bool locked = false,
}) {
  String mark(String title) => test ? '$title (test)' : title;
  if (locked) {
    return MessageNotificationText(
      mark(messagePublicTitle),
      lockedNotificationBody,
    );
  }
  final chat = chatName?.trim().isNotEmpty == true ? chatName!.trim() : null;
  final sender = senderName?.trim().isNotEmpty == true
      ? senderName!.trim()
      : null;
  if (!previews) {
    return MessageNotificationText(
      mark(genericNotificationTitle),
      genericNotificationBody,
    );
  }
  if (preview == null || preview.trim().isEmpty) {
    return MessageNotificationText(
      mark(chat ?? genericNotificationTitle),
      genericNotificationBody,
    );
  }
  if (group) {
    return MessageNotificationText(
      mark(chat ?? sender ?? genericNotificationTitle),
      sender == null ? preview : '$sender: $preview',
      detailed: true,
    );
  }
  return MessageNotificationText(
    mark(sender ?? chat ?? genericNotificationTitle),
    preview,
    detailed: true,
  );
}

/// Whether this device can show the event's content.
bool notificationContentAvailable(Event event) =>
    !event.redacted &&
    event.type != EventTypes.Encrypted &&
    event.messageType != MessageTypes.BadEncrypted;

/// Builds the MessagingStyle, keeping earlier messages of the same chat
/// notification (oldest first by time, bounded to the newest, without
/// duplicates). Pushes can be handled out of order (concurrent FCM callbacks,
/// a cold start's buffered pushes), so the history is sorted, not appended.
///
/// Android does not return bitmap icons of an active notification, so earlier
/// senders get theirs back from [knownIcons] (by person key).
MessagingStyleInformation messagingStyle({
  required MessageNotificationText text,
  required String? chatName,
  required bool group,
  required String senderName,
  required String senderKey,
  required DateTime timestamp,
  required String preview,
  AndroidIcon<Object>? senderIcon,
  Map<String, AndroidIcon<Object>> knownIcons = const {},
  MessagingStyleInformation? previous,
  int maxMessages = 6,
  bool storyReply = false,
}) {
  final sender = Person(name: senderName, key: senderKey, icon: senderIcon);
  final message = Message(preview, timestamp, sender);
  final history = [
    ...?previous?.messages
        ?.where(
          (m) =>
              !(m.text == message.text &&
                  m.timestamp.millisecondsSinceEpoch ==
                      message.timestamp.millisecondsSinceEpoch) &&
              // A story reply replaces its story card's line.
              !(storyReply && _storyCardLine(m, senderKey, timestamp)),
        )
        .map(
          (m) => _withIcon(
            m,
            m.person?.key == senderKey ? senderIcon : knownIcons[m.person?.key],
          ),
        ),
    message,
  ];
  // Stable: equal timestamps keep their earlier order.
  final indexed = history.indexed.toList()
    ..sort((a, b) {
      final byTime = a.$2.timestamp.compareTo(b.$2.timestamp);
      return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
    });
  history
    ..clear()
    ..addAll(indexed.map((entry) => entry.$2));
  return MessagingStyleInformation(
    const Person(name: 'You'),
    conversationTitle: group ? (chatName ?? text.title) : null,
    groupConversation: group,
    messages: history.length > maxMessages
        ? history.sublist(history.length - maxMessages)
        : history,
  );
}

/// Whether [previous] shows the story card line a story reply from
/// [senderKey] at [timestamp] replaces (the bridge sends the card first,
/// with the same timestamp): the reply's notification then updates the
/// line silently instead of alerting a second time.
bool absorbsStoryCardLine(
  MessagingStyleInformation? previous,
  String senderKey,
  DateTime timestamp,
) =>
    previous?.messages?.any((m) => _storyCardLine(m, senderKey, timestamp)) ??
    false;

bool _storyCardLine(Message m, String senderKey, DateTime timestamp) {
  // Exactly the same moment: another message of the same person a second
  // earlier keeps its line.
  return m.person?.key == senderKey &&
      m.timestamp.millisecondsSinceEpoch == timestamp.millisecondsSinceEpoch;
}

/// Person keys of earlier messages whose icon Android did not return.
Set<String> notificationKeysWithoutIcon(MessagingStyleInformation? style) => {
  for (final m in style?.messages ?? const <Message>[])
    if (m.person?.icon == null && m.person?.key != null) m.person!.key!,
};

Message _withIcon(Message message, AndroidIcon<Object>? icon) {
  final person = message.person;
  if (person == null || person.icon != null || icon == null) return message;
  return Message(
    message.text,
    message.timestamp,
    Person(
      bot: person.bot,
      icon: icon,
      important: person.important,
      key: person.key,
      name: person.name,
      uri: person.uri,
    ),
    dataMimeType: message.dataMimeType,
    dataUri: message.dataUri,
  );
}

/// "3 messages in 2 chats" for the group summary.
String notificationSummaryLine(int messages, int chats) =>
    '$messages ${messages == 1 ? 'message' : 'messages'} in '
    '$chats ${chats == 1 ? 'chat' : 'chats'}';

/// Own read position check for a push event, replacing the SDK's
/// `returnNullIfSeen` heuristic.
///
/// Seen when the fully-read marker or one of the account's own read receipts
/// points at this event, or when a locally known read position is strictly
/// newer than the event. An unknown read position never hides a message.
Future<bool> personalNotificationSeen(
  Event event, {
  Future<Event?> Function(String eventId)? lookup,
}) async {
  final room = event.room;
  final positions = <String>{};
  if (room.fullyRead.isNotEmpty) positions.add(room.fullyRead);
  final receipts = room.receiptState;
  for (final timeline in [receipts.global, receipts.mainThread]) {
    if (timeline == null) continue;
    for (final receipt in [
      timeline.latestOwnReceipt,
      timeline.ownPublic,
      timeline.ownPrivate,
    ]) {
      if (receipt != null) positions.add(receipt.eventId);
    }
  }
  if (positions.contains(event.eventId)) return true;
  final find =
      lookup ?? (String id) => room.client.database.getEventById(id, room);
  for (final position in positions) {
    if (!position.startsWith(r'$')) continue;
    Event? marker;
    try {
      marker = await find(position);
    } catch (_) {
      marker = null;
    }
    if (marker != null && marker.originServerTs.isAfter(event.originServerTs)) {
      return true;
    }
  }
  return false;
}
