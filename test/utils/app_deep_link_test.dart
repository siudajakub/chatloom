// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/utils/app_deep_link.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a chat link names its room and goes to the link handler', () {
    final link = AppDeepLink.chat('!fixture:example.invalid');
    expect(link, 'pl.personal.chat://chat/!fixture:example.invalid');
    expect(AppDeepLink.matches(link), isTrue);
    expect(
      AppDeepLink.redirect(Uri.parse(link)),
      '/rooms/newprivatechat#$link',
    );
  });

  test('a link without a target opens the inbox', () {
    for (final link in [
      'pl.personal.chat://chat',
      'pl.personal.chat://chat/',
    ]) {
      expect(AppDeepLink.redirect(Uri.parse(link)), '/rooms', reason: link);
    }
  });

  test('other links are left alone', () {
    for (final link in [
      '/rooms/settings',
      'https://matrix.to/#/!fixture:example.invalid',
      'pl.personal.chat://login?token=x',
      'pl.personal.chat://chatter/x',
    ]) {
      expect(AppDeepLink.redirect(Uri.parse(link)), isNull, reason: link);
    }
  });
}
