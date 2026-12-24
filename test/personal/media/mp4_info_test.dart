// SPDX-License-Identifier: AGPL-3.0-or-later
// Codecs and private data of a video, read and removed without an encode.
import 'dart:typed_data';

import 'package:chatloom/personal/media/mp4_info.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mini_mp4.dart';

String _text(Uint8List bytes) => String.fromCharCodes(bytes);

void main() {
  test('names the codecs and the container', () async {
    final h264 = (await Mp4Info.ofBytes(miniMp4()))!;
    expect((h264.isH264, h264.isHevc, h264.isAacOrSilent), (true, false, true));
    expect(h264.quickTime, isFalse);
    expect(h264.cleanable, isTrue);
    for (final codec in ['hvc1', 'hev1', 'dvh1']) {
      final hevc = (await Mp4Info.ofBytes(miniMp4(video: codec)))!;
      expect((hevc.isH264, hevc.isHevc), (false, true), reason: codec);
    }
    final mov = (await Mp4Info.ofBytes(miniMp4(brand: 'qt  ')))!;
    expect(mov.quickTime, isTrue);
    expect(
      (await Mp4Info.ofBytes(miniMp4(audio: 'Opus')))!.isAacOrSilent,
      isFalse,
    );
    expect(
      (await Mp4Info.ofBytes(miniMp4(audio: null)))!.isAacOrSilent,
      isTrue,
    );
  });

  test('a file and its bytes read the same', () async {
    final info = await Mp4Info.of(
      XFile.fromData(miniMp4(video: 'hvc1'), name: 'clip.mp4'),
    );
    expect(info?.videoCodec, 'hvc1');
  });

  test('the location goes, every offset and the picture stay', () async {
    final source = miniMp4(location: true);
    final before = Uint8List.fromList(source);
    expect(_text(source), contains('+52.2297'));
    final cleaned = (await cleanVideoBytes(source))!;
    expect(_text(cleaned), isNot(contains('+52.2297')));
    expect(_text(cleaned), isNot(contains('udta')));
    expect(cleaned.length, source.length);
    // ftyp and mdat are untouched.
    expect(cleaned.sublist(0, 16 + 8 + 64), source.sublist(0, 16 + 8 + 64));
    expect((await Mp4Info.ofBytes(cleaned))!.videoCodec, 'avc1');
    expect(source, before, reason: 'the source is never changed');
  });

  test('a position track loses its samples and is no track any more', () async {
    final source = miniMp4(dataTrack: 'fictional-position');
    final cleaned = (await cleanVideoBytes(source))!;
    expect(_text(cleaned), isNot(contains('fictional-position')));
    expect(_text(cleaned), isNot(contains('mebx')));
    expect(cleaned.length, source.length);
    expect(cleaned.where((b) => b == 7).length, greaterThanOrEqualTo(64));
  });

  group('however the file is laid out, the picture stays where it was', () {
    Uint8List file({
      required bool moovFirst,
      required bool farOffsets,
      required bool wideMedia,
      bool private = true,
    }) => miniMp4(
      moovFirst: moovFirst,
      farOffsets: farOffsets,
      wideMedia: wideMedia,
      location: private,
      dataTrack: private ? 'fictional-position' : null,
    );
    for (final (moovFirst, farOffsets, wideMedia) in [
      (false, false, false),
      (true, false, false),
      (false, true, false),
      (false, false, true),
      (true, true, true),
    ]) {
      test('index first $moovFirst, co64 $farOffsets, 64-bit mdat '
          '$wideMedia', () async {
        final source = file(
          moovFirst: moovFirst,
          farOffsets: farOffsets,
          wideMedia: wideMedia,
        );
        expect(firstSample(source), List.filled(64, 7), reason: 'fixture');
        final cleaned = (await cleanVideoBytes(source))!;
        expect(cleaned.length, source.length);
        expect(firstSample(cleaned), firstSample(source));
        expect(_text(cleaned), isNot(contains('+52.2297')));
        expect(_text(cleaned), isNot(contains('fictional-position')));
        final info = (await Mp4Info.ofBytes(cleaned))!;
        expect((info.videoCodec, info.audioCodec), ('avc1', 'mp4a'));
        expect(info.cleanable, isTrue);
        // Without anything private the very same bytes go out.
        final plain = file(
          moovFirst: moovFirst,
          farOffsets: farOffsets,
          wideMedia: wideMedia,
          private: false,
        );
        expect(await cleanVideoBytes(plain), same(plain));
      });
    }

    test('a fragmented file keeps its fragments byte for byte', () async {
      final source = miniFragmentedMp4(location: true);
      final cleaned = (await cleanVideoBytes(source))!;
      expect(cleaned.length, source.length);
      expect(_text(cleaned), isNot(contains('+52.2297')));
      final at = _text(source).indexOf('moof') - 4;
      expect(cleaned.sublist(at), source.sublist(at));
      expect((await Mp4Info.ofBytes(cleaned))!.isH264, isTrue);
    });

    test('a position track in fragments is refused', () async {
      expect(
        await cleanVideoBytes(
          miniFragmentedMp4(dataTrack: 'fictional-position'),
        ),
        isNull,
      );
    });
  });

  test('data after the last box is dropped', () async {
    final source = miniMp4(trailing: '\u0000\u0000fictional-trailer');
    final cleaned = (await cleanVideoBytes(source))!;
    expect(cleaned, miniMp4());
  });

  test('nothing private: the same bytes', () async {
    final source = miniMp4();
    expect(await cleanVideoBytes(source), same(source));
  });

  test('what cannot be told apart is refused, not sent silently', () async {
    // A text track may be subtitles or a drone's position log.
    expect(
      await cleanVideoBytes(
        miniMp4(dataTrack: 'fictional-log', dataHandler: 'text'),
      ),
      isNull,
    );
    final damaged = miniMp4(location: true);
    expect(
      await cleanVideoBytes(
        Uint8List.sublistView(damaged, 0, damaged.length - 10),
      ),
      isNull,
    );
  });

  test('other containers are left alone', () async {
    final webm = Uint8List.fromList([0x1A, 0x45, 0xDF, 0xA3, 1, 2, 3, 4, 5]);
    expect(await cleanVideoBytes(webm), same(webm));
    expect(await Mp4Info.ofBytes(webm), isNull);
    expect(await Mp4Info.ofBytes(Uint8List(0)), isNull);
  });
}
