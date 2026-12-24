// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';

import 'contracts.dart';
import 'transcription.dart' show sha256Hex;

/// No provider credential or remote message identifier is part of the text
/// sent for summarisation. Everything travels through the private journal.
enum SummaryScopeKind { messages, hours, days, all }

enum SummaryDetail { brief, standard, detailed }

/// What the text is for. A worker without support for [catchUp] ignores the
/// field and writes an ordinary summary of the same messages.
enum SummaryPurpose { summary, catchUp }

class SummaryException implements Exception {
  final String code;
  const SummaryException(this.code);
  @override
  String toString() => 'SummaryException($code)';
}

class SummaryCancelledException extends SummaryException {
  const SummaryCancelledException() : super('cancelled');
}

class SummaryCancellation {
  bool _cancelled = false;
  final _completion = Completer<void>();
  Future<void> get whenCancelled => _completion.future;
  bool get isCancelled => _cancelled;
  bool get cancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _completion.complete();
  }

  void throwIfCancelled() {
    if (_cancelled) throw const SummaryCancelledException();
  }
}

class SummaryRequest {
  final SummaryScopeKind scope;
  final int amount;
  final SummaryDetail detail;
  final String language;
  final SummaryPurpose purpose;

  /// The app adds the question to the encrypted source, outside the manifest.
  final SummaryQuestion? question;
  const SummaryRequest({
    this.scope = SummaryScopeKind.messages,
    this.amount = 100,
    this.detail = SummaryDetail.standard,
    this.language = 'pl',
    this.purpose = SummaryPurpose.summary,
    this.question,
  });

  bool get isValid =>
      (language == 'pl' || language == 'en') &&
      (purpose == SummaryPurpose.summary ||
          (question == null && scope == SummaryScopeKind.messages)) &&
      (question == null ||
          (question!.isValid &&
              (scope == SummaryScopeKind.messages ||
                  scope == SummaryScopeKind.all))) &&
      (scope == SummaryScopeKind.all ||
          (amount >= 1 &&
              amount <=
                  switch (scope) {
                    SummaryScopeKind.messages => 10000,
                    SummaryScopeKind.hours => 8760,
                    SummaryScopeKind.days => 3650,
                    SummaryScopeKind.all => 1,
                  }));

  Map<String, dynamic> toJson() => {
    'scope': scope.name,
    'amount': amount,
    'detail': detail.name,
    'language': language,
    if (purpose != SummaryPurpose.summary) 'purpose': purpose.name,
  };
  factory SummaryRequest.fromJson(Map<String, dynamic> json) {
    try {
      final value = SummaryRequest(
        scope: SummaryScopeKind.values.byName(json['scope'] as String),
        amount: json['amount'] as int,
        detail: SummaryDetail.values.byName(json['detail'] as String),
        language: json['language'] as String,
        purpose: SummaryPurpose.values.byName(
          json['purpose'] as String? ?? SummaryPurpose.summary.name,
        ),
      );
      if (!value.isValid) throw const SummaryException('invalid_request');
      return value;
    } on SummaryException {
      rethrow;
    } catch (_) {
      throw const SummaryException('invalid_request');
    }
  }
  @override
  String toString() => 'SummaryRequest(${scope.name}, ${detail.name})';
}

class SummaryQuestion {
  static const maxLength = 1000;
  static const maxPrevious = 4;
  static const maxAnswerLength = 1500;

  final String text;
  final List<String> previousQuestions;

  /// The answers to [previousQuestions], in the same order, each cut to
  /// [maxAnswerLength]. Empty when the app only sends the questions.
  final List<String> previousAnswers;

  SummaryQuestion(
    this.text, {
    Iterable<String> previousQuestions = const [],
    Iterable<String> previousAnswers = const [],
  }) : previousQuestions = List.unmodifiable(previousQuestions),
       previousAnswers = List.unmodifiable(
         previousAnswers.map((answer) => _clip(answer, maxAnswerLength)),
       );

  bool get isValid =>
      _validText(text) &&
      previousQuestions.length <= maxPrevious &&
      previousQuestions.every(_validText) &&
      (previousAnswers.isEmpty ||
          (previousAnswers.length == previousQuestions.length &&
              previousAnswers.every((answer) => answer.trim().isNotEmpty)));

  static bool _validText(String text) =>
      text.trim().isNotEmpty && text.length <= maxLength;

  Map<String, dynamic> toJson() => {
    'text': text,
    if (previousQuestions.isNotEmpty) 'previousQuestions': previousQuestions,
    if (previousAnswers.isNotEmpty) 'previousAnswers': previousAnswers,
  };

  factory SummaryQuestion.fromJson(Map<String, dynamic> json) {
    final question = SummaryQuestion(
      json['text'] as String,
      previousQuestions: (json['previousQuestions'] as List? ?? const [])
          .cast<String>(),
      previousAnswers: (json['previousAnswers'] as List? ?? const [])
          .cast<String>(),
    );
    if (!question.isValid) throw const SummaryException('invalid_question');
    return question;
  }

  @override
  String toString() => 'SummaryQuestion(redacted)';
}

/// At most [length] UTF-16 units, never half of a surrogate pair.
String _clip(String text, int length) {
  if (text.length <= length) return text;
  var end = length - 1;
  if ((text.codeUnitAt(end - 1) & 0xfc00) == 0xd800) end--;
  return '${text.substring(0, end)}…';
}

Duration? _wholeMinutes(Duration? offset) =>
    offset == null ? null : Duration(minutes: offset.inMinutes);

/// ISO 8601 with the requester's UTC offset. Workers without support for the
/// offset parse the same instant and continue in UTC.
String _timeToJson(DateTime time, Duration? utcOffset) {
  if (utcOffset == null) return time.toUtc().toIso8601String();
  final local = time.toUtc().add(utcOffset).toIso8601String();
  final minutes = utcOffset.inMinutes.abs();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.substring(0, local.length - 1)}'
      '${utcOffset.isNegative ? '-' : '+'}'
      '${two(minutes ~/ 60)}:${two(minutes % 60)}';
}

final _offsetSuffix = RegExp(r'T.*([+-])(\d\d):(\d\d)$');

Duration? _offsetFromJson(String time) {
  final match = _offsetSuffix.firstMatch(time);
  if (match == null) return null;
  final hours = int.parse(match.group(2)!);
  final minutes = int.parse(match.group(3)!);
  if (hours > 18 || minutes > 59) {
    throw const SummaryException('invalid_source');
  }
  final offset = Duration(hours: hours, minutes: minutes);
  return match.group(1) == '-' ? -offset : offset;
}

/// The message that another message answers, shortened to a cue. The app only
/// quotes messages that it may also send in full.
class SummaryReply {
  static const maxLength = 200;

  final String sender;
  final String text;
  final bool fromRequester;

  SummaryReply({
    required this.sender,
    required String text,
    this.fromRequester = false,
  }) : text = _clip(text.trim(), maxLength);

  Map<String, dynamic> toJson() => {
    'sender': sender,
    'text': text,
    if (fromRequester) 'fromRequester': true,
  };

  factory SummaryReply.fromJson(Map<String, dynamic> json) => SummaryReply(
    sender: json['sender'] as String,
    text: json['text'] as String,
    fromRequester: json['fromRequester'] as bool? ?? false,
  );

  bool get isValid => text.isNotEmpty && sender.length <= 255;

  @override
  String toString() => 'SummaryReply(redacted)';
}

class SummaryMessage {
  final DateTime timestamp;

  /// The requester's offset from UTC at [timestamp], so that it follows
  /// daylight saving time. Null when the app did not say.
  final Duration? utcOffset;
  final String sender;
  final String text;

  /// Written by the account that asks for the summary or the answer.
  /// Meaningful only with [SummarySource.marksRequester].
  final bool fromRequester;
  final SummaryReply? replyTo;

  /// Already read when the catch-up was asked for. Sent only so that the
  /// first new messages make sense.
  final bool context;
  const SummaryMessage({
    required this.timestamp,
    required this.sender,
    required this.text,
    this.utcOffset,
    this.fromRequester = false,
    this.replyTo,
    this.context = false,
  });

  /// What a catch-up reports: new, and written by someone else.
  bool get missed => !context && !fromRequester;

  Map<String, dynamic> toJson() => {
    'timestamp': _timeToJson(timestamp, _wholeMinutes(utcOffset)),
    'sender': sender,
    'text': text,
    if (fromRequester) 'fromRequester': true,
    if (replyTo != null) 'replyTo': replyTo!.toJson(),
    if (context) 'context': true,
  };
  factory SummaryMessage.fromJson(Map<String, dynamic> json) {
    final timestamp = json['timestamp'] as String;
    return SummaryMessage(
      timestamp: DateTime.parse(timestamp),
      utcOffset: _offsetFromJson(timestamp),
      sender: json['sender'] as String,
      text: json['text'] as String,
      fromRequester: json['fromRequester'] as bool? ?? false,
      replyTo: json['replyTo'] == null
          ? null
          : SummaryReply.fromJson(
              Map<String, dynamic>.from(json['replyTo'] as Map),
            ),
      context: json['context'] as bool? ?? false,
    );
  }
  @override
  String toString() => 'SummaryMessage(redacted)';
}

/// New fields here are optional in both directions: an older worker ignores
/// them (it checks the digest of the received bytes, then reads the fields it
/// knows), and a newer worker describes the input it got without them.
class SummarySource {
  final List<SummaryMessage> messages;
  final bool complete;
  final int omittedMessages;
  final String? coverageNote;
  final SummaryQuestion? question;

  /// The app compared every sender with the account, so messages without
  /// [SummaryMessage.fromRequester] are known to be written by others.
  final bool marksRequester;

  /// How the requester is called in these chats, for a catch-up in which they
  /// wrote nothing themselves. At most [maxRequesterNames].
  final List<String> requesterNames;
  static const maxRequesterNames = 3;

  /// When the user asked, with the local offset: the "now" of a question
  /// about yesterday or last week.
  final DateTime? requestedAt;
  final Duration? requestedUtcOffset;
  SummarySource({
    required List<SummaryMessage> messages,
    required this.complete,
    this.omittedMessages = 0,
    this.coverageNote,
    this.question,
    this.marksRequester = false,
    Iterable<String> requesterNames = const [],
    this.requestedAt,
    this.requestedUtcOffset,
  }) : messages = List.unmodifiable(messages),
       requesterNames = List.unmodifiable(
         requesterNames.take(maxRequesterNames),
       );

  /// The same messages with a different statement of what they cover.
  SummarySource withCoverage({required bool complete, String? coverageNote}) =>
      SummarySource(
        messages: messages,
        complete: complete,
        omittedMessages: omittedMessages,
        coverageNote: coverageNote,
        question: question,
        marksRequester: marksRequester,
        requesterNames: requesterNames,
        requestedAt: requestedAt,
        requestedUtcOffset: requestedUtcOffset,
      );

  Map<String, dynamic> toJson() => {
    'messages': messages.map((m) => m.toJson()).toList(),
    'complete': complete,
    'omittedMessages': omittedMessages,
    if (coverageNote != null) 'coverageNote': coverageNote,
    if (marksRequester) 'marksRequester': true,
    if (requesterNames.isNotEmpty) 'requesterNames': requesterNames,
    if (requestedAt != null)
      'requestedAt': _timeToJson(
        requestedAt!,
        _wholeMinutes(requestedUtcOffset),
      ),
    if (question != null) 'question': question!.toJson(),
  };
  factory SummarySource.fromJson(Map<String, dynamic> json) {
    try {
      final messages = (json['messages'] as List)
          .map(
            (value) => SummaryMessage.fromJson(
              Map<String, dynamic>.from(value as Map),
            ),
          )
          .toList();
      final omitted = json['omittedMessages'] as int? ?? 0;
      if (messages.isEmpty ||
          messages.length > 10000 ||
          omitted < 0 ||
          messages.any(
            (m) =>
                m.text.trim().isEmpty ||
                m.sender.length > 255 ||
                m.replyTo?.isValid == false,
          ) ||
          (json['coverageNote'] as String? ?? '').length > 2000) {
        throw const SummaryException('invalid_source');
      }
      for (var i = 1; i < messages.length; i++) {
        if (messages[i].timestamp.isBefore(messages[i - 1].timestamp)) {
          throw const SummaryException('invalid_source');
        }
      }
      final names = (json['requesterNames'] as List? ?? const [])
          .cast<String>()
          .toList();
      if (names.any((name) => name.trim().isEmpty || name.length > 255)) {
        throw const SummaryException('invalid_source');
      }
      final requestedAt = json['requestedAt'] as String?;
      return SummarySource(
        messages: messages,
        complete: json['complete'] as bool,
        omittedMessages: omitted,
        coverageNote: json['coverageNote'] as String?,
        marksRequester: json['marksRequester'] as bool? ?? false,
        requesterNames: names,
        requestedAt: requestedAt == null ? null : DateTime.parse(requestedAt),
        requestedUtcOffset: requestedAt == null
            ? null
            : _offsetFromJson(requestedAt),
        question: json['question'] == null
            ? null
            : SummaryQuestion.fromJson(
                Map<String, dynamic>.from(json['question'] as Map),
              ),
      );
    } on SummaryException {
      rethrow;
    } catch (_) {
      throw const SummaryException('invalid_source');
    }
  }
  @override
  String toString() => 'SummarySource(${messages.length} messages, redacted)';
}

/// The parts of a catch-up, in reading order: what others want from the
/// requester comes first.
enum CatchUpSection {
  forYou('For you', 10),
  decided('Decided', 5),
  dates('Dates', 5),
  also('Also', 3);

  const CatchUpSection(this.title, this.maxItems);
  final String title;
  final int maxItems;
}

/// One line of a catch-up. [refs] are positions in [SummarySource.messages],
/// counted from 1. Only the device that collected the messages knows which
/// events they are.
class CatchUpItem {
  static const maxLength = 300;
  static const maxRefs = 3;

  final CatchUpSection section;
  final String text;
  final List<int> refs;
  CatchUpItem({
    required this.section,
    required String text,
    Iterable<int> refs = const [],
  }) : text = _clip(text.trim().replaceAll(RegExp(r'\s+'), ' '), maxLength),
       refs = List.unmodifiable(refs.toSet().take(maxRefs));

  Map<String, dynamic> toJson() => {
    'section': section.name,
    'text': text,
    'refs': refs,
  };

  /// Null for anything this version cannot show.
  static CatchUpItem? tryParse(Object? json) {
    if (json is! Map) return null;
    final (name, text, refs) = (json['section'], json['text'], json['refs']);
    if (text is! String || text.trim().isEmpty || refs is! List) return null;
    for (final section in CatchUpSection.values) {
      if (section.name == name) {
        return CatchUpItem(
          section: section,
          text: text,
          refs: refs.whereType<int>(),
        );
      }
    }
    return null;
  }

  @override
  String toString() => 'CatchUpItem(${section.name}, redacted)';
}

const catchUpNothingImportant = 'Nothing that needs you.';

/// [items] as text, for copying and for readers of [SummaryResult.text].
String catchUpText(List<CatchUpItem> items) => items.isEmpty
    ? catchUpNothingImportant
    : [
        for (final section in CatchUpSection.values)
          if (items.any((item) => item.section == section))
            [
              '## ${section.title}',
              for (final item in items)
                if (item.section == section) '- ${item.text}',
            ].join('\n'),
      ].join('\n\n');

/// Result only; selected source text and transport identifiers are never echoed.
class SummaryResult {
  final String text;
  final String model;
  final int messageCount;
  final DateTime startedAt;
  final DateTime endedAt;
  final bool complete;
  final double? estimatedCostUsd;
  final String? coverageNote;

  /// The lines of a catch-up; empty when nothing important happened. Null for
  /// every other result, including one of a worker that cannot catch up.
  final List<CatchUpItem>? items;
  const SummaryResult({
    required this.text,
    required this.model,
    required this.messageCount,
    required this.startedAt,
    required this.endedAt,
    required this.complete,
    this.estimatedCostUsd,
    this.coverageNote,
    this.items,
  });

  SummaryResult withItems(List<CatchUpItem>? items) => SummaryResult(
    text: text,
    model: model,
    messageCount: messageCount,
    startedAt: startedAt,
    endedAt: endedAt,
    complete: complete,
    estimatedCostUsd: estimatedCostUsd,
    coverageNote: coverageNote,
    items: items,
  );

  Map<String, dynamic> toJson() => {
    'text': text,
    'model': model,
    'messageCount': messageCount,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'endedAt': endedAt.toUtc().toIso8601String(),
    'complete': complete,
    if (estimatedCostUsd != null) 'estimatedCostUsd': estimatedCostUsd,
    if (coverageNote != null) 'coverageNote': coverageNote,
    if (items != null) 'items': [for (final item in items!) item.toJson()],
  };
  factory SummaryResult.fromJson(Map<String, dynamic> json) => SummaryResult(
    text: json['text'] as String,
    model: json['model'] as String,
    messageCount: json['messageCount'] as int,
    startedAt: DateTime.parse(json['startedAt'] as String),
    endedAt: DateTime.parse(json['endedAt'] as String),
    complete: json['complete'] as bool,
    estimatedCostUsd: (json['estimatedCostUsd'] as num?)?.toDouble(),
    coverageNote: json['coverageNote'] as String?,
    items: _items(json['items']),
  );

  /// Null, so that the reader falls back to [text], when any line is not
  /// understood: a list with a silent gap would look complete.
  static List<CatchUpItem>? _items(Object? json) {
    if (json is! List) return null;
    final items = json.map(CatchUpItem.tryParse).toList();
    return items.contains(null) ? null : List.unmodifiable(items.nonNulls);
  }

  @override
  String toString() => 'SummaryResult($messageCount messages, redacted)';
}

/// Immutable input manifest. The generous but finite byte cap bounds both
/// journal replication and provider spend; exceeding it always fails explicitly.
class SummaryUpload {
  static const maxSourceBytes = 400000;

  /// What the app may fill with messages. The rest of [maxSourceBytes] is for
  /// the question, earlier questions and answers, and the coverage note.
  static const maxHistoryBytes = 350000;
  static const maxParts = 100;
  static const partBytes = 12000;
  final String id;
  final Map<String, dynamic> manifest;
  final List<Map<String, dynamic>> parts;
  SummaryUpload._(this.id, this.manifest, this.parts);
  String partEntity(int index) => summaryPartEntity(id, index);
  static String summaryPartEntity(String id, int index) =>
      'summary-source:$id:$index';

  factory SummaryUpload.create({
    required String id,
    required ConversationRef conversation,
    required SummaryRequest request,
    required SummarySource source,
  }) {
    if (!validSummaryId(id) || !request.isValid) {
      throw const SummaryException('invalid_request');
    }
    if (source.messages.isEmpty) throw const SummaryException('no_messages');
    // The manifest and durable job do not contain the question text.
    final value = source.toJson()..remove('question');
    if (request.question case final question?) {
      value['question'] = question.toJson();
    }
    SummarySource.fromJson(value);
    final encoded = jsonEncode(value);
    final bytes = utf8.encode(encoded);
    if (bytes.length > maxSourceBytes) {
      throw const SummaryException('source_too_large');
    }
    final digest = sha256Hex(bytes);
    final texts = <String>[];
    var start = 0;
    while (start < bytes.length) {
      var end = start + partBytes;
      if (end > bytes.length) end = bytes.length;
      while (end < bytes.length && (bytes[end] & 0xc0) == 0x80) {
        end--;
      }
      texts.add(utf8.decode(bytes.sublist(start, end)));
      start = end;
    }
    if (texts.length > maxParts)
      throw const SummaryException('source_too_large');
    return SummaryUpload._(
      id,
      {
        'id': id,
        'conversation': conversation.toJson(),
        'request': request.toJson(),
        if (request.question != null) 'question': true,
        'partCount': texts.length,
        'sourceDigest': digest,
        'sourceBytes': bytes.length,
      },
      [
        for (var i = 0; i < texts.length; i++)
          {
            'summaryId': id,
            'index': i,
            'count': texts.length,
            'sha256': digest,
            'text': texts[i],
          },
      ],
    );
  }
}

bool validSummaryId(String value) =>
    RegExp(r'^summary:[a-zA-Z0-9_-]{8,128}$').hasMatch(value);
