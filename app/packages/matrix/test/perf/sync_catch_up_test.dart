// SPDX-License-Identifier: AGPL-3.0-or-later
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:matrix/encryption.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/database/sqflite_box.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vodozemac/vodozemac.dart' as vod;

import '../fake_client.dart';

// Run from packages/matrix with dart test -r expanded and select one case
// with --plain-name for separate-process comparisons. Setup, JSON parsing
// and encryption of the synthetic input are outside the measured section.
void main() {
  for (final lifted in [false, true]) {
    test('catch-up, lifted cache limits = $lifted', () async {
      final directory = await Directory.systemTemp.createTemp('catch-up');
      final oldBoxes = Box.maxCachedValues;
      final oldSessions = KeyManager.maxCachedInboundGroupSessions;
      if (lifted) {
        Box.maxCachedValues = 100000;
        KeyManager.maxCachedInboundGroupSessions = 100000;
      }
      addTearDown(() async {
        Box.maxCachedValues = oldBoxes;
        KeyManager.maxCachedInboundGroupSessions = oldSessions;
        await directory.delete(recursive: true);
      });
      var eventQueries = 0;
      var eventReadUs = 0;
      var sessionQueries = 0;
      final sessionTable = RegExp(r'\bbox_inbound_group_session\b');
      // Test-only instrumentation from sqflite, using the resolved SDK version.
      // ignore: experimental_member_use
      final factory = SqfliteDatabaseFactoryLogger(
        databaseFactoryFfi,
        options: SqfliteLoggerOptions(
          log: (event) {
            if (event is! SqfliteLoggerSqlEvent || event.name != 'query')
              return;
            if (event.sql.contains('box_events')) {
              eventQueries++;
              eventReadUs += event.sw?.elapsedMicroseconds ?? 0;
            }
            if (sessionTable.hasMatch(event.sql)) sessionQueries++;
          },
        ),
      );
      final sqlite = await factory.openDatabase('${directory.path}/db');
      await sqlite.execute("PRAGMA key = 'synthetic benchmark key'");
      expect(await sqlite.rawQuery('PRAGMA cipher_version'), isNotEmpty);
      final database = await MatrixSdkDatabase.init(
        'benchmark',
        database: sqlite,
        sqfliteFactory: factory,
        fileStorageLocation: directory.uri,
      );
      final client = await getClient(database: database, logLevel: Level.error);
      addTearDown(() => client.dispose(closeDatabase: true));
      Logs().level = Level.error;
      final keys = client.encryption!.keyManager;
      final sessions = <int, vod.GroupSession>{};
      const sender = '@bridge:example.org';
      String roomId(int i) => '!bridge$i:example.org';
      for (var i = 0; i < 600; i++) {
        if (i % 10 == 0) continue;
        final session = sessions[i] = vod.GroupSession();
        await keys.setInboundGroupSession(
          roomId(i % 300),
          session.sessionId,
          client.identityKey,
          {
            'algorithm': AlgorithmTypes.megolmV1AesSha2,
            'room_id': roomId(i % 300),
            'session_id': session.sessionId,
            'session_key': session.sessionKey,
          },
        );
      }

      Map<String, dynamic> room(int i, int count, int batch) {
        final id = roomId(i);
        final session = sessions[i + (batch.isOdd ? 300 : 0)];
        final events = [
          for (var j = 0; j < count; j++)
            {
              'event_id': '\$event-$i-$batch-$j',
              'sender': sender,
              'origin_server_ts': 1700000000000 + batch * 100 + j,
              'type': session == null
                  ? EventTypes.Message
                  : EventTypes.Encrypted,
              'content': session == null
                  ? {'msgtype': 'm.text', 'body': 'hello'}
                  : {
                      'algorithm': AlgorithmTypes.megolmV1AesSha2,
                      'session_id': session.sessionId,
                      'sender_key': client.identityKey,
                      'device_id': 'BRIDGE',
                      'ciphertext': session.encrypt(
                        jsonEncode({
                          'room_id': id,
                          'type': EventTypes.Message,
                          'content': {'msgtype': 'm.text', 'body': 'hello'},
                        }),
                      ),
                    },
            },
        ];
        return {
          if (batch == 0 && session != null)
            'state': {
              'events': [
                {
                  'type': EventTypes.Encryption,
                  'state_key': '',
                  'sender': sender,
                  'event_id': '\$enc-$i',
                  'origin_server_ts': 1700000000000,
                  'content': {'algorithm': AlgorithmTypes.megolmV1AesSha2},
                },
              ],
            },
          'timeline': {
            'events': events,
            'limited': batch == 1 && i % 17 == 0,
            'prev_batch': 'before-$batch-$i',
          },
          'ephemeral': {
            'events': [
              {
                'type': 'm.typing',
                'content': {
                  'user_ids': [sender],
                },
              },
              {
                'type': 'm.receipt',
                'content': {
                  events.last['event_id']: {
                    'm.read': {
                      sender: {'ts': 1700000000000},
                    },
                  },
                },
              },
            ],
          },
          'account_data': {
            'events': [
              {
                'type': 'm.fully_read',
                'content': {'event_id': events.first['event_id']},
              },
            ],
          },
        };
      }

      Future<void> process(Map<String, dynamic> joined, int batch) async {
        final update = SyncUpdate.fromJson(
          jsonDecode(
                jsonEncode({
                  'next_batch': 'batch$batch',
                  'rooms': {'join': joined},
                }),
              )
              as Map<String, dynamic>,
        );
        expect(update.rooms!.join!.length, joined.length);
        eventQueries = 0;
        eventReadUs = 0;
        sessionQueries = 0;
        final clock = Stopwatch()..start();
        var handling = 0;
        await client.database.transaction(() async {
          await client.handleSync(update, direction: Direction.f);
          await client.database.storePrevBatch(update.nextBatch);
          handling = clock.elapsedMicroseconds;
        });
        final total = clock.elapsedMicroseconds;
        stdout.writeln(
          'lifted=$lifted batch=$batch handle_us=$handling '
          'commit_us=${total - handling} total_us=$total '
          'event_queries=$eventQueries event_read_us=$eventReadUs session_queries=$sessionQueries',
        );
      }

      await process({
        for (var i = 0; i < 300; i++) roomId(i): room(i, 1, 0),
      }, 0);
      await process({
        for (var i = 0; i < 300; i++) roomId(i): room(i, 5 + i % 46, 1),
      }, 1);
      for (var i = 2; i < 22; i++) {
        await process({roomId(i): room(i, 2, i)}, i);
      }
      for (var i = 0; i < 300; i++) {
        final latest = client.getRoomById(roomId(i))?.lastEvent;
        final routine = i >= 2 && i < 22;
        final batch = routine ? i : 1;
        final index = routine ? 1 : 4 + i % 46;
        expect(latest?.eventId, '\$event-$i-$batch-$index');
        expect(latest?.body, 'hello');
      }
    }, timeout: const Timeout(Duration(minutes: 6)));
  }
}
