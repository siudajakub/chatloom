// SPDX-License-Identifier: AGPL-3.0-or-later

/// A photo or video sent as "Original file" keeps its picture, sound, camera
/// data and date, but not the place it was taken, and nothing hidden after
/// the picture (a motion photo's clip). It is never encoded again for this:
/// the bytes that hold the location are blanked where they are.
///
/// JPEG, PNG, WebP, GIF, MP4 and MOV can be cleaned. For anything else (HEIC,
/// RAW, MKV, …) [canCleanOriginal] is false and the send preview says so.
library;

import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';

import 'media_quality.dart';
import 'mp4_info.dart';
import 'photo_encoder.dart';

/// Whether [cleanOriginal] is expected to work for [file], from its header
/// only. False also when the file cannot be read.
Future<bool> canCleanOriginal(XFile file, {required bool video}) async {
  try {
    if (video) return (await Mp4Info.of(file))?.cleanable ?? false;
    final length = await file.length();
    final head = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, length < 64 ? length : 64)) {
      head.add(chunk);
    }
    return const {
      PhotoFormat.jpeg,
      PhotoFormat.png,
      PhotoFormat.webp,
      PhotoFormat.gif,
    }.contains(PhotoHeader.sniff(head.takeBytes()).format);
  } catch (_) {
    return false;
  }
}

/// [file]'s bytes without its location and hidden data, or null when they
/// cannot be removed. The file itself is never changed.
Future<Uint8List?> cleanOriginal(XFile file, {required bool video}) async {
  if (video) {
    final info = await Mp4Info.of(file);
    if (info == null || !info.cleanable) return null;
    return info.cleaned(await readOwned(file), owned: true);
  }
  return cleanOriginalPhoto(await file.readAsBytes());
}

/// [cleanOriginal] for a photo already in memory; [bytes] stay as they are.
Uint8List? cleanOriginalPhoto(Uint8List bytes) {
  final format = PhotoHeader.sniff(bytes).format;
  if (format != PhotoFormat.jpeg) return cleanPhotoMetadata(bytes, format);
  try {
    final out = Uint8List.fromList(bytes);
    final first = _cleanJpeg(out, 0);
    if (first == null) return null;
    var end = first;
    // An Ultra HDR photo is followed by its gain map, a JPEG of its own that
    // belongs to the picture. The first other thing ends the file.
    while (true) {
      final next = _nextJpeg(out, end);
      if (next == null) break;
      final after = _cleanJpeg(out, next);
      if (after == null) break;
      end = after;
    }
    return Uint8List.sublistView(out, 0, end);
  } on RangeError {
    return null;
  }
}

/// The JPEG that follows directly (after padding) at [at].
int? _nextJpeg(Uint8List b, int at) {
  var i = at;
  while (i < b.length && b[i] == 0) {
    i++;
  }
  return i + 3 < b.length &&
          b[i] == 0xFF &&
          b[i + 1] == 0xD8 &&
          b[i + 2] == 0xFF
      ? i
      : null;
}

const _exif = [0x45, 0x78, 0x69, 0x66, 0, 0];

/// XMP that names a place, in the namespaces cameras and editors use.
final _place = RegExp(
  'gps|location|geo:|city|country|sublocation|photoshop:state',
  caseSensitive: false,
);

/// Blanks what names a place in the JPEG at [start] of [b]; returns its end,
/// or null when it cannot be read.
int? _cleanJpeg(Uint8List b, int start) {
  var i = start + 2;
  while (i + 4 <= b.length) {
    if (b[i] != 0xFF) return null;
    final marker = b[i + 1];
    if (marker == 0xFF) {
      i++;
      continue;
    }
    if (marker == 0xDA) return jpegImageEnd(b, i);
    if (marker == 0xD9) return null;
    final end = i + 2 + ((b[i + 2] << 8) | b[i + 3]);
    final data = i + 4;
    if (end < data || end > b.length) return null;
    switch (marker) {
      case 0xE1:
        if (_startsWith(b, data, end, _exif)) {
          if (!_blankGps(b, data + 6, end)) b.fillRange(data, end, 0);
        } else {
          _cleanXmp(b, data, end);
        }
      case 0xED || 0xFE:
        // IPTC (city, country) and free text.
        b.fillRange(data, end, 0);
    }
    i = end;
  }
  return null;
}

bool _startsWith(Uint8List b, int at, int end, List<int> prefix) {
  if (at + prefix.length > end) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (b[at + i] != prefix[i]) return false;
  }
  return true;
}

/// Blanks an XMP packet that names a place; one that does not only loses
/// the mark of the motion clip, which is cut off.
void _cleanXmp(Uint8List b, int data, int end) {
  final text = String.fromCharCodes(Uint8List.sublistView(b, data, end));
  if (_place.hasMatch(text)) {
    b.fillRange(data, end, 0);
    return;
  }
  for (final match in RegExp(
    '(?:MotionPhoto|MicroVideo)(?:="|>)([0-9])',
  ).allMatches(text)) {
    b[data + match.end - 1] = 0x30;
  }
}

/// Empties the GPS directory of the EXIF block whose TIFF header is at
/// [tiff]: its values become zeros and its count 0. False when the block
/// cannot be read, so the caller drops all of it.
bool _blankGps(Uint8List b, int tiff, int end) {
  if (tiff + 8 > end) return false;
  final little = b[tiff] == 0x49;
  if (!little && b[tiff] != 0x4D) return false;
  int u16(int at) {
    if (at < tiff || at + 2 > end) throw const _BadExif();
    return little ? b[at] | (b[at + 1] << 8) : (b[at] << 8) | b[at + 1];
  }

  int u32(int at) =>
      little ? u16(at) | (u16(at + 2) << 16) : (u16(at) << 16) | u16(at + 2);
  const sizes = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8];
  try {
    final seen = <int>{};
    var ifd = u32(tiff + 4);
    while (ifd != 0 && seen.add(ifd)) {
      final at = tiff + ifd;
      final count = u16(at);
      for (var n = 0; n < count; n++) {
        final entry = at + 2 + n * 12;
        if (u16(entry) != 0x8825) continue;
        final gps = tiff + u32(entry + 8);
        final values = u16(gps);
        for (var v = 0; v < values; v++) {
          final value = gps + 2 + v * 12;
          final type = u16(value + 2);
          final size = (type < sizes.length ? sizes[type] : 8) * u32(value + 4);
          if (size > 4) {
            final from = tiff + u32(value + 8);
            if (from < tiff || from + size > end) throw const _BadExif();
            b.fillRange(from, from + size, 0);
          }
        }
        final last = gps + 2 + values * 12;
        if (last > end) throw const _BadExif();
        b.fillRange(gps, last, 0);
        // The link to a next directory, now right after the count.
      }
      ifd = u32(at + 2 + count * 12);
    }
    return true;
  } on _BadExif {
    return false;
  }
}

class _BadExif implements Exception {
  const _BadExif();
}
