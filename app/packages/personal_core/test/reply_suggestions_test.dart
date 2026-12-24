// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

import 'package:personal_core/personal_core.dart';
import 'package:test/test.dart';

SuggestionMessage message(String text, {bool own = false}) => SuggestionMessage(
  at: '2026-11-10 17:00',
  own: own,
  sender: own ? 'me' : 'Sam',
  text: text,
);

SuggestionRequest request(List<SuggestionMessage> messages, {int? replyTo}) =>
    SuggestionRequest(
      id: 'suggest-12345678',
      createdAt: DateTime.utc(2026, 11, 10, 16),
      now: '2026-11-10 17:00',
      group: true,
      style: ' short ',
      messages: messages,
      replyTo: replyTo,
    );

void main() {
  test('a request survives the way to the worker', () {
    final sent = request([message('hi', own: true), message('hey')]);
    final read = SuggestionRequest.tryParse(jsonDecode(jsonEncode(sent)))!;
    expect(read.toJson(), sent.toJson());
    expect(read.messages.first.own, true);
    expect(read.style, 'short');
  });

  test('malformed or newer requests are not acted on', () {
    final json = request([message('hi')]).toJson();
    for (final bad in <Object?>[
      null,
      'text',
      {...json, 'version': 2},
      {...json, 'id': 'other'},
      {...json, 'messages': <Object>[]},
      {...json, 'replyTo': 1},
      {...json, 'style': 'x' * 4001},
    ]) {
      expect(SuggestionRequest.tryParse(bad), isNull);
    }
  });

  test('a long chat loses its oldest messages, never the answered one', () {
    final messages = [
      for (var i = 0; i < 80; i++) message('$i ${'ż' * 700}'),
    ];
    final last = request(messages).fitted();
    expect(last.isValid, true);
    expect(last.messages.last.text, startsWith('79 '));
    final old = request(messages, replyTo: 3).fitted();
    expect(old.isValid, true);
    expect(old.messages[old.replyTo!].text, startsWith('3 '));
    expect(old.messages.last.text, startsWith('79 '));
    final near = request(messages, replyTo: 78).fitted();
    expect(near.messages[near.replyTo!].text, startsWith('78 '));
  });

  test('a result carries texts or a known code', () {
    final result = SuggestionResult.of('suggest-12345678', ['a', 'b']);
    expect(SuggestionResult.tryParse(result.toJson())!.suggestions, ['a', 'b']);
    expect(
      SuggestionResult.tryParse({
        'version': 1,
        'id': 'suggest-12345678',
        'error': 'private detail',
      })!.error,
      SuggestionErrors.failed,
    );
  });

  test('settings: on by default, unreadable ones send nothing', () {
    expect(SuggestionPolicy.fromValue(null).enabled, true);
    expect(SuggestionPolicy.fromValue({'version': 2}).enabled, false);
    expect(SuggestionPolicy.fromValue('x').enabled, false);
    const policy = SuggestionPolicy(
      style: ' mine ',
      networksOff: {'slack'},
      chatsOff: {'!a:x'},
    );
    final read = SuggestionPolicy.fromValue(policy.toJson());
    expect(read.effectiveStyle, 'mine');
    expect(read.allows(roomId: '!b:x', network: 'signal'), true);
    expect(read.allows(roomId: '!a:x', network: 'signal'), false);
    expect(read.allows(roomId: '!b:x', network: 'slack'), false);
    expect(SuggestionPolicy.defaults.effectiveStyle, defaultSuggestionStyle);
  });
}
