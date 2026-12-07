// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'dart:io';

/// Position in the log: a day file and a byte offset in it.
class DiagnosticsCursor {
  const DiagnosticsCursor(this.file, this.offset);

  final String file;
  final int offset;

  Map<String, Object> toJson() => {'f': file, 'o': offset};

  static DiagnosticsCursor? fromJson(Object? json) {
    if (json is! Map) return null;
    final file = json['f'];
    final offset = json['o'];
    if (file is! String || offset is! int || offset < 0) return null;
    if (!DiagnosticsStore.isLogName(file)) return null;
    return DiagnosticsCursor(file, offset);
  }

  @override
  bool operator ==(Object other) =>
      other is DiagnosticsCursor &&
      other.file == file &&
      other.offset == offset;

  @override
  int get hashCode => Object.hash(file, offset);

  @override
  String toString() => '$file@$offset';
}

/// Complete lines between [from] and [to] (always in one day file).
class DiagnosticsChunk {
  const DiagnosticsChunk(this.lines, this.from, this.to);

  final List<String> lines;
  final DiagnosticsCursor from;
  final DiagnosticsCursor to;
}

/// Append-only daily JSONL files under `<root>/diagnostics`
/// (`YYYY-MM-DD.jsonl`, UTC days). Files older than [keepDays] and anything
/// over [maxBytes] (oldest day first) are deleted. Every method may throw an
/// I/O error; [DiagnosticsRecorder] and the uploader swallow them.
class DiagnosticsStore {
  DiagnosticsStore({
    required Future<Directory?> Function() root,
    DateTime Function()? clock,
    this.keepDays = 7,
    this.maxBytes = 2 << 20,
  }) : _root = root,
       _clock = clock ?? DateTime.now;

  final Future<Directory?> Function() _root;
  final DateTime Function() _clock;
  final int keepDays;
  final int maxBytes;
  Directory? _directory;

  /// Records dropped because the size limit was reached.
  int overflowed = 0;

  static final _name = RegExp(r'^\d{4}-\d{2}-\d{2}\.jsonl$');
  static bool isLogName(String name) => _name.hasMatch(name);

  static String dayOf(DateTime at) {
    final utc = at.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-'
        '${two(utc.day)}.jsonl';
  }

  Future<Directory?> directory() async {
    final known = _directory;
    if (known != null) return known;
    final root = await _root();
    if (root == null) return null;
    return _directory = Directory('${root.path}/diagnostics');
  }

  /// Day files, oldest first.
  Future<List<File>> files() async {
    final dir = await directory();
    if (dir == null || !await dir.exists()) return const [];
    final found = <File>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && isLogName(_basename(entity.path))) {
        found.add(entity);
      }
    }
    found.sort((a, b) => _basename(a.path).compareTo(_basename(b.path)));
    return found;
  }

  static String _basename(String path) =>
      path.substring(path.lastIndexOf(Platform.pathSeparator) + 1);

  /// Appends [records] (already validated) to their day files.
  Future<void> append(List<Map<String, Object>> records) async {
    if (records.isEmpty) return;
    final dir = await directory();
    if (dir == null) return;
    final byDay = <String, StringBuffer>{};
    final countByDay = <String, int>{};
    for (final record in records) {
      final day = dayOf(
        DateTime.fromMillisecondsSinceEpoch(record['t'] as int, isUtc: true),
      );
      (byDay[day] ??= StringBuffer())
        ..write(jsonEncode(record))
        ..write('\n');
      countByDay[day] = (countByDay[day] ?? 0) + 1;
    }
    await dir.create(recursive: true);
    final today = dayOf(_clock());
    final incoming = byDay.values.fold<int>(0, (sum, b) => sum + b.length);
    var total = await _retain(dir, protect: today, incoming: incoming);
    for (final entry in byDay.entries) {
      // Records are ASCII by construction: one byte per character.
      final text = entry.value.toString();
      if (total + text.length > maxBytes) {
        overflowed += countByDay[entry.key]!;
        continue;
      }
      total += await _appendLines(File('${dir.path}/${entry.key}'), text);
    }
  }

  /// Appends [text] to [file]; a torn last line (a process killed while it
  /// wrote) is closed with a newline first, so it stays one unreadable line
  /// instead of swallowing the first new record. Returns the bytes written.
  static Future<int> _appendLines(File file, String text) async {
    final handle = await file.open(mode: FileMode.append);
    try {
      final length = await handle.length();
      var written = text;
      if (length > 0) {
        await handle.setPosition(length - 1);
        final last = await handle.read(1);
        if (last.isNotEmpty && last.first != 0x0a) written = '\n$text';
        await handle.setPosition(length);
      }
      await handle.writeString(written);
      return written.length;
    } finally {
      await handle.close();
    }
  }

  /// Deletes days older than [keepDays], then the oldest days while the log
  /// plus [incoming] bytes is over [maxBytes] (never [protect]); returns the
  /// bytes left.
  Future<int> _retain(
    Directory dir, {
    required String protect,
    required int incoming,
  }) async {
    final now = _clock().toUtc();
    final cutoff = dayOf(
      DateTime.utc(now.year, now.month, now.day - (keepDays - 1)),
    );
    final kept = <(File, int)>[];
    for (final file in await files()) {
      final name = _basename(file.path);
      if (name.compareTo(cutoff) < 0) {
        await file.delete();
        continue;
      }
      kept.add((file, await file.length()));
    }
    var total = kept.fold<int>(0, (sum, entry) => sum + entry.$2);
    for (final (file, size) in kept) {
      if (total + incoming <= maxBytes) break;
      if (_basename(file.path) == protect) continue;
      await file.delete();
      total -= size;
    }
    return total;
  }

  /// Lines kept on this device.
  Future<int> count() async {
    var lines = 0;
    for (final file in await files()) {
      await for (final chunk in file.openRead()) {
        for (final byte in chunk) {
          if (byte == 0x0a) lines++;
        }
      }
    }
    return lines;
  }

  /// Deletes every day file.
  Future<void> clear() async {
    for (final file in await files()) {
      await file.delete();
    }
  }

  /// The next complete unread lines: the oldest day file with bytes after
  /// its upload offset in [offsets] (file name → byte offset; a missing
  /// file starts at 0, a file shorter than its offset was cleared and
  /// written again and starts at 0). Every day file is read to its end, so
  /// records written into an earlier day after the clock moved back are
  /// still found. At most [maxRecords] lines and [maxBytes] bytes, all from
  /// one day; null means nothing is left. A torn last line is skipped until
  /// the next append closes it.
  Future<DiagnosticsChunk?> readFrom(
    Map<String, int> offsets, {
    int maxRecords = 1000,
    int maxBytes = 240 * 1024,
  }) async {
    for (final file in await files()) {
      final name = _basename(file.path);
      final length = await file.length();
      var offset = offsets[name] ?? 0;
      if (offset > length) offset = 0;
      if (offset >= length) continue;
      final bytes = await _read(file, offset, maxBytes);
      final lines = <String>[];
      var used = 0;
      var start = 0;
      for (var j = 0; j < bytes.length && lines.length < maxRecords; j++) {
        if (bytes[j] != 0x0a) continue;
        lines.add(latin1.decode(bytes.sublist(start, j)));
        used = j + 1;
        start = j + 1;
      }
      if (lines.isEmpty) continue;
      return DiagnosticsChunk(
        lines,
        DiagnosticsCursor(name, offset),
        DiagnosticsCursor(name, offset + used),
      );
    }
    return null;
  }

  /// Names of the day files present now.
  Future<Set<String>> names() async => {
    for (final file in await files()) _basename(file.path),
  };

  /// The lines between [from] and [to] again (a retried batch), or null
  /// when they are no longer there.
  Future<List<String>?> readRange(
    DiagnosticsCursor from,
    DiagnosticsCursor to,
  ) async {
    if (from.file != to.file || to.offset <= from.offset) return null;
    final dir = await directory();
    if (dir == null) return null;
    final file = File('${dir.path}/${from.file}');
    if (!await file.exists() || await file.length() < to.offset) return null;
    final bytes = await _read(file, from.offset, to.offset - from.offset);
    if (bytes.length != to.offset - from.offset || bytes.last != 0x0a) {
      return null;
    }
    return latin1
        .decode(bytes.sublist(0, bytes.length - 1))
        .split('\n')
        .toList();
  }

  static Future<List<int>> _read(File file, int offset, int max) async {
    final handle = await file.open();
    try {
      await handle.setPosition(offset);
      return await handle.read(max);
    } finally {
      await handle.close();
    }
  }
}
