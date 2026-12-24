// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

/// Whether the device is on Wi-Fi or Ethernet with no cellular transport
/// beside it. Data saver holds large photos back only while this is false
/// (also until the first answer, and when the platform cannot tell).
class UnmeteredNetwork {
  UnmeteredNetwork._();

  static final ValueNotifier<bool> _available = ValueNotifier(false);
  static ValueListenable<bool> get available => _available;

  static StreamSubscription<List<ConnectivityResult>>? _subscription;

  static bool isUnmetered(Iterable<ConnectivityResult> networks) =>
      (networks.contains(ConnectivityResult.wifi) ||
          networks.contains(ConnectivityResult.ethernet)) &&
      !networks.contains(ConnectivityResult.mobile);

  /// Follows the connection for the life of the app; repeated calls are free.
  static void start() {
    if (_subscription != null) return;
    try {
      final connectivity = Connectivity();
      _subscription = connectivity.onConnectivityChanged.listen(
        (networks) => _available.value = isUnmetered(networks),
        onError: (Object _) {},
      );
      unawaited(
        connectivity.checkConnectivity().then(
          (networks) => _available.value = isUnmetered(networks),
          onError: (Object _) {},
        ),
      );
    } catch (_) {
      // No connectivity plugin: data saver keeps its careful default.
    }
  }

  @visibleForTesting
  static set debugAvailable(bool value) => _available.value = value;
}
