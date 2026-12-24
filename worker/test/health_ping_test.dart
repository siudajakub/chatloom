// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:personal_worker/src/health.dart';
import 'package:personal_worker/src/health_ping.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  late List<http.Request> requests;
  late FutureOr<http.Response> Function() answer;
  late HealthPing ping;

  setUp(() {
    now = DateTime.utc(2026, 12, 24, 12);
    requests = [];
    answer = () => http.Response('{}', 200);
    ping = HealthPing(
      relayUrl: Uri.parse('http://127.0.0.1:8088/internal/reminder'),
      token: 'fixture-token',
      timeout: const Duration(milliseconds: 50),
      clientFactory: () => MockClient((request) async {
        requests.add(request);
        return answer();
      }),
      clock: () => now,
    );
  });

  test('codes and times only, to the relay\'s own gateway', () async {
    final since = DateTime.utc(2026, 12, 24, 11);
    await ping.sendIfDue([(code: WorkerIssues.keyRejected, since: since)]);
    final request = requests.single;
    expect(request.method, 'POST');
    expect('${request.url}', 'http://127.0.0.1:8088/internal/health');
    expect(request.headers['Authorization'], 'Bearer fixture-token');
    expect(request.followRedirects, isFalse);
    expect(jsonDecode(request.body), {
      'v': 1,
      'issues': [
        {
          'code': 'ai_key_rejected',
          'since': since.millisecondsSinceEpoch ~/ 1000,
        },
      ],
    });
  });

  test('once a minute, whatever the gateway answers', () async {
    answer = () => http.Response('{}', 503);
    await ping.sendIfDue(const []);
    await ping.sendIfDue(const []);
    expect(requests, hasLength(1));
    now = now.add(HealthPing.interval);
    answer = () => throw http.ClientException('refused');
    await ping.sendIfDue(const []);
    now = now.add(HealthPing.interval);
    answer = () => Completer<http.Response>().future;
    await ping.sendIfDue(const []);
    expect(requests, hasLength(3));
    // A clock set back must not silence it.
    now = now.subtract(const Duration(days: 1));
    answer = () => http.Response('{}', 200);
    await ping.sendIfDue(const []);
    expect(requests, hasLength(4));
  });
}
