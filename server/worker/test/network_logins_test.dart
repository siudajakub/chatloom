// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_worker/src/health.dart';
import 'package:personal_worker/src/network_logins.dart';
import 'package:personal_worker/src/store.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

class _UnusedDatabase implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected database access');
}

class _Client extends Client {
  _Client(http.Client httpClient)
    : super(
        'network logins fixture',
        database: _UnusedDatabase(),
        httpClient: httpClient,
      );
  @override
  String? get userID => '@fixture:beeper.com';
}

void main() {
  final start = DateTime.utc(2026, 12, 24, 12);
  late DateTime now;
  late WorkerStore store;
  late WorkerHealth health;
  late _Client client;
  late NetworkLogins logins;
  late List<http.Request> requests;
  late Map<String, http.Response Function()> answers;

  void bridge(String bot, String protocol) {
    final room = Room(id: '!$protocol:beeper.local', client: client)
      ..partial = false
      ..setState(
        StrippedStateEvent(
          type: 'm.bridge',
          content: {
            'bridgebot': bot,
            'protocol': {'id': protocol},
          },
          senderId: bot,
          stateKey: protocol,
        ),
      );
    client.rooms.add(room);
  }

  http.Response whoami(List<Map<String, Object?>> states) => http.Response(
    jsonEncode({
      'status': 200,
      'body': {
        'bridge_bot': '@fixturebot:beeper.local',
        'logins': [
          for (final state in states) {'id': 'private-login', 'state': state},
        ],
      },
    }),
    200,
  );

  Future<List<String>> poll([Duration after = NetworkLogins.interval]) async {
    now = now.add(after);
    logins.pollIfDue();
    await logins.idle;
    health.syncSucceeded();
    return [for (final issue in health.issues()) issue.code];
  }

  setUp(() {
    now = start;
    requests = [];
    answers = {};
    store = WorkerStore(sqlite3.openInMemory());
    health = WorkerHealth(store, clock: () => now);
    client = _Client(
      MockClient((request) async {
        requests.add(request);
        final name = request.url.pathSegments.reversed.elementAt(2);
        return answers[name]!();
      }),
    );
    client
      ..homeserver = Uri.parse('https://matrix.beeper.com')
      ..accessToken = 'fixture-token';
    logins = NetworkLogins(client, health, clock: () => now);
  });
  tearDown(() => store.close());

  test('asks each bridge through the homeserver with its own token', () async {
    bridge('@sh-whatsappbot:beeper.local', 'whatsappgo');
    bridge('@sh-whatsappbot:beeper.local', 'whatsapp');
    answers['sh-whatsapp'] = () => whoami([
      {'state_event': 'CONNECTED'},
    ]);
    expect(await poll(), isEmpty);
    final request = requests.single;
    expect(request.url.host, 'matrix.beeper.com');
    expect(
      request.url.path,
      '/_hungryserv/fixture/_matrix/asmux/mxauth/appservice/fixture/'
      'sh-whatsapp/exec/http_proxy',
    );
    expect(request.headers['Authorization'], 'Bearer fixture-token');
    final body = jsonDecode(request.body) as Map;
    expect(body['method'], 'GET');
    expect(body['path'], '/_matrix/provision/v3/whoami');
    // Not due again within the interval.
    await poll(const Duration(minutes: 1));
    expect(requests, hasLength(1));
  });

  test('a refused login is reported, a removed one is not', () async {
    bridge('@sh-whatsappbot:beeper.local', 'whatsapp');
    final since = start.subtract(const Duration(hours: 1));
    answers['sh-whatsapp'] = () => whoami([
      {'state_event': 'CONNECTED'},
      {
        'state_event': 'BAD_CREDENTIALS',
        'timestamp': since.millisecondsSinceEpoch ~/ 1000,
      },
    ]);
    expect(await poll(), ['network_signed_out:whatsapp']);
    expect(health.issues().single.since, since);
    // The user's own sign-out removes the login from the bridge.
    answers['sh-whatsapp'] = () => whoami([]);
    expect(await poll(), isEmpty);
  });

  test('a failing bridge keeps its last state and is asked less', () async {
    bridge('@sh-signalbot:beeper.local', 'signal');
    answers['sh-signal'] = () => whoami([
      {'state_event': 'CONNECTED', 'user_action': 'RELOGIN'},
    ]);
    expect(await poll(), isEmpty); // First seen now, no time of its own.
    answers['sh-signal'] = () => http.Response('{}', 502);
    expect(await poll(), ['network_signed_out:signal']);
    expect(await poll(), ['network_signed_out:signal']);
    expect(requests, hasLength(2), reason: 'Backs off after a failure');
    await poll();
    expect(requests, hasLength(3));
  });

  test('a bridge without this API is left alone', () async {
    bridge('@sh-discordbot:beeper.local', 'discord');
    answers['sh-discord'] = () => http.Response('{}', 404);
    expect(await poll(), isEmpty);
    expect(await poll(const Duration(hours: 1)), isEmpty);
    expect(requests, hasLength(1));
  });

  test('other homeservers and other bots are never asked', () async {
    bridge('@sh-whatsappbot:example.invalid', 'whatsapp');
    bridge('@../x:beeper.local', 'signal');
    await poll();
    bridge('@sh-telegrambot:beeper.local', 'telegram');
    client.homeserver = Uri.parse('https://beeper.com.example.invalid');
    await poll();
    expect(requests, isEmpty);
  });
}
