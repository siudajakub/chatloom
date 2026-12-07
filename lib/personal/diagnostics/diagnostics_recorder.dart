// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/diagnostics/diagnostics_record.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_store.dart';

/// Buffers validated records in memory and appends them to a
/// [DiagnosticsStore]: every [flushAfter] (a one-shot timer, armed only
/// while records wait), at [flushAt] records, and whenever [flush] is
/// called (background, end of a push wake, before an upload). One queued
/// writer; I/O errors are swallowed. While [enabled] is off nothing is
/// buffered, timed or written.
class DiagnosticsRecorder {
  DiagnosticsRecorder({
    required this.store,
    DateTime Function()? clock,
    bool enabled = true,
    this.flushAfter = const Duration(seconds: 30),
    this.flushAt = 50,
    this.maxBuffered = 1000,
  }) : _clock = clock ?? DateTime.now,
       _enabled = enabled;

  final DiagnosticsStore store;
  final DateTime Function() _clock;
  final Duration flushAfter;
  final int flushAt;

  /// Records held while writes keep failing; older ones are dropped.
  final int maxBuffered;

  bool _enabled;
  final _buffer = <Map<String, Object>>[];
  Timer? _timer;
  Future<void> _queue = Future<void>.value();

  /// Records refused by validation (never written).
  int invalid = 0;

  /// Records lost to a full buffer or a failed write.
  int lost = 0;

  bool get enabled => _enabled;
  set enabled(bool on) {
    _enabled = on;
    if (!on) {
      _timer?.cancel();
      _timer = null;
      _buffer.clear();
    }
  }

  int get buffered => _buffer.length;
  DateTime now() => _clock();

  void add(String kind, Map<String, Object?> values) {
    if (!_enabled) return;
    final record = diagnosticsRecord(kind, values, _clock());
    if (record == null) {
      invalid++;
      return;
    }
    addRecord(record);
  }

  /// Adds an already validated record.
  void addRecord(Map<String, Object> record) {
    if (!_enabled) return;
    _buffer.add(record);
    if (_buffer.length > maxBuffered) {
      _buffer.removeAt(0);
      lost++;
    }
    if (_buffer.length >= flushAt) {
      unawaited(flush());
    } else {
      _timer ??= Timer(flushAfter, () {
        _timer = null;
        unawaited(flush());
      });
    }
  }

  /// Writes everything buffered so far; completes when it is on disk (or
  /// the write failed). Never throws.
  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    final next = _queue.then((_) => _write());
    _queue = next.catchError((Object _) {});
    return _queue;
  }

  Future<void> _write() async {
    if (_buffer.isEmpty || !_enabled) return;
    final batch = List.of(_buffer);
    _buffer.clear();
    try {
      await store.append(batch);
    } catch (_) {
      // Keep them for the next flush, bounded.
      _buffer.insertAll(0, batch);
      while (_buffer.length > maxBuffered) {
        _buffer.removeAt(0);
        lost++;
      }
    }
  }

  /// Runs [action] after pending writes, in the same queue (clear, read).
  Future<T?> serial<T>(Future<T> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result.then<T?>((value) => value, onError: (Object _) => null);
  }

  /// Drops the buffer and every file.
  Future<void> clear() {
    _timer?.cancel();
    _timer = null;
    _buffer.clear();
    return serial(store.clear);
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
