// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'package:matrix/matrix.dart';
import 'health.dart';
import 'matrix_transport.dart' show ensureRoomState;

typedef NetworkBridge = ({String name, String network});

/// Asks the bridges now and then whether their networks are still signed in,
/// the way the app does (`BridgeHealthMonitor`): provisioning `whoami` with
/// the session's own access token, through the homeserver only. Works on
/// Beeper homeservers; elsewhere it asks nothing.
///
/// A sign-out the user asked for removes the login from the bridge, so only
/// logins that are still there but refused by the network are reported.
/// Everything here is optional: no failure reaches the daemon loop.
class NetworkLogins {
  static const interval = Duration(minutes: 15);

  /// After failures, and for bridges without this API.
  static const maxInterval = Duration(hours: 6);
  static const timeout = Duration(seconds: 20);
  static const maxBridges = 32;
  static const _maxAnswerBytes = 256000;

  final Client client;
  final WorkerHealth health;
  final DateTime Function() clock;
  final _asked = <String, _Bridge>{};
  DateTime? _nextAt;
  Future<void>? _active;

  NetworkLogins(this.client, this.health, {DateTime Function()? clock})
    : clock = clock ?? DateTime.now;

  /// Completes when the running poll ended (tests).
  Future<void> get idle => _active ?? Future<void>.value();

  /// Starts a poll beside the loop when one is due.
  void pollIfDue() {
    final now = clock();
    final next = _nextAt;
    if (_active != null || (next != null && now.isBefore(next))) return;
    _nextAt = now.add(interval);
    _active = _poll().catchError((_) {}).whenComplete(() => _active = null);
  }

  Future<void> _poll() async {
    final homeserver = client.homeserver;
    if (homeserver == null ||
        homeserver.scheme != 'https' ||
        !RegExp(
          r'(^|\.)beeper(-staging|-dev)?\.com$',
        ).hasMatch(homeserver.host)) {
      return;
    }
    for (final room in client.rooms.toList()) {
      await ensureRoomState(client, room);
    }
    final bridges = networkBridges(client.rooms);
    _asked.removeWhere(
      (name, _) => !bridges.any((bridge) => bridge.name == name),
    );
    for (final bridge in bridges) {
      final state = _asked.putIfAbsent(bridge.name, _Bridge.new);
      final now = clock();
      if (state.nextAt?.isAfter(now) ?? false) continue;
      try {
        final since = signedOutSince(await _whoami(homeserver, bridge), now);
        state
          ..failures = 0
          ..signedOutSince = since
          ..known = true
          ..nextAt = null;
      } on _NoSuchApi {
        state
          ..signedOutSince = null
          ..known = true
          ..nextAt = now.add(maxInterval);
      } catch (_) {
        // The last answer stands until the bridge answers again.
        state.failures++;
        final wait = interval * (1 << state.failures.clamp(1, 5));
        state.nextAt = now.add(wait > maxInterval ? maxInterval : wait);
      }
    }
    final signedOut = <String, DateTime>{};
    final unknown = <String>{};
    for (final bridge in bridges) {
      final state = _asked[bridge.name]!;
      if (!state.known) unknown.add(bridge.network);
      final since = state.signedOutSince;
      if (since != null) signedOut[bridge.network] = since;
    }
    health.networks(signedOut, unknown: unknown);
  }

  Future<Object?> _whoami(Uri homeserver, NetworkBridge bridge) async {
    final userId = client.userID!;
    final user = userId.substring(1, userId.indexOf(':'));
    final authorization = 'Bearer ${client.accessToken!}';
    final hungry = homeserver.pathSegments.contains('_hungryserv');
    final response = await client.httpClient
        .post(
          homeserver.replace(
            pathSegments: [
              ...homeserver.pathSegments.where((segment) => segment.isNotEmpty),
              if (!hungry) ...['_hungryserv', user],
              ...['_matrix', 'asmux', 'mxauth', 'appservice', user],
              ...[bridge.name, 'exec', 'http_proxy'],
            ],
          ),
          headers: {
            'Authorization': authorization,
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'method': 'GET',
            'path': '/_matrix/provision/v3/whoami',
            'query': Uri(queryParameters: {'user_id': userId}).query,
            'headers': {
              'Authorization': [authorization],
              'Content-Type': ['application/json'],
            },
          }),
        )
        .timeout(timeout);
    if (response.statusCode == 404 || response.statusCode == 405) {
      throw const _NoSuchApi();
    }
    if (response.statusCode != 200 ||
        response.bodyBytes.length > _maxAnswerBytes) {
      throw const FormatException();
    }
    final answer = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
    if (answer['status'] == 404 || answer['status'] == 405) {
      throw const _NoSuchApi();
    }
    if (answer['status'] != 200) throw const FormatException();
    final body = answer['body'];
    return body is String
        ? jsonDecode(utf8.decode(base64.decode(base64.normalize(body))))
        : body;
  }
}

class _Bridge {
  int failures = 0;
  bool known = false;
  DateTime? signedOutSince;
  DateTime? nextAt;
}

class _NoSuchApi implements Exception {
  const _NoSuchApi();
}

/// The bridges declared in room state, by bot: bbctl and Beeper name a
/// bridge's bot `@<bridge>bot:beeper.local`.
List<NetworkBridge> networkBridges(Iterable<Room> rooms) {
  final bot = RegExp(r'^@([a-z0-9-]{1,64})bot:beeper\.local$');
  final found = <String, NetworkBridge>{};
  for (final room in rooms) {
    for (final type in const [
      'm.bridge',
      'uk.half-shot.bridge',
      'com.beeper.bridge',
    ]) {
      for (final state in room.states[type]?.values ?? <StrippedStateEvent>[]) {
        final id = state.content['bridgebot'];
        final protocol = state.content['protocol'];
        if (id is! String || protocol is! Map) continue;
        final name = bot.firstMatch(id)?.group(1);
        final network = canonicalNetworkId(protocol['id']);
        if (name == null || network == null || network == 'matrix') continue;
        if (found.length < NetworkLogins.maxBridges) {
          found[name] ??= (name: name, network: network);
        }
      }
    }
  }
  return found.values.toList();
}

/// Same names as the app's `canonicalNetwork`; others keep their own id.
String? canonicalNetworkId(Object? protocol) {
  if (protocol is! String) return null;
  final id = protocol.trim().toLowerCase();
  if (!RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(id)) return null;
  return switch (id) {
    'facebook' || 'facebookgo' || 'meta' => 'messenger',
    'instagramgo' => 'instagram',
    'telegramgo' => 'telegram',
    'whatsappgo' => 'whatsapp',
    'slackgo' => 'slack',
    'signalgo' => 'signal',
    'discordgo' => 'discord',
    _ => id,
  };
}

/// Since when a login in a `whoami` answer needs a new sign-in; null when
/// none does.
DateTime? signedOutSince(Object? whoami, DateTime now) {
  if (whoami is! Map || whoami['bridge_bot'] is! String) {
    throw const FormatException();
  }
  final logins = whoami['logins'];
  DateTime? since;
  for (final login in logins is List ? logins : const []) {
    final state = login is Map ? login['state'] : null;
    if (state is! Map ||
        !(const {
              'BAD_CREDENTIALS',
              'LOGGED_OUT',
            }.contains(state['state_event']) ||
            state['user_action'] == 'RELOGIN')) {
      continue;
    }
    final seconds = state['timestamp'];
    var at = now;
    if (seconds is num && seconds > 0) {
      final reported = DateTime.fromMillisecondsSinceEpoch(
        (seconds * 1000).round(),
        isUtc: true,
      );
      if (reported.isBefore(now)) at = reported;
    }
    if (since == null || at.isBefore(since)) since = at;
  }
  return since;
}
