// SPDX-License-Identifier: AGPL-3.0-or-later
// Synthetic share intents: no files are read except through the seam.
import 'package:chatloom/personal/share/share_intake.dart';
import 'package:chatloom/widgets/share_scaffold_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

void main() {
  const jpegHeader = [0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0x4A, 0x46, 0x49, 0x46];

  test('file URIs become paths, percent-decoded', () {
    expect(
      sharedFilePath('file:///data/cache/My%20clip.mp4'),
      '/data/cache/My clip.mp4',
    );
    expect(sharedFilePath('/data/cache/photo.jpg'), '/data/cache/photo.jpg');
  });

  test('a file without a usable type is typed by name, then bytes', () async {
    expect(await sharedFileMime('/c/a.jpg', null), 'image/jpeg');
    expect(await sharedFileMime('/c/a.mp4', '*/*'), 'video/mp4');
    expect(
      await sharedFileMime('/c/image', null, header: (_) async => jpegHeader),
      'image/jpeg',
    );
    expect(await sharedFileMime('/c/a.bin', 'video/mp4'), 'video/mp4');
    expect(
      await sharedFileMime('/c/blob', null, header: (_) async => null),
      isNull,
    );
  });

  test(
    'mixed photos, videos and text keep their order; links dropped',
    () async {
      final items = await shareItemsFromIntent(
        [
          SharedMediaFile(path: '/c/one.jpg', type: SharedMediaType.image),
          SharedMediaFile(path: '/c/two', type: SharedMediaType.file),
          SharedMediaFile(
            path: 'chatloom://fictional',
            type: SharedMediaType.url,
          ),
          SharedMediaFile(path: 'Fictional note', type: SharedMediaType.text),
        ],
        deepLinkPrefix: 'chatloom://',
        header: (_) async => jpegHeader,
      );
      expect(items, hasLength(3));
      expect((items![0] as FileShareItem).value.mimeType, 'image/jpeg');
      expect((items[1] as FileShareItem).value.mimeType, 'image/jpeg');
      expect((items[2] as TextShareItem).value, 'Fictional note');
      expect(
        await shareItemsFromIntent([
          SharedMediaFile(path: 'chatloom://x', type: SharedMediaType.url),
        ], deepLinkPrefix: 'chatloom://'),
        isNull,
      );
    },
  );

  test('a replayed launch share is handled once', () {
    final gate = ShareIntentGate();
    final files = [
      SharedMediaFile(path: '/c/one.jpg', type: SharedMediaType.image),
    ];
    final at = DateTime.utc(2026, 12, 13, 12);
    expect(gate.admit(files, initial: true, now: at), isTrue);
    // The same intent echoed on the stream when the activity attached.
    expect(gate.admit(files, now: at.add(const Duration(seconds: 1))), isFalse);
    // The inbox rebuilt (unlock, account switch) and asked again.
    expect(
      gate.admit(files, initial: true, now: at.add(const Duration(minutes: 3))),
      isFalse,
    );
    expect(
      gate.admit(files, initial: true, now: at.add(const Duration(hours: 1))),
      isTrue,
    );
    expect(gate.admit(const [], now: at), isFalse);
  });

  test('the same photo shared twice to two people goes through both times', () {
    // The plugin copies each share to cache/<display name>: same path.
    final gate = ShareIntentGate();
    final files = [
      SharedMediaFile(path: '/cache/IMG_1.jpg', type: SharedMediaType.image),
    ];
    final at = DateTime.utc(2026, 12, 13, 12);
    expect(gate.admit(files, now: at), isTrue);
    expect(gate.admit(files, now: at.add(const Duration(seconds: 40))), isTrue);
    // Also when the first share started the app.
    final cold = ShareIntentGate();
    expect(cold.admit(files, initial: true, now: at), isTrue);
    expect(cold.admit(files, now: at.add(const Duration(minutes: 1))), isTrue);
    // A stream share is not replayed by a later initial-media read either.
    expect(
      cold.admit(files, initial: true, now: at.add(const Duration(minutes: 2))),
      isFalse,
    );
  });
}
