// SPDX-License-Identifier: AGPL-3.0-or-later
// A message of the watch asks for its permission again right before every
// request; one of the phone never does. Offline.
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../notion/conversation_test_support.dart';

void main() {
  late ConversationRoom room;
  late int requests, questions;
  late bool allowed;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
    final client = ConversationClient()
      ..homeserver = Uri.parse('https://example.invalid');
    room = ConversationRoom(client, '!fixture:example.invalid');
    PersonalPrivacy.bind(client);
    addTearDown(() => PersonalPrivacy.forget(client));
    requests = questions = 0;
    allowed = true;
  });

  Future<bool> permission() async {
    questions++;
    return allowed;
  }

  /// What the SDK runs for a message once its turn has come.
  Future<String?> request({bool lost = false}) =>
      room.client.wrapOutgoingRequest!(
        room,
        EventTypes.Message,
        {'msgtype': MessageTypes.Text, 'body': 'Fictional'},
        'fixture-transaction',
        () async {
          requests++;
          if (lost) throw TimeoutException('fictional');
          return r'$accepted';
        },
      );

  Matcher refused({required bool requested}) => throwsA(
    isA<SendNotPermitted>()
        .having((error) => error.requested, 'requested', requested)
        // The SDK neither tries this again nor keeps it to itself.
        .having((error) => error.error, 'error', MatrixError.M_FORBIDDEN),
  );

  test('refused from the start, nothing runs', () async {
    allowed = false;
    var started = false;
    await expectLater(
      PersonalPrivacy.withSendPermission(permission, () async {
        started = true;
        return request();
      }),
      refused(requested: false),
    );
    expect((started, requests), (false, 0));
  });

  test('taken back while the message waits for its turn, it does not '
      'leave', () async {
    final turn = Completer<void>();
    final sending = PersonalPrivacy.withSendPermission(permission, () async {
      await turn.future;
      return request();
    });
    allowed = false;
    turn.complete();
    await expectLater(sending, refused(requested: false));
    expect(requests, 0);
  });

  test('taken back between two requests, the first may have arrived', () async {
    await expectLater(
      PersonalPrivacy.withSendPermission(permission, () async {
        await expectLater(
          request(lost: true),
          throwsA(isA<TimeoutException>()),
        );
        allowed = false;
        return request();
      }),
      refused(requested: true),
    );
    expect(requests, 1);
  });

  test('allowed, it leaves; without a permission nobody is asked', () async {
    expect(
      await PersonalPrivacy.withSendPermission(permission, request),
      r'$accepted',
    );
    expect(questions, 2);
    allowed = false;
    expect(
      await PersonalPrivacy.withSendPermission(null, request),
      r'$accepted',
    );
    expect(await request(), r'$accepted');
    expect((questions, requests), (2, 3));
  });
}
