// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/wear/watch_chats.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// What the watches were given: the inbox published last, as digests under
/// the phone's own key. It is kept across processes, because most of them
/// start only to find out that nothing has changed; without names or text.
@immutable
class WatchPublished {
  const WatchPublished._({
    required this.account,
    required this.signedOut,
    required this.hidden,
    required this.glance,
    required this.surface,
    required this.content,
  });

  /// Whose chats they are; null when nobody is signed in, or when that was
  /// not known yet.
  final String? account;

  /// The watch was told that nobody is signed in: it deletes the account.
  final bool signedOut;

  /// Without names and text at all, or ([glance] false) none on the tile.
  final bool hidden, glance;

  /// Stands for what the tile and the complication show.
  final String surface;

  /// Stands for everything but the time.
  final String content;

  /// [head] is the inbox without its chats (`WatchRequests.inboxHead`).
  factory WatchPublished.of(
    Map<String, Object?> head, {
    List<WatchRow> rows = const [],
    bool hasMore = false,
  }) {
    final glance = head['glance'] != false;
    return WatchPublished._(
      account: head['account'] as String?,
      signedOut: head['signedOut'] == true,
      hidden: head['hidden'] == true,
      glance: glance,
      surface: _digest([head['unread'], if (glance) ..._drawn(rows)]),
      content: _digest([
        {...head}..remove('updatedAt'),
        for (final row in rows) [row.json, row.deleted?.eventId],
        hasMore,
      ]),
    );
  }

  /// The chats the tile draws, and what it draws of them: `Inbox.recentChats`
  /// and `drawn` of the watch app. The time is not on the tile.
  static Iterable<Object?> _drawn(List<WatchRow> rows) {
    final recent = [
      for (final row in rows)
        if (row.json['muted'] != true && row.json['ephemeral'] != true) row,
    ];
    mergeSort(
      recent,
      compare: (a, b) => (b.json['ts']! as int).compareTo(a.json['ts']! as int),
    );
    return [
      for (final row in recent.take(2)) ...[
        for (final key in const [
          'id',
          'title',
          'avatar',
          'unread',
          'markedUnread',
          'previewSender',
          'preview',
        ])
          row.json[key],
        row.deleted?.eventId,
      ],
    ];
  }

  static String _digest(List<Object?> parts) => Hmac(
    sha256,
    utf8.encode(AppSettings.personalWatchAccountKey.value),
  ).convert(utf8.encode(jsonEncode(parts))).toString().substring(0, 32);

  /// Whether both belong to the same account and show as much of it.
  bool sameRules(WatchPublished other) =>
      account == other.account &&
      signedOut == other.signedOut &&
      hidden == other.hidden &&
      glance == other.glance;

  /// This one, while the tile was last updated with [earlier].
  WatchPublished withSurfaceOf(WatchPublished earlier) => WatchPublished._(
    account: account,
    signedOut: signedOut,
    hidden: hidden,
    glance: glance,
    surface: earlier.surface,
    content: content,
  );

  /// What an earlier process published. Null when that is not certain.
  static WatchPublished? stored() {
    final raw = AppSettings.personalWatchPublished.value;
    if (raw.isEmpty) return null;
    try {
      if (jsonDecode(raw) case {
        'account': final String? account,
        'signedOut': final bool signedOut,
        'hidden': final bool hidden,
        'glance': final bool glance,
        'surface': final String surface,
        'content': final String content,
      }) {
        return WatchPublished._(
          account: account,
          signedOut: signedOut,
          hidden: hidden,
          glance: glance,
          surface: surface,
          content: content,
        );
      }
    } on FormatException {
      // As good as nothing.
    }
    return null;
  }

  Future<void> store() => AppSettings.personalWatchPublished.setItem(
    jsonEncode({
      'account': account,
      'signedOut': signedOut,
      'hidden': hidden,
      'glance': glance,
      'surface': surface,
      'content': content,
    }),
  );

  /// From now on nobody knows what the watches have: should this process
  /// end, the next one publishes whatever is right then.
  static Future<void> forget() async {
    if (AppSettings.personalWatchPublished.value.isEmpty) return;
    await AppSettings.personalWatchPublished.setItem('');
  }
}
