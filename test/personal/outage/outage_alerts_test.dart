// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:chatloom/personal/diagnostics/diagnostics_uploader.dart';
import 'package:chatloom/personal/inbox_health.dart';
import 'package:chatloom/personal/outage/outage_alerts.dart';
import 'package:chatloom/personal/outage/outage_help.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/worker_readiness.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/ui/notion/notion_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _token = 'synthetic-health-token-1234567890';

class _UnusedDatabase implements DatabaseApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `OutageWatchPlugin`, as far as Dart sees it.
class _Android {
  bool? enabled;
  String? base, token;
  int configured = 0;
  int cleared = 0;

  Future<Object?> call(MethodCall call) async {
    switch (call.method) {
      case 'setEnabled':
        enabled = call.arguments as bool;
      case 'hasToken':
        return token != null;
      case 'configure':
        configured++;
        final arguments = call.arguments as Map;
        base = arguments['base'] as String;
        token = arguments['token'] as String;
      case 'clear':
        cleared++;
        base = token = null;
      default:
        throw MissingPluginException();
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _Android android;
  late List<http.Request> requests;
  late http.Response Function() answer;
  late DateTime now;
  var user = '@synthetic-owner:example.invalid';
  var on = true;
  var forgotten = 0;
  Uri? endpoint;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    android = _Android();
    requests = [];
    answer = () => http.Response(jsonEncode({'token': _token}), 200);
    now = DateTime(2026, 12, 24, 9);
    user = '@synthetic-owner:example.invalid';
    on = true;
    forgotten = 0;
    endpoint = Uri.parse('https://push.example.invalid$healthTokenPath');
    messenger.setMockMethodCallHandler(OutageTokenSetup.channel, android.call);
  });

  tearDown(
    () => messenger.setMockMethodCallHandler(OutageTokenSetup.channel, null),
  );

  OutageTokenSetup setup() => OutageTokenSetup(
    preferences: SharedPreferences.getInstance,
    endpoint: () => endpoint,
    account: () async => DiagnosticsAccount(
      user,
      () async => {'access_token': 'synthetic-proof'},
      forget: () => forgotten++,
    ),
    enabled: () => on,
    transport: () => MockClient((request) async {
      requests.add(request);
      return answer();
    }),
    clock: () => now,
  );

  test('gets a token with the OpenID proof once and hands it over', () async {
    await setup().refresh();
    expect(requests.single.url.path, '/_personal/health/v1/token');
    expect(requests.single.followRedirects, isFalse);
    final body = jsonDecode(requests.single.body) as Map;
    // Exactly the two fields the gateway checks; no account name.
    expect(body.keys.toSet(), {'account_sha256', 'openid'});
    expect(requests.single.body, isNot(contains('synthetic-owner')));
    expect(android.base, 'https://push.example.invalid');
    expect(android.token, _token);
    expect(android.enabled, isTrue);

    now = now.add(const Duration(days: 30));
    await setup().refresh();
    expect(requests, hasLength(1));
  });

  test('a refused token is replaced, at most once a day', () async {
    await setup().refresh();
    android.token = null; // Android got a 401.
    now = now.add(const Duration(hours: 23));
    await setup().refresh();
    expect(requests, hasLength(1));
    now = now.add(const Duration(hours: 2));
    await setup().refresh();
    expect(requests, hasLength(2));
    expect(android.token, _token);
  });

  test('no answer waits an hour, a refusal a day', () async {
    answer = () => throw http.ClientException('offline');
    await setup().refresh();
    await setup().refresh();
    expect(requests, hasLength(1));
    now = now.add(const Duration(minutes: 61));
    answer = () => http.Response('{}', 403);
    await setup().refresh();
    expect(requests, hasLength(2));
    expect(forgotten, 1);
    now = now.add(const Duration(hours: 5));
    await setup().refresh();
    expect(requests, hasLength(2));
    expect(android.configured, 0);
  });

  test('an unusable token never reaches Android', () async {
    for (final body in [
      '[]',
      'nonsense',
      '{"token":7}',
      '{"token":"short"}',
      jsonEncode({'token': '$_token\r\nX-Other: 1'}),
      jsonEncode({'token': 'x' * 5000}),
    ]) {
      now = now.add(const Duration(days: 2));
      answer = () => http.Response(body, 200);
      await setup().refresh();
    }
    expect(requests, hasLength(6));
    expect(android.configured, 0);
  });

  test('switched off or without a gateway nothing is asked', () async {
    on = false;
    await setup().refresh();
    expect(android.enabled, isFalse);
    on = true;
    endpoint = null;
    await setup().refresh();
    expect(requests, isEmpty);
  });

  test('another account or gateway drops the old token at once', () async {
    await setup().refresh();
    user = '@synthetic-second:example.invalid';
    answer = () => http.Response('{}', 500);
    await setup().refresh();
    expect(requests, hasLength(2));
    expect(android.token, isNull);
  });

  test('signing out clears Android and allows a new setup', () async {
    final client = setup();
    await client.refresh();
    await client.signedOut();
    expect(android.token, isNull);
    expect(android.cleared, greaterThan(0));
    await client.refresh();
    expect(requests, hasLength(2));
    expect(android.token, _token);
  });

  test('a token that arrives after signing out is dropped', () async {
    late OutageTokenSetup client;
    Future<void>? signedOut;
    answer = () {
      signedOut = client.signedOut();
      return http.Response(jsonEncode({'token': _token}), 200);
    };
    client = setup();
    await client.refresh();
    await signedOut;
    expect(android.configured, 0);
  });

  test('a tapped alert opens only known settings pages', () {
    expect(outageRoute('bridge_server_signed_out'), '/rooms/settings/sync');
    expect(outageRoute('server_unreachable'), '/rooms/settings/sync');
    expect(outageRoute('worker_silent'), '/rooms/settings/sync');
    expect(
      outageRoute('push_rejected'),
      '/rooms/settings/notifications/diagnostics',
    );
    expect(
      outageRoute('network_signed_out:whatsapp'),
      '/rooms/settings/networks/whatsapp',
    );
    expect(outageRoute('network_signed_out:../account'), isNull);
    expect(outageRoute('/rooms/settings/account'), isNull);
    expect(outageRoute(null), isNull);
  });

  test('every problem of the server has a row and steps', () {
    for (final code in WorkerIssueCodes.fixed) {
      expect(reportedIssue(code), isNotNull, reason: code);
      if (code == WorkerIssueCodes.pushRejected) continue;
      expect(outageSteps(code), isNotEmpty, reason: code);
    }
  });

  testWidgets('private sync explains how to sign the bridge server in', (
    tester,
  ) async {
    final client = Client('outage help test', database: _UnusedDatabase());
    final personal = PersonalClient.forTesting(
      client,
      openStore: () async => throw StateError('No store in this test'),
    );
    addTearDown(personal.dispose);
    personal.workerReadiness = WorkerReadiness(
      receivedAt: now,
      healthy: true,
      issues: const ['bridge_server_signed_out', 'network_signed_out:signal'],
    );
    Future<void> pump() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: NotionTheme.build(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: OutageHelp(
                key: UniqueKey(),
                personal: personal,
                clock: () => now,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pump();
    expect(find.text('Bridge server is signed out'), findsOneWidget);
    expect(find.textContaining('recovery key'), findsOneWidget);
    // A signed-out network has its own page.
    expect(find.byType(NotionCallout), findsOneWidget);
    // An old heartbeat says nothing about now.
    now = now.add(const Duration(hours: 1));
    await pump();
    expect(find.byType(NotionCallout), findsNothing);
  });
}
