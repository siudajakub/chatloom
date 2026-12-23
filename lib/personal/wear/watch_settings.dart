// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:chatloom/config/setting_keys.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// Settings › Watch.
abstract final class WatchSettings {
  static bool get enabled => AppSettings.personalWatchEnabled.value;

  static const defaultQuickReplies = [
    'OK',
    'Yes',
    'No',
    'On my way',
    "Can't talk now",
    'Call you later',
  ];
  static const maxQuickReplies = 12;
  static const maxQuickReplyLength = 80;

  /// The replies offered on the watch, in order. A damaged value falls back
  /// to the defaults; an empty list is the user's choice.
  static List<String> get quickReplies {
    final raw = AppSettings.personalWatchQuickReplies.value;
    if (raw.isEmpty) return defaultQuickReplies;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) return _clean(decoded.whereType<String>());
    } on FormatException {
      // Falls through to the defaults.
    }
    return defaultQuickReplies;
  }

  static Future<void> setQuickReplies(Iterable<String> replies) {
    final clean = _clean(replies);
    return AppSettings.personalWatchQuickReplies.setItem(
      listEquals(clean, defaultQuickReplies) ? '' : jsonEncode(clean),
    );
  }

  static List<String> _clean(Iterable<String> replies) {
    final seen = <String>{};
    for (final reply in replies) {
      final text = reply.trim();
      if (text.isEmpty || text.length > maxQuickReplyLength) continue;
      seen.add(text);
      if (seen.length == maxQuickReplies) break;
    }
    return List.unmodifiable(seen);
  }
}

/// The watches that have talked to this phone, and whether each had a screen
/// lock the last time. Only hashes of the transport's node ids are stored.
///
/// Without a remembered watch the bridge does nothing at all: no listeners,
/// no platform calls.
abstract final class KnownWatches {
  static const _limit = 8;

  /// A watch that has been silent for this long no longer decides what the
  /// published inbox may contain.
  static const _forgetAfter = Duration(days: 60);

  static String _hash(String nodeId) =>
      sha256.convert(utf8.encode(nodeId)).toString().substring(0, 24);

  static Map<String, ({bool secure, int at})> _read() {
    final raw = AppSettings.personalWatchNodes.value;
    if (raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final oldest = DateTime.now().subtract(_forgetAfter);
      return {
        for (final MapEntry(:key, :value) in decoded.entries)
          if (key is String &&
              value is Map &&
              value['at'] is int &&
              (value['at'] as int) > oldest.millisecondsSinceEpoch)
            key: (secure: value['secure'] == true, at: value['at'] as int),
      };
    } on FormatException {
      return {};
    }
  }

  static bool get any => _read().isNotEmpty;

  /// Whether every remembered watch and every one of [connected] is known to
  /// have a screen lock. An unknown watch counts as not secure.
  static bool allSecure(Iterable<String> connected) {
    final known = _read();
    return known.isNotEmpty &&
        known.values.every((node) => node.secure) &&
        connected.every((id) => known.containsKey(_hash(id)));
  }

  /// Whether [nodeId] had a screen lock when it last talked to the phone.
  static bool isSecure(String nodeId) =>
      _read()[_hash(nodeId)]?.secure ?? false;

  /// Remembers [nodeId]. Returns whether that can change what may be
  /// published (a new watch, or its lock was set or removed).
  static Future<bool> remember(String nodeId, {required bool secure}) async {
    final known = _read();
    final key = _hash(nodeId);
    final previous = known[key];
    final now = DateTime.now();
    if (previous != null &&
        previous.secure == secure &&
        now.millisecondsSinceEpoch - previous.at <
            const Duration(hours: 12).inMilliseconds) {
      return false;
    }
    known[key] = (secure: secure, at: now.millisecondsSinceEpoch);
    final newest = known.entries.toList()
      ..sort((a, b) => b.value.at.compareTo(a.value.at));
    await AppSettings.personalWatchNodes.setItem(
      jsonEncode({
        for (final MapEntry(:key, :value) in newest.take(_limit))
          key: {'secure': value.secure, 'at': value.at},
      }),
    );
    return previous?.secure != secure;
  }
}
