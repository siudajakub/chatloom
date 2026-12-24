// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:chatloom/personal/hidden_messages.dart';
import 'package:chatloom/personal/kept_messages.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/seen_positions.dart';
import 'package:chatloom/personal/view_once_openings.dart';
import 'package:matrix/matrix.dart';

/// Loads what [client]'s inbox needs from this device's encrypted store: the
/// private replica (merged people, pins, mutes) and the local records that
/// hide or keep messages. Nothing is requested. Every surface that shows
/// chats (the inbox, the watch) must have awaited it, so a message removed
/// for the user never appears there first. Throws while the store or one of
/// the two message records cannot be read.
Future<void> loadLocalInboxOf(Client client) async {
  await PersonalClient.of(client).loadLocal();
  // Local preview privacy must not wait for journal networking. Apply
  // hidden/kept records before publishing the first usable inbox.
  await Future.wait([
    HiddenMessages.instance.ensureLoaded(client, requireSuccess: true),
    KeptMessages.instance.ensureLoaded(client, requireSuccess: true),
  ]);
  SeenPositions.instance.load(client);
  ViewOnceOpenings.instance.load(client);
}
