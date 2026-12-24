// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/config/app_config.dart';
import 'package:chatloom/personal/person_location.dart';
import 'package:matrix/matrix.dart';

/// ChatLoom's own links (`pl.personal.chat://chat/…`): "Open on phone" from
/// the watch, and invite links handed over by the browser.
///
/// Any app on the phone can open one, so a link only navigates. It never
/// sends, joins or changes anything by itself.
abstract final class AppDeepLink {
  /// The link that opens the conversation of [roomId].
  static String chat(String roomId) => '${AppConfig.deepLinkPrefix}$roomId';

  static bool matches(String url) {
    final link = url.toLowerCase();
    return link.startsWith(AppConfig.deepLinkPrefix) ||
        AppConfig.deepLinkPrefix == '$link/';
  }

  /// Where the router sends [uri]; null when it is not such a link. A link
  /// without a target (the watch's "Open ChatLoom") opens the inbox.
  static String? redirect(Uri uri) {
    final link = uri.toString();
    if (!matches(link)) return null;
    return link.length <= AppConfig.deepLinkPrefix.length
        ? '/rooms'
        : '/rooms/newprivatechat#$link';
  }

  /// The location of [room]'s conversation: the merged chat when the room
  /// belongs to a person, like a tap on its inbox row.
  static Future<String> location(Room room, {String? eventId}) async {
    await personGroupIdForNotification(room.client, room.id);
    return conversationLocation(room, eventId: eventId);
  }
}
