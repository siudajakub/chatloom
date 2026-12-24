// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:io';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/automatic_push.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_record.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_recorder.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_store.dart';
import 'package:chatloom/personal/diagnostics/diagnostics_uploader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What Settings shows about the log.
class DiagnosticsOverview {
  const DiagnosticsOverview({
    this.available = false,
    this.enabled = false,
    this.records = 0,
    this.upload = const DiagnosticsUploadStatus(),
  });

  /// Whether a server to send to is known (build gateway or a hand-entered
  /// ChatLoom gateway).
  final bool available;
  final bool enabled;

  /// Records kept on this device.
  final int records;
  final DiagnosticsUploadStatus upload;
}

/// Persistent, identifier-free diagnostics log (docs/diagnostics-upload.md).
///
/// [add] validates a record (labels, numbers, bools, short enums only),
/// buffers it and lets [DiagnosticsRecorder] append it to a daily JSONL file;
/// [DiagnosticsUploader] sends new records to the owner's push gateway at
/// start, every 10 minutes on screen and when the app goes to the
/// background, never during a push wake. It never throws, never blocks and,
/// while switched off, does no work at all.
abstract final class DiagnosticsLog {
  static const enabledKey = 'personal_diag_enabled_v1';

  /// Records kept before [install] (start-up), at most.
  static const _earlyCapacity = 200;

  static DiagnosticsRecorder? _recorder;
  static DiagnosticsUploader? _uploader;
  static final _early = <Map<String, Object>>[];
  static bool _earlyOpen = true;
  static int _earlyInvalid = 0;
  static final _clients = <Client>[];

  static AppLifecycleListener? _lifecycle;
  static Timer? _periodic;
  static Timer? _startUpload;
  static StreamSubscription<List<ConnectivityResult>>? _network;
  static String? _lastNetwork;
  static bool _headless = false;
  static bool _shown = false;
  static DateTime? _lastAutomatic;
  static String? _app;

  /// Uploads on screen, this often.
  static const uploadEvery = Duration(minutes: 10);

  /// Records [kind] with [values] (labels, numbers, bools, short enums only).
  static void add(String kind, [Map<String, Object?> values = const {}]) {
    try {
      final recorder = _recorder;
      if (recorder != null) {
        recorder.add(kind, values);
        return;
      }
      if (!_earlyOpen) return;
      final record = diagnosticsRecord(kind, values, DateTime.now());
      if (record == null) {
        _earlyInvalid++;
        return;
      }
      if (_early.length < _earlyCapacity) _early.add(record);
    } catch (_) {}
  }

  /// Records refused by validation so far.
  static int get invalid => _earlyInvalid + (_recorder?.invalid ?? 0);

  /// Writes buffered records now (background, end of a push wake).
  static Future<void> flush() async {
    try {
      await _recorder?.flush();
    } catch (_) {}
  }

  /// A client whose account can prove an upload (OpenID). Called for every
  /// client the app creates; logged-out ones are skipped at upload time.
  static void attachClient(Client client) {
    if (_clients.contains(client)) return;
    _clients.add(client);
    if (_clients.length > 8) _clients.removeAt(0);
  }

  /// Starts the log for this process ([headless]: a push wake without UI).
  static void install({
    required SharedPreferences store,
    required bool headless,
  }) {
    if (_recorder != null) return;
    try {
      final enabled = store.getBool(enabledKey) ?? automaticPushAvailable;
      final recorder = DiagnosticsRecorder(
        store: DiagnosticsStore(
          root: () async {
            if (kIsWeb) return null;
            return getApplicationSupportDirectory();
          },
        ),
        enabled: enabled,
      );
      _use(recorder, _uploaderFor(recorder, () async => store));
      _headless = headless;
      _shown = !headless;
      add('app.start', {'cold': true, 'headless': headless});
      _lifecycle = AppLifecycleListener(onStateChange: _onState);
      _watchNetwork();
      if (!headless) {
        _startUpload = Timer(const Duration(seconds: 20), _automaticUpload);
        _periodic = Timer.periodic(uploadEvery, (_) => _automaticUpload());
      }
    } catch (_) {}
  }

  static void _use(DiagnosticsRecorder recorder, DiagnosticsUploader uploader) {
    _recorder = recorder;
    _uploader = uploader;
    _earlyOpen = false;
    recorder.invalid += _earlyInvalid;
    _earlyInvalid = 0;
    for (final record in _early) {
      recorder.addRecord(record);
    }
    _early.clear();
  }

  static DiagnosticsUploader _uploaderFor(
    DiagnosticsRecorder recorder,
    Future<SharedPreferences> Function() preferences,
  ) => DiagnosticsUploader(
    recorder: recorder,
    preferences: preferences,
    endpoint: endpoint,
    account: account,
    device: _device,
  );

  /// Upload URL ([gatewayUri]).
  static Uri? endpoint() => gatewayUri(diagnosticsUploadPath);

  /// [path] on the build's gateway, or on a ChatLoom gateway entered by hand
  /// under Settings › Developer (https only); null without either.
  static Uri? gatewayUri(String path) {
    try {
      const register = '/_personal/push/v1/register';
      final registration = personalPushRegistration;
      if (registration.endsWith(register)) {
        return Uri.parse(
          registration.substring(0, registration.length - register.length) +
              path,
        );
      }
      const notify = '/_matrix/push/v1/notify';
      final manual = AppSettings.pushNotificationsGatewayUrl.value.trim();
      if (!manual.endsWith(notify)) return null;
      final uri = Uri.tryParse(
        manual.substring(0, manual.length - notify.length) + path,
      );
      return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty
          ? uri
          : null;
    } catch (_) {
      return null;
    }
  }

  /// OpenID proofs, reused until shortly before they expire.
  static final _proofs = DiagnosticsOpenIdCache();

  /// The signed-in account and its proof, also for the health token
  /// (`OutageAlerts`); works with the log switched off.
  static Future<DiagnosticsAccount?> account() async {
    for (final client in List.of(_clients)) {
      final user = client.userID;
      if (user == null || !client.isLogged()) continue;
      return diagnosticsAccountFor(
        user,
        () async => (await client.requestOpenIdToken(user, {})).toJson(),
        _proofs,
      );
    }
    return null;
  }

  /// [user]'s account whose proof comes from [proofs] (fetched with
  /// [fetch] when none is valid) and is dropped there on a 401/403.
  @visibleForTesting
  static DiagnosticsAccount diagnosticsAccountFor(
    String user,
    Future<Map<String, Object?>> Function() fetch,
    DiagnosticsOpenIdCache proofs,
  ) => DiagnosticsAccount(
    user,
    () => proofs.get(user, fetch),
    forget: () => proofs.forget(user),
  );

  static Future<Map<String, String>> _device() async {
    var app = _app;
    if (app == null) {
      try {
        final info = await PackageInfo.fromPlatform();
        app = DiagnosticsUploader.sanitizeApp(
          '${info.version}+${info.buildNumber}',
        );
      } catch (_) {
        app = '0';
      }
      _app = app;
    }
    return {'platform': kIsWeb ? 'web' : Platform.operatingSystem, 'app': app};
  }

  static void _onState(AppLifecycleState state) {
    add('app.state', {'s': state.name});
    switch (state) {
      case AppLifecycleState.resumed:
        if (!_shown) {
          // The push wake's engine now shows the app: a warm start.
          _shown = true;
          add('app.start', {'cold': false, 'headless': false});
          _automaticUpload();
        }
        _periodic ??= Timer.periodic(uploadEvery, (_) => _automaticUpload());
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _periodic?.cancel();
        _periodic = null;
        _startUpload?.cancel();
        _startUpload = null;
        if (_shown) {
          _automaticUpload();
        } else {
          unawaited(flush());
        }
      case AppLifecycleState.inactive:
        break;
    }
  }

  static void _watchNetwork() {
    try {
      _network = Connectivity().onConnectivityChanged.listen((results) {
        final kind = results.contains(ConnectivityResult.wifi)
            ? 'wifi'
            : results.contains(ConnectivityResult.mobile)
            ? 'mobile'
            : results.isEmpty ||
                  results.every((r) => r == ConnectivityResult.none)
            ? 'none'
            : 'other';
        if (kind == _lastNetwork) return;
        _lastNetwork = kind;
        add('net.change', {'s': kind});
      }, onError: (Object _) {});
    } catch (_) {}
  }

  /// Start, every [uploadEvery] on screen and going to the background;
  /// never while only a push woke the process. Hidden then paused (or a
  /// quick switch back) shares one upload.
  static void _automaticUpload() {
    if (!_shown) return;
    final now = DateTime.now();
    final last = _lastAutomatic;
    if (last != null && now.difference(last) < const Duration(seconds: 15)) {
      unawaited(flush());
      return;
    }
    _lastAutomatic = now;
    final uploader = _uploader;
    if (uploader == null) return;
    unawaited(uploader.upload().catchError((Object _) => null));
  }

  /// Settings: whether the log records and uploads.
  static Future<void> setEnabled(bool on) async {
    try {
      _recorder?.enabled = on;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(enabledKey, on);
    } catch (_) {}
  }

  /// Settings: Send now. Null when there was nothing to send or no server.
  static Future<DiagnosticsUploadResult?> sendNow() async {
    try {
      return await _uploader?.upload();
    } catch (_) {
      return null;
    }
  }

  /// Settings: Clear. Deletes every record on this device.
  static Future<void> clear() async {
    try {
      await _recorder?.clear();
      await _uploader?.reset();
    } catch (_) {}
  }

  static Future<DiagnosticsOverview> overview() async {
    final recorder = _recorder;
    final uploader = _uploader;
    if (recorder == null || uploader == null) {
      return DiagnosticsOverview(available: endpoint() != null);
    }
    var records = recorder.buffered;
    try {
      records += await recorder.serial(recorder.store.count) ?? 0;
    } catch (_) {}
    return DiagnosticsOverview(
      available: endpoint() != null,
      enabled: recorder.enabled,
      records: records,
      upload: await uploader.status(),
    );
  }

  /// Tests: use [recorder] and [uploader] instead of [install].
  @visibleForTesting
  static void debugUse(
    DiagnosticsRecorder recorder,
    DiagnosticsUploader uploader,
  ) => _use(recorder, uploader);

  @visibleForTesting
  static void debugReset() {
    _recorder?.dispose();
    _recorder = null;
    _uploader = null;
    _early.clear();
    _earlyOpen = true;
    _earlyInvalid = 0;
    _clients.clear();
    _proofs.clear();
    _lifecycle?.dispose();
    _lifecycle = null;
    _periodic?.cancel();
    _periodic = null;
    _startUpload?.cancel();
    _startUpload = null;
    unawaited(_network?.cancel());
    _network = null;
    _lastNetwork = null;
    _headless = false;
    _shown = false;
    _lastAutomatic = null;
  }

  /// Records waiting before [install] (tests).
  @visibleForTesting
  static List<Map<String, Object>> get debugEarly => List.of(_early);

  /// Whether this process started for a push without UI.
  static bool get headless => _headless && !_shown;
}
