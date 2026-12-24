// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';

/// Reply suggestions, made only when the user asks for them.
///
/// The app sends one end-to-end encrypted to-device message to the paired
/// worker and gets one back. Nothing of it is written to the private journal,
/// to a room or to the worker's database, and the protocol has no recipient:
/// only the composer (or the watch's review screen) sends a text, after a tap
/// of the user.
abstract final class SuggestionLimits {
  static const version = 1;
  static const requestType = 'com.chatloom.suggest.request';
  static const resultType = 'com.chatloom.suggest.result';

  static const suggestions = 3;
  static const maxSuggestionChars = 400;
  static const maxMessages = 60;
  static const maxTextChars = 1500;
  static const maxQuoteChars = 200;
  static const maxNameChars = 80;
  static const maxStyleChars = 4000;

  /// The whole request as JSON: one encrypted device message must hold it.
  static const maxRequestBytes = 30000;
  static const maxResultBytes = 8000;

  /// A worker that gets a request later than this ignores it.
  static const lifetime = Duration(seconds: 45);

  /// How long the worker may take for the texts.
  static const timeout = Duration(seconds: 15);

  /// How long the app waits for the answer: the worker's time and the way
  /// there and back through two sync loops.
  static const appTimeout = Duration(seconds: 30);
  static const dailyBudgetUsd = 0.10;

  static bool validId(Object? id) =>
      id is String && RegExp(r'^suggest-[a-zA-Z0-9-]{8,80}$').hasMatch(id);
}

/// The codes a [SuggestionResult] may carry. Never text from a provider.
abstract final class SuggestionErrors {
  static const notConfigured = 'suggest_not_configured';
  static const invalidRequest = 'suggest_invalid_request';
  static const expired = 'suggest_expired';
  static const busy = 'suggest_busy';
  static const dailyBudget = 'suggest_daily_budget';
  static const keyRejected = 'suggest_key_rejected';
  static const creditEmpty = 'suggest_credit_empty';
  static const rateLimited = 'suggest_rate_limited';
  static const unavailable = 'suggest_unavailable';
  static const failed = 'suggest_failed';

  static const all = {
    notConfigured,
    invalidRequest,
    expired,
    busy,
    dailyBudget,
    keyRejected,
    creditEmpty,
    rateLimited,
    unavailable,
    failed,
  };
}

/// One message of the conversation, oldest first in a request.
class SuggestionMessage {
  /// Local time of the user, `2026-12-24 18:05`.
  final String at;

  /// Written by the user.
  final bool own;
  final String sender;
  final String text;

  /// The start of the message this one replies to.
  final String? quote;

  const SuggestionMessage({
    required this.at,
    required this.own,
    required this.sender,
    required this.text,
    this.quote,
  });

  Map<String, dynamic> toJson() => {
    'at': at,
    if (own) 'own': true,
    'sender': sender,
    'text': text,
    if (quote != null) 'quote': quote,
  };

  factory SuggestionMessage.fromJson(Map<String, dynamic> json) =>
      SuggestionMessage(
        at: json['at'] as String,
        own: json['own'] == true,
        sender: json['sender'] as String,
        text: json['text'] as String,
        quote: json['quote'] as String?,
      );

  bool get isValid =>
      RegExp(r'^\d{4}-\d\d-\d\d \d\d:\d\d$').hasMatch(at) &&
      sender.length <= SuggestionLimits.maxNameChars &&
      text.trim().isNotEmpty &&
      text.length <= SuggestionLimits.maxTextChars &&
      (quote == null || quote!.length <= SuggestionLimits.maxQuoteChars);

  @override
  String toString() => 'SuggestionMessage(redacted)';
}

class SuggestionRequest {
  final String id;
  final DateTime createdAt;

  /// Local time of the user, written like [SuggestionMessage.at].
  final String now;
  final bool group;

  /// The user's own instruction; empty means the default one.
  final String style;
  final List<SuggestionMessage> messages;

  /// The message the user chose to answer, when it is not simply the last.
  final int? replyTo;

  /// Suggestions already shown: a repeated request asks for other ones.
  final List<String> avoid;

  SuggestionRequest({
    required this.id,
    required this.createdAt,
    required this.now,
    required this.group,
    required this.style,
    required Iterable<SuggestionMessage> messages,
    this.replyTo,
    Iterable<String> avoid = const [],
  }) : messages = List.unmodifiable(messages),
       avoid = List.unmodifiable(avoid);

  Map<String, dynamic> toJson() => {
    'version': SuggestionLimits.version,
    'id': id,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'now': now,
    if (group) 'group': true,
    if (style.trim().isNotEmpty) 'style': style.trim(),
    'messages': [for (final message in messages) message.toJson()],
    if (replyTo != null) 'replyTo': replyTo,
    if (avoid.isNotEmpty) 'avoid': avoid,
  };

  bool get isValid =>
      SuggestionLimits.validId(id) &&
      RegExp(r'^\d{4}-\d\d-\d\d \d\d:\d\d$').hasMatch(now) &&
      style.length <= SuggestionLimits.maxStyleChars &&
      messages.isNotEmpty &&
      messages.length <= SuggestionLimits.maxMessages &&
      messages.every((message) => message.isValid) &&
      (replyTo == null || (replyTo! >= 0 && replyTo! < messages.length)) &&
      avoid.length <= 4 * SuggestionLimits.suggestions &&
      avoid.every(
        (text) => text.length <= SuggestionLimits.maxSuggestionChars,
      ) &&
      utf8.encode(jsonEncode(toJson())).length <=
          SuggestionLimits.maxRequestBytes;

  /// Drops the oldest messages until the request fits one device message.
  /// The message the user answers always stays.
  SuggestionRequest fitted() {
    var from = messages.length > SuggestionLimits.maxMessages
        ? messages.length - SuggestionLimits.maxMessages
        : 0;
    final keep = replyTo;
    while (true) {
      final kept = [
        for (final (index, message) in messages.indexed)
          if (index >= from || index == keep) message,
      ];
      final request = SuggestionRequest(
        id: id,
        createdAt: createdAt,
        now: now,
        group: group,
        style: style,
        messages: kept,
        replyTo: keep == null
            ? null
            : keep >= from
            ? keep - from
            : 0,
        avoid: avoid,
      );
      if (kept.length <= SuggestionLimits.maxMessages &&
              utf8.encode(jsonEncode(request.toJson())).length <=
                  SuggestionLimits.maxRequestBytes ||
          from >= messages.length - 1) {
        return request;
      }
      from++;
    }
  }

  /// Null when [json] is not a request this version may act on.
  static SuggestionRequest? tryParse(Object? json) {
    if (json is! Map || json['version'] != SuggestionLimits.version) {
      return null;
    }
    try {
      final request = SuggestionRequest(
        id: json['id'] as String,
        createdAt: DateTime.parse(json['createdAt'] as String),
        now: json['now'] as String,
        group: json['group'] == true,
        style: json['style'] as String? ?? '',
        messages: [
          for (final message in json['messages'] as List)
            SuggestionMessage.fromJson(
              Map<String, dynamic>.from(message as Map),
            ),
        ],
        replyTo: json['replyTo'] as int?,
        avoid: (json['avoid'] as List? ?? const []).cast<String>().toList(),
      );
      return request.isValid ? request : null;
    } catch (_) {
      return null;
    }
  }

  @override
  String toString() => 'SuggestionRequest(${messages.length} messages)';
}

/// Either [suggestions] or an [error] code.
class SuggestionResult {
  final String id;
  final List<String> suggestions;
  final String? error;

  SuggestionResult.of(this.id, Iterable<String> suggestions)
    : suggestions = List.unmodifiable(suggestions),
      error = null;
  const SuggestionResult.failure(this.id, String this.error)
    : suggestions = const [];

  Map<String, dynamic> toJson() => {
    'version': SuggestionLimits.version,
    'id': id,
    if (error == null) 'suggestions': suggestions else 'error': error,
  };

  static SuggestionResult? tryParse(Object? json) {
    if (json is! Map || json['version'] != SuggestionLimits.version) {
      return null;
    }
    final id = json['id'];
    if (id is! String || !SuggestionLimits.validId(id)) return null;
    final error = json['error'];
    if (error != null) {
      return SuggestionResult.failure(
        id,
        SuggestionErrors.all.contains(error)
            ? error as String
            : SuggestionErrors.failed,
      );
    }
    final list = json['suggestions'];
    if (list is! List) return null;
    final texts = [
      for (final text in list.take(SuggestionLimits.suggestions))
        if (text is String &&
            text.trim().isNotEmpty &&
            text.length <= SuggestionLimits.maxSuggestionChars)
          text.trim(),
    ];
    return texts.isEmpty ? null : SuggestionResult.of(id, texts);
  }

  @override
  String toString() => 'SuggestionResult(${error ?? suggestions.length})';
}

/// Private journal metadata entity holding [SuggestionPolicy] JSON.
const suggestionPolicyEntity = 'suggestion-policy';

/// Synced, account-wide settings of reply suggestions.
class SuggestionPolicy {
  static const version = 1;

  /// Off hides every way to ask for suggestions.
  final bool enabled;

  /// The user's own instruction. Empty: [defaultSuggestionStyle].
  final String style;

  /// Networks and rooms without suggestions.
  final Set<String> networksOff;
  final Set<String> chatsOff;

  const SuggestionPolicy({
    this.enabled = true,
    this.style = '',
    this.networksOff = const {},
    this.chatsOff = const {},
  });

  static const defaults = SuggestionPolicy();

  /// Unreadable or newer settings: nothing is sent to a provider.
  static const disabled = SuggestionPolicy(enabled: false);

  factory SuggestionPolicy.fromValue(Object? value) {
    if (value == null) return defaults;
    if (value is! Map || value['version'] != version) return disabled;
    Set<String> ids(Object? list) => {
      if (list is List)
        for (final id in list)
          if (id is String && id.isNotEmpty && id.length <= 255) id,
    };
    final style = value['style'];
    return SuggestionPolicy(
      enabled: value['enabled'] == true,
      style: style is String && style.length <= SuggestionLimits.maxStyleChars
          ? style
          : '',
      networksOff: Set.unmodifiable(ids(value['networksOff'])),
      chatsOff: Set.unmodifiable(ids(value['chatsOff'])),
    );
  }

  Map<String, dynamic> toJson() => {
    'version': version,
    'enabled': enabled,
    'style': style,
    'networksOff': networksOff.toList()..sort(),
    'chatsOff': chatsOff.toList()..sort(),
  };

  SuggestionPolicy copyWith({
    bool? enabled,
    String? style,
    Set<String>? networksOff,
    Set<String>? chatsOff,
  }) => SuggestionPolicy(
    enabled: enabled ?? this.enabled,
    style: style ?? this.style,
    networksOff: networksOff ?? this.networksOff,
    chatsOff: chatsOff ?? this.chatsOff,
  );

  bool allows({required String roomId, required String network}) =>
      enabled && !networksOff.contains(network) && !chatsOff.contains(roomId);

  /// What a request carries as its style.
  String get effectiveStyle =>
      style.trim().isEmpty ? defaultSuggestionStyle : style.trim();
}

/// The instruction everyone starts with; it can be edited in the settings.
const defaultSuggestionStyle =
    'Write the way people text friends: short, casual and to the point, '
    'usually 2 to 10 words. No greeting, no sign-off, no emoji, no stock '
    'phrases. Match the tone of the conversation, and be a little fuller and '
    'more precise when it is about work.';
