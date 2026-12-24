// SPDX-License-Identifier: AGPL-3.0-or-later
// Asking the paired worker for reply suggestions. Fictional offline fixtures
// only: nothing is sent.
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../wear/watch_test_support.dart';
import 'suggestion_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SuggestionClient client;
  late SuggestionPersonal personal;
  late WireSuggestions service;
  late WatchRoom room;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    PersonalPrivacy.surfaceUnlocked = true;
    client = SuggestionClient();
    personal = SuggestionPersonal(client, MemoryStore());
    PersonalClient.debugUse(client, personal);
    addTearDown(personal.dispose);
    await personal.loadLocal();
    personal.workerReadiness = heartbeat();
    client.devices.addAll([
      FixtureDevice(client, 'WORKER', workerKey),
      FixtureDevice(client, 'LAPTOP', 'fixture-laptop-key'),
    ]);
    service = WireSuggestions(client);
    room = WatchRoom(client, '!anna:example.invalid')
      ..message(r'$one', 'Coming tonight?');
  });

  SuggestionAsk ask({
    List<Room>? sources,
    List<String> avoid = const [],
    bool surface = true,
    Future<void> Function()? beforeSend,
    Future<void> Function()? catchUp,
    Duration atMost = const Duration(seconds: 5),
  }) => SuggestionAsk(
    target: room,
    sources: sources ?? [room],
    avoid: avoid,
    surface: surface,
    beforeSend: beforeSend,
    catchUp: catchUp,
    atMost: atMost,
  );

  Matcher fails(String code, {bool? sent}) => throwsA(
    isA<SuggestionException>()
        .having((e) => e.code, 'code', code)
        .having((e) => e.sent, 'sent', sent ?? anything),
  );

  void answers([List<String> texts = const ['Sure', 'Not today']]) =>
      service.onRequest = (request) => scheduleMicrotask(
        () => service.answer(SuggestionResult.of(request.id, texts)),
      );

  test('one encrypted request to the paired worker, one answer', () async {
    answers();
    expect(await service.suggest(ask(avoid: ['Maybe'])), ['Sure', 'Not today']);
    expect(service.recipients.single.deviceId, 'WORKER');
    final request = service.requests.single;
    expect(request.isValid, isTrue);
    expect(request.messages.single.text, 'Coming tonight?');
    expect(request.avoid, ['Maybe']);
    expect(request.style, defaultSuggestionStyle);
    expect(SuggestionRequest.tryParse(request.toJson()), isNotNull);
  });

  test('the user’s own instruction goes along', () async {
    answers();
    personal.policy(const SuggestionPolicy(style: 'Only questions'));
    await service.suggest(ask());
    expect(service.requests.single.style, 'Only questions');
  });

  test('only a fresh, healthy, verified worker that offers it is asked', () {
    expect(service.available, isTrue);
    for (final other in [
      heartbeat(suggestions: 'not_configured'),
      heartbeat(suggestions: null, version: null),
      heartbeat(version: 2),
      heartbeat(healthy: false),
      heartbeat(verified: false),
      heartbeat(age: const Duration(minutes: 20)),
      heartbeat(deviceKey: 'fixture-unknown-key'),
    ]) {
      personal.workerReadiness = other;
      expect(service.available, isFalse);
    }
    personal.workerReadiness = heartbeat();
    personal.fakeReady = false;
    expect(service.available, isFalse);
    personal.fakeReady = true;
    client.encrypts = false;
    expect(service.available, isFalse);
    client.encrypts = true;
    personal.policy(const SuggestionPolicy(enabled: false));
    expect(service.available, isFalse);
  });

  test('an untrusted or ambiguous worker device gets nothing', () async {
    for (final devices in [
      [FixtureDevice(client, 'WORKER', workerKey, trusted: false)],
      [FixtureDevice(client, 'WORKER', workerKey, shut: true)],
      [
        FixtureDevice(client, 'WORKER', workerKey),
        FixtureDevice(client, 'COPY', workerKey),
      ],
      <DeviceKeys>[],
    ]) {
      client.devices
        ..clear()
        ..addAll(devices);
      await expectLater(
        service.suggest(ask()),
        fails(SuggestionProblems.notReady, sent: false),
      );
    }
    expect(service.requests, isEmpty);
  });

  test('switched off for the chat or its network, by either name', () async {
    final messenger = WatchRoom(
      client,
      '!messenger:example.invalid',
      network: 'facebookgo',
    );
    expect(service.allowsConversation(messenger, [messenger]), isTrue);
    for (final off in ['facebookgo', 'messenger']) {
      personal.policy(SuggestionPolicy(networksOff: {off}));
      expect(service.allowsConversation(messenger, [messenger]), isFalse);
      expect(service.allowsConversation(room, [room]), isTrue);
    }
    personal.policy(SuggestionPolicy(chatsOff: {room.id}));
    await expectLater(
      service.suggest(ask()),
      fails(SuggestionProblems.notAllowed, sent: false),
    );
    expect(service.requests, isEmpty);
  });

  test('one chat with disappearing messages rules out the person', () async {
    final other = WatchRoom(client, '!other:example.invalid')
      ..state(beeperDisappearingTimerKey, {
        'type': 'after_read',
        'timer': 60000,
      });
    await expectLater(
      service.suggest(ask(sources: [room, other])),
      fails(SuggestionProblems.notAllowed, sent: false),
    );
    expect(service.requests, isEmpty);
  });

  test('a chat of the person that is switched off is left out', () async {
    answers();
    final other = WatchRoom(client, '!other:example.invalid')
      ..message(r'$two', 'Elsewhere');
    personal.policy(SuggestionPolicy(chatsOff: {other.id}));
    await service.suggest(ask(sources: [room, other]));
    expect(
      [for (final m in service.requests.single.messages) m.text],
      ['Coming tonight?'],
    );
  });

  test('only the worker’s encrypted answer to this request counts', () async {
    service.onRequest = (request) {
      final result = SuggestionResult.of(request.id, ['Forged']);
      service
        ..answer(result, key: null)
        ..answer(result, key: 'fixture-laptop-key')
        ..answer(result, sender: '@anna:example.invalid')
        ..answer(result, type: 'com.example.other')
        ..answer(
          SuggestionResult.of('suggest-another-request', const ['Other']),
        );
    };
    await expectLater(
      service.suggest(ask(atMost: const Duration(milliseconds: 60))),
      fails(SuggestionProblems.timeout, sent: true),
    );
    // Nothing is asked again by itself.
    expect(service.requests, hasLength(1));
  });

  test('an error of the worker comes through as its code', () async {
    service.onRequest = (request) => scheduleMicrotask(
      () => service.answer(
        SuggestionResult.failure(request.id, SuggestionErrors.dailyBudget),
      ),
    );
    await expectLater(
      service.suggest(ask()),
      fails(SuggestionErrors.dailyBudget, sent: true),
    );
  });

  test('one request at a time in a chat; a cancelled one is dropped', () async {
    final asked = Completer<void>();
    service.onRequest = (_) => asked.complete();
    final first = service.suggest(ask());
    final dropped = expectLater(
      first,
      fails(SuggestionProblems.cancelled, sent: true),
    );
    await expectLater(
      service.suggest(ask()),
      fails(SuggestionErrors.busy, sent: false),
    );
    await asked.future;
    service.cancel(room);
    await dropped;
    answers();
    expect(await service.suggest(ask()), hasLength(2));
  });

  test('an app lock drops the request of the app, not of a watch', () async {
    void lock(SuggestionRequest request) {
      PersonalPrivacy.surfaceUnlocked = false;
      scheduleMicrotask(
        () => service.answer(SuggestionResult.of(request.id, const ['Sure'])),
      );
    }

    addTearDown(() => PersonalPrivacy.surfaceUnlocked = true);
    service.onRequest = lock;
    await expectLater(
      service.suggest(ask()),
      fails(SuggestionProblems.cancelled, sent: true),
    );
    expect(await service.suggest(ask(surface: false)), ['Sure']);
  });

  test('the caller’s last look comes before the sending', () async {
    await expectLater(
      service.suggest(ask(beforeSend: () async => throw StateError('no'))),
      throwsStateError,
    );
    // A rule that changes during that look counts too.
    await expectLater(
      service.suggest(
        ask(
          beforeSend: () async =>
              personal.policy(SuggestionPolicy(chatsOff: {room.id})),
        ),
      ),
      fails(SuggestionProblems.notAllowed, sent: false),
    );
    expect(service.requests, isEmpty);
  });

  test('a failed sending is reported and not repeated', () async {
    service.onRequest = (_) => throw StateError('Fictional outage');
    await expectLater(
      service.suggest(ask()),
      fails(SuggestionProblems.offline, sent: true),
    );
    expect(service.requests, hasLength(1));
  });

  test('without a running sync the news is fetched while waiting', () async {
    var fetched = 0;
    SuggestionRequest? open;
    service.onRequest = (request) => open = request;
    final texts = await service.suggest(
      ask(
        catchUp: () async {
          fetched++;
          service.answer(SuggestionResult.of(open!.id, const ['Sure']));
        },
      ),
    );
    expect(texts, ['Sure']);
    expect(fetched, 1);
  });

  test('an empty chat has nothing to answer', () async {
    room.sourceEvents.clear();
    await expectLater(
      service.suggest(ask()),
      fails(SuggestionProblems.noMessages, sent: false),
    );
  });

  test('every code has a short English line', () {
    for (final code in [
      ...SuggestionErrors.all,
      SuggestionProblems.notReady,
      SuggestionProblems.notAllowed,
      SuggestionProblems.noMessages,
      SuggestionProblems.offline,
      SuggestionProblems.timeout,
      '',
    ]) {
      final text = suggestionErrorText(code);
      expect(text, endsWith('.'));
      expect(text, isNot(contains('suggest_')));
      expect(text.length, lessThan(60));
    }
  });
}
