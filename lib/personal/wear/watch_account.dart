// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'dart:math';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/utils/client_manager.dart';
import 'package:crypto/crypto.dart';
import 'package:matrix/matrix.dart';

/// The name the watch knows an account by: the same after every restart, and
/// useless to anyone without this phone's random key. The Matrix ID itself
/// never leaves the phone.
abstract final class WatchAccount {
  /// Makes the key on first use. A name is only handed out once its key is
  /// stored: with another key the watch would take the same account for a
  /// new one and delete what it has.
  static Future<void> prepare() async {
    if (AppSettings.personalWatchAccountKey.value.isNotEmpty) return;
    final random = Random.secure();
    await AppSettings.personalWatchAccountKey.setItem(
      base64Url.encode([for (var i = 0; i < 32; i++) random.nextInt(256)]),
    );
  }

  /// Null without a signed-in account, or before the first [prepare].
  static String? of(Client client) {
    final key = AppSettings.personalWatchAccountKey.value;
    final userId = client.userID;
    if (key.isEmpty || userId == null) return null;
    return Hmac(
      sha256,
      utf8.encode(key),
    ).convert(utf8.encode(userId)).toString().substring(0, 32);
  }

  /// The account a watch was last greeted with; empty before the first time.
  static String get greeted => AppSettings.personalWatchAccount.value;

  static Future<void> rememberGreeted(String account) async {
    if (account == greeted) return;
    await AppSettings.personalWatchAccount.setItem(account);
  }
}

/// Whose chats the watch gets right now.
class WatchSession {
  const WatchSession.signedIn(Client this.client) : signedOut = false;
  const WatchSession._(this.client, {required this.signedOut});

  /// Accounts may still be opening: nothing is known yet.
  static const starting = WatchSession._(null, signedOut: false);

  /// Certainly nobody is signed in.
  static const nobody = WatchSession._(null, signedOut: true);

  final Client? client;
  final bool signedOut;

  /// What the watch is told about whose chats these are. Null only when
  /// nobody is signed in: while the accounts open it is still the same one.
  String? get account {
    final client = this.client;
    if (client != null) return WatchAccount.of(client);
    final greeted = WatchAccount.greeted;
    return signedOut || greeted.isEmpty ? null : greeted;
  }

  /// The account open in the app ([active]). Without the app the one the
  /// watch already has, so that closing the app or another order of opening
  /// the accounts does not look like a change of account.
  static WatchSession of(List<Client> clients, Client? active) {
    if (active != null && _open(active)) {
      return WatchSession.signedIn(active);
    }
    final signedIn = [
      for (final client in clients)
        if (_open(client)) client,
    ];
    final greeted = WatchAccount.greeted;
    for (final client in signedIn) {
      if (greeted.isNotEmpty && WatchAccount.of(client) == greeted) {
        return WatchSession.signedIn(client);
      }
    }
    final certain = _allKnown(clients);
    if (signedIn.isEmpty) return certain ? nobody : starting;
    // The account the watch has may be the one that has not opened yet.
    if (greeted.isNotEmpty && !certain) return starting;
    return WatchSession.signedIn(signedIn.first);
  }

  static bool _open(Client client) =>
      client.isLogged() && client.userID != null;

  /// Whether every account registered on this phone is open, or reported
  /// itself that it is signed out. An account that is still opening or could
  /// not be opened is neither.
  static bool _allKnown(List<Client> clients) {
    final List<String>? names;
    try {
      names = AppSettings.store.getStringList(ClientManager.clientNamespace);
    } catch (_) {
      return false;
    }
    return names != null &&
        names.every(
          (name) => clients.any(
            (client) =>
                client.clientName == name &&
                (_open(client) ||
                    client.onLoginStateChanged.value == LoginState.loggedOut),
          ),
        );
  }
}
