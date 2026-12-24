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
        ...mp4Box('stco', [..._u32(0), ..._u32(1), ..._u32(offset)]),
      ]),
    ]),
  ]),
]);

/// `ftyp`, `mdat` ([dataTrack]'s sample first, then [mediaBytes] of 7s),
/// `moov`, then [trailing].
Uint8List miniMp4({
  String brand = 'isom',
  String video = 'avc1',
  String? audio = 'mp4a',
  bool location = false,
  String? dataTrack,
  String dataHandler = 'meta',
  int mediaBytes = 64,
  String trailing = '',
}) {
  final ftyp = mp4Box('ftyp', [...brand.codeUnits, ..._u32(0)]);
  final data = dataTrack?.codeUnits ?? const <int>[];
  return Uint8List.fromList([
    ...ftyp,
    ...mp4Box('mdat', [...data, ...List.filled(mediaBytes, 7)]),
    ...mp4Box('moov', [
      ..._track('vide', video),
      if (audio != null) ..._track('soun', audio),
      if (dataTrack != null)
        ..._track(
          dataHandler,
          'mebx',
          sampleSize: data.length,
          offset: ftyp.length + 8,
        ),
      if (location) ...locationBox(),
    ]),
    ...trailing.codeUnits,
  ]);
}
