// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:personal_core/personal_core.dart';
import 'package:personal_worker/src/ports.dart';
import 'package:personal_worker/src/suggestion_provider.dart';
import 'package:test/test.dart';

SuggestionRequest request({List<String> avoid = const [], int? replyTo}) =>
    SuggestionRequest(
      id: 'suggest-12345678',
      createdAt: DateTime.utc(2026, 11, 10, 16),
      now: '2026-11-10 17:00',
      group: false,
      style: 'short',
      messages: const [
        SuggestionMessage(
          at: '2026-11-10 16:58',
          own: true,
          sender: 'me',
          text: 'hi',
        ),
        SuggestionMessage(
          at: '2026-11-10 16:59',
          own: false,
          sender: 'Sam',
          text: 'Dinner on Thursday?',
        ),
      ],
      replyTo: replyTo,
      avoid: avoid,
    );

http.Response answer(
  Object? content, {
  String finish = 'stop',
  String model = 'deepseek/deepseek-v4.1-flash',
  double? cost,
}) => http.Response(
  jsonEncode({
    'model': model,
    if (cost != null) 'usage': {'cost': cost},
    'choices': [
      {
        'finish_reason': finish,
        'message': {'content': content},
      },
    ],
  }),
  200,
);

const good = '{"replies":["yes","no","when"]}';

void main() {
  Future<List<String>> run(
    List<http.Response> answers, {
    List<http.Request>? sent,
    List<double>? costs,
    List<double>? real,
    SuggestionRequest? of,
  }) {
    var next = 0;
    return OpenRouterReplySuggester(
      'key',
      clientFactory: () => MockClient((request) async {
        sent?.add(request);
        return answers[next++];
      }),
    ).suggest(
      of ?? request(),
      (cost) => costs?.add(cost),
      onCost: (cost) => real?.add(cost),
    );
  }

  Matcher fails(String code) => throwsA(
    isA<WorkerFailure>().having((failure) => failure.code, 'code', code),
  );

  test(
    'asks once, only providers that keep nothing, and bounds the cost',
    () async {
      final sent = <http.Request>[];
      final costs = <double>[];
      expect(await run([answer(good)], sent: sent, costs: costs), [
        'yes',
        'no',
        'when',
      ]);
      expect(sent, hasLength(1));
      final body = jsonDecode(sent.single.body) as Map;
      expect(body['model'], replySuggestionModel);
      expect(body['provider']['zdr'], true);
      expect(body['provider']['data_collection'], 'deny');
      expect(costs.single, lessThan(0.02));
    },
  );

  test('marks the answered message and names what was shown before', () {
    final input =
        jsonDecode(suggestionInput(request(replyTo: 0, avoid: ['ok']))) as Map;
    expect(input['messages'][0]['answerThis'], true);
    expect(input['messages'][1].containsKey('answerThis'), false);
    expect(input['alreadySuggested'], ['ok']);
  });

  test('a cut off or empty answer is asked again once, not more', () async {
    final sent = <http.Request>[];
    expect(
      await run([answer(null, finish: 'length'), answer(good)], sent: sent),
      hasLength(3),
    );
    expect(sent, hasLength(2));
    await expectLater(
      run([answer(null, finish: 'length'), answer('')]),
      fails(SuggestionErrors.failed),
    );
  });

  test('a stuck request is asked again once, its price stays open', () async {
    var asked = 0;
    final real = <double>[];
    final suggester = OpenRouterReplySuggester(
      'key',
      firstTimeout: const Duration(milliseconds: 20),
      clientFactory: () => MockClient(
        (_) => asked++ == 0
            ? Completer<http.Response>().future
            : Future.value(answer(good, cost: 0.0002)),
      ),
    );
    expect(
      await suggester.suggest(request(), (_) {}, onCost: real.add),
      hasLength(3),
    );
    expect(asked, 2);
    expect(real, isEmpty);
  });

  test('names the real cost of all attempts, or nothing', () async {
    final real = <double>[];
    await run([
      answer(null, finish: 'length', cost: 0.0005),
      answer(good, cost: 0.00025),
    ], real: real);
    expect(real, [0.00075]);
    await run([
      answer(null, finish: 'length'),
      answer(good, cost: 0.1),
    ], real: real);
    expect(real, hasLength(1));
  });

  test('refusals of the provider keep their meaning', () async {
    for (final (status, code) in [
      (401, SuggestionErrors.keyRejected),
      (402, SuggestionErrors.creditEmpty),
      (429, SuggestionErrors.rateLimited),
      (503, SuggestionErrors.unavailable),
    ]) {
      final sent = <http.Request>[];
      await expectLater(
        run([http.Response('private detail', status)], sent: sent),
        fails(code),
      );
      expect(sent, hasLength(1));
    }
  });

  test('a dated build is the same model, another model is refused', () async {
    expect(
      await run([answer(good, model: 'deepseek/deepseek-v4.1-flash-20261214')]),
      hasLength(3),
    );
    await expectLater(
      run([answer(good, model: 'deepseek/deepseek-v4.1-flash-lite')]),
      fails(SuggestionErrors.failed),
    );
  });

  test('gives up in time', () async {
    final suggester = OpenRouterReplySuggester(
      'key',
      timeout: const Duration(milliseconds: 20),
      clientFactory: () => MockClient((_) => Completer<http.Response>().future),
    );
    await expectLater(
      suggester.suggest(request(), (_) {}),
      fails(SuggestionErrors.unavailable),
    );
  });

  test('without a key nothing is asked', () async {
    await expectLater(
      OpenRouterReplySuggester('').suggest(request(), (_) => fail('asked')),
      fails(SuggestionErrors.notConfigured),
    );
  });

  test('reads the answer: quotes, repeats, shown ones and fences', () {
    expect(
      parseSuggestions(
        '```json\n{"replies":["\\"ok\\"","OK"," sure ","later","x"]}\n```',
        avoid: ['Later'],
      ),
      ['ok', 'sure', 'x'],
    );
    for (final bad in ['', 'text', '{"replies":[]}', '{"replies":[1]}']) {
      expect(() => parseSuggestions(bad), throwsA(isA<WorkerFailure>()));
    }
  });
}
