// SPDX-License-Identifier: AGPL-3.0-or-later
// `suggest` of wear/PROTOCOL.md. Fictional offline fixtures only: nothing is
// sent and nothing is paid for.
import 'dart:async';

import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:chatloom/personal/worker_readiness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:personal_core/personal_core.dart';

import '../suggestions/suggestion_test_support.dart';
import 'watch_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late WatchFixture phone;
  late WatchRoom room;
  late FakeSuggestions suggestions;
  late Map<String, Object?> params;

  setUp(() async {
    phone = await WatchFixture.create();
    room = WatchRoom(phone.client, '!anna:example.invalid');
    room.last(r'$one', 'Coming tonight?');
    suggestions = phone.phone.suggestions = FakeSuggestions(phone.client);
    params = {'chatId': 'r:${room.id}'};
  });

  void policy(SuggestionPolicy policy) =>
      phone.personal.values[suggestionPolicyEntity] = policy.toJson();

  test('a tap gets up to three texts for the chat it names', () async {
    expect(await phone.ok('suggest', params: params), {
      'suggestions': ['Sure', 'Not today', 'Later?'],
    });
    final ask = suggestions.asks.single;
    expect(ask.target.id, room.id);
    expect(ask.surface, isFalse);
    expect(ask.replyTo, isNull);
    await phone.ok(
      'suggest',
      params: {
        ...params,
        'replyTo': r'$one',
        'avoid': ['Sure'],
      },
    );
    expect(suggestions.asks.last.replyTo?.eventId, r'$one');
    expect(suggestions.asks.last.avoid, ['Sure']);
    expect(room.sent, isEmpty);
  });

  test('malformed parameters are refused', () async {
    for (final avoid in [
      'Sure',
      [1],
      [''],
      ['x' * 401],
      [for (var i = 0; i < 13; i++) 'Text $i'],
    ]) {
      expect(
        await phone.error('suggest', params: {...params, 'avoid': avoid}),
        'bad_request',
      );
    }
    expect(await phone.error('suggest'), 'bad_request');
    expect(suggestions.asks, isEmpty);
  });

  test('a repeated request never pays twice, running or answered', () async {
    suggestions.gate = Completer<void>();
    final first = phone.request('suggest', params: params, id: 'same-request');
    final again = phone.request('suggest', params: params, id: 'same-request');
    while (suggestions.asks.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    suggestions.gate!.complete();
    expect(await first, await again);
    expect(
      await phone.request('suggest', params: params, id: 'same-request'),
      await first,
    );
    expect(suggestions.asks, hasLength(1));
    // A new tap is a new request.
    await phone.ok('suggest', params: params);
    expect(suggestions.asks, hasLength(2));
  });

  test('a failure that was paid for is not repeated, another one is', () async {
    suggestions.failure = const SuggestionException(
      SuggestionProblems.timeout,
      sent: true,
    );
    for (var i = 0; i < 2; i++) {
      final answer = await phone.request('suggest', params: params, id: 'paid');
      expect(answer['error'], 'timeout');
    }
    expect(suggestions.asks, hasLength(1));
    suggestions.failure = const SuggestionException(
      SuggestionProblems.notReady,
    );
    for (var i = 0; i < 2; i++) {
      final answer = await phone.request('suggest', params: params, id: 'free');
      expect(answer['error'], 'not_ready');
    }
    expect(suggestions.asks, hasLength(3));
  });

  test('every refusal has a code the watch knows', () async {
    for (final MapEntry(key: code, value: error) in const {
      SuggestionErrors.busy: 'not_ready',
      SuggestionErrors.notConfigured: 'not_ready',
      SuggestionErrors.unavailable: 'not_ready',
      SuggestionProblems.offline: 'not_ready',
      SuggestionProblems.notAllowed: 'not_allowed',
      SuggestionProblems.noMessages: 'not_allowed',
      SuggestionErrors.expired: 'timeout',
      SuggestionErrors.failed: 'internal',
      SuggestionErrors.creditEmpty: 'internal',
    }.entries) {
      suggestions.failure = SuggestionException(code);
      expect(await phone.error('suggest', params: params), error, reason: code);
    }
  });

  test('the app lock is checked before the request and before the '
      'answer', () async {
    phone.appLock = true;
    expect(
      await phone.error('suggest', params: params, secure: false),
      'content_hidden',
    );
    expect(suggestions.asks, isEmpty);
    // With a screen lock on the watch it may ask.
    await phone.ok('suggest', params: params);
    // Set while the answer is on its way.
    phone.appLock = false;
    suggestions.asks.clear();
    suggestions.gate = Completer<void>();
    final answer = phone.error('suggest', params: params, secure: false);
    while (suggestions.asks.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    phone.appLock = true;
    suggestions.gate!.complete();
    expect(await answer, 'content_hidden');
  });

  test('without a worker the phone looks for it once, then says so', () async {
    suggestions.ready = false;
    expect(await phone.error('suggest', params: params), 'not_ready');
    expect(phone.phone.catchUps, 1);
    expect(suggestions.asks, isEmpty);
  });

  test('a chat without suggestions says so and is refused', () async {
    Future<Map> row() async =>
        ((await phone.ok('inbox'))['chats'] as List).single as Map;
    expect(await row(), isNot(contains('suggest')));
    policy(SuggestionPolicy(chatsOff: {room.id}));
    expect((await row())['suggest'], isFalse);
    expect(
      ((await phone.ok('messages', params: params))['chat'] as Map)['suggest'],
      isFalse,
    );
    await phone.bridge.refresh();
    expect(
      ((phone.transport.published.last['chats'] as List).single
          as Map)['suggest'],
      isFalse,
    );
    expect(await phone.error('suggest', params: params), 'not_allowed');

    policy(SuggestionPolicy.defaults);
    room.state(beeperDisappearingTimerKey, {
      'type': 'after_read',
      'timer': 60000,
    });
    expect((await row())['suggest'], isFalse);
    expect(await phone.error('suggest', params: params), 'not_allowed');
    expect(suggestions.asks, isEmpty);
  });

  test('hello tells whether suggestions exist, also right after a '
      'start', () async {
    Future<Object?> offered() async => (await phone.ok('hello'))['suggestions'];
    expect(await offered(), isFalse);
    phone.personal.workerReadiness = heartbeat();
    expect(await offered(), isTrue);
    // The new process has not heard from the worker yet.
    await phone.restart();
    expect(phone.personal.workerReadiness, isNull);
    expect(await offered(), isTrue);
    policy(const SuggestionPolicy(enabled: false));
    expect(await offered(), isFalse);
    policy(SuggestionPolicy.defaults);
    phone.personal.workerReadiness = WorkerReadiness(
      receivedAt: DateTime.now(),
      suggestions: 'not_configured',
    );
    expect(await offered(), isFalse);
    phone.appLock = true;
    expect(
      await phone.ok('hello', secure: false),
      isNot(contains('suggestions')),
    );
  });
}
