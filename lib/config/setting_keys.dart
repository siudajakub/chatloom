// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';

import 'package:async/async.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix_api_lite/utils/logs.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum AppSettings<T> {
  textMessageMaxLength<int>('textMessageMaxLength', 16384),

  /// Max lines for unselected HTML/text bubbles; 0 = unlimited (no fade).
  messagePreviewMaxLines<int>('chat.fluffy.message_preview_max_lines', 50),

  /// Voice note effects, off by default like Telegram (2026-10-31): the
  /// platform's call-tuned gain control and noise suppressor pump and thin
  /// out a close voice. Defaults are read at use and never written, so
  /// installs that never changed them follow the new default while an
  /// explicit choice is kept.
  audioRecordingAutoGain<bool>('audioRecordingAutoGain', false),
  audioRecordingEchoCancel<bool>('audioRecordingEchoCancel', false),
  audioRecordingNoiseSuppress<bool>('audioRecordingNoiseSuppress', false),
  showNoGoogle<bool>('chat.fluffy.show_no_google', false),
  unifiedPushRegistered<bool>('chat.fluffy.unifiedpush.registered', false),
  unifiedPushEndpoint<String>('chat.fluffy.unifiedpush.endpoint', ''),
  // Empty: the gateway set at build time (CHATLOOM_PUSH_GATEWAY), if any.
  pushNotificationsGatewayUrl<String>('pushNotificationsGatewayUrl', ''),
  pushNotificationsPusherFormat<String>(
    'pushNotificationsPusherFormat',
    'event_id_only',
  ),
  renderHtml<bool>('chat.fluffy.renderHtml', true),
  hideRedactedEvents<bool>('chat.fluffy.hideRedactedEvents', false),

  /// "Keep deleted messages" (2026-10-31): a device-local copy of a
  /// message taken just before a deletion syncs (`KeptMessages`). On by
  /// default, so that every deleted message's content stays visible
  /// (2026-12-13); the three below only apply while it is on.
  keepDeletedMessages<bool>('pl.personal.chat.keep_deleted', true),

  /// Keep messages another person (or a network admin) deleted.
  keepDeletedByOthers<bool>('pl.personal.chat.keep_deleted.others', true),

  /// Keep messages the user deleted (here or in a network's own app); on
  /// by default since 2026-12-13 ("You deleted this" with the content).
  keepDeletedOwn<bool>('pl.personal.chat.keep_deleted.own', true),

  /// Keep view-once and disappearing messages: an explicit opt-in that
  /// overrides the default of never keeping them.
  keepDeletedDisappearing<bool>(
    'pl.personal.chat.keep_deleted.disappearing',
    false,
  ),
  hideUnknownEvents<bool>('chat.fluffy.hideUnknownEvents', true),
  autoplayImages<bool>('chat.fluffy.autoplay_images', true),

  /// Telegram's emoji → sticker suggestions above the composer when the
  /// message is a single emoji. Settings › Stickers.
  stickerSuggestions<bool>('pl.personal.stickers.suggest_by_emoji', true),
  personalIncognito<bool>('pl.personal.incognito', true),

  /// Accent preset of the colour system (`NotionAccent.name`). Read by
  /// `ThemeController`, which rebuilds the theme live when it changes.
  appearanceAccent<String>('pl.personal.appearance.accent', 'blue'),

  /// Colour intensity (`NotionIntensity.name`): muted, balanced or vivid.
  appearanceIntensity<String>('pl.personal.appearance.intensity', 'balanced'),

  /// Local inbox, conversation layout and motion preferences (JSON).
  appearanceDisplay<String>('pl.personal.appearance.display', '{}'),

  /// A custom accent colour as `#RRGGBB`; empty uses the accent preset.
  appearanceCustomAccent<String>('pl.personal.appearance.custom_accent', ''),

  /// Show the bridge's preview card under messages with links.
  showLinkPreviews<bool>('pl.personal.chat.link_previews', true),

  /// The long-press reaction bar as a JSON list of emoji; empty uses
  /// `NotionReactions.defaults`. Networks with a fixed reaction set still
  /// keep only what they allow.
  quickReactions<String>('pl.personal.chat.quick_reactions', ''),

  /// Prefetch voice notes and round videos (ciphertext into the encrypted
  /// media cache) as soon as a chat is open, so playback starts instantly.
  personalAutoDownloadVoiceRounds<bool>(
    'pl.personal.media.auto_download_voice_rounds',
    true,
  ),
  personalAutoDownloadWifiOnly<bool>(
    'pl.personal.media.auto_download_wifi_only',
    true,
  ),

  /// Prefer previews over large original images until explicitly opened.
  /// Defaults are read, never migrated over an explicit stored preference.
  personalDataSaver<bool>('pl.personal.media.data_saver', true),

  /// "Standard" quality in the send preview means Economy
  /// (`MediaProfile.economy`): photos up to 1280 px, video up to 480p.
  personalSmallerMedia<bool>('pl.personal.media.smaller_sends', false),

  /// Voice note capture: platform voice-communication path (AEC + NS + AGC).
  personalVoiceIsolation<bool>('pl.personal.voice.isolation', false),

  /// Voice note capture: higher bitrate (Opus 96 kbps / AAC 128 kbps).
  personalVoiceHighQuality<bool>('pl.personal.voice.high_quality', false),

  /// Voice note capture (Android): record from a connected Bluetooth
  /// headset's call microphone (SCO, 8–16 kHz). Off like Telegram's "record
  /// via Bluetooth": the phone's microphone is used.
  personalVoiceBluetoothMic<bool>('pl.personal.voice.bluetooth_mic', false),

  /// Voice note playback speed, remembered across notes (Telegram).
  personalVoicePlaybackSpeed<double>('pl.personal.voice.playback_speed', 1.25),

  /// The full-screen players show a finished transcript in time with
  /// playback (Apple Music lyrics); the toggle is remembered here.
  personalMediaTranscriptVisible<bool>(
    'pl.personal.media.transcript_visible',
    true,
  ),
  personalRoundHighQuality<bool>('pl.personal.round.high_quality', false),
  personalRoundStabilization<bool>('pl.personal.round.stabilization', true),

  /// Round video capture: voice-communication microphone path. Off by
  /// default (2026-10-31): rounds use the plain microphone like Telegram.
  personalRoundNoiseReduction<bool>('pl.personal.round.noise_reduction', false),

  /// Show sender and message preview (decrypted on this device only) in
  /// message notifications. Hidden while the app lock is set; on the lock
  /// screen Android hides it only with "hide sensitive content".
  personalNotificationPreviews<bool>(
    'pl.personal.notifications.previews',
    true,
  ),

  /// Alerts about problems (Settings › Notifications): the phone's own check
  /// of the server (`OutageAlerts`). Handed to Android by the app.
  personalOutageAlerts<bool>('pl.personal.outage.alerts', true),

  /// ChatLoom on the watch (Settings › Watch). On by default: without a
  /// watch that has the app nothing runs.
  ///
  /// `WearBridge.isEnabled` (Android) reads the same key and default
  /// natively: change them only together.
  personalWatchEnabled<bool>('pl.personal.watch.enabled', true),

  /// Quick replies offered on the watch, a JSON list; empty means the
  /// defaults (`WatchSettings.quickReplies`).
  personalWatchQuickReplies<String>('pl.personal.watch.quick_replies', ''),

  /// Watches that have talked to this phone and whether each has a screen
  /// lock: hashed ids and times only (`KnownWatches`).
  personalWatchNodes<String>('pl.personal.watch.nodes', ''),

  /// Random key of the account name a watch gets instead of the Matrix ID
  /// (`WatchAccount`). It never leaves the phone.
  personalWatchAccountKey<String>('pl.personal.watch.account_key', ''),

  /// That name of the account a watch was last greeted with.
  personalWatchAccount<String>('pl.personal.watch.account', ''),

  /// Digests of the inbox last published for the watch (`WatchPublished`):
  /// no names, no text.
  personalWatchPublished<String>('pl.personal.watch.published', ''),

  /// No watch was given an inbox with chats of a later time (`WatchClock`).
  personalWatchUpdatedAt<int>('pl.personal.watch.updated_at', 0),

  /// Inbox encryption notice dismissed until its issues change: an account
  /// hash and issue signatures (see `E2eeNoticeDismissal`), no ids.
  personalE2eeNoticeDismissed<String>('pl.personal.e2ee_notice.dismissed', ''),

  /// Settings › Advanced › Developer options: shows logs, the app
  /// configuration, manual push setup, key details and "Message info".
  /// Read only through `DeveloperOptions` (lib/personal/developer_options.dart).
  personalDeveloperOptions<bool>('pl.personal.developer_options', false),
  sendTypingNotifications<bool>('chat.fluffy.send_typing_notifications', true),
  sendPublicReadReceipts<bool>('chat.fluffy.send_public_read_receipts', true),
  swipeRightToLeftToReply<bool>('chat.fluffy.swipeRightToLeftToReply', true),
  sendOnEnter<bool>('chat.fluffy.send_on_enter', false),
  shareKeysWith<String>('chat.fluffy.share_keys_with_2', 'all'),
  displayChatDetailsColumn('chat.fluffy.display_chat_details_column', false),
  // AppConfig-mirrored settings
  applicationName<String>('chat.fluffy.application_name', 'ChatLoom'),
  defaultHomeserver<String>(
    'chat.fluffy.default_homeserver',
    'matrix.beeper.com',
  ),
  emojiSuggestionLocale<String>('emoji_suggestion_locale', ''),
  enableSoftLogout<bool>('chat.fluffy.enable_soft_logout', true),
  enableMatrixNativeOIDC<bool>('chat.fluffy.enable_matrix_native_oidc', true),
  presetHomeserver<String>('chat.fluffy.preset_homeserver', ''),
  welcomeText<String>('chat.fluffy.welcome_text', ''),
  // OIDC client registration metadata (RFC 7591). Empty optional URLs are
  // omitted from the registration request.
  website<String>(
    'chat.fluffy.website_url',
    'https://github.com/siudajakub/chatloom',
  ),
  logoUrl<String>('chat.fluffy.logo_url', ''),
  privacyPolicy<String>('chat.fluffy.privacy_policy_url', ''),
  tos<String>('chat.fluffy.tos_url', ''),
  sendTimelineEventTimeout<int>('chat.fluffy.send_timeline_event_timeout', 15),
  webNotificationSound<bool>('chat.fluffy.web_notification_sound', true),
  chatFilter<String>('chat.fluffy.chat_filter', 'allChats'),
  showThumbnailsInTimeline<bool>('chat.fluffy.showThumbnailsInTimeline', true),

  /// Double tap reacts with the network's first quick reaction (on by
  /// default, like Messenger/Instagram/Telegram).
  doubleTapToReact<bool>('chat.fluffy.double_tap_to_react', true),

  /// An emoji the user picked for double tap; empty means automatic: the
  /// network's first quick reaction, a heart wherever it has one.
  doubleTapReaction<String>('chat.fluffy.double_tap_reaction', ''),

  /// "Remind me · Fri 14:00" under a message that names a time, found on this
  /// device. Settings › Chats › "Suggest reminders".
  suggestReminders<bool>('pl.personal.chat.suggest_reminders', true),

  /// When it was last turned on (ms): a chat's "Don't suggest in this chat"
  /// from before that no longer counts.
  suggestRemindersSince<int>('pl.personal.chat.suggest_reminders_since', 0),

  /// Inbox row swipes: left moves unread chats down or archives read chats,
  /// right marks read or unread. Settings › Chats › "Swipe chats in the list".
  inboxSwipeActions<bool>('pl.personal.inbox.swipe_actions', true),

  /// What a swipe towards the start (left) and the end (right) does:
  /// `InboxSwipeChoice.name` (archive, read, pin, moveDown, none).
  inboxSwipeLeft<String>('pl.personal.inbox.swipe_left', 'archive'),
  inboxSwipeRight<String>('pl.personal.inbox.swipe_right', 'read'),

  /// Chat header line "online" / "last seen …" from received Matrix
  /// presence. Display only: it never changes what this device sends.
  /// Settings › Privacy & security › "Show activity status".
  personalShowPresence<bool>('pl.personal.chat.show_presence', true),
  benchmarksInLogs<bool>('chat.fluffy.benchmarks_in_logs', false);

  final String key;
  final T _defaultValue;

  const AppSettings(this.key, this._defaultValue);

  static SharedPreferences get store => _store!;
  static SharedPreferences? _store;

  static Map<String, Object?>? _platformConfiguration;

  T get defaultValue {
    final platformConfig = _platformConfiguration?[name];
    if (platformConfig is T) return platformConfig;
    return _defaultValue;
  }

  /// Keys that record this device's push registration and what its watches
  /// were given, not a preference: [resetPreferences] keeps them so the
  /// registration stays consistent and an app lock set later still hides
  /// the chats on a watch.
  static const deviceStateSettings = {
    unifiedPushRegistered,
    unifiedPushEndpoint,
    pushNotificationsGatewayUrl,
    pushNotificationsPusherFormat,
    personalWatchNodes,
    personalWatchAccountKey,
    personalWatchAccount,
    personalWatchPublished,
    personalWatchUpdatedAt,
  };

  /// Restores every app preference to its default. It never clears the
  /// whole store: the account registry, push registration and other
  /// non-setting entries are kept.
  static Future<void> resetPreferences() async {
    final store = AppSettings.store;
    for (final setting in values) {
      if (deviceStateSettings.contains(setting)) continue;
      await store.remove(setting.key);
    }
    // The platform default that [init] writes on first start.
    await store.setBool(AppSettings.sendOnEnter.key, !PlatformInfos.isMobile);
  }

  static Future<SharedPreferences> init({bool loadWebConfigFile = true}) async {
    if (AppSettings._store != null) return AppSettings.store;

    final store = AppSettings._store = await SharedPreferences.getInstance();

    if (store.getBool(AppSettings.sendOnEnter.key) == null) {
      await store.setBool(AppSettings.sendOnEnter.key, !PlatformInfos.isMobile);
    }

    // Web builds may preset settings from a config.json next to the app.
    if (kIsWeb && loadWebConfigFile) {
      try {
        final configJsonString = utf8.decode(
          (await http.get(Uri.parse('config.json'))).bodyBytes,
        );
        _platformConfiguration =
            json.decode(configJsonString) as Map<String, Object?>;
      } on FormatException catch (_) {
        Logs().v('[ConfigLoader] config.json not found');
      } catch (e) {
        Logs().v('[ConfigLoader] config.json not found', e);
      }
    }

    return store;
  }
}

extension AppSettingsBoolNExtension on AppSettings<bool?> {
  bool? get value {
    final value = Result(() => AppSettings.store.getBool(key));
    final error = value.asError;
    if (error != null) {
      Logs().e(
        'Unable to fetch $key from storage. Removing entry...',
        error.error,
        error.stackTrace,
      );
    }
    return value.asValue?.value;
  }

  Future<void> setItem(bool value) => AppSettings.store.setBool(key, value);
}

extension AppSettingsBoolExtension on AppSettings<bool> {
  bool get value {
    final value = Result(() => AppSettings.store.getBool(key));
    final error = value.asError;
    if (error != null) {
      Logs().e(
        'Unable to fetch $key from storage. Removing entry...',
        error.error,
        error.stackTrace,
      );
    }
    return value.asValue?.value ?? defaultValue;
  }

  Future<void> setItem(bool value) => AppSettings.store.setBool(key, value);
}

extension AppSettingsStringExtension on AppSettings<String> {
  String get value {
    final value = Result(() => AppSettings.store.getString(key));
    final error = value.asError;
    if (error != null) {
      Logs().e(
        'Unable to fetch $key from storage. Removing entry...',
        error.error,
        error.stackTrace,
      );
    }
    return value.asValue?.value ?? defaultValue;
  }

  Future<void> setItem(String value) => AppSettings.store.setString(key, value);
}

extension AppSettingsIntExtension on AppSettings<int> {
  int get value {
    final value = Result(() => AppSettings.store.getInt(key));
    final error = value.asError;
    if (error != null) {
      Logs().e(
        'Unable to fetch $key from storage. Removing entry...',
        error.error,
        error.stackTrace,
      );
    }
    return value.asValue?.value ?? defaultValue;
  }

  Future<void> setItem(int value) => AppSettings.store.setInt(key, value);
}

extension AppSettingsDoubleExtension on AppSettings<double> {
  double get value {
    final value = Result(() => AppSettings.store.getDouble(key));
    final error = value.asError;
    if (error != null) {
      Logs().e(
        'Unable to fetch $key from storage. Removing entry...',
        error.error,
        error.stackTrace,
      );
    }
    return value.asValue?.value ?? defaultValue;
  }

  Future<void> setItem(double value) => AppSettings.store.setDouble(key, value);
}
