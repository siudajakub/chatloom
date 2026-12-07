// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chatloom/personal/diagnostics/diagnostics_record.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_recorder.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_section.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_store.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_uploader.dart';
import 'package:chatloom/personal/diagnostics/op_diagnostics.dart';
import 'package:chatloom/personal/diagnostics_log.dart';
import 'package:chatloom/personal/performance_probe.dart';
import 'package:chatloom/personal/performance_probe_client.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../notion/conversation_test_support.dart';

/// Answers uploads from a script of statuses; records every body.
class FakeGateway extends http.BaseClient {
  FakeGateway(this.answers);

  final List<Object> answers;
  final bodies = <Map<String, dynamic>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = await request.finalize().bytesToString();
    bodies.add(jsonDecode(body) as Map<String, dynamic>);
    final answer = answers.isEmpty ? 200 : answers.removeAt(0);
    if (answer is Exception) throw answer;
    final (status, headers) = answer is (int, Map<String, String>)
        ? answer
        : (answer as int, const <String, String>{});
    return http.StreamedResponse(
      Stream.value(utf8.encode('{"stored":1,"dropped":0}')),
      status,
      headers: headers,
    );
  }
}

List<Map<String, dynamic>> _lines(Directory root) {
  final dir = Directory('${root.path}/diagnostics');
  if (!dir.existsSync()) return const [];
  final files = dir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    for (final file in files)
      for (final line in file.readAsLinesSync())
        jsonDecode(line) as Map<String, dynamic>,
  ];
}

void main() {
  late Directory root;
  var now = DateTime.utc(2026, 12, 7, 12);

  setUp(() {
    root = Directory.systemTemp.createTempSync('diag_test');
    now = DateTime.utc(2026, 12, 7, 12);
    DiagnosticsLog.debugReset();
  });

  tearDown(() {
    DiagnosticsLog.debugReset();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  DiagnosticsStore store({int maxBytes = 2 << 20}) => DiagnosticsStore(
    root: () async => root,
    clock: () => now,
    maxBytes: maxBytes,
  );

  DiagnosticsRecorder recorder({
    bool enabled = true,
    Duration flushAfter = const Duration(seconds: 30),
    DiagnosticsStore? using,
  }) => DiagnosticsRecorder(
    store: using ?? store(),
    clock: () => now,
    enabled: enabled,
    flushAfter: flushAfter,
  );

  group('validation', () {
    test('accepts labels, ints, bools and short enums; drops nulls', () {
      final record = diagnosticsRecord('sync.ok', {
        'kind': 'poll',
        'wait': 30012,
        'loop_off': true,
        'db': null,
        'err': 'TimeoutException',
      }, now);
      expect(record, {
        't': now.millisecondsSinceEpoch,
        'k': 'sync.ok',
        'v': {
          'kind': 'poll',
          'wait': 30012,
          'loop_off': true,
          'err': 'TimeoutException',
        },
      });
      expect(
        diagnosticsRecord('app.start', const {}, now),
        isNot(contains('v')),
      );
    });

    test('rejects identifiers, long strings, nesting and bad names', () {
      for (final value in <Object>[
        '@anna:example.invalid',
        '!room:example.invalid',
        r'$event',
        '#alias:example.invalid',
        'https://example.invalid',
        'two words',
        'x' * 49,
        {'nested': 1},
        [1],
        1.5,
        maxDiagnosticsInt + 1,
      ]) {
        expect(
          diagnosticsRecord('sync.ok', {'v': value}, now),
          isNull,
          reason: '$value',
        );
      }
      expect(diagnosticsRecord('Sync.ok', const {}, now), isNull);
      expect(diagnosticsRecord('sync.ok', const {'Bad': 1}, now), isNull);
      expect(
        diagnosticsRecord('sync.ok', {
          for (var i = 0; i < 17; i++) 'k$i': i,
        }, now),
        isNull,
      );
      expect(diagnosticsRecord('x' * 49, const {}, now), isNull);
      expect(diagnosticsRecordFromJson({'t': 1, 'k': 'a', 'extra': 1}), isNull);
      expect(diagnosticsRecordFromJson({'t': 1, 'k': 'a', 'v': {}}), isNotNull);
    });

    test('namespace is the short label before the first colon', () {
      expect(
        diagnosticsNamespace('moved-down:!r:example.invalid'),
        'moved-down',
      );
      expect(diagnosticsNamespace('org:fixture'), 'org');
      expect(diagnosticsNamespace('settings'), 'settings');
      expect(diagnosticsNamespace(r'!room:example.invalid'), '-');
      expect(diagnosticsNamespace('@anna:example.invalid'), '-');
      expect(diagnosticsNamespace('Upper:x'), '-');
      expect(diagnosticsNamespace('${'a' * 33}:x'), '-');
    });

    test('an invalid record is dropped and counted, never thrown', () {
      final log = recorder();
      log.add('sync.ok', {'room': '!r:example.invalid'});
      expect(log.invalid, 1);
      expect(log.buffered, 0);
      expect(() => DiagnosticsLog.add('bad kind'), returnsNormally);
      expect(DiagnosticsLog.invalid, 1);
      log.dispose();
    });
  });

  group('recorder', () {
    test('buffers until flush, the timer or 50 records', () async {
      final log = recorder(flushAfter: const Duration(milliseconds: 20));
      log.add('app.state', {'s': 'paused'});
      expect(_lines(root), isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await log.flush();
      expect(_lines(root), hasLength(1));
      final slow = recorder(using: store());
      for (var i = 0; i < 50; i++) {
        slow.add('sync.ok', {'events': i});
      }
      await slow.flush();
      expect(_lines(root), hasLength(51));
      expect(
        File('${root.path}/diagnostics/2026-12-07.jsonl').existsSync(),
        isTrue,
      );
      log.dispose();
      slow.dispose();
    });

    test('disabled: nothing is buffered, timed or written', () async {
      final log = recorder(enabled: false);
      log.add('app.state', {'s': 'paused'});
      expect(log.buffered, 0);
      await log.flush();
      expect(Directory('${root.path}/diagnostics').existsSync(), isFalse);
      // Switching off drops what was waiting.
      final on = recorder();
      on.add('app.state', {'s': 'paused'});
      on.enabled = false;
      await on.flush();
      expect(Directory('${root.path}/diagnostics').existsSync(), isFalse);
      on.dispose();
    });

    test('a failed write keeps the records for the next flush', () async {
      var broken = true;
      final log = DiagnosticsRecorder(
        store: DiagnosticsStore(
          root: () async =>
              broken ? throw const FileSystemException('fictional') : root,
          clock: () => now,
        ),
        clock: () => now,
      );
      log.add('app.state', {'s': 'paused'});
      await log.flush();
      expect(log.buffered, 1);
      broken = false;
      await log.flush();
      expect(_lines(root), hasLength(1));
      log.dispose();
    });

    test('keeps 7 days and at most maxBytes, oldest first', () async {
      final dir = Directory('${root.path}/diagnostics')..createSync();
      File('${dir.path}/2026-11-30.jsonl').writeAsStringSync('{}\n');
      File('${dir.path}/2026-12-01.jsonl').writeAsStringSync('x' * 700);
      File('${dir.path}/2026-12-05.jsonl').writeAsStringSync('y' * 300);
      File('${dir.path}/notes.txt').writeAsStringSync('kept');
      final log = recorder(using: store(maxBytes: 1000));
      log.add('app.state', {'s': 'resumed'});
      await log.flush();
      final names = dir.listSync().map((e) => e.path.split('/').last).toList()
        ..sort();
      // 30 Nov is older than 7 days; 1 Dec goes to fit under 1000 bytes.
      expect(names, ['2026-12-05.jsonl', '2026-12-07.jsonl', 'notes.txt']);
      // Today alone over the limit: new records are dropped.
      final tiny = store(maxBytes: 50);
      final full = recorder(using: tiny);
      full.add('app.state', {'s': 'paused'});
      await full.flush();
      expect(tiny.overflowed, 1);
      log.dispose();
      full.dispose();
    });
  });

  group('uploader', () {
    late SharedPreferences prefs;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
    });

    DiagnosticsUploader uploader(
      DiagnosticsRecorder log,
      FakeGateway gateway, {
      int maxRecords = 1000,
      Map<String, String> device = const {
        'platform': 'android',
        'app': '1.0.0+1',
      },
      void Function()? forget,
    }) => DiagnosticsUploader(
      recorder: log,
      preferences: () async => prefs,
      endpoint: () =>
          Uri.parse('https://push.example.invalid$diagnosticsUploadPath'),
      account: () async => DiagnosticsAccount(
        '@owner:example.invalid',
        () async => {'access_token': 'fictional', 'expires_in': 3600},
        forget: forget,
      ),
      device: () async => device,
      transport: () => gateway,
      maxRecords: maxRecords,
    );

    Future<void> write(DiagnosticsRecorder log, int count) async {
      for (var i = 0; i < count; i++) {
        log.add('sync.ok', {'events': i});
      }
      await log.flush();
    }

    test('chunks, envelope and cursor; resumes after a busy server', () async {
      final log = recorder();
      await write(log, 25);
      final gateway = FakeGateway([
        200,
        (429, {'retry-after': '120'}),
      ]);
      final up = uploader(log, gateway, maxRecords: 10);
      expect(await up.upload(), DiagnosticsUploadResult.busy);
      expect(gateway.bodies, hasLength(2));
      final first = gateway.bodies.first;
      expect(first['records'], hasLength(10));
      expect(first['account_sha256'], hasLength(64));
      expect(first['account_sha256'], isNot(contains('owner')));
      expect(first['device']['install'], matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(first['batch'], matches(RegExp(r'^[A-Za-z0-9_-]{22,64}$')));
      final busyBatch = gateway.bodies[1]['batch'];
      // Retry-After is respected: no request until it passed.
      expect(await up.upload(), isNull);
      expect(gateway.bodies, hasLength(2));
      now = now.add(const Duration(minutes: 3));
      expect(await up.upload(), DiagnosticsUploadResult.sent);
      // The refused chunk went again under the same batch id.
      expect(gateway.bodies[2]['batch'], busyBatch);
      expect(gateway.bodies[2]['records'], gateway.bodies[1]['records']);
      final sent = [
        for (final body in gateway.bodies.skip(2))
          for (final record in body['records'] as List)
            if ((record as Map)['k'] == 'sync.ok') record['v']['events'],
      ];
      expect(sent, [for (var i = 10; i < 25; i++) i]);
      // diag.upload records describe the attempts.
      final status = await up.status();
      expect(status.result, DiagnosticsUploadResult.sent);
      expect(status.sentAt, isNotNull);
      log.dispose();
    });

    test('no answer keeps the batch and its id for the next run', () async {
      final log = recorder();
      await write(log, 3);
      final gateway = FakeGateway([const SocketException('fictional'), 200]);
      final up = uploader(log, gateway);
      expect(await up.upload(), DiagnosticsUploadResult.network);
      expect(prefs.getString(DiagnosticsUploader.batchKey), isNotNull);
      // Backoff: nothing before 60 s.
      expect(await up.upload(), isNull);
      now = now.add(const Duration(seconds: 61));
      expect(await up.upload(), DiagnosticsUploadResult.sent);
      expect(gateway.bodies[1]['batch'], gateway.bodies[0]['batch']);
      expect(gateway.bodies[1]['records'], gateway.bodies[0]['records']);
      expect(prefs.getString(DiagnosticsUploader.batchKey), isNull);
      log.dispose();
    });

    test('another error skips the batch and logs diag.upload', () async {
      final log = recorder();
      await write(log, 3);
      final gateway = FakeGateway([400]);
      final up = uploader(log, gateway);
      expect(await up.upload(), DiagnosticsUploadResult.rejected);
      await log.flush();
      final logged = _lines(root).where((r) => r['k'] == 'diag.upload');
      expect(logged.single['v'], {'n': 3, 'ms': isA<int>(), 'status': 400});
      // Only the diag.upload record is new now.
      final again = FakeGateway([200]);
      final next = uploader(log, again);
      expect(await next.upload(), DiagnosticsUploadResult.sent);
      expect(
        (again.bodies.single['records'] as List).map((r) => (r as Map)['k']),
        ['diag.upload'],
      );
      log.dispose();
    });

    test(
      'a cleared log forgets the cursor; nothing new sends nothing',
      () async {
        final log = recorder();
        final gateway = FakeGateway([]);
        final up = uploader(log, gateway);
        expect(await up.upload(), isNull);
        await write(log, 2);
        expect(await up.upload(), DiagnosticsUploadResult.sent);
        await log.clear();
        await up.reset();
        expect(prefs.getString(DiagnosticsUploader.cursorKey), isNull);
        expect(_lines(root), isEmpty);
        log.dispose();
      },
    );

    test('device block matches the gateway; unknown platform waits', () async {
      expect(DiagnosticsUploader.sanitizeApp('1.0_beta:3+12'), '1.0.beta.3+12');
      expect(DiagnosticsUploader.sanitizeApp('9' * 40), '9' * 32);
      expect(DiagnosticsUploader.sanitizeApp(''), '0');
      final log = recorder();
      await write(log, 2);
      final gateway = FakeGateway([200]);
      expect(
        await uploader(
          log,
          gateway,
          device: const {'platform': 'plan9', 'app': '1'},
        ).upload(),
        isNull,
      );
      expect(gateway.bodies, isEmpty);
      expect(
        await uploader(
          log,
          gateway,
          device: const {'platform': 'macos', 'app': 'x_y:z'},
        ).upload(),
        DiagnosticsUploadResult.sent,
      );
      final device = gateway.bodies.single['device'] as Map;
      expect(device['platform'], 'macos');
      expect(device['app'], matches(RegExp(r'^[0-9A-Za-z.+-]{1,32}$')));
      log.dispose();
    });

    test(
      '413 skips the batch; 5xx keeps it with exponential backoff',
      () async {
        final log = recorder();
        await write(log, 2);
        final gateway = FakeGateway([413, 500, 500, 200]);
        final up = uploader(log, gateway);
        expect(await up.upload(), DiagnosticsUploadResult.rejected);
        expect(prefs.getString(DiagnosticsUploader.batchKey), isNull);
        expect(prefs.getInt(DiagnosticsUploader.retryKey), isNull);
        // Only the diag.upload record of the 413 is left.
        expect(await up.upload(), DiagnosticsUploadResult.network);
        final kept = gateway.bodies[1]['batch'];
        expect(
          prefs.getInt(DiagnosticsUploader.retryKey),
          now.add(const Duration(seconds: 60)).millisecondsSinceEpoch,
        );
        now = now.add(const Duration(seconds: 61));
        expect(await up.upload(), DiagnosticsUploadResult.network);
        expect(gateway.bodies[2]['batch'], kept);
        expect(
          prefs.getInt(DiagnosticsUploader.retryKey),
          now.add(const Duration(seconds: 120)).millisecondsSinceEpoch,
        );
        now = now.add(const Duration(seconds: 121));
        expect(await up.upload(), DiagnosticsUploadResult.sent);
        expect(gateway.bodies[3]['batch'], kept);
        expect(prefs.getInt(DiagnosticsUploader.failuresKey), isNull);
        expect(DiagnosticsUploader.backoff(1), const Duration(seconds: 60));
        expect(DiagnosticsUploader.backoff(3), const Duration(minutes: 4));
        expect(DiagnosticsUploader.backoff(7), const Duration(hours: 1));
        expect(DiagnosticsUploader.backoff(50), const Duration(hours: 1));
        log.dispose();
      },
    );

    test(
      '401/403 keeps the batch, drops the proof, gives up after 24 h',
      () async {
        final log = recorder();
        await write(log, 2);
        var forgotten = 0;
        final gateway = FakeGateway([
          403,
          (401, {'retry-after': '7200'}),
          403,
          200,
        ]);
        final up = uploader(log, gateway, forget: () => forgotten++);
        expect(await up.upload(), DiagnosticsUploadResult.noProof);
        expect(forgotten, 1);
        final batch = gateway.bodies.first['batch'];
        now = now.add(const Duration(seconds: 61));
        expect(await up.upload(), DiagnosticsUploadResult.noProof);
        expect(gateway.bodies[1]['batch'], batch);
        // Retry-After is capped at one hour.
        expect(
          prefs.getInt(DiagnosticsUploader.retryKey),
          now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
        );
        now = now.add(const Duration(hours: 25));
        expect(await up.upload(), DiagnosticsUploadResult.rejected);
        expect(gateway.bodies[2]['batch'], batch);
        expect(forgotten, 3);
        // The next batch holds only the diag.upload records.
        expect(await up.upload(), DiagnosticsUploadResult.sent);
        expect(
          (gateway.bodies[3]['records'] as List).map((r) => (r as Map)['k']),
          everyElement('diag.upload'),
        );
        log.dispose();
      },
    );

    test('OpenID proof is reused until 60 s before it expires', () async {
      var fetched = 0;
      final cache = DiagnosticsOpenIdCache(clock: () => now);
      final account = DiagnosticsLog.diagnosticsAccountFor(
        '@owner:example.invalid',
        () async => {
          'access_token': 'fictional-${fetched++}',
          'expires_in': 3600,
        },
        cache,
      );
      expect((await account.openId())['access_token'], 'fictional-0');
      now = now.add(const Duration(seconds: 3539));
      expect((await account.openId())['access_token'], 'fictional-0');
      now = now.add(const Duration(seconds: 1));
      expect((await account.openId())['access_token'], 'fictional-1');
      account.forget!();
      expect((await account.openId())['access_token'], 'fictional-2');
      expect(fetched, 3);
    });

    test('a torn last line is closed before the next append', () async {
      final dir = Directory('${root.path}/diagnostics')..createSync();
      final file = File('${dir.path}/2026-12-07.jsonl')
        ..writeAsStringSync('{"t":1,"k":"sync.ok"');
      final log = recorder();
      await write(log, 2);
      final text = file.readAsStringSync();
      expect(text.split('\n').first, '{"t":1,"k":"sync.ok"');
      expect(text.split('\n')[1], startsWith('{"t":'));
      final gateway = FakeGateway([200]);
      expect(
        await uploader(log, gateway).upload(),
        DiagnosticsUploadResult.sent,
      );
      expect(
        [
          for (final r in gateway.bodies.single['records'] as List)
            (r as Map)['v']['events'],
        ],
        [0, 1],
      );
      log.dispose();
    });

    test('records written into an earlier day after the clock moved back '
        'are uploaded', () async {
      final log = recorder();
      await write(log, 1);
      final gateway = FakeGateway([]);
      final up = uploader(log, gateway);
      expect(await up.upload(), DiagnosticsUploadResult.sent);
      now = now.subtract(const Duration(days: 1));
      log.add('sync.ok', {'events': 99});
      await log.flush();
      now = now.add(const Duration(days: 1, minutes: 1));
      expect(await up.upload(), DiagnosticsUploadResult.sent);
      final sent = [
        for (final body in gateway.bodies.skip(1))
          for (final r in body['records'] as List)
            if ((r as Map)['k'] == 'sync.ok') r['v']['events'],
      ];
      expect(sent, [99]);
      final offsets =
          jsonDecode(prefs.getString(DiagnosticsUploader.cursorKey)!) as Map;
      expect(
        offsets.keys,
        containsAll(['2026-12-06.jsonl', '2026-12-07.jsonl']),
      );
      log.dispose();
    });

    test('Retry-After parsing', () {
      expect(
        DiagnosticsUploader.retryAfter(null, now),
        const Duration(seconds: 60),
      );
      expect(
        DiagnosticsUploader.retryAfter('30', now),
        const Duration(seconds: 30),
      );
      expect(
        DiagnosticsUploader.retryAfter('99999', now),
        const Duration(hours: 1),
      );
      expect(
        DiagnosticsUploader.retryAfter(
          HttpDate.format(now.add(const Duration(minutes: 5))),
          now,
        ),
        const Duration(minutes: 5),
      );
    });

    test('disabled: no upload', () async {
      final log = recorder(enabled: false);
      final gateway = FakeGateway([]);
      expect(await uploader(log, gateway).upload(), isNull);
      expect(gateway.bodies, isEmpty);
    });
  });

  group('emitters', () {
    test('op lifecycle reaches the log with namespace only', () async {
      final data = <String, Map<String, dynamic>>{};
      var ids = 0;
      final replica = PersonalReplica(
        read: (key) async => data[key],
        write: (key, value) async =>
            data[key] = jsonDecode(jsonEncode(value)) as Map<String, dynamic>,
        newOperationId: () => 'fixture-op-${ids++}',
        clock: () => now,
        onOpEvent: recordOpDiagnostics,
      );
      const entity = 'moved-down:!room:example.invalid';
      await replica.queueMetadata(entity, {'on': true});
      final op = replica.pending.values.single;
      now = now.add(const Duration(seconds: 2));
      await replica.markPublishing(op.opId);
      await replica.acceptResult(
        PersonalOperation(
          opId: 'ack',
          kind: 'metadata.result',
          entityId: entity,
          baseRevision: 1,
          createdAt: now,
          payload: {
            'revision': 1,
            'acceptedOpId': op.opId,
            'value': {'on': true},
          },
        ),
      );
      await replica.acceptResult(
        PersonalOperation(
          opId: 'other-device',
          kind: 'metadata.result',
          entityId: entity,
          baseRevision: 2,
          createdAt: now,
          payload: {
            'revision': 2,
            'acceptedOpId': 'foreign',
            'value': {'on': false},
          },
        ),
      );
      final records = DiagnosticsLog.debugEarly;
      expect(records.map((r) => r['k']), [
        'op.staged',
        'op.published',
        'op.acked',
        'meta.remote',
      ]);
      expect(records[1]['v'], {
        'op': 'metadata.put',
        'ns': 'moved-down',
        'ms': 2000,
      });
      expect(records.last['v'], {'ns': 'moved-down'});
      expect(jsonEncode(records), isNot(contains('example.invalid')));
      expect(jsonEncode(records), isNot(contains('fixture-op')));
    });

    test('rejections carry the worker code', () {
      recordOpDiagnostics(
        'rejected',
        'transcript.request',
        'transcript:!r:example.invalid',
        ageMs: 5,
        code: 'not_found',
      );
      recordOpDiagnostics('conflict', 'metadata.put', 'org:x', code: 'a b');
      final records = DiagnosticsLog.debugEarly;
      expect(records.first['v'], {
        'op': 'transcript.request',
        'ns': 'transcript',
        'ms': 5,
        'code': 'not_found',
      });
      expect((records.last['v'] as Map)['code'], 'other');
    });

    testWidgets('push pairing persists only the delay', (tester) async {
      final client = ConversationClient();
      final room = ConversationRoom(client, '!pair:example.invalid');
      ClientPerformanceProbe.watch(client);
      ClientPerformanceProbe.pushArrived(client, r'$late', onScreen: false);
      await tester.pump(const Duration(milliseconds: 40));
      client.onTimelineEvent.add(
        Event.fromMatrixEvent(
          MatrixEvent(
            type: EventTypes.Message,
            content: {'msgtype': 'm.text', 'body': 'Fictional'},
            senderId: '@anna:example.invalid',
            eventId: r'$late',
            originServerTs: DateTime.utc(2026),
          ),
          room,
        ),
      );
      await tester.pump();
      final records = DiagnosticsLog.debugEarly;
      expect(records.map((r) => r['k']), ['push.recv', 'push.to_sync']);
      expect(records.first['v'], {'on_screen': false, 'local': false});
      expect((records.last['v'] as Map).keys, ['ms', 'on_screen']);
      final text = jsonEncode(records);
      expect(text, isNot(contains('late')));
      expect(text, isNot(contains('example.invalid')));
      PersonalPerformanceProbe.reset();
    });

    testWidgets('a phase still running after 20 s is one sync.stall', (
      tester,
    ) async {
      final client = ConversationClient();
      ClientPerformanceProbe.watch(client);
      client.onSyncStatus.add(
        const SyncStatusUpdate(SyncStatus.waitingForResponse),
      );
      await tester.pump(const Duration(seconds: 19));
      expect(DiagnosticsLog.debugEarly, isEmpty);
      await tester.pump(const Duration(seconds: 2));
      client.onSyncStatus.add(const SyncStatusUpdate(SyncStatus.processing));
      await tester.pump(const Duration(seconds: 25));
      client.onSyncStatus.add(
        SyncStatusUpdate(
          SyncStatus.error,
          error: SdkError(exception: TimeoutException('fictional')),
        ),
      );
      await tester.pump();
      final records = DiagnosticsLog.debugEarly;
      expect(records.map((r) => r['k']), ['sync.stall', 'sync.fail']);
      expect((records.first['v'] as Map)['phase'], 'waiting');
      expect((records.last['v'] as Map)['err'], 'TimeoutException');
      PersonalPerformanceProbe.reset();
    });
  });

  group('settings', () {
    testWidgets('shows records, last upload and failures', (tester) async {
      final at = DateTime(2026, 12, 7, 12);
      await tester.pumpWidget(
        MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          home: Scaffold(
            body: DiagnosticsSection(
              now: () => at,
              load: () async => DiagnosticsOverview(
                available: true,
                enabled: true,
                records: 42,
                upload: DiagnosticsUploadStatus(
                  sentAt: at.subtract(const Duration(minutes: 3)),
                  result: DiagnosticsUploadResult.sent,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Send diagnostics to your server'), findsOneWidget);
      expect(find.text('42 records on this device'), findsOneWidget);
      expect(find.text('Last sent 3 min ago'), findsOneWidget);
      expect(find.text('Send now'), findsOneWidget);
      expect(find.text('Clear diagnostics'), findsOneWidget);
    });

    test('status lines in plain words', () {
      final at = DateTime(2026, 12, 7, 12);
      expect(
        describeDiagnosticsUpload(const DiagnosticsUploadStatus(), at),
        'Not sent yet',
      );
      expect(
        describeDiagnosticsUpload(
          const DiagnosticsUploadStatus(
            result: DiagnosticsUploadResult.network,
            status: 0,
          ),
          at,
        ),
        'Not sent yet · Your server could not be reached',
      );
      expect(
        describeDiagnosticsUpload(
          DiagnosticsUploadStatus(
            sentAt: at.subtract(const Duration(days: 2)),
            result: DiagnosticsUploadResult.rejected,
            status: 413,
          ),
          at,
        ),
        'Last sent 2 days ago · Your server refused the last batch (error 413)',
      );
    });
  });
}
