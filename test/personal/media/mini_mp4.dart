// SPDX-License-Identifier: AGPL-3.0-or-later
// Tiny MP4/MOV files made of real boxes around fictional media data.
import 'dart:typed_data';

List<int> _u32(int v) => [v >> 24 & 255, v >> 16 & 255, v >> 8 & 255, v & 255];

Uint8List mp4Box(String type, List<int> body) =>
    Uint8List.fromList([..._u32(8 + body.length), ...type.codeUnits, ...body]);

/// The QuickTime tag phones write the filming position to.
Uint8List locationBox([String place = '+52.2297+021.0122/']) => mp4Box('udta', [
  ...mp4Box('\u00A9xyz', [0, place.length, 0x15, 0xC7, ...place.codeUnits]),
]);

Uint8List _track(
  String handler,
  String codec, {
  int sampleSize = 0,
  int offset = 0,
  bool far = false,
}) => mp4Box('trak', [
  ...mp4Box('mdia', [
    ...mp4Box('hdlr', [
      ..._u32(0),
      ..._u32(0),
      ...handler.codeUnits,
      ...List.filled(13, 0),
    ]),
    ...mp4Box('minf', [
      ...mp4Box('stbl', [
        ...mp4Box('stsd', [
          ..._u32(0),
          ..._u32(1),
          ...mp4Box(codec, List.filled(8, 0)),
        ]),
        ...mp4Box('stsz', [
          ..._u32(0),
          ..._u32(sampleSize),
          ..._u32(sampleSize == 0 ? 0 : 1),
        ]),
        ...mp4Box('stsc', [
          ..._u32(0),
          ..._u32(1),
          ..._u32(1),
          ..._u32(1),
          ..._u32(1),
        ]),
        ...mp4Box(far ? 'co64' : 'stco', [
          ..._u32(0),
          ..._u32(1),
          if (far) ..._u32(0),
          ..._u32(offset),
        ]),
      ]),
    ]),
  ]),
]);

/// The bytes of the first track's sample, found through its tables like a
/// player finds them.
Uint8List firstSample(Uint8List file) {
  final text = String.fromCharCodes(file);
  final data = ByteData.sublistView(file);
  final size = data.getUint32(text.indexOf('stsz') + 8);
  final far = text.indexOf('co64');
  final offset = far < 0
      ? data.getUint32(text.indexOf('stco') + 12)
      : data.getUint32(far + 12) * 0x100000000 + data.getUint32(far + 16);
  return Uint8List.sublistView(file, offset, offset + size);
}

/// `ftyp`, `mdat` ([dataTrack]'s sample first, then [mediaBytes] of 7s, the
/// video's only sample), `moov`, then [trailing].
///
/// [moovFirst] puts the index before the media, as streaming files do;
/// [farOffsets] uses `co64`, [wideMedia] a 64-bit `mdat` size.
Uint8List miniMp4({
  String brand = 'isom',
  String video = 'avc1',
  String? audio = 'mp4a',
  bool location = false,
  String? dataTrack,
  String dataHandler = 'meta',
  int mediaBytes = 64,
  String trailing = '',
  bool moovFirst = false,
  bool farOffsets = false,
  bool wideMedia = false,
}) {
  final ftyp = mp4Box('ftyp', [...brand.codeUnits, ..._u32(0)]);
  final data = dataTrack?.codeUnits ?? const <int>[];
  final media = [...data, ...List.filled(mediaBytes, 7)];
  final header = wideMedia ? 16 : 8;
  Uint8List moov(int mediaAt) => mp4Box('moov', [
    ..._track(
      'vide',
      video,
      sampleSize: mediaBytes,
      offset: mediaAt + data.length,
      far: farOffsets,
    ),
    if (audio != null) ..._track('soun', audio, far: farOffsets),
    if (dataTrack != null)
      ..._track(
        dataHandler,
        'mebx',
        sampleSize: data.length,
        offset: mediaAt,
        far: farOffsets,
      ),
    if (location) ...locationBox(),
  ]);
  final before = moovFirst ? moov(0).length : 0;
  final index = moov(ftyp.length + before + header);
  return Uint8List.fromList([
    ...ftyp,
    if (moovFirst) ...index,
    if (wideMedia) ...[
      ..._u32(1),
      ...'mdat'.codeUnits,
      ..._u32(0),
      ..._u32(16 + media.length),
      ...media,
    ] else
      ...mp4Box('mdat', media),
    if (!moovFirst) ...index,
    ...trailing.codeUnits,
  ]);
}

/// A fragmented file: an index without samples, then `moof` and `mdat`.
Uint8List miniFragmentedMp4({bool location = false, String? dataTrack}) =>
    Uint8List.fromList([
      ...mp4Box('ftyp', [...'iso5'.codeUnits, ..._u32(0)]),
      ...mp4Box('moov', [
        ..._track('vide', 'avc1'),
        if (dataTrack != null) ..._track('meta', 'mebx'),
        ...mp4Box('mvex', mp4Box('trex', List.filled(24, 0))),
        if (location) ...locationBox(),
      ]),
      ...mp4Box('moof', [
        ...mp4Box('mfhd', List.filled(8, 0)),
        ...mp4Box('traf', [
          ...mp4Box('tfhd', List.filled(8, 0)),
          ...mp4Box('trun', List.filled(12, 0)),
        ]),
      ]),
      ...mp4Box('mdat', [...?dataTrack?.codeUnits, ...List.filled(64, 7)]),
    ]);
