// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:typed_data';

import 'package:chatloom/personal/bridged_room.dart';
import 'package:chatloom/personal/conversation_classification.dart'
    show canonicalNetwork;
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:matrix/matrix.dart';

/// One shared Instagram/Facebook video delivered several times, played once.
///
/// The Meta bridge turns every share of a reel, post or story (and the story
/// card of every reply to one's own story) into its own upload: each message has a
/// different `mxc://` and, in encrypted rooms, a different key, so the mxc
/// keyed caches see unrelated files. The share's link (`external_url`, which
/// the bridge takes from Meta's share data, `igconv/xma.go` `fetchXMA`)
/// names the source: a story's media id, a post's shortcode (and carousel
/// item). Two messages with the same source in Meta portal rooms carry the
/// same video, so the second plays the first one's cached copy.
///
/// The index maps the account and source to the last cached copy's mxc and
/// its `file` (key, IV, hash). It lives only in the SQLCipher media cache,
/// next to the events that already hold those keys, with the one-day
/// Instagram lifetime of the ciphertext video cache it points into. Reuse
/// never downloads: it needs the copy's ciphertext in that cache, and the
/// SDK still checks its SHA-256 before decrypting. Anything else (miss,
/// damaged entry, failed check) falls back to the message's own download.
///
/// Only bridged Meta rooms (Instagram, Messenger) and encrypted videos take
/// part, so a native Matrix room cannot seed media for a story link, and the
/// network is part of the key. The link alone is not trusted: in Messenger
/// E2EE rooms the share is built on the sender's device, so a modified
/// client could pair any video with a popular link. A copy is reused only
/// when its plaintext size, MIME type and duration (when either announces
/// one) equal the message's own; a different rendition downloads as before.
abstract final class SharedMediaAlias {
  static const _version = 'v2';

  /// Stable source of [event]'s shared video, e.g. `instagram|story|<id>`,
  /// or null when it has none or may not use the index.
  static String? sourceOf(Event event) {
    if (event.redacted || !event.isAttachmentEncrypted) return null;
    final video =
        event.messageType == MessageTypes.Video ||
        event.attachmentMimetype.toLowerCase().startsWith('video/');
    if (!video) return null;
    final network = _metaNetwork(event.room);
    if (network == null) return null;
    final external = event.content['external_url'];
    if (external is! String || external.length > 2048) return null;
    final source = sourceOfUrl(external);
    return source == null ? null : '$network|$source';
  }

  /// Source of a Meta share link: `story|<media id>`, `post|<shortcode>`
  /// (reel, post and IGTV links of one shortcode are the same media), with
  /// `|<child id>` for a carousel item, or `fb-video|<id>`. Null for
  /// anything without a stable media identifier (profiles, other hosts).
  static String? sourceOfUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    final host = uri.host.toLowerCase();
    final List<String> parts;
    try {
      parts = uri.pathSegments.where((p) => p.isNotEmpty).toList();
    } on FormatException {
      return null;
    }
    final digits = RegExp(r'^[0-9]{1,40}$');
    final code = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
    String? query(String name) {
      try {
        return uri.queryParameters[name];
      } on FormatException {
        return null;
      }
    }

    if (_within(host, 'instagram.com') || _within(host, 'instagr.am')) {
      // /stories/<user>/<media id>/ (also /stories/direct/<id>).
      if (parts.length == 3 &&
          parts[0] == 'stories' &&
          digits.hasMatch(parts[2])) {
        return 'story|${parts[2]}';
      }
      // /p|reel|reels|tv/<code>/, also /<user>/reel/<code>/.
      final offset = parts.length == 3 ? 1 : 0;
      if (parts.length != offset + 2 ||
          !const {'p', 'reel', 'reels', 'tv'}.contains(parts[offset]) ||
          !code.hasMatch(parts[offset + 1])) {
        return null;
      }
      final child =
          query('carousel_share_child_media_id') ?? query('img_index');
      final item = child != null && RegExp(r'^[0-9_]{1,64}$').hasMatch(child)
          ? '|$child'
          : '';
      return 'post|${parts[offset + 1]}$item';
    }
    if (_within(host, 'facebook.com') || _within(host, 'fb.com')) {
      // /reel/<id>, /watch/?v=<id>, /<page>/videos/<id>.
      if (parts.length == 2 &&
          parts[0] == 'reel' &&
          digits.hasMatch(parts[1])) {
        return 'fb-video|${parts[1]}';
      }
      if (parts.length == 1 && parts[0] == 'watch') {
        final id = query('v');
        if (id != null && digits.hasMatch(id)) return 'fb-video|$id';
      }
      if (parts.length == 3 &&
          parts[1] == 'videos' &&
          digits.hasMatch(parts[2])) {
        return 'fb-video|${parts[2]}';
      }
    }
    return null;
  }

  static bool _within(String host, String domain) =>
      host == domain || host.endsWith('.$domain');

  static String? _metaNetwork(Room room) {
    for (final type in bridgeInfoStateTypes) {
      for (final state
          in room.states[type]?.values ?? const <StrippedStateEvent>[]) {
        final protocol = state.content['protocol'];
        if (protocol is! Map) continue;
        final network =
            canonicalNetwork(protocol['id']) ??
            canonicalNetwork(protocol['displayname']);
        if (network == 'instagram' || network == 'messenger') return network;
        if (network != null) return null;
      }
    }
    return null;
  }

  /// Index key of [source] for [account]: a hash under the Instagram media
  /// namespace (one-day lifetime, cleared with the media cache). Neither the
  /// account, the room nor the link appears in the key.
  static Uri keyFor(String account, String source) => Uri(
    scheme: 'chatloom-media',
    host: 'instagram',
    path:
        '/alias/$_version/${sha256.convert(utf8.encode(jsonEncode([account, source])))}',
  );

  /// The copy [key] points to, or null (missing, expired or damaged; a
  /// damaged entry is removed).
  static Future<SharedMediaCopy?> read(DatabaseApi database, Uri key) async {
    final Uint8List? bytes;
    try {
      bytes = await database.getFile(key);
    } catch (error) {
      Logs().w('shared_media_alias_read_failed', error.runtimeType.toString());
      return null;
    }
    if (bytes == null) return null;
    final copy = SharedMediaCopy._decode(bytes);
    if (copy == null) await remove(database, key);
    return copy;
  }

  /// Points [key] at [event]'s attachment (its mxc and `file`).
  static Future<void> write(DatabaseApi database, Uri key, Event event) async {
    final copy = SharedMediaCopy.of(event);
    if (copy == null) return;
    try {
      await database.storeFile(
        key,
        copy._encode(),
        DateTime.now().millisecondsSinceEpoch,
      );
    } catch (error) {
      Logs().w('shared_media_alias_write_failed', error.runtimeType.toString());
    }
  }

  /// [event]'s file from [copy]'s cached ciphertext, or null when that is
  /// not cached or fails [decrypt]'s hash check (the entry and the damaged
  /// ciphertext are then dropped). Never touches the network: [read] and
  /// [drop] are the ciphertext cache, [decrypt] is the SDK's check and
  /// decryption of the shadow event. [check] throws when the caller's
  /// download was cancelled; cancellation always propagates.
  static Future<MatrixFile?> reuse({
    required DatabaseApi database,
    required Uri key,
    required Event event,
    required SharedMediaCopy copy,
    required Future<Uint8List?> Function(Uri mxc) read,
    required Future<void> Function(Uri mxc) drop,
    required Future<MatrixFile> Function(Event shadow, Uint8List ciphertext)
    decrypt,
    required void Function() check,
  }) async {
    if (copy.mxc == event.attachmentMxcUrl || !copy.matches(event)) {
      return null;
    }
    check();
    final ciphertext = await read(copy.mxc);
    check();
    if (ciphertext == null) return null;
    final MatrixFile file;
    try {
      file = await decrypt(copy.shadowOf(event), ciphertext);
    } catch (_) {
      check();
      await remove(database, key);
      await drop(copy.mxc);
      return null;
    }
    check();
    return file;
  }

  static Future<void> remove(DatabaseApi database, Uri key) async {
    try {
      await database.deleteFile(key);
    } catch (_) {}
  }
}

/// An encrypted attachment another message of the same source already
/// cached: its mxc and the `file` object that decrypts it.
class SharedMediaCopy {
  final Uri mxc;
  final Map<String, Object?> file;

  /// Announced plaintext size, MIME type and duration of the copy.
  final int size;
  final String mimetype;
  final int? duration;

  const SharedMediaCopy._(
    this.mxc,
    this.file,
    this.size,
    this.mimetype,
    this.duration,
  );

  /// [event]'s encrypted attachment, or null (also without an announced
  /// size and MIME type, which reuse must compare).
  static SharedMediaCopy? of(Event event) {
    final file = event.content['file'];
    if (file is! Map) return null;
    return _valid(Map<String, Object?>.from(file), _infoOf(event.infoMap));
  }

  static ({int? size, String? mimetype, int? duration}) _infoOf(Map info) {
    final size = info['size'];
    final mimetype = info['mimetype'];
    final duration = info['duration'];
    return (
      size: size is int && size > 0 ? size : null,
      mimetype: mimetype is String && mimetype.trim().isNotEmpty
          ? mimetype.trim().toLowerCase()
          : null,
      duration: duration is int ? duration : null,
    );
  }

  /// Whether [event] announces the same plaintext as this copy.
  bool matches(Event event) {
    final info = _infoOf(event.infoMap);
    return info.size == size &&
        info.mimetype == mimetype &&
        info.duration == duration;
  }

  static SharedMediaCopy? _valid(
    Map<String, Object?> file,
    ({int? size, String? mimetype, int? duration}) info,
  ) {
    final url = file['url'];
    final key = file['key'];
    final hashes = file['hashes'];
    final size = info.size;
    final mimetype = info.mimetype;
    if (url is! String ||
        file['iv'] is! String ||
        key is! Map ||
        key['k'] is! String ||
        hashes is! Map ||
        hashes['sha256'] is! String ||
        size == null ||
        mimetype == null) {
      return null;
    }
    final mxc = Uri.tryParse(url);
    if (mxc == null || mxc.scheme != 'mxc' || mxc.host.isEmpty) return null;
    return SharedMediaCopy._(mxc, file, size, mimetype, info.duration);
  }

  Uint8List _encode() => Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'file': file,
        'info': {'size': size, 'mimetype': mimetype, 'duration': ?duration},
      }),
    ),
  );

  static SharedMediaCopy? _decode(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > 16 * 1024) return null;
    try {
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map || json['file'] is! Map || json['info'] is! Map) {
        return null;
      }
      return _valid(
        Map<String, Object?>.from(json['file'] as Map),
        _infoOf(json['info'] as Map),
      );
    } catch (_) {
      return null;
    }
  }

  /// Replaces [shadowOf] in tests, whose events decrypt without the SDK.
  @visibleForTesting
  static Event Function(SharedMediaCopy copy, Event event)? debugShadow;

  /// [event] with this copy as its attachment: same id, room, sender and
  /// metadata, so access checks and the file name stay [event]'s own.
  Event shadowOf(Event event) =>
      debugShadow?.call(this, event) ?? _shadowOf(event);

  Event _shadowOf(Event event) => Event(
    content: {...event.content, 'file': file}..remove('url'),
    type: event.type,
    eventId: event.eventId,
    senderId: event.senderId,
    originServerTs: event.originServerTs,
    room: event.room,
    unsigned: event.unsigned,
    stateKey: event.stateKey,
  )..status = event.status;
}
