// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';

/// The time an inbox for the watch is stamped with (`updatedAt`). The watch
/// drops a published inbox that is older than what it has, so this never goes
/// back: not when the phone's clock does, and not in the next process.
abstract final class WatchClock {
  static int next() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = AppSettings.personalWatchUpdatedAt.value;
    final time = now > last ? now : last + 1;
    // In memory at once; what is stamped does not wait for the disk.
    unawaited(
      AppSettings.personalWatchUpdatedAt
          .setItem(time)
          .catchError((Object _) {}),
    );
    return time;
  }
}
