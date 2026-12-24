// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:personal_worker/src/health.dart';
import 'package:personal_worker/src/store.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  final start = DateTime.utc(2026, 12, 24, 12);
  late DateTime now;
  late WorkerStore store;
  late WorkerHealth health;

  WorkerHealth build({bool localSource = true}) =>
      WorkerHealth(store, localSource: localSource, clock: () => now);
  void pass(Duration time) => now = now.add(time);
  List<String> codes() => [for (final issue in health.issues()) issue.code];

  setUp(() {
    now = start;
    store = WorkerStore(sqlite3.openInMemory());
    health = build();
  });
  tearDown(() => store.close());

  /// Lets time pass while the worker's own sync works.
  void passSynced(Duration time) {
    pass(time);
    health.syncSucceeded();
  }

  void transcript(
    String id, {
    String state = 'queued',
    DateTime? createdAt,
    bool dated = true,
  }) =>
      store.saveJob({
        'id': id,
        'kind': 'transcript',
        'state': state,
        'revision': 1,
        if (dated) 'createdAt': (createdAt ?? start).toIso8601String(),
      });

  test('a sync that stopped is reported after 15 minutes', () {
    health.syncSucceeded();
    pass(const Duration(minutes: 14, seconds: 59));
    expect(codes(), isEmpty);
    pass(const Duration(seconds: 1));
    expect(health.issues(), [(code: 'matrix_sync_stalled', since: start)]);
    health.syncSucceeded();
    expect(codes(), isEmpty);
  });

  test('a signed-out bridge server keeps the start of the outage', () {
    health.sourceFailed(signedOut: false);
    passSynced(const Duration(minutes: 10));
    health.sourceFailed(signedOut: true);
    expect(codes(), isEmpty);
    passSynced(const Duration(minutes: 5));
    health.sourceFailed(signedOut: true);
    expect(health.issues(), [
      (code: 'bridge_server_signed_out', since: start),
    ]);
    health.sourceAnswered();
    expect(codes(), isEmpty);
  });

  test('two refusals in a row, not one, blame the key or the credit', () {
    health.provider('openai_auth_failed');
    health.provider(null);
    health.provider('summary_auth_failed');
    expect(codes(), isEmpty);
    // Busy or offline says nothing either way.
    health.provider('openai_unavailable');
    pass(const Duration(minutes: 1));
    health.provider('suggest_key_rejected');
    expect(health.issues(), [(code: 'ai_key_rejected', since: start)]);
    health.provider('gist_payment_required');
    health.provider('openai_payment_required');
    expect(codes(), ['ai_credit_empty', 'ai_key_rejected']);
    health.provider(null);
    expect(codes(), isEmpty);
  });

  test('waiting transcripts are reported after 30 minutes', () {
    transcript('a');
    expect(codes(), isEmpty);
    passSynced(const Duration(minutes: 30));
    expect(health.issues(), [(code: 'transcripts_stuck', since: start)]);
    transcript('a', state: 'done');
    health.transcriptFinished();
    expect(codes(), isEmpty);
  });

  test('jobs waiting for keys, old ones and one lost source are no outage', () {
    transcript('keys', state: 'waitingKeys');
    transcript('old', createdAt: start.subtract(const Duration(days: 2)));
    transcript('gone', state: 'waitingSync');
    expect(codes(), isEmpty);
    passSynced(const Duration(minutes: 20));
    health.transcriptFinished();
    passSynced(const Duration(hours: 1));
    expect(codes(), isEmpty);
  });

  test('jobs from before jobs had a date are no outage', () {
    transcript('undated', state: 'waitingSync', dated: false);
    transcript('undated-queued', dated: false);
    passSynced(const Duration(hours: 1));
    expect(codes(), isEmpty);
  });

  test('a busy queue that keeps finishing is healthy', () {
    transcript('last');
    for (var i = 0; i < 6; i++) {
      expect(codes(), isEmpty);
      passSynced(const Duration(minutes: 10));
      health.transcriptFinished();
    }
    expect(codes(), isEmpty);
  });

  test('reminder hints count only with a relay', () {
    store.enqueueReminderHint('a' * 64, {
      'hintId': 'a' * 64,
      'emittedAt': start.toIso8601String(),
    });
    passSynced(const Duration(minutes: 31));
    expect(codes(), isEmpty);
    health.watchReminders = true;
    passSynced(const Duration(minutes: 1));
    expect(health.issues(), [(code: 'reminders_stuck', since: start)]);
    store.acknowledgeReminderHint('a' * 64);
    passSynced(const Duration(minutes: 1));
    expect(codes(), isEmpty);
  });

  test('networks: reported after 15 minutes, unknown ones keep theirs', () {
    health.networks({'whatsapp': start, 'signal': start});
    expect(codes(), isEmpty);
    passSynced(const Duration(minutes: 15));
    // A bridge repeats its state with a new time: the outage keeps its start.
    health.networks({'whatsapp': now}, unknown: {'signal'});
    expect(health.issues(), [
      (code: 'network_signed_out:signal', since: start),
      (code: 'network_signed_out:whatsapp', since: start),
    ]);
    health.networks({});
    expect(codes(), isEmpty);
  });

  test('a restart keeps the outage, but not the refusals of an old key', () {
    health
      ..sourceFailed(signedOut: true)
      ..provider('openai_auth_failed')
      ..provider('openai_auth_failed');
    expect(codes(), ['ai_key_rejected']);
    pass(const Duration(minutes: 16));
    health = build();
    expect(health.issues(), [
      (code: 'bridge_server_signed_out', since: start),
    ]);
    // Without a local source there is nothing to be signed out of.
    health = build(localSource: false);
    expect(codes(), isEmpty);
  });

  test('damaged stored state is ignored', () {
    store.setCheckpoint(WorkerHealth.checkpointKey, '{"x":"y"}');
    health = build();
    expect(codes(), isEmpty);
  });

  test('at most 16 issues are reported', () {
    health.networks({for (var i = 0; i < 20; i++) 'network-$i': start});
    passSynced(const Duration(minutes: 20));
    expect(codes(), hasLength(WorkerIssues.maxReported));
  });
}
