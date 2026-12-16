// SPDX-License-Identifier: AGPL-3.0-or-later

/// What another app shares into ChatLoom (Android's share sheet), turned
/// into [ShareItem]s once: deep links dropped, file URIs as paths, a type
/// for every file, and the same share never handled twice.
library;

import 'dart:io';

import 'package:chatloom/widgets/share_scaffold_dialog.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:mime/mime.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

/// A shared file's local path: the plugin copies `content://` streams into
/// the app's cache and hands out absolute paths, some apps a `file://` URI
/// (percent-encoded: "My%20clip.mp4").
@visibleForTesting
String sharedFilePath(String path) {
  if (!path.startsWith('file://')) return path;
  try {
    return Uri.parse(path).toFilePath();
  } catch (_) {
    return path.substring('file://'.length);
  }
}

/// The type of a shared file when the sharing app did not name one (a
/// `SEND_MULTIPLE` carries none per file; a cached copy may have no
/// extension): from its name, else from its first bytes. Without a type a
/// photo would go out as a document with its original bytes.
@visibleForTesting
Future<String?> sharedFileMime(
  String path,
  String? declared, {
  Future<List<int>?> Function(String path)? header,
}) async {
  final usable =
      declared != null &&
      declared.contains('/') &&
      !declared.endsWith('/*') &&
      declared != 'application/octet-stream';
  if (usable) return declared;
  final byName = lookupMimeType(path);
  if (byName != null) return byName;
  final bytes = await (header ?? _header)(path);
  if (bytes == null || bytes.isEmpty) return declared;
  return lookupMimeType(path, headerBytes: bytes) ?? declared;
}

Future<List<int>?> _header(String path) async {
  RandomAccessFile? file;
  try {
    file = await File(path).open();
    return await file.read(defaultMagicNumbersMaxLength);
  } catch (_) {
    return null;
  } finally {
    await file?.close();
  }
}

/// [files] from the plugin as share items, in order; null when nothing is
/// left to share (only deep links, which the router opens itself).
Future<List<ShareItem>?> shareItemsFromIntent(
  List<SharedMediaFile> files, {
  required String deepLinkPrefix,
  Future<List<int>?> Function(String path)? header,
}) async {
  final items = <ShareItem>[];
  for (final file in files) {
    if (file.path.startsWith(deepLinkPrefix)) continue;
    if (file.type == SharedMediaType.text || file.type == SharedMediaType.url) {
      if (file.path.trim().isNotEmpty) items.add(TextShareItem(file.path));
      continue;
    }
    final path = sharedFilePath(file.path);
    if (path.isEmpty) continue;
    final mime = await sharedFileMime(path, file.mimeType, header: header);
    items.add(FileShareItem(XFile(path, mimeType: mime)));
    // A caption some apps send along with one file (EXTRA_TEXT).
    final message = file.message;
    if (message != null && message.trim().isNotEmpty) {
      items.add(TextShareItem(message));
    }
  }
  return items.isEmpty ? null : items;
}

/// Drops a replay of the launch share, never a fresh one.
///
/// Android keeps the launch intent as the plugin's initial media until it
/// is reset, and returns it again when the inbox is built anew (account
/// switch, unlock); attaching the activity also emits that intent on the
/// stream. A share that arrives on the stream is a new intent and always
/// goes through, even with the same path: the plugin copies every share to
/// `cache/<display name>`, so the same photo shared again to someone else
/// has the same path.
class ShareIntentGate {
  ShareIntentGate({
    this.window = const Duration(minutes: 10),
    this.echo = const Duration(seconds: 5),
  });

  static final instance = ShareIntentGate();

  /// How long a handled share is remembered against initial-media replays.
  final Duration window;

  /// How close a stream event must follow the initial media to count as
  /// the same intent delivered twice.
  final Duration echo;

  final _seen = <String, ({DateTime at, bool initial})>{};

  /// Whether [files] should be handled (and remembers them). [initial] marks
  /// the plugin's initial media; anything else came from the stream.
  bool admit(
    List<SharedMediaFile> files, {
    bool initial = false,
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    _seen.removeWhere((_, seen) => at.difference(seen.at) > window);
    final key = [
      for (final file in files) '${file.type.name}:${file.path}',
    ].join('\n');
    if (key.isEmpty) return false;
    final seen = _seen[key];
    if (seen != null) {
      // Initial media handled before is a replay of that intent.
      if (initial) return false;
      // The same intent, once from the initial media and once on the stream.
      if (seen.initial && at.difference(seen.at) <= echo) return false;
    }
    _seen.remove(key);
    if (_seen.length >= 16) _seen.remove(_seen.keys.first);
    _seen[key] = (at: at, initial: initial);
    return true;
  }
}
