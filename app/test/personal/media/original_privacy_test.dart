// SPDX-License-Identifier: AGPL-3.0-or-later
// "Original file": the picture as it was taken, without where it was taken.
import 'dart:typed_data';

import 'package:chatloom/personal/media/original_privacy.dart';
import 'package:chatloom/personal/media/photo_encoder.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'mini_mp4.dart';

/// A camera JPEG: orientation 6, a GPS position, a comment.
Uint8List _photo() {
  final image = img.Image(width: 40, height: 20);
  for (final p in image) {
    p
      ..r = p.x * 6
      ..g = p.y * 12
      ..b = 90;
  }
  image.exif.gpsIfd['GPSLatitude'] = img.IfdValueRational(52, 1);
  image.exif.imageIfd['Make'] = img.IfdValueAscii('Fictional');
  image.exif.imageIfd.orientation = 6;
  return img.encodeJpg(image);
}

Uint8List _join(List<List<int>> parts) =>
    Uint8List.fromList([for (final part in parts) ...part]);

/// [segment] inserted right after the start marker of [jpeg].
Uint8List _withSegment(Uint8List jpeg, int marker, String text) => _join([
  jpeg.sublist(0, 2),
  [0xFF, marker, (text.length + 2) >> 8, (text.length + 2) & 255],
  text.codeUnits,
  jpeg.sublist(2),
]);

void main() {
  test('a photo loses its position and keeps everything else', () {
    final source = _photo();
    final before = Uint8List.fromList(source);
    final cleaned = cleanOriginalPhoto(source)!;
    final exif = img.decodeJpgExif(cleaned)!;
    expect(exif.gpsIfd.isEmpty, isTrue);
    expect(exif.imageIfd.orientation, 6, reason: 'still shown upright');
    expect(cleaned.length, source.length, reason: 'nothing encoded again');
    expect(source, before, reason: 'the source is never changed');
    final a = img.decodeJpg(source)!, b = img.decodeJpg(cleaned)!;
    expect(b.getPixel(3, 5), a.getPixel(3, 5));
  });

  test('comments, place names and a hidden motion clip go', () {
    final source = _join([
      _withSegment(
        _withSegment(_photo(), 0xFE, 'fictional comment'),
        0xE1,
        'http://ns.adobe.com/xap/1.0/\u0000<x photoshop:City="Fictional"/>',
      ),
      miniMp4(location: true),
    ]);
    final cleaned = cleanOriginalPhoto(source)!;
    final text = String.fromCharCodes(cleaned);
    expect(text, isNot(contains('fictional comment')));
    expect(text, isNot(contains('photoshop:City')));
    expect(text, isNot(contains('ftyp')));
    expect(text, isNot(contains('+52.2297')));
    expect(img.decodeJpg(cleaned), isNotNull);
  });

  test('an Ultra HDR gain map stays with the picture', () {
    final gainMap = img.encodeJpg(img.Image(width: 8, height: 8));
    final source = _join([_photo(), gainMap, 'fictional tail'.codeUnits]);
    final cleaned = cleanOriginalPhoto(source)!;
    expect(cleaned.length, _photo().length + gainMap.length);
    expect(cleaned.sublist(_photo().length), gainMap);
  });

  test('a format it cannot clean is reported, never passed as clean', () async {
    final heic = Uint8List.fromList([
      0, 0, 0, 24, ...'ftypheic'.codeUnits, ...List.filled(12, 0), //
    ]);
    expect(cleanOriginalPhoto(heic), isNull);
    final file = XFile.fromData(heic, name: 'photo.heic');
    expect(await canCleanOriginal(file, video: false), isFalse);
    expect(await cleanOriginal(file, video: false), isNull);
    final log = XFile.fromData(
      miniMp4(dataTrack: 'log', dataHandler: 'text'),
      name: 'clip.mp4',
    );
    expect(await canCleanOriginal(log, video: true), isFalse);
    expect(await cleanOriginal(log, video: true), isNull);
  });

  test('a video original loses its location only', () async {
    final source = miniMp4(brand: 'qt  ', video: 'hvc1', location: true);
    final file = XFile.fromData(source, name: 'clip.mov');
    expect(await canCleanOriginal(file, video: true), isTrue);
    final cleaned = (await cleanOriginal(file, video: true))!;
    expect(cleaned.length, source.length);
    expect(String.fromCharCodes(cleaned), isNot(contains('+52.2297')));
    expect(String.fromCharCodes(source), contains('+52.2297'));
  });

  test('a compressed photo carries nothing after the picture', () {
    final source = _join([_photo(), miniMp4(location: true)]);
    final stripped = stripPhotoMetadata(source);
    expect(String.fromCharCodes(stripped), isNot(contains('ftyp')));
    expect(img.decodeJpg(stripped), isNotNull);
  });
}
