// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:math';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';

/// The time an inbox for the watch is stamped with (`updatedAt`). The watch
/// drops a published inbox that is older than what it has, so this never goes
/// back: not when the phone's clock does, and not in the next process.
///
/// The next process begins after the stored time. That one is a little ahead,
/// so that most lists need no write of their own.
class WatchClock {
  WatchClock(this._write);

  /// How far ahead of the phone's clock the stored time is, and so how far a
  /// new process may begin ahead of it, however often one starts. The watch
  /// takes ten minutes for a wrong clock.
  static const ahead = Duration(minutes: 5);

  /// Stores a time; false when that failed.
  final Future<bool> Function(int time) _write;

  late int _last = AppSettings.personalWatchUpdatedAt.value;
  // Not from [_last]: that one has already moved when this is first read.
  late int _stored = AppSettings.personalWatchUpdatedAt.value;
  Future<void>? _storing;

  /// The next time, for an inbox without chats: that one waits for no store.
  /// Should a later process begin before it all the same, the watch stays
  /// without chats until it asks for them.
  int next() {
    _last = max(DateTime.now().millisecondsSinceEpoch, _last + 1);
    if (_last > _stored) _store().ignore();
    return _last;
  }

  /// The next time, once no later process can use an earlier one: with chats
  /// that a watch already has under it, it would ignore the list that hides
  /// them. Throws `not_ready` when it cannot be stored.
  Future<int> nextStored() async {
    final time = next();
    while (time > _stored) {
      await _store();
    }
    return time;
  }

  Future<void> _store() => _storing ??= _storeAhead().whenComplete(() {
    _storing = null;
  });

  Future<void> _storeAhead() async {
    final time = max(_last, DateTime.now().add(ahead).millisecondsSinceEpoch);
    var written = false;
    try {
      written = await _write(time);
    } catch (_) {
      // As good as not written.
    }
    if (!written) throw WatchError.notReady;
    _stored = time;
  }
}
