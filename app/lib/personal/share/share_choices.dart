// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/personal_client.dart';
import 'package:flutter/foundation.dart';

/// What was chosen the last time something was shared to one chat: the
/// chat (network) of a merged person and the HD toggle.
@immutable
class ShareChoice {
  final String? roomId;
  final bool hd;
  final DateTime at;
  const ShareChoice({this.roomId, required this.hd, required this.at});

  Map<String, Object?> toJson() => {
    'room': ?roomId,
    'hd': hd,
    'at': at.millisecondsSinceEpoch,
  };

  static ShareChoice? fromJson(Object? json) {
    if (json is! Map) return null;
    final at = json['at'];
    final room = json['room'];
    return ShareChoice(
      roomId: room is String ? room : null,
      hd: json['hd'] == true,
      at: DateTime.fromMillisecondsSinceEpoch(at is int ? at : 0),
    );
  }

  @override
  String toString() => 'ShareChoice(hd: $hd)';
}

/// The last share choice per chat, device-local in the encrypted private
/// store (never synced, never sent), at most [limit] chats (oldest dropped).
/// One record, read once per run; a storage failure only forgets choices.
class ShareChoices {
  ShareChoices({
    required Future<Map<String, dynamic>?> Function() read,
    required Future<void> Function(Map<String, dynamic> value) write,
    this.limit = 200,
  }) : _read = read,
       _write = write;

  static const recordKey = 'share-choices';

  static final _byClient = Expando<ShareChoices>('share choices');

  static ShareChoices of(PersonalClient personal) =>
      _byClient[personal] ??= ShareChoices(
        read: () => personal.readLocalRecord(recordKey),
        write: (value) => personal.writeLocalRecord(recordKey, value),
      );

  final Future<Map<String, dynamic>?> Function() _read;
  final Future<void> Function(Map<String, dynamic> value) _write;
  final int limit;
  Map<String, ShareChoice>? _choices;
  Future<Map<String, ShareChoice>>? _loading;
  Future<void> _writes = Future.value();

  /// The choice for [entityId] once [load] finished; null before that.
  ShareChoice? cached(String entityId) => _choices?[entityId];

  Future<Map<String, ShareChoice>> load() =>
      _loading ??= _load().then((value) => _choices = value);

  Future<Map<String, ShareChoice>> _load() async {
    try {
      final record = await _read();
      final chats = record?['chats'];
      if (chats is! Map) return {};
      final choices = <String, ShareChoice>{};
      for (final entry in chats.entries) {
        final choice = ShareChoice.fromJson(entry.value);
        if (entry.key is String && choice != null) {
          choices[entry.key as String] = choice;
        }
      }
      return choices;
    } catch (_) {
      return {};
    }
  }

  Future<ShareChoice?> choiceFor(String entityId) async =>
      (await load())[entityId];

  /// Remembers [choice] for [entityId]; writes are serialized.
  Future<void> remember(String entityId, ShareChoice choice) {
    final run = _writes.then((_) async {
      final choices = await load();
      choices[entityId] = choice;
      if (choices.length > limit) {
        final oldest = choices.entries.toList()
          ..sort((a, b) => a.value.at.compareTo(b.value.at));
        for (final entry in oldest.take(choices.length - limit)) {
          choices.remove(entry.key);
        }
      }
      try {
        await _write({
          'v': 1,
          'chats': {
            for (final entry in choices.entries)
              entry.key: entry.value.toJson(),
          },
        });
      } catch (_) {
        // Forgetting a choice is harmless; the share itself goes on.
      }
    });
    _writes = run;
    return run;
  }
}
