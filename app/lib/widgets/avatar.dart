// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:chatloom/personal/media/avatar_cache.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/widgets/mxc_image.dart';
import 'package:chatloom/widgets/presence_builder.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

class Avatar extends StatelessWidget {
  final Uri? mxContent;
  final String? name;
  final double size;
  final void Function()? onTap;
  static const double defaultSize = 48;
  final Client? client;
  final String? presenceUserId;
  final Color? presenceBackgroundColor;
  final BorderRadius? borderRadius;
  final IconData? icon;
  final ShapeBorder? shapeBorder;
  final Color? backgroundColor;
  final Color? textColor;

  const Avatar({
    this.mxContent,
    this.name,
    this.size = defaultSize,
    this.onTap,
    this.client,
    this.presenceUserId,
    this.presenceBackgroundColor,
    this.borderRadius,
    this.shapeBorder,
    this.icon,
    this.backgroundColor,
    this.textColor,
    super.key,
  });

  /// Rows and pins of a first screen, and how long it may wait for them.
  static const int firstScreenCount = 18;
  static const Duration firstScreenLimit = Duration(milliseconds: 100);

  static String _cacheKey(Uri? mxContent, int bucket) =>
      '${mxContent}_avatar$bucket';

  /// Brings avatars that are on disk into memory, decoded for [size], so
  /// that rows built next draw them on their first frame instead of
  /// initials. Never asks the network and gives up after [limit]; null when
  /// there is nothing to wait for (no opened cache, no avatars, app locked).
  static Future<void>? warm(
    Client client,
    Iterable<Uri> avatars, {
    required double size,
    required double devicePixelRatio,
    Duration limit = firstScreenLimit,
  }) {
    if (AvatarCache.opened == null || !PersonalPrivacy.surfaceUnlocked) {
      return null;
    }
    final uris = {
      for (final uri in avatars)
        if (uri.isScheme('mxc')) uri,
    }.take(firstScreenCount).toList();
    if (uris.isEmpty) return null;
    final physicalSide = size * devicePixelRatio;
    final account = client.userID;
    var expired = false;
    Future<void> load(Uri uri) async {
      final bytes = await AvatarCache.stored(client, uri, physicalSide);
      if (bytes == null ||
          expired ||
          client.userID != account ||
          !PersonalPrivacy.surfaceUnlocked) {
        return;
      }
      await MxcImage.seedThumbnail(
        client,
        uri,
        bytes,
        cacheKey: _cacheKey(uri, AvatarCache.bucketFor(physicalSide)),
        side: size,
        devicePixelRatio: devicePixelRatio,
        loadBytes: AvatarCache.loadAvatar,
      );
    }

    return Future.wait(uris.map(load)).timeout(
      limit,
      onTimeout: () {
        expired = true;
        return const [];
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final borderRadius =
        this.borderRadius ?? BorderRadius.circular(NotionTokens.avatarRadius);
    final presenceUserId = this.presenceUserId;
    // One memory entry per disk bucket: rows of different sizes share it.
    final bucket = AvatarCache.bucketFor(
      size * MediaQuery.devicePixelRatioOf(context),
    );
    final container = Stack(
      children: [
        SizedBox(
          width: size,
          height: size,
          child: Material(
            color: theme.brightness == Brightness.light
                ? Colors.white
                : Colors.black,
            shape:
                shapeBorder ??
                RoundedSuperellipseBorder(
                  borderRadius: borderRadius,
                  side: BorderSide.none,
                ),
            clipBehavior: Clip.antiAlias,
            child: MxcImage(
              usePlaceholderOnError: true,
              client: client,
              borderRadius: borderRadius,
              key: ValueKey(mxContent.toString()),
              cacheKey: _cacheKey(mxContent, bucket),
              uri: mxContent,
              loadBytes: AvatarCache.loadAvatar,
              retryFailedAfter: const Duration(seconds: 30),
              fit: BoxFit.cover,
              width: size,
              height: size,
              placeholder: (_) => NotionInitialAvatar(
                name: name,
                size: size,
                backgroundColor: backgroundColor,
                textColor: textColor,
                icon: icon,
              ),
            ),
          ),
        ),
        if (presenceUserId != null)
          PresenceBuilder(
            client: client,
            userId: presenceUserId,
            builder: (context, presence) {
              if (presence == null ||
                  (presence.presence == PresenceType.offline &&
                      presence.lastActiveTimestamp == null)) {
                return const SizedBox.shrink();
              }
              final dotColor = presence.presence.isOnline
                  ? Colors.green
                  : presence.presence.isUnavailable
                  ? Colors.orange
                  : Colors.grey;
              return Positioned(
                bottom: -3,
                right: -3,
                // A status change pulses the dot and blends its colour; the
                // first appearance stays still (avatars rebuild on scroll).
                child: NotionPop(
                  trigger: presence.presence,
                  playOnMount: false,
                  child: Container(
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(
                      color:
                          presenceBackgroundColor ?? theme.colorScheme.surface,
                      borderRadius: BorderRadius.circular(32),
                    ),
                    alignment: Alignment.center,
                    child: AnimatedContainer(
                      duration: NotionMotion.of(context, NotionMotion.short),
                      curve: NotionMotion.standard,
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: dotColor,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          width: 1,
                          color: theme.colorScheme.surface,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
      ],
    );
    if (onTap == null) return container;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(onTap: onTap, child: container),
    );
  }
}
