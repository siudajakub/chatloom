// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'package:personal_core/personal_core.dart';
import 'store.dart';

/// Content-free problem codes, as in the heartbeat and the gateway ping.
abstract final class WorkerIssues {
  static const bridgeSignedOut = 'bridge_server_signed_out';
  static const bridgeUnreachable = 'bridge_server_unreachable';
  static const syncStalled = 'matrix_sync_stalled';
  static const transcriptsStuck = 'transcripts_stuck';
  static const keyRejected = 'ai_key_rejected';
  static const creditEmpty = 'ai_credit_empty';
  static const remindersStuck = 'reminders_stuck';

  /// Followed by a canonical network id (`whatsapp`).
  static const networkSignedOut = 'network_signed_out:';

  /// Most issues one report carries.
  static const maxReported = 16;
}

typedef WorkerIssue = ({String code, DateTime since});

/// What the worker knows about its own duties: when a problem began and
/// whether it has lasted long enough to be reported.
///
/// Problems in progress are kept in a checkpoint (codes and times only), so
/// a restart in the middle of an outage neither hides nor restarts it. The
/// next observation confirms or clears them.
class WorkerHealth {
  static const checkpointKey = 'health';
  static const queueCheckInterval = Duration(minutes: 1);

  /// A transcript older than this is a problem of that one message.
  static const transcriptAgeLimit = Duration(hours: 24);

  static Duration threshold(String code) => switch (code) {
    WorkerIssues.keyRejected || WorkerIssues.creditEmpty => Duration.zero,
    WorkerIssues.transcriptsStuck ||
    WorkerIssues.remindersStuck => const Duration(minutes: 30),
    _ => const Duration(minutes: 15),
  };

  /// Provider refusals by the failure code each AI job reports.
  static const _refusals = {
    'openai_auth_failed': WorkerIssues.keyRejected,
    'gist_auth_failed': WorkerIssues.keyRejected,
    'summary_auth_failed': WorkerIssues.keyRejected,
    SuggestionErrors.keyRejected: WorkerIssues.keyRejected,
    'openai_payment_required': WorkerIssues.creditEmpty,
    'gist_payment_required': WorkerIssues.creditEmpty,
    'summary_payment_required': WorkerIssues.creditEmpty,
    SuggestionErrors.creditEmpty: WorkerIssues.creditEmpty,
  };

  final WorkerStore store;
  final DateTime Function() clock;

  /// Whether a reminder relay is configured: without one, hints wait by
  /// design.
  bool watchReminders = false;

  final _failing = <String, DateTime>{};

  /// First refusal of an AI provider since its last success.
  final _refused = <String, DateTime>{};
  DateTime _syncedAt;
  DateTime? _transcribedAt;

  /// When each unfinished transcript was first seen waiting.
  Map<String, DateTime> _waiting = {};
  DateTime? _queuesCheckedAt;
  String _saved = '{}';

  /// [localSource]: a local bridge source is configured.
  WorkerHealth(
    this.store, {
    bool localSource = true,
    DateTime Function()? clock,
  }) : clock = clock ?? DateTime.now,
       _syncedAt = (clock ?? DateTime.now)() {
    final stored = store.checkpoint(checkpointKey);
    if (stored == null) return;
    _saved = stored;
    try {
      for (final entry in (jsonDecode(stored) as Map).entries) {
        final since = DateTime.fromMillisecondsSinceEpoch(
          (entry.value as int) * 1000,
          isUtc: true,
        );
        if (!since.isAfter(_syncedAt)) _failing[entry.key as String] = since;
      }
    } catch (_) {
      _failing.clear();
    }
    if (!localSource) sourceAnswered();
  }

  void syncSucceeded() {
    _syncedAt = clock();
    _failing.remove(WorkerIssues.syncStalled);
  }

  void sourceAnswered() => _failing
    ..remove(WorkerIssues.bridgeSignedOut)
    ..remove(WorkerIssues.bridgeUnreachable);

  /// The local bridge source failed. One outage may show both ways, so the
  /// latest answer names it and the first one dates it.
  void sourceFailed({required bool signedOut}) {
    final since =
        _failing.remove(WorkerIssues.bridgeSignedOut) ??
        _failing.remove(WorkerIssues.bridgeUnreachable) ??
        clock();
    _failing[signedOut
            ? WorkerIssues.bridgeSignedOut
            : WorkerIssues.bridgeUnreachable] =
        since;
  }

  void transcriptFinished() {
    _transcribedAt = clock();
    _failing.remove(WorkerIssues.transcriptsStuck);
  }

  /// The outcome of one AI request: null after a success, otherwise its
  /// failure code. Only two refusals in a row count; other failures (busy,
  /// offline) say nothing about the key or the credit.
  void provider(String? failure) {
    if (failure == null) {
      _refused.clear();
      _failing
        ..remove(WorkerIssues.keyRejected)
        ..remove(WorkerIssues.creditEmpty);
      return;
    }
    final code = _refusals[failure];
    if (code == null) return;
    final first = _refused[code];
    if (first == null) {
      _refused[code] = clock();
    } else {
      _failing.putIfAbsent(code, () => first);
    }
  }

  /// The bridges' login states: networks signed out since a time, and those
  /// not known at the moment (their last state stands).
  void networks(
    Map<String, DateTime> signedOut, {
    Set<String> unknown = const {},
  }) {
    const prefix = WorkerIssues.networkSignedOut;
    _failing.removeWhere((code, _) {
      if (!code.startsWith(prefix)) return false;
      final network = code.substring(prefix.length);
      return !signedOut.containsKey(network) && !unknown.contains(network);
    });
    signedOut.forEach(
      (network, since) => _failing.putIfAbsent('$prefix$network', () => since),
    );
  }

  /// The problems that lasted long enough, by code.
  List<WorkerIssue> issues() {
    final now = clock();
    if (now.difference(_syncedAt) >= const Duration(minutes: 2)) {
      _failing.putIfAbsent(WorkerIssues.syncStalled, () => _syncedAt);
    }
    final checked = _queuesCheckedAt;
    if (checked == null || now.difference(checked) >= queueCheckInterval) {
      _queuesCheckedAt = now;
      _checkTranscripts(now);
      _checkReminders();
    }
    _save();
    final codes = _failing.keys.toList()..sort();
    return [
      for (final code in codes)
        if (now.difference(_failing[code]!) >= threshold(code))
          (code: code, since: _failing[code]!),
    ].take(WorkerIssues.maxReported).toList();
  }

  /// The queue is stuck when its oldest job waits while none finishes. Jobs
  /// waiting for room keys may wait for hours and are left out.
  void _checkTranscripts(DateTime now) {
    final waiting = <String, DateTime>{};
    DateTime? oldest;
    for (final job in store.jobsWhere('transcript', [
      'queued',
      'processing',
      'waitingSync',
    ])) {
      final created = DateTime.tryParse(job['createdAt'] as String? ?? '');
      // Jobs from before 2026-10-19 carry no date. A few of them wait forever
      // for a source that is gone and say nothing about the queue.
      if (created == null || now.difference(created) > transcriptAgeLimit) {
        continue;
      }
      final id = job['id'] as String;
      var since = waiting[id] = _waiting[id] ?? now;
      final finished = _transcribedAt;
      if (finished != null && since.isBefore(finished)) {
        // Others went through after it: only its own source is gone.
        if (job['state'] == 'waitingSync') continue;
        since = finished;
      }
      if (oldest == null || since.isBefore(oldest)) oldest = since;
    }
    _waiting = waiting;
    final since = oldest;
    if (since == null) {
      _failing.remove(WorkerIssues.transcriptsStuck);
    } else {
      _failing.putIfAbsent(WorkerIssues.transcriptsStuck, () => since);
    }
  }

  void _checkReminders() {
    final hints = watchReminders ? store.reminderHints : const [];
    final since = hints.isEmpty
        ? null
        : DateTime.tryParse(hints.first['emittedAt'] as String? ?? '');
    if (since == null) {
      _failing.remove(WorkerIssues.remindersStuck);
    } else {
      _failing[WorkerIssues.remindersStuck] = since;
    }
  }

  /// AI refusals are left out: a restart is how a new key gets in.
  void _save() {
    final codes = _failing.keys.toList()..sort();
    final value = jsonEncode({
      for (final code in codes)
        if (!_refusals.containsValue(code))
          code: _failing[code]!.millisecondsSinceEpoch ~/ 1000,
    });
    if (value == _saved) return;
    store.setCheckpoint(checkpointKey, value);
    _saved = value;
  }
}
