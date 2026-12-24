// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/automatic_push.dart' show pushAccountDigest;
import 'package:chatloom/personal/diagnostics/diagnostics_uploader.dart'
    show DiagnosticsAccount;
import 'package:chatloom/personal/diagnostics_log.dart';
import 'package:chatloom/personal/inbox_health.dart' show networkRoute;
import 'package:chatloom/personal/worker_readiness.dart' show WorkerIssueCodes;
import 'package:chatloom/utils/platform_infos.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart' show Logs;
import 'package:shared_preferences/shared_preferences.dart';

/// Path that turns an OpenID proof into a health token on the push gateway.
const healthTokenPath = '/_personal/health/v1/token';

/// Gets the read-only health token and hands it to Android, whose
/// `OutageWatchJob` then checks the server without Flutter. The token only
/// reads a status without content; the proof is the one the diagnostics
/// upload uses (account, cache and gateway address included).
class OutageTokenSetup {
  OutageTokenSetup({
    required this.preferences,
    required this.endpoint,
    required this.account,
    required this.enabled,
    http.Client Function()? transport,
    DateTime Function()? clock,
    this.timeout = const Duration(seconds: 20),
  }) : _transport = transport ?? http.Client.new,
       _clock = clock ?? DateTime.now;

  /// Same name as `OutageWatchPlugin.CHANNEL`.
  static const channel = MethodChannel('pl.personal.chat/outage');

  /// Account digest and gateway the token belongs to.
  static const ownerKey = 'personal_outage_owner_v1';
  static const notBeforeKey = 'personal_outage_not_before_v1';

  /// After the gateway answered, with a token or without: a token it keeps
  /// refusing is asked for once a day.
  static const answeredWait = Duration(days: 1);

  /// After no answer at all (offline, or the gateway is down).
  static const unansweredWait = Duration(hours: 1);

  static const maxResponseBytes = 4096;

  /// Only what is safe in a request header.
  static final _usable = RegExp(r'^[A-Za-z0-9._~+/=-]{16,512}$');

  final Future<SharedPreferences> Function() preferences;
  final Uri? Function() endpoint;
  final Future<DiagnosticsAccount?> Function() account;
  final bool Function() enabled;
  final http.Client Function() _transport;
  final DateTime Function() _clock;
  final Duration timeout;

  Future<void>? _running;
  int _generation = 0;

  /// Tells Android whether to watch and, when it has no usable token (none
  /// yet, refused by the gateway, another account or gateway), gets one.
  /// Never throws; shares a run already in progress.
  Future<void> refresh() =>
      _running ??= _refresh().whenComplete(() => _running = null);

  /// The switch was moved: a run that read the old value does not count.
  Future<void> settingChanged() async {
    await _running;
    await refresh();
  }

  Future<void> _refresh() async {
    final generation = _generation;
    try {
      final on = enabled();
      await channel.invokeMethod<void>('setEnabled', on);
      final url = on ? endpoint() : null;
      if (url == null) return;
      final owner = await account();
      if (owner == null || generation != _generation) return;
      final prefs = await preferences();
      final digest = pushAccountDigest(owner.userId);
      final base = url.origin;
      final binding = '$digest $base';
      final same = prefs.getString(ownerKey) == binding;
      // False also after the gateway refused the token (401).
      if (same && await channel.invokeMethod<bool>('hasToken') == true) return;
      final now = _clock();
      final notBefore = prefs.getInt(notBeforeKey);
      if (same &&
          notBefore != null &&
          now.millisecondsSinceEpoch < notBefore &&
          // A clock set back must not stop it for longer than one wait.
          notBefore - now.millisecondsSinceEpoch <=
              answeredWait.inMilliseconds) {
        return;
      }
      // From here on a token of another account or gateway is not used.
      if (!same) {
        await channel.invokeMethod<void>('clear');
        await prefs.setString(ownerKey, binding);
      }
      final (answered, token) = await _request(url, digest, owner);
      if (generation != _generation) return;
      await prefs.setInt(
        notBeforeKey,
        now
            .add(answered ? answeredWait : unansweredWait)
            .millisecondsSinceEpoch,
      );
      if (token == null || !enabled()) return;
      await channel.invokeMethod<void>('configure', {
        'base': base,
        'token': token,
      });
    } catch (error) {
      // No token, account or address in the log.
      Logs().w('[Outage] setup_failed', error.runtimeType.toString());
    }
  }

  /// Whether the gateway answered, and the token it gave.
  Future<(bool, String?)> _request(
    Uri url,
    String digest,
    DiagnosticsAccount owner,
  ) async {
    final transport = _transport();
    try {
      final proof = await owner.openId().timeout(timeout);
      final request = http.Request('POST', url)
        ..followRedirects = false
        ..headers['content-type'] = 'application/json'
        ..body = jsonEncode({'account_sha256': digest, 'openid': proof});
      final response = await transport.send(request).timeout(timeout);
      final bytes = await response.stream
          .expand((chunk) => chunk)
          .take(maxResponseBytes + 1)
          .toList()
          .timeout(timeout);
      final status = response.statusCode;
      if (status == 401 || status == 403) owner.forget?.call();
      if (status != 200 || bytes.length > maxResponseBytes) {
        return (status < 500 && status != 429, null);
      }
      final body = jsonDecode(utf8.decode(bytes));
      final token = body is Map ? body['token'] : null;
      return (true, token is String && _usable.hasMatch(token) ? token : null);
    } on FormatException {
      return (true, null);
    } catch (_) {
      return (false, null);
    } finally {
      transport.close();
    }
  }

  /// The account left this phone: Android forgets the token, stops watching
  /// and removes its alerts.
  Future<void> signedOut() async {
    _generation++;
    try {
      await channel.invokeMethod<void>('clear');
      final prefs = await preferences();
      await prefs.remove(ownerKey);
      await prefs.remove(notBeforeKey);
    } catch (error) {
      Logs().w('[Outage] clear_failed', error.runtimeType.toString());
    }
  }
}

/// Alerts about problems on Android: the setup of the native watcher and
/// what a tap on its notification opens. Does nothing on other platforms,
/// where the inbox row is the only notice.
abstract final class OutageAlerts {
  static final _setup = OutageTokenSetup(
    preferences: SharedPreferences.getInstance,
    endpoint: () => DiagnosticsLog.gatewayUri(healthTokenPath),
    account: DiagnosticsLog.account,
    enabled: () => AppSettings.personalOutageAlerts.value,
  );

  /// Whether this phone can watch a server at all.
  static bool get available =>
      PlatformInfos.isAndroid &&
      DiagnosticsLog.gatewayUri(healthTokenPath) != null;

  /// The app is on screen (start and every return). Android checks the
  /// server itself then (`MainActivity.onResume`); this keeps its token.
  static Future<void> resumed() async {
    if (PlatformInfos.isAndroid) await _setup.refresh();
  }

  static Future<void> settingChanged() async {
    if (PlatformInfos.isAndroid) await _setup.settingChanged();
  }

  static Future<void> signedOut() async {
    if (PlatformInfos.isAndroid) await _setup.signedOut();
  }

  /// Opens the settings page of a tapped alert once an account is signed in
  /// and the first frame is there: now for the tap that started the app, or
  /// when Android reports one.
  static void attach({
    required bool Function() signedIn,
    required void Function(String route) open,
  }) {
    if (!PlatformInfos.isAndroid) return;
    OutageTokenSetup.channel.setMethodCallHandler((call) async {
      if (call.method == 'tapped') await _openTapped(signedIn, open);
    });
    unawaited(_openTapped(signedIn, open));
  }

  static Future<void> _openTapped(
    bool Function() signedIn,
    void Function(String route) open,
  ) async {
    try {
      final route = outageRoute(
        await OutageTokenSetup.channel.invokeMethod<String>('takeTapped'),
      );
      if (route == null) return;
      await WidgetsBinding.instance.endOfFrame;
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (!signedIn()) {
        if (DateTime.now().isAfter(deadline)) return;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      open(route);
    } catch (error) {
      Logs().w('[Outage] open_failed', error.runtimeType.toString());
    }
  }
}

/// The settings page for the problem [code] of a tapped alert. The word comes
/// from an intent any app could send, so only known ones open something.
String? outageRoute(String? code) {
  if (code == null) return null;
  final network = WorkerIssueCodes.networkOf(code);
  if (network != null) return networkRoute(network);
  if (code == WorkerIssueCodes.pushRejected) {
    return '/rooms/settings/notifications/diagnostics';
  }
  return WorkerIssueCodes.fixed.contains(code) ||
          const {'server_unreachable', 'worker_silent'}.contains(code)
      ? '/rooms/settings/sync'
      : null;
}
