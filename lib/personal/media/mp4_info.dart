// SPDX-License-Identifier: AGPL-3.0-or-later

/// What an MP4 or MOV file says about itself without decoding it: the codecs
/// (a network that only takes H.264 must never get an HEVC clip unchanged)
/// and where it keeps private data (the place it was filmed, camera notes,
/// a motion track with GPS, bytes hidden after the last box).
///
/// [Mp4Info.cleaned] removes that data without touching the picture or the
/// sound: every box keeps its place and length, a private one becomes an
/// empty `free` box, so no offset in the file changes. A file whose private
/// data cannot be told apart safely is not [Mp4Info.cleanable]; callers
/// re-encode it or say so, they never send it silently.
library;

import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';

class Mp4Info {
  /// The sample entry of the first video and audio track (`avc1`, `hvc1`,
  /// `mp4a`, …); null without such a track.
  final String? videoCodec, audioCodec;

  /// A QuickTime file (`.mov`), whatever its name says.
  final bool quickTime;

  /// Whether [cleaned] can remove everything private.
  final bool cleanable;

  /// Bytes to zero: [start, end).
  final List<(int, int)> _zero;

  /// Boxes to turn into `free`: the offset of their type.
  final List<int> _free;

  /// The end of the last box; anything after it is dropped.
  final int _end;

  const Mp4Info._({
    this.videoCodec,
    this.audioCodec,
    this.quickTime = false,
    this.cleanable = false,
    List<(int, int)> zero = const [],
    List<int> free = const [],
    int end = 0,
  }) : _zero = zero,
       _free = free,
       _end = end;

  bool get isH264 => videoCodec == 'avc1' || videoCodec == 'avc3';

  bool get isHevc =>
      const {'hvc1', 'hev1', 'dvh1', 'dvhe'}.contains(videoCodec);

  /// No sound, or AAC.
  bool get isAacOrSilent => audioCodec == null || audioCodec == 'mp4a';

  /// Whether the file may go out as it is, as an MP4: H.264 ([hevc] too
  /// where the network and its bridge pass that on) and AAC, whose private
  /// data can be removed without an encode. Whatever its name says (`.m4v`,
  /// `.3gp`, a `.mov` with an MP4 brand); a QuickTime file never.
  bool sendableAsMp4({required bool hevc}) =>
      cleanable && !quickTime && (isH264 || (hevc && isHevc)) && isAacOrSilent;

  /// Reads the boxes of [file], not its media data. Null when it is no MP4
  /// or MOV file, or a damaged one.
  static Future<Mp4Info?> of(XFile file) async {
    try {
      final length = await file.length();
      return await _parse(length, (start, end) async {
        final out = BytesBuilder(copy: false);
        await for (final chunk in file.openRead(start, end)) {
          out.add(chunk);
        }
        return out.takeBytes();
      });
    } catch (_) {
      return null;
    }
  }

  static Future<Mp4Info?> ofBytes(Uint8List bytes) async {
    try {
      return await _parse(
        bytes.length,
        (start, end) async => Uint8List.sublistView(bytes, start, end),
      );
    } catch (_) {
      return null;
    }
  }

  /// [bytes] (the file this was read from) without its private data, or null
  /// when that is not possible. The same object when there is nothing to
  /// remove. [bytes] is changed only when [owned]: the caller read it for
  /// this and nothing else holds it.
  Uint8List? cleaned(Uint8List bytes, {bool owned = false}) {
    if (!cleanable || bytes.length < _end) return null;
    if (_zero.isEmpty && _free.isEmpty) {
      return _end == bytes.length
          ? bytes
          : Uint8List.sublistView(bytes, 0, _end);
    }
    final out = owned ? bytes : Uint8List.fromList(bytes);
    for (final (start, end) in _zero) {
      out.fillRange(start, end, 0);
    }
    for (final at in _free) {
      out.setRange(at, at + 4, _freeType);
    }
    return _end == out.length ? out : Uint8List.sublistView(out, 0, _end);
  }
}

/// [bytes] of a video about to be sent, without its private data: unchanged
/// when it is no MP4 or MOV file (other containers have no standard place
/// for a location), null when it is one that cannot be cleaned.
Future<Uint8List?> cleanVideoBytes(
  Uint8List bytes, {
  bool owned = false,
}) async {
  if (!_looksLikeMp4(bytes)) return bytes;
  final info = await Mp4Info.ofBytes(bytes);
  return info?.cleaned(bytes, owned: owned);
}

/// [file]'s bytes in a buffer of their own, whatever backs the file.
Future<Uint8List> readOwned(XFile file) async {
  final bytes = Uint8List(await file.length());
  var at = 0;
  await for (final chunk in file.openRead()) {
    if (at + chunk.length > bytes.length) {
      throw StateError('The file changed while it was read.');
    }
    bytes.setAll(at, chunk);
    at += chunk.length;
  }
  if (at != bytes.length) {
    throw StateError('The file changed while it was read.');
  }
  return bytes;
}

final _freeType = Uint8List.fromList('free'.codeUnits);

const _firstBoxes = {'ftyp', 'moov', 'mdat', 'wide', 'free', 'skip', 'pnot'};

/// Top-level boxes a player needs; every other one is emptied.
const _mediaBoxes = {
  'ftyp', 'styp', 'pdin', 'moov', 'mdat', 'wide', //
  'moof', 'mfra', 'sidx', 'ssix', 'prft',
};

/// Video, sound, timecode and captions muxed for them. Anything else (`meta`,
/// `camm`, …) is a data track, which is where cameras log their position.
const _mediaHandlers = {'vide', 'soun', 'tmcd', 'clcp'};

/// Text tracks may be subtitles or a drone's position log: not for this code
/// to decide.
const _textHandlers = {'text', 'sbtl', 'subt'};

/// Adobe XMP in a `uuid` box (which can hold a location). Other uuid boxes
/// inside a track, such as the 360° projection, belong to the picture.
const _xmpUuid = [
  0xBE, 0x7A, 0xCF, 0xCB, 0x97, 0xA9, 0x42, 0xE8, //
  0x9C, 0x71, 0x99, 0x94, 0x91, 0xE3, 0xAF, 0xAC,
];

/// A box index is small; a larger `moov` is damaged or hostile.
const _maxIndex = 64 * 1024 * 1024;

typedef _Read = Future<Uint8List> Function(int start, int end);

bool _looksLikeMp4(Uint8List bytes) =>
    bytes.length >= 8 && _firstBoxes.contains(_type(bytes, 4));

String _type(Uint8List b, int at) =>
    String.fromCharCodes(Uint8List.sublistView(b, at, at + 4));

bool _isType(Uint8List b, int at) {
  for (var i = at; i < at + 4; i++) {
    // Printable ASCII, and QuickTime's `©` in front of a tag.
    if ((b[i] < 0x20 || b[i] > 0x7E) && b[i] != 0xA9) return false;
  }
  return true;
}

int _u32(Uint8List b, int at) =>
    (b[at] << 24) | (b[at + 1] << 16) | (b[at + 2] << 8) | b[at + 3];

int _u64(Uint8List b, int at) => _u32(b, at) * 0x100000000 + _u32(b, at + 4);

/// One box: [start] of its header, [body] and [end], in file offsets.
class _Box {
  final String type;
  final int start, body, end;
  const _Box(this.type, this.start, this.body, this.end);
}

/// The box whose header is at [at] of [b] (file offset [base] + [at]), or
/// null when there is none that fits before [limit].
_Box? _boxAt(Uint8List b, int at, int base, int limit) {
  if (at + 8 > b.length || !_isType(b, at + 4)) return null;
  var size = _u32(b, at);
  var header = 8;
  if (size == 1) {
    if (at + 16 > b.length) return null;
    size = _u64(b, at + 8);
    header = 16;
  } else if (size == 0) {
    size = limit - (base + at);
  }
  final start = base + at;
  if (size < header || size > limit - start) return null;
  return _Box(_type(b, at + 4), start, start + header, start + size);
}

Future<Mp4Info?> _parse(int length, _Read read) async {
  final zero = <(int, int)>[];
  final free = <int>[];
  final media = <(int, int)>[];
  void blank(_Box box) {
    free.add(box.start + 4);
    zero.add((box.body, box.end));
  }

  _Box? moov;
  var fragmented = false;
  var quickTime = true;
  var end = 0;
  while (end < length) {
    final head = await read(end, end + 16 > length ? length : end + 16);
    final box = _boxAt(head, 0, end, length);
    if (end == 0 && (box == null || !_firstBoxes.contains(box.type))) {
      return null;
    }
    // Not a box any more: data appended to the file.
    if (box == null) break;
    switch (box.type) {
      case 'ftyp':
        final brand = await read(box.body, box.end.clamp(0, box.body + 4));
        quickTime = brand.length < 4 || _type(brand, 0) == 'qt  ';
      case 'moov':
        if (moov != null) return null;
        moov = box;
      case 'moof':
        fragmented = true;
      case 'mdat':
        media.add((box.body, box.end));
      case 'free' || 'skip':
        zero.add((box.body, box.end));
      default:
        if (!_mediaBoxes.contains(box.type)) blank(box);
    }
    end = box.end;
  }
  if (moov == null || moov.end - moov.start > _maxIndex) return null;
  if (media.isEmpty) return null;

  final index = await read(moov.start, moov.end);
  final base = moov.start;
  final tracks = <_Track>[];
  var cleanable = true;
  for (final box in _children(index, base, moov)) {
    switch (box.type) {
      case 'cmov':
        return null; // A compressed index: nothing can be read here.
      case 'udta' || 'meta' || 'uuid':
        blank(box);
      case 'free' || 'skip':
        zero.add((box.body, box.end));
      case 'trak':
        tracks.add(_Track.read(index, base, box));
    }
  }
  for (final track in tracks) {
    if (_mediaHandlers.contains(track.handler)) {
      track.private.forEach(blank);
      continue;
    }
    if (_textHandlers.contains(track.handler) || fragmented) {
      cleanable = false;
      continue;
    }
    final samples = track.samples(index, base);
    if (samples == null ||
        samples.any((s) => !media.any((m) => s.$1 >= m.$1 && s.$2 <= m.$2))) {
      cleanable = false;
      continue;
    }
    zero.addAll(samples);
    blank(track.box);
  }
  String? codec(String handler) =>
      tracks.where((t) => t.handler == handler).firstOrNull?.codec;
  return Mp4Info._(
    videoCodec: codec('vide'),
    audioCodec: codec('soun'),
    quickTime: quickTime,
    cleanable: cleanable,
    zero: zero,
    free: free,
    end: end,
  );
}

/// The boxes inside [parent], read from [index] (which starts at [base]).
/// Throws when they do not add up: such a file is not touched.
Iterable<_Box> _children(
  Uint8List index,
  int base,
  _Box parent, {
  int skip = 0,
}) sync* {
  var at = parent.body + skip;
  while (at < parent.end) {
    // QuickTime ends some lists with a zero word.
    if (parent.end - at < 8) return;
    final box = _boxAt(index, at - base, base, parent.end);
    if (box == null) throw const FormatException('Damaged box list');
    yield box;
    at = box.end;
  }
}

class _Track {
  final _Box box;
  final String handler;
  final String? codec;

  /// Private boxes of a track that itself stays.
  final List<_Box> private;
  final _Box? _table;

  const _Track._(this.box, this.handler, this.codec, this.private, this._table);

  factory _Track.read(Uint8List index, int base, _Box trak) {
    final private = <_Box>[];
    var handler = '';
    _Box? table;
    for (final box in _children(index, base, trak)) {
      final xmp =
          box.type == 'uuid' &&
          box.end - box.body >= 16 &&
          List.generate(
            16,
            (i) => index[box.body - base + i] == _xmpUuid[i],
          ).every((same) => same);
      if (box.type == 'udta' || box.type == 'meta' || xmp) private.add(box);
      if (box.type != 'mdia') continue;
      for (final inner in _children(index, base, box)) {
        if (inner.type == 'hdlr' && inner.end - inner.body >= 12) {
          handler = _type(index, inner.body - base + 8);
        }
        if (inner.type != 'minf') continue;
        for (final part in _children(index, base, inner)) {
          if (part.type == 'stbl') table = part;
        }
      }
    }
    String? codec;
    if (table != null) {
      final stsd = _find(index, base, table, 'stsd');
      if (stsd != null && stsd.end - stsd.body >= 16) {
        codec = _type(index, stsd.body - base + 12);
      }
    }
    return _Track._(trak, handler, codec, private, table);
  }

  static _Box? _find(Uint8List index, int base, _Box parent, String type) =>
      _children(index, base, parent).where((b) => b.type == type).firstOrNull;

  /// Where this track's samples lie in the file, or null when its tables do
  /// not say so consistently.
  List<(int, int)>? samples(Uint8List index, int base) {
    final table = _table;
    if (table == null) return null;
    final sizes = _find(index, base, table, 'stsz');
    final chunks = _find(index, base, table, 'stsc');
    final near = _find(index, base, table, 'stco');
    final far = _find(index, base, table, 'co64');
    final offsets = near ?? far;
    if (sizes == null || chunks == null || offsets == null) return null;
    final s = sizes.body - base, c = chunks.body - base;
    final o = offsets.body - base;
    final fixed = _u32(index, s + 4), count = _u32(index, s + 8);
    final runs = _u32(index, c + 4), total = _u32(index, o + 4);
    final width = near != null ? 4 : 8;
    if (sizes.end - sizes.body < 12 + (fixed == 0 ? count * 4 : 0) ||
        chunks.end - chunks.body < 8 + runs * 12 ||
        offsets.end - offsets.body < 8 + total * width) {
      return null;
    }
    if (count == 0) return const [];
    if (runs == 0) return null;
    final out = <(int, int)>[];
    var sample = 0, run = 0;
    for (var chunk = 1; chunk <= total && sample < count; chunk++) {
      while (run + 1 < runs && _u32(index, c + 8 + (run + 1) * 12) <= chunk) {
        run++;
      }
      final per = _u32(index, c + 8 + run * 12 + 4);
      final at = o + 8 + (chunk - 1) * width;
      final start = width == 4 ? _u32(index, at) : _u64(index, at);
      var end = start;
      for (var i = 0; i < per && sample < count; i++, sample++) {
        end += fixed != 0 ? fixed : _u32(index, s + 12 + sample * 4);
      }
      out.add((start, end));
    }
    return sample == count ? out : null;
  }
}
