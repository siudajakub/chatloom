// SPDX-License-Identifier: AGPL-3.0-or-later
// Generous: a heavily loaded machine takes seconds per socket round trip.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:personal_core/personal_core.dart';
import 'package:personal_worker/src/config.dart';
import 'package:personal_worker/src/engine.dart';
import 'package:personal_worker/src/local_api.dart';
import 'package:personal_worker/src/ports.dart';
import 'package:personal_worker/src/store.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'engine_test.dart' show FakeTranscriber, FakeTransport;

const account = '@self:example.invalid';
const room = '!synthetic:example.invalid';
const other = '!other:beeper.local';
const secret = 'SECRET-CONTENT';

String uuid(int n) =>
    '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

/// The API over a real socket, an in-memory store and the real engine. The
/// "daemon loop" is one microtask per wake-up while [looping].
class Fixture {
  final Directory directory;
  final WorkerStore store;
  final WorkerEngine engine;
  late final LocalApi api;
  final logs = <String>[];
  var now = DateTime.utc(2026, 12, 24, 10);
  var looping = true;
  var wakes = 0;

  Fixture._(this.directory, this.store, this.engine);

  String get socket => '${directory.path}/api.sock';

  static Future<Fixture> start({
    Duration readTimeout = const Duration(seconds: 10),
    Duration writeWait = const Duration(seconds: 8),
    bool listen = true,
  }) async {
    // A short path: Unix socket paths are limited to about 100 bytes.
    final directory = await Directory('/tmp').createTemp('worker-api-');
    final store = WorkerStore(sqlite3.openInMemory());
    late final Fixture fixture;
    final engine = WorkerEngine(
      store,
      FakeTransport(),
      FakeTranscriber(),
      clock: () => fixture.now,
    );
    fixture = Fixture._(directory, store, engine);
    fixture.api = LocalApi(
      socketPath: fixture.socket,
      engine: engine,
      accountId: account,
      sendsEnabled: false,
      onQueued: () {
        fixture.wakes++;
        if (fixture.looping) scheduleMicrotask(fixture.api.drain);
      },
      clock: () => fixture.now,
      log: fixture.logs.add,
      readTimeout: readTimeout,
      writeWait: writeWait,
    );
    addTearDown(() async {
      await fixture.api.close();
      await directory.delete(recursive: true);
    });
    if (listen) await fixture.api.start();
    return fixture;
  }

  Future<Socket> connect() => Socket.connect(
    InternetAddress(socket, type: InternetAddressType.unix),
    0,
  );

  /// The raw answer body.
  Future<String> raw(
    String op,
    List<int> body, {
    String method = 'POST',
  }) async {
    final client = HttpClient()
      ..connectionFactory = (_, _, _) => Socket.startConnect(
        InternetAddress(socket, type: InternetAddressType.unix),
        0,
      );
    try {
      final request = await client.openUrl(
        method,
        Uri.parse('http://localhost/v1/$op'),
      );
      request.contentLength = body.length;
      request.add(body);
      final response = await request.close();
      return await utf8.decoder.bind(response).join();
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> call(String op, [Map? input]) async =>
      jsonDecode(await raw(op, utf8.encode(jsonEncode(input ?? {}))))
          as Map<String, dynamic>;

  Future<Map<String, dynamic>> ok(String op, [Map? input]) async {
    final answer = await call(op, input);
    expect(answer['ok'], isTrue, reason: '$op: $answer');
    return answer['result'] as Map<String, dynamic>;
  }

  Future<String> error(String op, [Map? input]) async {
    final answer = await call(op, input);
    expect(answer.keys, ['ok', 'error']);
    expect(answer['error'], matches(r'^[a-z][a-z0-9_]{1,48}$'));
    return answer['error'] as String;
  }

  void put(String entity, Object? value, {bool deleted = false}) =>
      store.saveMetadata(
        entity,
        (store.metadata(entity)?['revision'] as int? ?? 0) + 1,
        deleted,
        value,
      );

  Map<String, dynamic> value(String entity) =>
      Map<String, dynamic>.from(store.metadata(entity)!['value'] as Map);

  void person(String id, List<String> rooms, {String? name}) => put(
    'person:$id',
    PersonGroup(
      id: id,
      name: name ?? 'Person $id',
      members: [
        for (final roomId in rooms)
          ConversationRef(
            accountId: account,
            roomId: roomId,
            network: 'telegram',
          ),
      ],
      defaultRoomId: rooms.first,
    ).toJson(),
  );

  /// A command as the journal hands it over from a device.
  void device(PersonalOperation op) {
    try {
      engine.accept(op);
    } on WorkerFailure catch (e) {
      engine.rejectInvalid(op, e.code);
    }
  }
}

/// Everything [socket] receives until the server ends the connection; a
/// dropped connection may end in a reset instead of an orderly close.
Future<String> received(Socket socket) {
  final ended = Completer<String>();
  final text = StringBuffer();
  void end([Object? _]) {
    if (!ended.isCompleted) ended.complete('$text');
  }

  unawaited(socket.done.then<void>((_) {}, onError: (_) {}));
  socket.listen(
    (chunk) => text.write(utf8.decode(chunk)),
    onError: end,
    onDone: end,
  );
  return ended.future;
}

class Device {
  final _data = <String, Map<String, dynamic>>{};
  static var _ops = 0;
  late final replica = PersonalReplica(
    read: (key) async => _data[key],
    write: (key, value) async =>
        _data[key] = jsonDecode(jsonEncode(value)) as Map<String, dynamic>,
    newOperationId: () => 'device-op-${_ops++}',
    clock: () => DateTime.utc(2026, 12, 24, 9),
  );

  Future<void> receive(Fixture f) async {
    for (final body in f.store.outbox) {
      await replica.acceptResult(
        PersonalOperation.fromJson(
          jsonDecode(jsonEncode(body)) as Map<String, dynamic>,
        ),
      );
    }
  }

  Future<void> publish(Fixture f) async {
    for (final id in replica.pending.keys.toList()) {
      if (replica.isAttempted(id)) continue;
      f.device((await replica.markPublishing(id))!);
    }
  }
}

void main() {
  final socketPath = Platform.isWindows ? 'Unix sockets only.' : false;

  group('configuration', () {
    WorkerConfig read(Map<String, Object?> extra) {
      final directory = Directory.systemTemp.createTempSync('worker-config-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/config.json')
        ..writeAsStringSync(
          jsonEncode({
            'stateDirectory': '/var/lib/x',
            'temporaryDirectory': '/run/x/audio',
            'credentialsPath': '/run/x/credentials.json',
            ...extra,
          }),
        );
      return WorkerConfig.read(file.path);
    }

    test('is off by default and in the deployment example', () {
      expect(read({}).localApiSocket, isNull);
      expect(WorkerConfig.read('config.example.json').localApiSocket, isNull);
    });
    test('accepts only a normalized path below /run', () {
      const good = '/run/personal-worker-api/api.sock';
      expect(read({'localApiSocket': good}).localApiSocket, good);
      for (final bad in [
        'api.sock',
        '/tmp/api.sock',
        '/run',
        '/run/../tmp/api.sock',
        '/run//api.sock',
        7,
      ]) {
        expect(
          () => read({'localApiSocket': bad}),
          throwsA(isA<WorkerFailure>()),
          reason: '$bad',
        );
      }
      expect(
        () => read({'localApiSocket': good, 'localSourceSocket': good}),
        throwsA(isA<WorkerFailure>()),
      );
    });
  });

  group('transport', () {
    test('socket mode is 0660 and close removes it', () async {
      final f = await Fixture.start();
      expect(
        FileSystemEntity.typeSync(f.socket),
        FileSystemEntityType.unixDomainSock,
      );
      expect(FileStat.statSync(f.socket).mode & 0x1ff, 0x1b0); // 0660
      await f.api.close();
      expect(
        FileSystemEntity.typeSync(f.socket),
        FileSystemEntityType.notFound,
      );
    });

    test('replaces a dead socket, never a file or a live socket', () async {
      final f = await Fixture.start(listen: false);
      final dead = await ServerSocket.bind(
        InternetAddress(f.socket, type: InternetAddressType.unix),
        0,
      );
      await expectLater(
        f.api.start(),
        throwsA(
          isA<WorkerFailure>().having(
            (e) => e.code,
            'code',
            'local_api_socket_in_use',
          ),
        ),
      );
      await dead.close();
      if (!FileSystemEntity.isFileSync(f.socket) &&
          FileSystemEntity.typeSync(f.socket) ==
              FileSystemEntityType.notFound) {
        // Dart may unlink on close; leave a dead one behind with a process
        // that ends without unlinking.
        final made = await Process.run('python3', [
          '-c',
          'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])',
          f.socket,
        ]);
        expect(made.exitCode, 0);
      }
      expect(
        FileSystemEntity.typeSync(f.socket),
        FileSystemEntityType.unixDomainSock,
      );
      await f.api.start();
      expect((await f.ok('status'))['api'], 1);
      await f.api.close();

      final g = await Fixture.start(listen: false);
      File(g.socket).writeAsStringSync('keep');
      await expectLater(g.api.start(), throwsA(isA<WorkerFailure>()));
      expect(File(g.socket).readAsStringSync(), 'keep');
    });

    test('refuses bad requests with a code only', () async {
      final f = await Fixture.start();
      Future<Object?> code(String op, String body, {String m = 'POST'}) async =>
          (jsonDecode(await f.raw(op, utf8.encode(body), method: m))
              as Map)['error'];
      expect(await code('status', '{'), 'invalid_json');
      expect(await code('status', '[]'), 'invalid_json');
      expect(await code('status', ''), 'invalid_json');
      expect(jsonDecode(await f.raw('status', [0xff, 0xfe])), {
        'ok': false,
        'error': 'invalid_json',
      });
      expect(await code('nope-$secret', '{}'), 'unknown_op');
      expect(await code('set_archived', '{}'), 'unknown_op');
      expect(await code('status', '{}', m: 'PUT'), 'method_not_allowed');
      expect(await code('status', '{"$secret":1}'), 'invalid_request');
      for (final bad in [
        {'roomId': 'synthetic'},
        {'roomId': '!a b'},
        {'roomId': '!a\n'},
        {'roomId': 7},
        {'roomId': '!${'x' * 300}'},
        {},
      ]) {
        expect(await f.error('conversation', bad), 'invalid_request');
      }
      expect(await f.error('organization', {'limit': 201}), 'invalid_request');
      expect(await f.error('organization', {'limit': 0}), 'invalid_request');
    });

    test('an oversized body is refused and answered', () async {
      final f = await Fixture.start();
      for (final size in [LocalApi.maxBodyBytes + 1, 200 * 1024]) {
        expect(jsonDecode(await f.raw('status', List.filled(size, 0x20))), {
          'ok': false,
          'error': 'body_too_large',
        });
      }
      final fits = '{}'.padRight(LocalApi.maxBodyBytes);
      expect(
        (jsonDecode(await f.raw('status', utf8.encode(fits))) as Map)['ok'],
        isTrue,
      );
    });

    test('stalled clients are dropped, with or without headers', () async {
      final f = await Fixture.start(
        readTimeout: const Duration(milliseconds: 300),
      );
      final silent = await f.connect();
      final headers = await f.connect()
        ..write('POST /v1/status HTTP/1.1\r\nhost: x\r\n');
      final body = await f.connect()
        ..write(
          'POST /v1/status HTTP/1.1\r\nhost: x\r\ncontent-length: 10\r\n\r\n{',
        );
      final answers = await Future.wait([
        for (final socket in [silent, headers, body]) received(socket),
      ]).timeout(const Duration(seconds: 5));
      expect(answers[0], isEmpty);
      expect(answers[1], isEmpty);
      expect(answers[2], contains('"error":"timeout"'));
      expect((await f.ok('status'))['api'], 1);
    });

    test('a fifth connection is refused until one ends', () async {
      final f = await Fixture.start();
      final open = [
        for (var i = 0; i < LocalApi.maxConnections; i++) await f.connect(),
      ];
      // The accepts are asynchronous; one answered refusal proves the limit.
      final fifth = await f.connect();
      expect(
        await received(fifth),
        allOf(startsWith('HTTP/1.1 503'), contains('"error":"busy"')),
      );
      open.first.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await f.ok('status'))['api'], 1);
      for (final socket in open) {
        socket.destroy();
      }
    });

    test('a handler failure is answered and never escapes', () async {
      final escaped = <Object>[];
      await runZonedGuarded(() async {
        final f = await Fixture.start();
        f.put('org:$room', {'nickname': secret});
        f.store.close();
        expect(await f.error('organization'), 'internal_error');
        expect(
          await f.error('set_placement', {
            'opId': uuid(1),
            'roomId': room,
            'placement': 'aside',
          }),
          'internal_error',
        );
        // Also a client that hangs up at once.
        (await f.connect()
              ..write('POST /v1/status HTTP/1.1\r\n'))
            .destroy();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(f.logs, ['Local API internal_error']);
      }, (error, _) => escaped.add(error));
      expect(escaped, isEmpty);
    });

    test('close drops open connections and queued writes quickly', () async {
      final f = await Fixture.start();
      f.looping = false;
      final idle = await f.connect();
      final stalled = await f.connect()
        ..write('POST /v1/status HTTP/1.1\r\ncontent-length: 9\r\n\r\n{');
      final ended = [received(idle), received(stalled)];
      // Queued, never executed: the caller sees `stopping` or a closed
      // connection.
      final write = f
          .call('move_down', {'opId': uuid(1), 'roomId': room, 'until': 0})
          .then<Object?>((answer) => answer['error'], onError: (_) => 'closed');
      while (f.wakes == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final elapsed = Stopwatch()..start();
      await f.api.close();
      f.api.drain();
      expect(await write, anyOf('stopping', 'closed'));
      await Future.wait(ended);
      expect(elapsed.elapsed, lessThan(const Duration(seconds: 3)));
      expect(f.store.outbox, isEmpty);
      await f.api.close();
    });

    test('a process with open connections exits on SIGTERM', () async {
      final directory = await Directory('/tmp').createTemp('worker-api-');
      final path = '${directory.path}/api.sock';
      final process = await Process.start(Platform.resolvedExecutable, [
        // Not `dart run`: no build hooks and no parent process that would
        // receive the signal instead.
        '--packages=.dart_tool/package_config.json',
        'test/fixtures/local_api_shutdown_probe.dart',
        path,
      ]);
      final error = utf8.decoder.bind(process.stderr).join();
      final output = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      addTearDown(() async {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
        await directory.delete(recursive: true);
      });
      expect(await output.moveNext(), isTrue);
      expect(output.current, 'listening');
      final address = InternetAddress(path, type: InternetAddressType.unix);
      final idle = await Socket.connect(address, 0);
      final stalled = await Socket.connect(address, 0)
        ..write('POST /v1/status HTTP/1.1\r\ncontent-length: 9\r\n\r\n{');
      final ended = [received(idle), received(stalled)];
      final elapsed = Stopwatch()..start();
      expect(process.kill(ProcessSignal.sigterm), isTrue);
      expect(
        await process.exitCode.timeout(const Duration(seconds: 5)),
        0,
        reason: await error,
      );
      expect(elapsed.elapsed, lessThan(const Duration(seconds: 5)));
      expect(FileSystemEntity.typeSync(path), FileSystemEntityType.notFound);
      await Future.wait(ended);
    }, timeout: const Timeout(Duration(minutes: 5)));
  }, skip: socketPath);

  group('reads', () {
    test('status names the operations, and no archive', () async {
      final f = await Fixture.start();
      final status = await f.ok('status');
      expect(status, {
        'api': 1,
        'capabilities': LocalApi.capabilities,
        'now': f.now.millisecondsSinceEpoch,
      });
      expect(status['capabilities'], isNot(contains('set_archived')));
    });

    test(
      'organization pages over both kinds, whitelisted fields only',
      () async {
        final f = await Fixture.start();
        f.put('org:!a', {
          ...ConversationMetadata(
            entityId: '!a',
            placement: ChatPlacement.aside,
            archived: true,
            pinOrder: 3,
            muted: true,
            mutedUntil: f.now.add(const Duration(hours: 1)),
            lowPriority: true,
            nickname: 'Nick',
            avatarAsset: secret,
            labelIds: const ['label-$secret'],
            theme: const ChatTheme(wallpaperAsset: secret),
          ).toJson(),
          'archivedAt': '2026-12-01T00:00:00.000Z',
          'archiveSources': {'!a': '\$$secret'},
          'future': secret,
        });
        f.put('org:!b', null, deleted: true);
        f.put('org:!c', {'pinOrder': 'unreadable'});
        f.put('moved-down:!d', {'until': 1700000000000, 'at': 1});
        f.put('moved-down:!e', {'until': 0, 'at': 1});
        f.put('draft:!a', {'text': secret});
        f.put('organized', {'x': secret});
        const empty = {
          'archived': false,
          'pinned': false,
          'muted': false,
          'lowPriority': false,
        };
        final all = await f.ok('organization');
        expect(all, {
          'items': [
            {
              'entity': '!a',
              'placement': 'aside',
              'archived': true,
              'archivedAt': DateTime.utc(2026, 12).millisecondsSinceEpoch,
              'pinned': true,
              'muted': true,
              'lowPriority': true,
              'nickname': 'Nick',
              'revision': 1,
            },
            {'entity': '!c', 'revision': 1},
            {
              'entity': '!d',
              ...empty,
              'movedDownUntil': 1700000000000,
              'revision': 0,
            },
            {'entity': '!e', ...empty, 'revision': 0},
          ],
          'after': null,
        });
        expect(jsonEncode(all), isNot(contains(secret)));
        for (final limit in [1, 2, 3]) {
          final seen = <Object?>[];
          String? after;
          do {
            final page = await f.ok('organization', {
              'limit': limit,
              'after': ?after,
            });
            seen.addAll(
              (page['items'] as List).map((i) => (i as Map)['entity']),
            );
            after = page['after'] as String?;
          } while (after != null);
          expect(seen, ['!a', '!c', '!d', '!e']);
        }
      },
    );

    test('ignored chats and stored group defaults are named', () async {
      final f = await Fixture.start();
      f.put('org:!i', {'ignored': true});
      f.put('network-policy:telegram', {
        'groupPlacement': 'inbox',
        'future': secret,
      });
      f.put('network-policy:slack', null, deleted: true);
      final item = ((await f.ok('organization'))['items'] as List).single;
      expect((item as Map)['placement'], 'ignored');
      expect(await f.ok('networks'), {
        'networks': [
          {'network': 'telegram', 'groupPlacement': 'inbox'},
        ],
      });
    });

    test('a page never exceeds the response limit', () async {
      final f = await Fixture.start();
      for (var i = 0; i < 60; i++) {
        f.put('org:!r${'$i'.padLeft(3, '0')}', {'nickname': 'ż' * 10000});
      }
      final seen = <Object?>{};
      String? after;
      do {
        final raw = await f.raw(
          'organization',
          utf8.encode(jsonEncode({'limit': 200, 'after': ?after})),
        );
        expect(utf8.encode(raw).length, lessThan(LocalApi.maxResponseBytes));
        final page = (jsonDecode(raw) as Map)['result'] as Map;
        seen.addAll((page['items'] as List).map((i) => (i as Map)['entity']));
        after = page['after'] as String?;
      } while (after != null);
      expect(seen, hasLength(60));
    });

    test('people follow the personal_core validity rules', () async {
      final f = await Fixture.start();
      f.person('b', ['!1', '!2']);
      f.person('a', ['!2', '!3', '!4']); // Larger: owns !2.
      f.person('gone', ['!5', '!6']);
      f.put('person:gone', null, deleted: true);
      f.put('person:bad', {'id': 'elsewhere', 'name': secret});
      f.put('person:foreign', {
        'id': 'foreign',
        'name': secret,
        'members': [
          for (final id in ['!7', '!8'])
            {'accountId': '@else:example.invalid', 'roomId': id},
        ],
        'defaultRoomId': '!7',
      });
      const a = {
        'id': 'a',
        'name': 'Person a',
        'roomIds': ['!2', '!3', '!4'],
        'defaultRoomId': '!2',
      };
      const b = {
        'id': 'b',
        'name': 'Person b',
        'roomIds': ['!1', '!2'],
        'defaultRoomId': '!1',
      };
      expect(await f.ok('people'), {
        'people': [a, b],
        'after': null,
      });
      expect(await f.ok('people', {'limit': 1}), {
        'people': [a],
        'after': 'a',
      });
      expect(await f.ok('people', {'limit': 1, 'after': 'a'}), {
        'people': [b],
        'after': null,
      });
      f.put('org:person:a', {'placement': 'aside'});
      f.put('org:!2', {'placement': 'inbox'});
      final conversation = await f.ok('conversation', {'roomId': '!2'});
      expect(conversation['entity'], 'person:a');
      expect(conversation['placement'], 'aside');
      expect(conversation['person'], a);
      expect((await f.ok('conversation', {'roomId': '!7'})), {
        'entity': '!7',
        'archived': false,
        'pinned': false,
        'muted': false,
        'lowPriority': false,
        'revision': 0,
        'person': null,
      });
    });

    test('transcripts of one chat, newest first, capped text', () async {
      final f = await Fixture.start();
      void transcript(int n, String roomId, Map<String, Object?> fields) {
        final source = SourceEventRef(
          conversation: ConversationRef(accountId: account, roomId: roomId),
          eventId: '\$event$n',
        );
        f.store.saveJob({
          'id': transcriptEntityId(source),
          'kind': 'transcript',
          'revision': 1,
          'source': source.toJson(),
          'state': 'done',
          ...fields,
        });
      }

      // The cut would fall inside the emoji's surrogate pair.
      final long = '${'x' * (LocalApi.maxTextLength - 1)}😀tail';
      transcript(1, room, {
        'text': 'first',
        'gist': 'gist',
        'language': 'pl',
        'durationSeconds': 12.5,
        'timing': secret,
        'estimatedCostUsd': 1,
      });
      transcript(2, other, {'text': secret});
      transcript(3, room, {'text': long});
      transcript(4, room, {
        'state': 'waitingSync',
        'errorCode': 'source_status_unknown',
        'text': null,
        'pendingResult': {'text': secret},
      });
      transcript(5, room, {
        'state': 'cancelled',
        'errorCode': 'source_redacted',
        'text': null,
      });
      const first = {
        'roomId': room,
        'eventId': r'$event1',
        'state': 'done',
        'text': 'first',
        'truncated': false,
        'gist': 'gist',
        'language': 'pl',
        'durationMs': 12500,
      };
      final result = await f.ok('transcripts', {'roomId': room});
      expect(result['before'], isNull);
      expect(result['transcripts'], [
        {'roomId': room, 'eventId': r'$event5', 'state': 'cancelled'},
        {'roomId': room, 'eventId': r'$event4', 'state': 'waitingSync'},
        {
          'roomId': room,
          'eventId': r'$event3',
          'state': 'done',
          'text': 'x' * (LocalApi.maxTextLength - 1),
          'truncated': true,
        },
        first,
      ]);
      expect(jsonEncode(result), isNot(contains(secret)));
      final page = await f.ok('transcripts', {'roomId': room, 'limit': 3});
      expect(page['transcripts'], hasLength(3));
      final rest = await f.ok('transcripts', {
        'roomId': room,
        'limit': 3,
        'before': page['before'],
      });
      expect(rest, {
        'transcripts': [first],
        'before': null,
      });
      expect(
        await f.error('transcripts', {'roomId': room, 'before': 'x'}),
        'invalid_request',
      );
      expect(
        await f.ok('transcript', {'roomId': room, 'eventId': r'$event1'}),
        first,
      );
      expect(
        await f.error('transcript', {'roomId': other, 'eventId': r'$event1'}),
        'not_found',
      );
      expect(
        await f.error('transcript', {'roomId': room, 'eventId': 'event1'}),
        'invalid_request',
      );
    });

    test('many long transcripts page within the response limit', () async {
      final f = await Fixture.start();
      for (var i = 0; i < 40; i++) {
        final source = SourceEventRef(
          conversation: const ConversationRef(accountId: account, roomId: room),
          eventId: '\$e$i',
        );
        f.store.saveJob({
          'id': transcriptEntityId(source),
          'kind': 'transcript',
          'revision': 1,
          'source': source.toJson(),
          'state': 'done',
          'text': 'ż' * 30000,
        });
      }
      final seen = <Object?>{};
      String? before;
      do {
        final page = await f.ok('transcripts', {
          'roomId': room,
          'limit': 50,
          'before': ?before,
        });
        seen.addAll(
          (page['transcripts'] as List).map((t) => (t as Map)['eventId']),
        );
        before = page['before'] as String?;
      } while (before != null);
      expect(seen, hasLength(40));
    });

    test('summaries, reminders and scheduled messages', () async {
      final f = await Fixture.start();
      for (final (n, roomId) in [(1, room), (2, other)]) {
        f.store.command('request$n', {
          'payload': {
            'conversation': {'roomId': roomId},
          },
        });
        f.store.saveJob({
          'id': 'summary-$n',
          'kind': 'summary',
          'revision': 3,
          'state': n == 1 ? 'done' : 'queued',
          'acceptedOpId': 'request$n',
          if (n == 1) 'text': 'summary text',
          if (n == 2) 'question': true,
          'sourceDigest': secret,
        });
      }
      const first = {
        'id': 'summary-1',
        'roomId': room,
        'kind': 'summary',
        'state': 'done',
        'text': 'summary text',
        'truncated': false,
      };
      expect(await f.ok('summaries'), {
        'summaries': [
          {
            'id': 'summary-2',
            'roomId': other,
            'kind': 'question',
            'state': 'queued',
          },
          first,
        ],
      });
      expect(await f.ok('summaries', {'roomId': room, 'limit': 1}), {
        'summaries': [first],
      });

      final due = f.now.add(const Duration(days: 1));
      for (final (id, state) in [
        ('later', 'waitingKeys'),
        ('sooner', 'queued'),
        ('fired', 'done'),
      ]) {
        f.store.saveJob({
          'id': id,
          'kind': 'reminder',
          'revision': 2,
          'state': state,
          'conversation': const ConversationRef(
            accountId: account,
            roomId: room,
          ).toJson(),
          'dueAt': due
              .add(Duration(hours: id == 'later' ? 1 : 0))
              .toIso8601String(),
          if (id == 'later') 'untilReply': true,
        });
        f.store.saveJob({
          'id': 'schedule-$id',
          'kind': 'schedule',
          'revision': 1,
          'state': state,
          'target': {
            'conversation': {'accountId': account, 'roomId': room},
          },
          'dueAt': due.toIso8601String(),
          'content': {'msgtype': 'm.text', 'body': 'hello $id'},
          'transactionId': secret,
        });
      }
      final reminders = await f.ok('reminders');
      expect(reminders, {
        'reminders': [
          {
            'id': 'sooner',
            'roomId': room,
            'dueAt': due.millisecondsSinceEpoch,
            'untilReply': false,
            'revision': 2,
          },
          {
            'id': 'later',
            'roomId': room,
            'dueAt': due.millisecondsSinceEpoch + 3600000,
            'untilReply': true,
            'revision': 2,
          },
        ],
      });
      final scheduled = await f.ok('scheduled');
      expect(scheduled['sendsEnabled'], isFalse);
      expect(scheduled['scheduled'], hasLength(2));
      expect(
        (scheduled['scheduled'] as List).singleWhere(
          (s) => (s as Map)['state'] == 'queued',
        ),
        {
          'id': 'schedule-sooner',
          'roomId': room,
          'dueAt': due.millisecondsSinceEpoch,
          'text': 'hello sooner',
          'state': 'queued',
        },
      );
      expect(jsonEncode(scheduled), isNot(contains(secret)));
    });
  }, skip: socketPath);

  group('writes', () {
    test('set_placement writes what the app writes', () async {
      final f = await Fixture.start();
      final stored = {
        ...ConversationMetadata(
          entityId: room,
          archived: true,
          lowPriority: true,
          pinOrder: 2,
          nickname: 'Nick',
          revision: 6,
        ).toJson(),
        'archiveSources': {room: r'$last'},
        'notificationMode': 'aNewerMode',
        'future': {'kept': true},
      };
      f.put('org:$room', stored);
      final result = await f.ok('set_placement', {
        'opId': uuid(1),
        'roomId': room,
        'placement': 'aside',
      });
      expect(result, {
        'entity': room,
        'revision': 2,
        'changed': true,
        'duplicate': false,
      });
      // NotionMetadataActions.moveTo, plus values this build cannot read.
      expect(f.value('org:$room'), {
        ...stored,
        ...ConversationMetadata.fromJson(
          stored,
        ).moveTo(ChatPlacement.aside).toJson(),
        'notificationMode': 'aNewerMode',
      });
      final published = f.store.outbox.single;
      expect(published['kind'], 'metadata.result');
      expect(published['entityId'], 'org:$room');
      expect((published['payload'] as Map)['revision'], 2);

      // Already there: nothing is written or published.
      expect(
        await f.ok('set_placement', {
          'opId': uuid(2),
          'roomId': room,
          'placement': 'aside',
        }),
        {'entity': room, 'revision': 2, 'changed': false, 'duplicate': false},
      );
      expect(f.store.outbox, hasLength(1));
      expect(f.logs, [
        'Local API set_placement accepted',
        'Local API set_placement unchanged',
      ]);
    });

    test('a chat without stored state gets the app\'s full value', () async {
      final f = await Fixture.start();
      await f.ok('set_placement', {
        'opId': uuid(1),
        'roomId': room,
        'placement': 'inbox',
      });
      expect(
        f.value('org:$room'),
        jsonDecode(
          jsonEncode(
            ConversationMetadata(
              entityId: room,
            ).moveTo(ChatPlacement.inbox).toJson(),
          ),
        ),
      );
    });

    test('writes to a merged chat reach the person', () async {
      final f = await Fixture.start();
      f.person('p', [room, other]);
      final placed = await f.ok('set_placement', {
        'opId': uuid(1),
        'roomId': other,
        'placement': 'aside',
      });
      expect(placed['entity'], 'person:p');
      expect(f.value('org:person:p')['entityId'], 'person:p');
      final moved = await f.ok('move_down', {
        'opId': uuid(2),
        'roomId': other,
        'until': f.now.millisecondsSinceEpoch,
      });
      expect(moved['entity'], 'person:p');
      expect(f.store.metadata('org:$other'), isNull);
      expect(f.store.metadata('moved-down:$other'), isNull);
    });

    test('move_down and its undo use the app\'s value', () async {
      final f = await Fixture.start();
      final until = f.now.millisecondsSinceEpoch - 5000;
      Future<Map<String, dynamic>> move(int n, int until) =>
          f.ok('move_down', {'opId': uuid(n), 'roomId': room, 'until': until});
      expect((await move(1, 0))['changed'], isFalse);
      expect(f.store.metadata('moved-down:$room'), isNull);
      expect((await move(2, until))['revision'], 1);
      expect(f.value('moved-down:$room'), {
        'until': until,
        'at': f.now.millisecondsSinceEpoch,
      });
      expect(
        (await f.ok('conversation', {'roomId': room}))['movedDownUntil'],
        until,
      );
      expect((await move(3, 0))['revision'], 2);
      final row = f.store.metadata('moved-down:$room')!;
      expect(row['deleted'], isFalse);
      expect((row['value'] as Map)['until'], 0);
      for (final bad in [
        -1,
        f.now.millisecondsSinceEpoch ~/ 1000,
        f.now.millisecondsSinceEpoch + 120000,
      ]) {
        expect(
          await f.error('move_down', {
            'opId': uuid(9),
            'roomId': room,
            'until': bad,
          }),
          'invalid_until',
        );
      }
    });

    test('reminders are created and cancelled as by the app', () async {
      final f = await Fixture.start();
      f.person('p', [room, other]);
      final due = f.now.add(const Duration(hours: 1));
      final create = {
        'opId': uuid(1),
        'id': uuid(100),
        'roomId': room,
        'dueAt': due.millisecondsSinceEpoch,
        'untilReply': true,
      };
      expect(await f.ok('reminder_create', create), {
        'id': uuid(100),
        'revision': 1,
        'changed': true,
        'duplicate': false,
      });
      final job = f.store.job(uuid(100))!;
      expect(job['state'], 'queued');
      expect(job['conversation'], {
        'accountId': account,
        'roomId': room,
        'network': 'telegram',
      });
      expect(job['dueAt'], due.toIso8601String());
      expect(job['untilReply'], isTrue);
      expect(
        await f.error('reminder_create', {...create, 'opId': uuid(2)}),
        'already_exists',
      );
      for (final bad in [f.now, f.now.add(const Duration(seconds: 30))]) {
        expect(
          await f.error('reminder_create', {
            ...create,
            'opId': uuid(3),
            'id': uuid(103),
            'dueAt': bad.millisecondsSinceEpoch,
          }),
          'invalid_due_at',
        );
      }
      // The repeated request still answers after the time has passed.
      f.now = f.now.add(const Duration(hours: 2));
      expect((await f.ok('reminder_create', create))['duplicate'], isTrue);

      final cancel = {'opId': uuid(4), 'id': uuid(100)};
      expect((await f.ok('reminder_cancel', cancel))['revision'], 2);
      expect(f.store.job(uuid(100))!['state'], 'cancelled');
      expect(
        (await f.ok('reminder_cancel', {
          ...cancel,
          'opId': uuid(5),
        }))['changed'],
        isFalse,
      );
      expect(
        await f.error('reminder_cancel', {'opId': uuid(6), 'id': uuid(200)}),
        'not_found',
      );
      f.store.saveJob({...job, 'id': uuid(101), 'state': 'done'});
      expect(
        await f.error('reminder_cancel', {'opId': uuid(7), 'id': uuid(101)}),
        'too_late',
      );
      expect(
        await f.error('reminder_cancel', {'opId': uuid(8), 'id': 'schedule-1'}),
        'invalid_request',
      );
    });

    test('a repeated opId is executed once', () async {
      final f = await Fixture.start();
      final request = {'opId': uuid(1), 'roomId': room, 'placement': 'aside'};
      await f.ok('set_placement', request);
      f.put('org:$room', {'placement': 'inbox'}); // A later device change.
      expect(await f.ok('set_placement', request), {
        'entity': room,
        'revision': 1,
        'changed': true,
        'duplicate': true,
      });
      expect(f.value('org:$room')['placement'], 'inbox');
      expect(f.store.outbox, hasLength(1));
      expect(
        await f.error('set_placement', {...request, 'placement': 'inbox'}),
        'op_id_reused',
      );
      expect(
        await f.error('move_down', {
          'opId': uuid(1),
          'roomId': room,
          'until': 0,
        }),
        'op_id_reused',
      );
    });

    test('a slow loop answers pending; the repeat gets the outcome', () async {
      final f = await Fixture.start(
        writeWait: const Duration(milliseconds: 80),
      );
      f.looping = false;
      final request = {'opId': uuid(1), 'roomId': room, 'placement': 'aside'};
      expect(await f.error('set_placement', request), 'pending');
      // Still queued: not queued twice.
      expect(await f.error('set_placement', request), 'pending');
      expect(f.wakes, 1);
      expect(
        await f.error('set_placement', {...request, 'placement': 'inbox'}),
        'op_id_reused',
      );
      f.api.drain();
      expect(await f.ok('set_placement', request), {
        'entity': room,
        'revision': 1,
        'changed': true,
        'duplicate': true,
      });
      expect(f.store.outbox, hasLength(1));
    });

    test('an outcome lost in a crash is recovered from the command', () async {
      final f = await Fixture.start();
      final request = {'opId': uuid(1), 'roomId': room, 'placement': 'aside'};
      await f.ok('set_placement', request);
      final key = 'local-api-op:${uuid(1)}';
      final record =
          jsonDecode(f.store.checkpoint(key)!) as Map<String, dynamic>
            ..remove('outcome')
            ..addAll({'key': 'org:$room', 'entity': room, 'base': 0});
      f.store.setCheckpoint(key, jsonEncode(record));
      expect(await f.ok('set_placement', request), {
        'entity': room,
        'revision': 1,
        'changed': true,
        'duplicate': true,
      });
      // Recorded but never executed: executed now.
      f.store.setCheckpoint(
        'local-api-op:${uuid(2)}',
        f.store.checkpoint(key)!,
      );
      expect(
        (await f.ok('set_placement', {
          ...request,
          'opId': uuid(2),
        }))['duplicate'],
        isFalse,
      );
      expect(f.store.outbox, hasLength(1));
    });

    test('the queue is bounded', () async {
      final f = await Fixture.start(writeWait: const Duration(milliseconds: 1));
      f.looping = false;
      Map<String, Object> request(int n) => {
        'opId': uuid(n),
        'roomId': room,
        'until': 0,
      };
      for (var n = 0; n < LocalApi.maxQueued; n++) {
        expect(await f.error('move_down', request(n)), 'pending');
      }
      expect(await f.error('move_down', request(99)), 'busy');
      f.api.drain();
      expect((await f.ok('move_down', request(0)))['duplicate'], isTrue);
      expect(await f.error('move_down', request(99)), 'pending');
    });

    test('refuses what it could not publish or read', () async {
      final f = await Fixture.start();
      final request = {'roomId': room, 'placement': 'aside'};
      f.put('org:$room', {'future': 'x' * LocalApi.maxValueBytes});
      expect(
        await f.error('set_placement', {'opId': uuid(1), ...request}),
        'value_too_large',
      );
      f.put('org:$room', {'pinOrder': secret});
      expect(
        await f.error('set_placement', {'opId': uuid(2), ...request}),
        'invalid_stored_state',
      );
      f.put('org:$room', [secret]);
      expect(
        await f.error('set_placement', {'opId': uuid(3), ...request}),
        'invalid_stored_state',
      );
      expect(f.store.outbox, isEmpty);
    });

    test('invalid writes never reach the queue', () async {
      final f = await Fixture.start();
      final good = {'opId': uuid(1), 'roomId': room, 'placement': 'aside'};
      for (final bad in [
        {...good, 'opId': 'x'},
        {...good}..remove('opId'),
        {...good, 'placement': 'ignored'},
        {...good, 'placement': 'groups'},
        {...good, 'entity': 'person:x'},
        {...good, 'roomId': 'person:x'},
        {...good, 'value': {}},
      ]) {
        expect(await f.error('set_placement', bad), 'invalid_request');
      }
      for (final op in [
        'metadata.put',
        'device.trust',
        'worker.pairing',
        'metadata.resync',
        'schedule.create',
        'transcript.request',
      ]) {
        expect(await f.error(op, good), 'unknown_op');
      }
      expect(f.wakes, 0);
    });
  }, skip: socketPath);

  group('with devices', () {
    test('a change reaches two devices; a pending edit conflicts', () async {
      final f = await Fixture.start();
      final phone = Device(), mac = Device();
      await phone.replica.queueMetadata('org:$room', {
        'nickname': 'Old',
        'future': 1,
      });
      await phone.publish(f);
      await phone.receive(f);
      await mac.receive(f);
      // The Mac edits offline while the API moves the chat.
      await mac.replica.queueMetadata('org:$room', {'nickname': 'Mine'});
      await f.ok('set_placement', {
        'opId': uuid(1),
        'roomId': room,
        'placement': 'aside',
      });
      await phone.receive(f);
      final shown = phone.replica.values['org:$room']!;
      expect(shown['placement'], 'aside');
      expect(shown['nickname'], 'Old');
      expect(shown['future'], 1);
      expect(phone.replica.conflicts, isEmpty);

      await mac.publish(f);
      await mac.receive(f);
      final conflict = mac.replica.conflicts['org:$room']!;
      expect((conflict['existingValue'] as Map)['placement'], 'aside');
      expect((conflict['proposedValue'] as Map)['nickname'], 'Mine');
      // The worker keeps the accepted state.
      expect(f.value('org:$room')['placement'], 'aside');
    });

    test('a device edit received first is merged, not overwritten', () async {
      final f = await Fixture.start();
      f.looping = false;
      f.put('org:$room', {'nickname': 'Old', 'placement': 'inbox'});
      final answer = f.ok('set_placement', {
        'opId': uuid(1),
        'roomId': room,
        'placement': 'aside',
      });
      while (f.wakes == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      // The loop reconciles the journal before it drains the queue.
      f.device(
        PersonalOperation(
          opId: 'device-edit',
          kind: 'metadata.put',
          entityId: 'org:$room',
          baseRevision: 1,
          createdAt: f.now,
          payload: const {
            'value': {'nickname': 'New', 'placement': 'inbox'},
          },
        ),
      );
      f.api.drain();
      expect((await answer)['revision'], 3);
      expect(f.value('org:$room')['nickname'], 'New');
      expect(f.value('org:$room')['placement'], 'aside');
    });

    test('a later Move down on a device wins over a waiting one', () async {
      final f = await Fixture.start();
      f.looping = false;
      final answer = f.error('move_down', {
        'opId': uuid(1),
        'roomId': room,
        'until': f.now.millisecondsSinceEpoch,
      });
      while (f.wakes == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final later = f.now.millisecondsSinceEpoch + 1000;
      f.device(
        PersonalOperation(
          opId: 'device-move',
          kind: 'metadata.put',
          entityId: 'moved-down:$room',
          createdAt: f.now,
          payload: {
            'value': {'until': 0, 'at': later},
          },
        ),
      );
      f.api.drain();
      expect(await answer, 'superseded');
      expect(f.value('moved-down:$room'), {'until': 0, 'at': later});
    });

    test('a reminder reaches a device and its cancel hides it', () async {
      final f = await Fixture.start();
      final phone = Device();
      await f.ok('reminder_create', {
        'opId': uuid(1),
        'id': uuid(100),
        'roomId': room,
        'dueAt': f.now.add(const Duration(days: 1)).millisecondsSinceEpoch,
      });
      await phone.receive(f);
      expect(phone.replica.reminders[uuid(100)]!['state'], 'queued');
      await f.ok('reminder_cancel', {'opId': uuid(2), 'id': uuid(100)});
      await phone.receive(f);
      expect(phone.replica.reminders[uuid(100)]!['state'], 'cancelled');
    });
  }, skip: socketPath);

  test('logs and errors carry no content or identifiers', () async {
    final f = await Fixture.start();
    f.put('org:!$secret', {'pinOrder': secret});
    final answers = <String>[];
    for (final (op, input) in [
      (secret, {}),
      ('conversation', {'roomId': secret}),
      (
        'set_placement',
        {'opId': uuid(1), 'roomId': '!$secret', 'placement': 'aside'},
      ),
      ('reminder_cancel', {'opId': uuid(2), 'id': uuid(3)}),
      ('transcript', {'roomId': '!$secret', 'eventId': '\$$secret'}),
    ]) {
      final raw = await f.raw(op, utf8.encode(jsonEncode(input)));
      expect(raw, contains('"ok":false'));
      answers.add(raw);
    }
    final output = [...answers, ...f.logs].join('\n');
    expect(output, isNot(contains(secret)));
    expect(output, isNot(contains('0000')));
    expect(f.logs, [
      'Local API set_placement refused:invalid_stored_state',
      'Local API reminder_cancel refused:not_found',
    ]);
  }, skip: socketPath);
}
