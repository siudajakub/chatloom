// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/wear/watch_history.dart';
import 'package:chatloom/personal/wear/watch_protocol.dart';
import 'package:chatloom/personal/wear/watch_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, Object?> _request([Map<String, Object?> changes = const {}]) => {
  'v': 1,
  'id': 'request-1',
  'method': 'inbox',
  'secure': true,
  'params': <String, Object?>{},
  ...changes,
};

Object? _fixture(String name) =>
    jsonDecode(File('wear/fixtures/$name.json').readAsStringSync());

void main() {
  test('requests are parsed; anything malformed is a bad request', () {
    final request = WatchRequest.parse(_request());
    expect(request.method, WatchMethod.inbox);
    expect(request.secure, isTrue);
    for (final (json, error) in [
      (null, WatchError.badRequest),
      (<Object>[], WatchError.badRequest),
      (_request({'v': 2}), WatchError.unsupported),
      (_request({'v': '1'}), WatchError.badRequest),
      (_request({'id': 7}), WatchError.badRequest),
      (_request({'method': null}), WatchError.badRequest),
      (_request({'method': 'format'}), WatchError.unsupported),
      (_request({'params': 'x'}), WatchError.badRequest),
    ]) {
      expect(() => WatchRequest.parse(json), throwsA(error), reason: '$json');
    }
    // Only a real `true` counts as a watch with a screen lock.
    expect(WatchRequest.parse(_request({'secure': 'true'})).secure, isFalse);
    expect(WatchRequest.parse(_request({'secure': null})).secure, isFalse);
  });

  test('parameters are checked for type, range and length', () {
    const params = WatchParams({
      'text': 'ok',
      'empty': '',
      'number': 5,
      'half': 5.5,
      'flag': true,
      'list': ['a', 'b'],
      'mixed': ['a', 1],
      'actionId': 'action-fixture-1',
    });
    expect(params.text('text'), 'ok');
    expect(params.optionalText('missing'), isNull);
    expect(params.number('number', min: 0, max: 5), 5);
    expect(params.flag('flag'), isTrue);
    expect(params.list<String>('list', max: 2), ['a', 'b']);
    expect(params.actionId, 'action-fixture-1');
    expect(params.account, isNull);
    expect(const WatchParams({'account': 7}).account, isNull);
    expect(const WatchParams({'account': 'name'}).account, 'name');
    for (final read in <Object? Function()>[
      () => params.text('missing'),
      () => params.text('empty'),
      () => params.text('text', max: 1),
      () => params.text('number'),
      () => params.number('number', min: 6, max: 9),
      () => params.number('half', min: 0, max: 9),
      () => params.flag('text'),
      () => params.list<String>('list', max: 1),
      () => params.list<String>('mixed', max: 5),
      () => params.time('text'),
      () => const WatchParams({'actionId': 'short'}).actionId,
      () => const WatchParams({'actionId': 'has spaces in it'}).actionId,
    ]) {
      expect(read, throwsA(WatchError.badRequest));
    }
  });

  test('text is cut without splitting an emoji', () {
    expect(watchClip('abc', 3), 'abc');
    expect(watchClip('abcd', 3), 'abc');
    expect(watchClip('ab😀', 3), 'ab');
  });

  test('a budget ends waiting with `timeout`, and lets steps the answer '
      'does not need fail', () async {
    final budget = WatchBudget(const Duration(milliseconds: 40));
    await expectLater(
      budget.wait(Completer<void>().future),
      throwsA(WatchError.timeout),
    );
    await budget.tryWait(
      () async => throw StateError('offline'),
      atMost: const Duration(seconds: 1),
    );
    expect(budget.remaining, lessThan(const Duration(milliseconds: 40)));
  });

  test('page cursors survive the trip; a damaged one is a bad request', () {
    final cursor = WatchCursor.decode(
      const WatchCursor(1798041600000, r'$id|with|bars').encode(),
    );
    expect(cursor.ts, 1798041600000);
    expect(cursor.eventId, r'$id|with|bars');
    for (final value in ['%%%', 'bm90IGEgbnVtYmVy']) {
      expect(() => WatchCursor.decode(value), throwsA(WatchError.badRequest));
    }
  });

  test('the shared fixtures are in the shape this side writes', () {
    final failure = _fixture('error') as Map;
    expect(
      jsonDecode(watchFailure(failure['id'] as String, WatchError.needsReview)),
      failure,
    );
    final hidden = _fixture('inbox-hidden') as Map;
    const always = {'hidden', 'unread', 'updatedAt', 'chats', 'hasMore'};
    expect(hidden.keys, containsAll(always));
    expect(
      hidden.keys.toSet().difference(always),
      everyElement(isIn(const ['account', 'glance'])),
    );
    final thread = _fixture('messages') as Map;
    final result = thread['result'] as Map<String, dynamic>;
    expect(jsonDecode(watchResult(thread['id'] as String, result)), thread);
  });

  group('settings', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await AppSettings.init(loadWebConfigFile: false);
      await AppSettings.store.clear();
    });

    test(
      'quick replies: defaults, own list, empty list, damaged value',
      () async {
        expect(WatchSettings.enabled, isTrue);
        expect(WatchSettings.quickReplies, WatchSettings.defaultQuickReplies);
        await WatchSettings.setQuickReplies([' Hi ', 'Hi', '', 'Later']);
        expect(WatchSettings.quickReplies, ['Hi', 'Later']);
        await WatchSettings.setQuickReplies([]);
        expect(WatchSettings.quickReplies, isEmpty);
        await WatchSettings.setQuickReplies(WatchSettings.defaultQuickReplies);
        expect(AppSettings.personalWatchQuickReplies.value, isEmpty);
        await AppSettings.personalWatchQuickReplies.setItem('{broken');
        expect(WatchSettings.quickReplies, WatchSettings.defaultQuickReplies);
      },
    );

    test('watches are remembered by hash, and an unknown one is not '
        'secure', () async {
      expect(KnownWatches.any, isFalse);
      expect(KnownWatches.allSecure([]), isFalse);
      expect(await KnownWatches.remember('node-a', secure: true), isTrue);
      expect(await KnownWatches.remember('node-a', secure: true), isFalse);
      expect(AppSettings.personalWatchNodes.value, isNot(contains('node-a')));
      expect(KnownWatches.allSecure(['node-a']), isTrue);
      expect(KnownWatches.allSecure(['node-a', 'node-b']), isFalse);
      // A second watch without a lock decides, connected or not.
      expect(await KnownWatches.remember('node-b', secure: false), isTrue);
      expect(KnownWatches.allSecure(['node-a']), isFalse);
      expect(KnownWatches.isSecure('node-a'), isTrue);
      expect(KnownWatches.isSecure('node-b'), isFalse);
      await AppSettings.personalWatchNodes.setItem('{broken');
      expect(KnownWatches.any, isFalse);
      expect(KnownWatches.allSecure(['node-a']), isFalse);
    });
  });
}
