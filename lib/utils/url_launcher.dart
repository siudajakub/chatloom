// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:chatloom/config/app_config.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/personal/stickers/sticker_pack_import.dart';
import 'package:chatloom/personal/stickers/sticker_pack_sheet.dart';
import 'package:chatloom/widgets/adaptive_dialogs/show_notion_adaptive_dialog.dart';
import 'package:chatloom/widgets/adaptive_dialogs/show_ok_cancel_alert_dialog.dart';
import 'package:chatloom/widgets/adaptive_dialogs/user_dialog.dart';
import 'package:chatloom/widgets/future_loading_dialog.dart';
import 'package:chatloom/widgets/matrix.dart';
import 'package:collection/collection.dart' show IterableExtension;
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:punycode/punycode.dart';
import 'package:url_launcher/url_launcher_string.dart';

import '../widgets/adaptive_dialogs/public_room_dialog.dart';
import 'app_deep_link.dart';
import 'platform_infos.dart';

class UrlLauncher {
  /// The url to open.
  final String? url;

  /// The visible name in the GUI. For example the name of a markdown link
  /// which may differ from the actual url to open.
  final String? name;

  final BuildContext context;

  /// What a link in a message may open outside the app.
  static const openableSchemes = {
    'https', 'http', 'mailto', 'tel', 'sms', 'geo', //
  };

  const UrlLauncher(this.context, this.url, [this.name]);

  Future<void> launchUrl() async {
    final l10n = L10n.of(context);
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    final url = this.url;
    if (url == null || url.trim().isEmpty) {
      scaffoldMessenger.showSnackBar(
        const SnackBar(content: Text('Couldn’t open this link.')),
      );
      return;
    }
    if (url.toLowerCase().startsWith(AppConfig.deepLinkPrefix) ||
        url.toLowerCase().startsWith(AppConfig.inviteLinkPrefix) ||
        {'#', '@', '!', '+', '\$'}.contains(url[0]) ||
        url.toLowerCase().startsWith(AppConfig.schemePrefix)) {
      return openMatrixToUrl();
    }
    // A Telegram or WhatsApp sticker pack opens its pack sheet ("Add N
    // stickers"); the sheet still offers the network's own app.
    final stickerPack = StickerPackLink.parse(url);
    if (stickerPack != null) {
      await showStickerPackSheet(
        context,
        client: Matrix.of(context).client,
        link: stickerPack,
      );
      return;
    }
    final uri = Uri.tryParse(url);
    if (uri == null) {
      // we can't open this thing
      scaffoldMessenger.showSnackBar(
        const SnackBar(content: Text('Couldn’t open this link.')),
      );
      return;
    }

    // Anyone can write a link. Other schemes could open a local file, a
    // network share (it leaks the system login) or a command of another app.
    if (!openableSchemes.contains(uri.scheme)) {
      scaffoldMessenger.showSnackBar(
        const SnackBar(content: Text('Couldn’t open this link.')),
      );
      return;
    }

    if (name != null && url != name) {
      // If there is a name which differs from the url, we need to make sure
      // that the user can see the actual url before opening the browser.
      final consent = await showOkCancelAlertDialog(
        context: context,
        title: l10n.openLinkInBrowser,
        message: url,
        okLabel: l10n.open,
        cancelLabel: l10n.cancel,
      );
      if (consent != OkCancelResult.ok) return;
    }

    if (!{'https', 'http'}.contains(uri.scheme)) {
      // just launch non-https / non-http uris directly

      // we need to transmute geo URIs on desktop
      if (!PlatformInfos.isMobile && uri.scheme == 'geo') {
        final latlong = uri.path
            .split(';')
            .first
            .split(',')
            .map(double.tryParse)
            .toList();
        if (latlong.length == 2 &&
            latlong.first != null &&
            latlong.last != null) {
          // transmute geo URIs on desktop to openstreetmap links, as those usually can't handle
          // geo URIs
          launchUrlString(
            'https://www.openstreetmap.org/?mlat=${latlong.first}&mlon=${latlong.last}#map=16/${latlong.first}/${latlong.last}',
          );
          return;
        }
      }
      launchUrlString(url);
      return;
    }
    if (uri.host.isEmpty) {
      scaffoldMessenger.showSnackBar(
        const SnackBar(content: Text('Couldn’t open this link.')),
      );
      return;
    }
    // okay, we have either an http or an https URI.
    // As some platforms have issues with opening unicode URLs, we are going to help
    // them out by punycode-encoding them for them ourself.
    final newHost = punycodeHost(uri.host);
    // Force LaunchMode.externalApplication, otherwise url_launcher will default
    // to opening links in a webview on mobile platforms.
    launchUrlString(
      uri.replace(host: newHost).toString(),
      mode: LaunchMode.externalApplication,
    );
  }

  /// [host] with every non-ASCII label punycode-encoded. A label with a
  /// malformed `%` escape (or one the encoder rejects) leaves the host as
  /// it is: the browser decides, instead of the link throwing.
  @visibleForTesting
  static String punycodeHost(String host) {
    try {
      return host
          .split('.')
          .map((hostPartEncoded) {
            final hostPart = Uri.decodeComponent(hostPartEncoded);
            final hostPartPunycode = punycodeEncode(hostPart);
            return hostPartPunycode != '$hostPart-'
                ? 'xn--$hostPartPunycode'
                : hostPart;
          })
          .join('.');
    } catch (_) {
      return host;
    }
  }

  Future<void> openMatrixToUrl() async {
    final matrix = Matrix.of(context);
    final url = this.url!.replaceFirst(
      AppConfig.deepLinkPrefix,
      AppConfig.inviteLinkPrefix,
    );

    // The identifier might be a matrix.to url and needs escaping. Or, it might have multiple
    // identifiers (room id & event id), or it might also have a query part.
    // All this needs parsing.
    final identityParts =
        url.parseIdentifierIntoParts() ??
        Uri.tryParse(url)?.host.parseIdentifierIntoParts() ??
        Uri.tryParse(url)?.pathSegments
            .lastWhereOrNull((_) => true)
            ?.parseIdentifierIntoParts();
    if (identityParts == null) {
      return; // no match, nothing to do
    }
    if (identityParts.primaryIdentifier.sigil == '#' ||
        identityParts.primaryIdentifier.sigil == '!') {
      // we got a room! Let's open that one
      final roomIdOrAlias = identityParts.primaryIdentifier;
      final event = identityParts.secondaryIdentifier;
      var room =
          matrix.client.getRoomByAlias(roomIdOrAlias) ??
          matrix.client.getRoomById(roomIdOrAlias);
      var roomId = room?.id;
      // we make the servers a set and later on convert to a list, so that we can easily
      // deduplicate servers added via alias lookup and query parameter
      final servers = <String>{};
      if (room == null && roomIdOrAlias.sigil == '#') {
        // we were unable to find the room locally...so resolve it
        final response = await showFutureLoadingDialog(
          context: context,
          future: () => matrix.client.getRoomIdByAlias(roomIdOrAlias),
        );
        final result = response.result;
        if (result != null) {
          roomId = result.roomId;
          servers.addAll(result.servers!);
          room = matrix.client.getRoomById(roomId!);
        }
      }
      servers.addAll(identityParts.via);
      if (!context.mounted) return;
      if (room != null) {
        if (room.isSpace) return;
        // ChatLoom's own link opens what the inbox row opens.
        if (AppDeepLink.matches(this.url!)) {
          final location = await AppDeepLink.location(room, eventId: event);
          if (context.mounted) context.go(location);
          return;
        }
        // we have the room, so....just open it
        if (event != null) {
          context.go(
            '/${Uri(pathSegments: ['rooms', room.id], queryParameters: {'event': event})}',
          );
        } else {
          context.go('/rooms/${room.id}');
        }
        return;
      } else {
        if (!context.mounted) return;
        await showNotionAdaptiveDialog<void>(
          context: context,
          barrierDismissible: true,
          builder: (c) =>
              PublicRoomDialog(roomAlias: identityParts.primaryIdentifier),
        );
      }
      if (roomIdOrAlias.sigil == '!') {
        if (!context.mounted) return;
        if (await showOkCancelAlertDialog(
              useRootNavigator: false,
              context: context,
              title: 'Join this chat?',
              okLabel: 'Join',
            ) ==
            OkCancelResult.ok) {
          roomId = roomIdOrAlias;
          if (!context.mounted) return;
          final client = matrix.client;
          final response = await showFutureLoadingDialog(
            context: context,
            future: () async {
              final joined = await client.joinRoom(
                roomIdOrAlias,
                via: servers.isNotEmpty ? servers.toList() : null,
              );
              // Open it once sync has it, not after a fixed wait (CS-34).
              if (client.getRoomById(joined)?.membership != Membership.join) {
                try {
                  await client
                      .waitForRoomInSync(joined, join: true)
                      .timeout(const Duration(seconds: 10));
                } on TimeoutException {
                  // Open it anyway; the chat fills in when sync catches up.
                }
              }
              return joined;
            },
          );
          if (response.error != null) return;
          if (!context.mounted) return;
          if (event != null) {
            context.go(
              Uri(
                pathSegments: ['rooms', response.result!],
                queryParameters: {'event': event},
              ).toString(),
            );
          } else {
            context.go('/rooms/${response.result!}');
          }
        }
      }
    } else if (identityParts.primaryIdentifier.sigil == '@') {
      final userId = identityParts.primaryIdentifier;
      var noProfileWarning = false;
      final profileResult = await showFutureLoadingDialog(
        context: context,
        future: () =>
            matrix.client.getProfileFromUserId(userId).catchError((_) {
              noProfileWarning = true;
              return Profile(userId: userId);
            }),
      );
      if (!context.mounted) return;
      await UserDialog.show(
        context: context,
        profile: profileResult.result!,
        noProfileWarning: noProfileWarning,
      );
    }
  }
}
