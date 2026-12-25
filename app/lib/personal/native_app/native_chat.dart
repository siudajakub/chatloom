// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/bridge_contact_search.dart';
import 'package:chatloom/personal/chat_handles.dart';
import 'package:chatloom/personal/network_chat_actions.dart';
import 'package:chatloom/personal/ui/contact_sheet.dart';
import 'package:chatloom/personal/ui/notion_network_filter.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';
import 'package:url_launcher/url_launcher.dart';

/// A one-to-one chat as its own network's app knows it: enough to open it
/// there and, on WhatsApp, to call the person. Android only: the Mac shows
/// neither calls nor "Open in …".
@immutable
class NativeChat {
  const NativeChat._(this.network, this.id);

  /// `whatsapp`, `messenger` or `instagram`.
  final String network;

  /// WhatsApp: the full number, digits only. Messenger: the person's numeric
  /// Facebook ID. Instagram: the username.
  final String id;

  String get appName => notionNetworkLabel(network);

  /// The menu value of "Open in …".
  String get action => '$actionPrefix$network:$id';
  static const actionPrefix = 'native:';

  /// Tells two chats on one network apart: the number, ID or username.
  String get label => network == 'whatsapp' ? '+$id' : id;

  /// Lets tests run as Android on a Linux host. Null: the platform.
  @visibleForTesting
  static bool? debugSupported;

  static bool get supported => debugSupported ?? PlatformInfos.isAndroid;

  static final _whatsappGhost = RegExp(r'^@(?:sh-)?whatsapp_(\d{7,15}):');
  static final _metaGhost = RegExp(r'^@[a-z0-9-]+_(\d{5,20}):');
  static final _phone = RegExp(r'^\+(\d{7,15})$');
  static final _instagramName = RegExp(r'^@([A-Za-z0-9._]{1,30})$');

  /// Null for groups, other networks, and people whose network ID this
  /// device does not know (yet: see [load]).
  static NativeChat? of(Room room) {
    if (!supported ||
        room.membership != Membership.join ||
        !room.isDirectChatForDisplay) {
      return null;
    }
    final network = NetworkChatFeatures.of(room).network;
    final person = room.directChatMatrixIDForDisplay;
    if (network == null || person == null) return null;
    String? identifier(ContactIdentifierKind kind, RegExp shape) {
      for (final found in contactIdentifiers(room, person)) {
        if (found.kind != kind) continue;
        final match = shape.firstMatch(found.value);
        if (match != null) return match[1];
      }
      return null;
    }

    final id = switch (network) {
      'whatsapp' =>
        _whatsappGhost.firstMatch(person)?[1] ??
            identifier(ContactIdentifierKind.phone, _phone) ??
            _numbers[room.client]?[person],
      'messenger' => _metaGhost.firstMatch(person)?[1],
      'instagram' => identifier(ContactIdentifierKind.username, _instagramName),
      _ => null,
    };
    return id == null ? null : NativeChat._(network, id);
  }

  /// WhatsApp numbers by ghost, from the bridge's contact list. In memory
  /// only, per client.
  static final _numbers = Expando<Map<String, String>>('whatsapp numbers');

  /// Finds what [of] still misses for [rooms]; true when it found any.
  ///
  /// The person's member event may not be in memory yet (Instagram usernames
  /// are there). WhatsApp chats use hidden IDs (`lid-…`) and the bridge keeps
  /// numbers out of profiles, but its contact list, which the search uses
  /// too, has the numbers of people saved on the phone.
  static Future<bool> load(
    Iterable<Room> rooms, {
    @visibleForTesting BridgeDirectory? directory,
  }) async {
    if (!supported) return false;
    final missing = [
      for (final room in rooms)
        if (directPeerOf(room) != null && of(room) == null) room,
    ];
    if (missing.isEmpty) return false;
    await ChatHandleIndex.loadMissingPeers(missing);
    for (final room in missing) {
      final person = directPeerOf(room);
      if (person == null ||
          of(room) != null ||
          NetworkChatFeatures.of(room).network != 'whatsapp') {
        continue;
      }
      final bridges = [
        for (final bridge in discoverBridges([room]))
          if (bridge.ownsGhost(person)) bridge,
      ];
      if (bridges.isEmpty) continue;
      final source = directory ?? BridgeDirectory.of(room.client);
      await source.probe(bridges);
      await source.loadContacts(bridges);
      final numbers = _numbers[room.client] ??= {};
      for (final bridge in bridges) {
        for (final entry
            in source.stateOf(bridge).contacts ??
                const <BridgeRemoteContact>[]) {
          final ghost = entry.contact.ghostId;
          if (ghost == null || !bridge.ownsGhost(ghost)) continue;
          for (final raw in entry.contact.identifiers) {
            if (!raw.startsWith('tel:')) continue;
            final number = _phone.firstMatch(raw.substring(4))?[1];
            if (number != null) numbers[ghost] = number;
          }
        }
      }
    }
    return missing.any((room) => of(room) != null);
  }

  /// The chats of [rooms] (a merged person's sources), each once.
  static List<NativeChat> all(Iterable<Room> rooms) =>
      {for (final room in rooms) ?of(room)}.toList();

  /// Links to try in order: the app itself, then the network's website.
  List<Uri> get links => switch (network) {
    'whatsapp' => [
      Uri.parse('whatsapp://send?phone=$id'),
      Uri.parse('https://wa.me/$id'),
    ],
    'messenger' => [
      Uri.parse('fb-messenger://user-thread/$id'),
      Uri.parse('https://www.facebook.com/messages/t/$id'),
    ],
    _ => [Uri.parse('https://ig.me/m/$id')],
  };

  /// False when nothing on this device takes any of the [links].
  Future<bool> open({
    @visibleForTesting Future<bool> Function(Uri link)? launch,
  }) async {
    launch ??= (link) => launchUrl(link, mode: LaunchMode.externalApplication);
    for (final link in links) {
      try {
        if (await launch(link)) return true;
      } catch (_) {
        // No app takes this link: try the next one.
      }
    }
    return false;
  }

  @override
  bool operator ==(Object other) =>
      other is NativeChat && other.network == network && other.id == id;
  @override
  int get hashCode => Object.hash(network, id);

  @override
  String toString() => 'NativeChat($network, redacted)';
}
