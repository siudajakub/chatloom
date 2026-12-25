// SPDX-License-Identifier: AGPL-3.0-or-later

/// The brief of a longer transcript: its summary in one to four sentences by
/// the length of the note ([transcriptSummarySentences]), shown as one
/// paragraph instead of the text. Written by the worker together with the
/// much shorter gist and shown by the apps; every sentence names the words of
/// the transcript that prove it. Records from before 2026-12-26 hold up to
/// five loose points (asks, dates, decisions, other facts) under the gist.
library;

import 'dart:convert';

import 'transcript_gist.dart';
import 'transcript_parts.dart';
import 'transcript_timing.dart';

const transcriptBriefVersion = 1;

/// Shorter transcripts have no brief: the text itself is short enough.
const transcriptBriefMinWords = 41;
const transcriptBriefMaxPoints = 5;
const transcriptBriefPointMaxChars = 200;
const transcriptBriefWhenMaxChars = 60;

/// Most JSON-encoded UTF-8 bytes of a whole record. With the text budget
/// (24000) and the timing budget (12000) a result stays below the SDK's
/// 60000-byte event limit after encryption.
const transcriptBriefMaxBytes = 2000;

/// Estimated line times drift: playback from a point starts this much early.
const transcriptBriefApproximateLead = Duration(seconds: 3);

/// Whether [text] is long enough for a brief.
bool transcriptWantsBrief(String text) =>
    transcriptGistWordCount(text) >= transcriptBriefMinWords;

/// Most sentences the summary of [text] may have. At a usual pace of speech:
/// one up to about 45 seconds, two up to two minutes, three up to four
/// minutes, then four.
int transcriptSummarySentences(String text) =>
    switch (transcriptGistWordCount(text)) {
      <= 100 => 1,
      <= 280 => 2,
      <= 560 => 3,
      _ => 4,
    };

/// [sentences] as one paragraph; each ends with a mark.
String transcriptSummaryText(Iterable<BriefPoint> sentences) =>
    sentences.map((s) => s.sentence).join(' ');

final _sentenceEnd = RegExp(r'''[.!?…]["'”’»)]*$''');

enum BriefPointKind {
  ask,
  date,
  decision,
  info;

  /// An unknown kind (a newer worker) is plain information.
  static BriefPointKind of(Object? name) {
    for (final kind in values) {
      if (kind.name == name) return kind;
    }
    return info;
  }
}

class BriefPoint {
  final BriefPointKind kind;
  final String text;

  /// UTF-16 range of the evidence in the whole transcript; null when the
  /// quoted words occur more than once, so the moment is unknown.
  final int? start, end;

  /// The date words as spoken; only for [BriefPointKind.date].
  final String? when;

  const BriefPoint({
    required this.kind,
    required this.text,
    this.start,
    this.end,
    this.when,
  });

  /// [text] closed like a sentence.
  String get sentence => _sentenceEnd.hasMatch(text) ? text : '$text.';

  Map<String, Object?> encode() => {
    'kind': kind.name,
    'text': text,
    'start': ?start,
    'end': ?end,
    'when': ?when,
  };

  /// This point with its texts on one line, or null when it breaks a limit
  /// or lies outside a transcript of [length].
  BriefPoint? _checked(int length) {
    final line = transcriptGistOneLine(text);
    if (line.isEmpty || line.length > transcriptBriefPointMaxChars) return null;
    final start = this.start, end = this.end;
    if (start == null || end == null) {
      if (start != null || end != null) return null;
    } else if (start < 0 || end <= start || end > length) {
      return null;
    }
    final date = kind == BriefPointKind.date && when != null
        ? transcriptGistOneLine(when!)
        : '';
    return BriefPoint(
      kind: kind,
      text: line,
      start: start,
      end: end,
      when: date.isEmpty || date.length > transcriptBriefWhenMaxChars
          ? null
          : date,
    );
  }

  @override
  String toString() => 'BriefPoint(${kind.name}, $start:$end, redacted)';
}

class TranscriptBrief {
  /// One to [transcriptBriefMaxPoints] points, most important first.
  final List<BriefPoint> points;

  /// UTF-16 length of the whole transcript the ranges refer to.
  final int textLength;

  /// The points are the sentences of the whole summary, in reading order;
  /// false for an older record, whose points add to the gist.
  final bool prose;

  /// Copied from identical media (a forward): it was recorded at another
  /// time, so its relative dates must not become reminders.
  final bool reused;

  /// Whether the ranges fit the text at hand; false while only the preview
  /// of a long transcript has arrived.
  final bool located;

  TranscriptBrief._(
    List<BriefPoint> points, {
    required this.textLength,
    required this.prose,
    required this.reused,
    required this.located,
  }) : points = List.unmodifiable(points);

  /// The brief of the whole transcript [text] within every limit: invalid
  /// and repeated points are left out, and so are the last ones that do not
  /// fit. Null when nothing remains.
  static TranscriptBrief? of(
    String text,
    Iterable<BriefPoint> points, {
    bool prose = false,
    bool reused = false,
  }) {
    final kept = <BriefPoint>[];
    // One quote may prove both a request and its deadline.
    final seen = <(BriefPointKind, int?, int?)>{};
    for (final point in points) {
      if (kept.length == transcriptBriefMaxPoints) break;
      final checked = point._checked(text.length);
      if (checked == null ||
          kept.any((other) => other.text == checked.text) ||
          (checked.start != null &&
              !seen.add((checked.kind, checked.start, checked.end)))) {
        continue;
      }
      kept.add(checked);
    }
    while (kept.isNotEmpty) {
      final brief = TranscriptBrief._(
        kept,
        textLength: text.length,
        prose: prose,
        reused: reused,
        located: true,
      );
      // Measured with the mark a copy may add ([asReused]).
      final record = {...brief.encode(), 'reused': true};
      final bytes = utf8.encode(jsonEncode(record)).length;
      if (bytes <= transcriptBriefMaxBytes) return brief;
      kept.removeLast();
    }
    return null;
  }

  /// A stored record of [text], or null when it is missing, malformed, of
  /// another version or written for another text.
  static TranscriptBrief? tryParse(Object? value, {required String text}) {
    if (value is! Map || value['v'] != transcriptBriefVersion) return null;
    final length = value['length'], points = value['points'];
    if (length is! int || points is! List) return null;
    final located = length == text.length;
    if (!located &&
        !(length > text.length && text.endsWith(transcriptPreviewSuffix))) {
      return null;
    }
    final kept = <BriefPoint>[];
    for (final point in points) {
      if (kept.length == transcriptBriefMaxPoints) break;
      if (point is! Map) continue;
      final text = point['text'], start = point['start'], end = point['end'];
      final when = point['when'];
      if (text is! String || start is! int? || end is! int?) continue;
      final checked = BriefPoint(
        kind: BriefPointKind.of(point['kind']),
        text: text,
        start: start,
        end: end,
        when: when is String ? when : null,
      )._checked(length);
      if (checked != null) kept.add(checked);
    }
    if (kept.isEmpty) return null;
    return TranscriptBrief._(
      kept,
      textLength: length,
      prose: value['prose'] == true,
      reused: value['reused'] == true,
      located: located,
    );
  }

  /// The same brief for a copy of the recording.
  TranscriptBrief asReused() => TranscriptBrief._(
    points,
    textLength: textLength,
    prose: prose,
    reused: true,
    located: located,
  );

  /// The summary to show for [text], as sentences. An older record is its
  /// [gist] and then the most important points, cut to the same length.
  List<BriefPoint> summary(String text, String? gist) {
    if (prose) return points;
    final lead = normalizeTranscriptGist(gist);
    return [
      if (lead != null) BriefPoint(kind: BriefPointKind.info, text: lead),
      ...points,
    ].take(transcriptSummarySentences(text)).toList();
  }

  Map<String, Object?> encode() => {
    'v': transcriptBriefVersion,
    'length': textLength,
    'points': [for (final point in points) point.encode()],
    if (prose) 'prose': true,
    if (reused) 'reused': true,
  };

  @override
  String toString() => 'TranscriptBrief(${points.length} points, redacted)';
}

/// Where in the recording the words at [offset] of [text] are spoken, for
/// playback from a brief point; null without any line. Estimated times start
/// [transcriptBriefApproximateLead] early.
Duration? transcriptPositionAt(
  TranscriptTiming timing,
  String text,
  int offset,
) {
  Duration? position;
  var cursor = 0;
  // Lines are trimmed slices of the text, in order.
  for (final line in timing.lines) {
    final start = text.indexOf(line.text, cursor);
    if (start < 0 || (start > offset && position != null)) break;
    cursor = start + line.text.length;
    position = line.start;
    for (final word in line.words) {
      if (start + word.textStart > offset) break;
      position = word.start;
    }
    if (cursor > offset) break;
  }
  if (position == null || !timing.approximate) return position;
  final early = position - transcriptBriefApproximateLead;
  return early.isNegative ? Duration.zero : early;
}
