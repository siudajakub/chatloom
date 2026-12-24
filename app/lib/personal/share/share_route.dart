// SPDX-License-Identifier: AGPL-3.0-or-later

/// Which chat of a share target (a merged person has one per network) the
/// shared photos, videos and files go to. A chat whose network is signed
/// out, or whose bridge refuses the kind of file, is never picked silently:
/// it stays visible with its reason and cannot be chosen.
library;

import 'package:chatloom/personal/bridge_health.dart';
import 'package:chatloom/personal/bridge_health_monitor.dart';
import 'package:chatloom/personal/capabilities.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/ui/notion_network_filter.dart';
import 'package:chatloom/widgets/share_scaffold_dialog.dart';
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';

/// One chat a share can go through.
class ShareRouteOption {
  final Room room;

  /// Network as `PersonalClient.networkOf` names it (`unknown` when native).
  final String network;

  /// Why this chat can't take the share now; null when it can.
  final String? blocked;

  /// A problem that does not stop the send ("Reconnecting").
  final String? warning;

  const ShareRouteOption({
    required this.room,
    required this.network,
    this.blocked,
    this.warning,
  });

  bool get deliverable => blocked == null;

  String get label => notionNetworkLabel(network);

  @override
  String toString() =>
      'ShareRouteOption($network${deliverable ? '' : ' blocked'})';
}

/// The chats of one target with the preselected one.
class ShareRoutePlan {
  /// Every chat of the target: deliverable ones first, in the target's
  /// order (the route the merged chat would take now, then by recency).
  final List<ShareRouteOption> options;

  /// The last network used for this chat when it can still deliver, else
  /// the first deliverable one; null when none can.
  final ShareRouteOption? preselected;

  const ShareRoutePlan(this.options, this.preselected);

  List<ShareRouteOption> get deliverable =>
      options.where((o) => o.deliverable).toList();

  /// Why nothing can be sent ([preselected] is null).
  String? get blockedReason =>
      preselected != null ? null : options.firstOrNull?.blocked;

  /// More than one network to choose from.
  bool get hasChoice => deliverable.length > 1;
}

/// Orders [rooms] (best first) into a plan. [blockedReason] and [warning]
/// judge one chat; [lastRoomId] is the chat used last time for this target.
ShareRoutePlan planShareRoute(
  List<Room> rooms, {
  required String? Function(Room room) blockedReason,
  String? Function(Room room)? warning,
  String? Function(Room room) networkOf = _networkOf,
  String? lastRoomId,
}) {
  final options = [
    for (final room in rooms)
      ShareRouteOption(
        room: room,
        network: networkOf(room) ?? 'unknown',
        blocked: blockedReason(room),
        warning: warning?.call(room),
      ),
  ];
  final ordered = [
    ...options.where((o) => o.deliverable),
    ...options.where((o) => !o.deliverable),
  ];
  final last = lastRoomId == null
      ? null
      : ordered.where((o) => o.deliverable && o.room.id == lastRoomId);
  return ShareRoutePlan(
    List.unmodifiable(ordered),
    last?.firstOrNull ?? ordered.where((o) => o.deliverable).firstOrNull,
  );
}

String? _networkOf(Room room) => PersonalClient.networkOf(room);

/// The bridge feature a file of [mimeType] is sent as.
BridgeFeature shareFeatureOf(String? mimeType) =>
    switch (MatrixFile.msgTypeFromMime(mimeType ?? '')) {
      MessageTypes.Image => BridgeFeature.image,
      MessageTypes.Video => BridgeFeature.video,
      MessageTypes.Audio => BridgeFeature.audio,
      _ => BridgeFeature.upload,
    };

/// The type of a shared file: its declared type, else from its name.
String? shareMimeOf(FileShareItem item) =>
    item.value.mimeType ??
    lookupMimeType(item.value.name) ??
    (item.value.path.isEmpty ? null : lookupMimeType(item.value.path));

/// Why [room] cannot take shared [items], or null. Files are checked by
/// their type only: photos and videos are compressed for the network before
/// upload, so the source's size and resolution don't decide here.
String? shareUnavailableReason(Room room, List<ShareItem> items) {
  for (final item in items) {
    if (item is! FileShareItem) continue;
    final mime = shareMimeOf(item);
    final result = RoomCapabilities.forFeature(
      shareFeatureOf(mime),
      room,
      media: mime == null ? null : BridgeMediaRequest(mimeType: mime),
    );
    if (result.status == CapabilityStatus.unavailable) {
      return result.reason.isEmpty
          ? 'This network does not accept this file.'
          : result.reason;
    }
  }
  return null;
}

/// A signed-out network takes nothing: the bridge would accept the event and
/// never deliver it. Null when the network is not known to be signed out.
String? signedOutReason(Room room, {BridgeHealthMonitor? monitor}) {
  final problem = (monitor ?? BridgeHealthMonitor.of(room.client)).problemFor(
    room,
  );
  if (problem == null || problem.state != BridgeHealthState.loggedOut) {
    return null;
  }
  return '${problem.label} is signed out';
}

/// A network problem worth showing next to a chat that can still send.
String? networkWarning(Room room, {BridgeHealthMonitor? monitor}) {
  final problem = (monitor ?? BridgeHealthMonitor.of(room.client)).problemFor(
    room,
  );
  if (problem == null || problem.state == BridgeHealthState.loggedOut) {
    return null;
  }
  return problem.summary.isEmpty ? problem.title : problem.summary;
}
