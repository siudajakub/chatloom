// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';

/// The channel uses the synced room draft. Thread drafts live in memory
/// for the lifetime of the room in this client session.
class ChatThreadDrafts {
  static final _rooms = Expando<Map<String, TextEditingValue>>();

  TextEditingValue channel = TextEditingValue.empty;

  TextEditingValue read(Room room, String? thread) => thread == null
      ? channel
      : _rooms[room]?[thread] ?? TextEditingValue.empty;

  void write(Room room, String? thread, TextEditingValue value) {
    final draft = value.copyWith(composing: TextRange.empty);
    if (thread == null) {
      channel = draft;
    } else {
      final threads = _rooms[room] ??= {};
      if (draft.text.isEmpty) {
        threads.remove(thread);
      } else {
        threads[thread] = draft;
      }
    }
  }
}
