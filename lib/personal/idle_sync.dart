// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';

/// Catches [client] up once before an action that did not come from the open
/// app (a notification reply, a watch request).
///
/// Device lists come with sync. While the app is not in the foreground no sync
/// loop runs (and a notification action's own client has none), so catch up
/// once before checking permissions/trust and encrypting. Restart a pending
/// long-poll rather than waiting behind a socket from an old network; the
/// caller bounds the wait. A failure still sends to known devices, like the
/// composer while offline.
Future<void> syncIfIdle(Client client) async {
  if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
    return;
  }
  await client.restartSync(timeout: Duration.zero);
}
