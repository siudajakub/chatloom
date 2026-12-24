// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

/// The watch ↔ phone messages of `wear/PROTOCOL.md`, version 1.
const watchProtocolVersion = 1;

/// The largest request text accepted (the transport allows 95 KB packed).
const watchMaxRequestChars = 400 * 1024;

/// The largest answer in UTF-8 bytes: below the transport's 95 KB also when
/// compression gains nothing.
const watchMaxResponseBytes = 90 * 1024;

/// Longest message text, transcript or preview sent to the watch.
const watchMaxText = 4000;

/// A refusal the watch understands. It never carries text, names or ids.
enum WatchError implements Exception {
  disabled('disabled'),

  /// The watch deletes its chats and unsent messages on this one: only when
  /// it is certain ([notReady] is the passing state).
  signedOut('signed_out'),
  notReady('not_ready'),
  contentHidden('content_hidden'),
  notFound('not_found'),
  notAllowed('not_allowed'),
  needsReview('needs_review'),
  unsupported('unsupported'),
  tooLarge('too_large'),
  timeout('timeout'),
  badRequest('bad_request'),
  internal('internal');

  const WatchError(this.code);
  final String code;
}

enum WatchMethod {
  hello,
  inbox,
  messages,
  sendText,
  sendVoice,
  react,
  vote,
  markRead,
  markUnread,
  mute,
  pin,
  archive,
  remind,
  transcribe,
  suggest,
  image,
  media,
  subscribe,
}

class WatchRequest {
  final String id;
  final WatchMethod method;

  /// The watch has a screen lock.
  final bool secure;
  final WatchParams params;
  const WatchRequest._(this.id, this.method, this.secure, this.params);

  /// The request id of [json], so that a malformed request is answered too.
  static String idOf(Object? json) {
    final id = json is Map ? json['id'] : null;
    return id is String && id.length <= 128 ? id : '';
  }

  factory WatchRequest.parse(Object? json) {
    if (json is! Map || json['v'] is! int) throw WatchError.badRequest;
    if (json['v'] != watchProtocolVersion) throw WatchError.unsupported;
    final id = idOf(json);
    final method = json['method'];
    final params = json['params'];
    if (id.isEmpty || method is! String || (params != null && params is! Map)) {
      throw WatchError.badRequest;
    }
    return WatchRequest._(
      id,
      WatchMethod.values.asNameMap()[method] ?? (throw WatchError.unsupported),
      json['secure'] == true,
      WatchParams(params is Map ? params : const {}),
    );
  }
}

/// Checked access to request parameters: anything missing, of another type
/// or out of range is a `bad_request`.
class WatchParams {
  final Map<Object?, Object?> _values;
  const WatchParams(this._values);

  static final _action = RegExp(r'^[A-Za-z0-9_-]{8,64}$');

  String text(String key, {int max = 512}) =>
      optionalText(key, max: max) ?? (throw WatchError.badRequest);

  String? optionalText(String key, {int max = 512}) {
    final value = _values[key];
    if (value == null) return null;
    if (value is! String || value.isEmpty || value.length > max) {
      throw WatchError.badRequest;
    }
    return value;
  }

  /// The account the watch means. Anything but text is no account at all.
  String? get account {
    final value = _values['account'];
    return value is String ? value : null;
  }

  String get actionId {
    final value = text('actionId', max: 64);
    return _action.hasMatch(value) ? value : throw WatchError.badRequest;
  }

  bool flag(String key, {bool? orElse}) {
    final value = _values[key] ?? orElse;
    return value is bool ? value : throw WatchError.badRequest;
  }

  int number(String key, {required int min, required int max, int? orElse}) {
    final value = _values[key] ?? orElse;
    if (value is! int || value < min || value > max) {
      throw WatchError.badRequest;
    }
    return value;
  }

  /// A time in epoch milliseconds.
  DateTime time(String key) => DateTime.fromMillisecondsSinceEpoch(
    number(key, min: 0, max: 8640000000000000),
  );

  DateTime? optionalTime(String key) => _values[key] == null ? null : time(key);

  /// Short texts, none when the key is absent.
  List<String> optionalTexts(
    String key, {
    required int max,
    required int maxChars,
  }) {
    if (_values[key] == null) return const [];
    final texts = list<String>(key, max: max);
    if (texts.any((text) => text.isEmpty || text.length > maxChars)) {
      throw WatchError.badRequest;
    }
    return texts;
  }

  List<T> list<T>(String key, {required int max}) {
    final value = _values[key];
    if (value is! List || value.length > max || value.any((e) => e is! T)) {
      throw WatchError.badRequest;
    }
    return List<T>.from(value);
  }
}

String watchResult(String id, Map<String, Object?> result) => jsonEncode({
  'v': watchProtocolVersion,
  'id': id,
  'ok': true,
  'result': result,
});

String watchFailure(String id, WatchError error) => jsonEncode({
  'v': watchProtocolVersion,
  'id': id,
  'ok': false,
  'error': error.code,
});

/// [text] cut to [max] characters, never inside a surrogate pair.
String watchClip(String text, [int max = watchMaxText]) {
  if (text.length <= max) return text;
  final last = text.codeUnitAt(max - 1);
  return text.substring(0, last & 0xFC00 == 0xD800 ? max - 1 : max);
}

/// The time one request may take, whatever its own work does. The watch
/// waits 52 s: this, and up to 25 s for the phone to start.
class WatchBudget {
  final Duration limit;
  final _clock = Stopwatch()..start();
  WatchBudget([this.limit = const Duration(seconds: 24)]);

  Duration get remaining {
    final left = limit - _clock.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  /// [work]'s result, or a `timeout` once the budget (or [atMost]) is spent.
  /// The work itself goes on: a repeated request finds it again.
  Future<T> wait<T>(Future<T> work, {Duration? atMost}) {
    final left = remaining;
    // A TimeoutException of [work] itself (a dead connection) passes as it
    // is: it means the work ended.
    return work.timeout(
      atMost != null && atMost < left ? atMost : left,
      onTimeout: () => throw WatchError.timeout,
    );
  }

  /// Like [wait] for a step the answer does not depend on (a catch-up):
  /// neither its failure nor a timeout ends the request.
  Future<void> tryWait(
    Future<void> Function() work, {
    required Duration atMost,
  }) async {
    try {
      await wait(work(), atMost: atMost);
    } catch (_) {}
  }
}
