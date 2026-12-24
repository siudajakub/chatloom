// SPDX-FileCopyrightText: 2019-Present Christian Kußowski
// SPDX-FileCopyrightText: 2019-Present Contributors to FluffyChat
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:ui' as ui;

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/l10n/l10n.dart';
import 'package:chatloom/pages/chat/message_deletion.dart'
    show bridgedNetworkLabel;
import 'package:chatloom/pages/chat/recording_output_cleanup.dart';
import 'package:chatloom/pages/chat/trust_user_key_dialog.dart';
import 'package:chatloom/personal/capabilities.dart'
    show
        BridgeFeature,
        CapabilityStatus,
        PersonalCapabilityUnavailable,
        RoomCapabilities;
import 'package:chatloom/personal/media/caption_followup.dart';
import 'package:chatloom/personal/media/editor/media_edit_plan.dart';
import 'package:chatloom/personal/media/editor/photo_editor_page.dart';
import 'package:chatloom/personal/media/editor/video_editor_page.dart';
import 'package:chatloom/personal/media/gallery_batch.dart';
import 'package:chatloom/personal/media/media_access.dart';
import 'package:chatloom/personal/media/media_quality.dart';
import 'package:chatloom/personal/media/original_privacy.dart';
import 'package:chatloom/personal/media/outgoing_media.dart';
import 'package:chatloom/personal/media/photo_encoder.dart';
import 'package:chatloom/personal/merged_attachments.dart';
import 'package:chatloom/personal/share/network_media_profile.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/matrix_file_extension.dart';
import 'package:chatloom/utils/other_party_can_receive.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:chatloom/utils/size_string.dart';
import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';
import 'package:uuid/uuid.dart';

import '../../utils/resize_video.dart';

/// Captured before a picker or trust dialog can change the active composer.
class FrozenAttachmentContext {
  final Room room;
  final Event? replyTo;
  final String? threadRootEventId, threadLastEventId;
  final bool Function() isCurrent;
  final String? _accountId;

  FrozenAttachmentContext({
    required this.room,
    required this.isCurrent,
    this.replyTo,
    this.threadRootEventId,
    this.threadLastEventId,
  }) : _accountId = room.client.userID;

  void validate() {
    if (!isCurrent() ||
        room.client.userID != _accountId ||
        !room.canSendDefaultMessages ||
        (replyTo != null &&
            (!identical(replyTo!.room.client, room.client) ||
                replyTo!.room.id != room.id ||
                replyTo!.redacted))) {
      throw StateError('The conversation changed. Open attachments again.');
    }
  }
}

/// Checks the selection against the destination before anything is shown
/// in the chat. [compressTo] is the preset photos and videos are compressed
/// with on the way (null: sent as files, unchanged), so limits are checked
/// against what is actually sent.
typedef AttachmentPreflight =
    Future<bool> Function(
      BuildContext context,
      List<XFile> files,
      String caption,
      MediaPreset? compressTo,
    );

/// Where a send preview's attachments go: the room with the reply, guard,
/// destination checks and accepted-event callback that belong to it.
class AttachmentDestination {
  final Room room;
  final Event? replyTo;
  final FrozenAttachmentContext? composeContext;
  final AttachmentPreflight? preflight;
  final void Function(String eventId, DateTime acceptedAt)? onAccepted;

  const AttachmentDestination({
    required this.room,
    this.replyTo,
    this.composeContext,
    this.preflight,
    this.onAccepted,
  });
}

/// A merged chat's source in the send preview: a row above the caption
/// names the network the attachments go to and, until the first one is in
/// the chat, lets the user send them through another source.
class AttachmentSourceChoice {
  /// The destination row for [room]; [onPressed] is null while locked
  /// (a send is under way or some attachments are already in the chat).
  final Widget Function(
    BuildContext context,
    Room room,
    VoidCallback? onPressed,
  )
  chip;

  /// Asks for another source; null keeps the current one.
  final Future<AttachmentDestination?> Function(
    BuildContext context,
    Room current,
  )
  choose;

  const AttachmentSourceChoice({required this.chip, required this.choose});
}

class AttachmentSendResult {
  final String caption;
  const AttachmentSendResult(this.caption);
}

/// Opens [dialog] as the full-screen send preview (UI-18): it rises from
/// the bottom (a translation only, so its glass bars blur from the first
/// frame) and covers the chat; Esc or the close button leaves it.
Future<AttachmentSendResult?> showSendFileDialog(
  BuildContext context,
  SendFileDialog dialog,
) {
  // Above every pane (like the dialog it replaced).
  final navigator = Navigator.of(context, rootNavigator: true);
  return navigator.push(
    _SendPreviewRoute(
      duration: NotionMotion.of(context, NotionMotion.long),
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      builder: (_) => dialog,
    ),
  );
}

class _SendPreviewRoute extends PageRoute<AttachmentSendResult> {
  _SendPreviewRoute({
    required this.builder,
    required this.duration,
    this.themes,
  }) : super(fullscreenDialog: true);

  final WidgetBuilder builder;
  final Duration duration;
  final CapturedThemes? themes;

  @override
  bool get opaque => false;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => duration;

  @override
  Duration get reverseTransitionDuration =>
      duration == Duration.zero ? Duration.zero : NotionMotion.reverse;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final page = builder(context);
    return themes?.wrap(page) ?? page;
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => SlideTransition(
    position: Tween(begin: const Offset(0, 1), end: Offset.zero).animate(
      CurvedAnimation(
        parent: animation,
        curve: NotionMotion.emphasized,
        reverseCurve: NotionMotion.exitFast,
      ),
    ),
    child: child,
  );
}

/// The send preview of picked photos, videos and files, Telegram and
/// Messenger style: a full-screen, swipeable preview of every item, a
/// thumbnail strip to pick and remove items, the caption composer at the
/// bottom and the send button. Open it with [showSendFileDialog].
///
/// It never asks whether to compress (J, 2026-10-24): photos and videos
/// are compressed on the device before upload ([MediaProfile.standard]).
/// One labelled control in the header changes that for this send (never
/// remembered): Standard, HD ([MediaProfile.hd]) or Original file, which is
/// what the attach menu's "File" entry opens with ([sendAsFiles]). An
/// original is never encoded again; only its location and hidden data are
/// removed ([cleanOriginal]).
class SendFileDialog extends StatefulWidget {
  final Room room;
  final List<XFile> files;
  final BuildContext outerContext;
  final String? threadLastEventId, threadRootEventId;
  final Event? replyTo;
  final String initialCaption;
  final FrozenAttachmentContext? composeContext;

  /// Whether the preview opens with HD chosen (the share sheet's choice);
  /// Standard otherwise.
  final bool initialHd;

  /// The attach menu's "File" entry (Telegram's "Send as file", MD-02):
  /// the preview opens with "Original file" chosen, so photos and videos go
  /// out as documents, never encoded again. Every other entry (gallery,
  /// camera, paste, drag and drop, sharing into the app) compresses
  /// automatically, without a question.
  final bool sendAsFiles;

  /// Checks the selection against the destination before anything is
  /// shown in the chat, e.g. a bridge's media limits for a merged chat's
  /// source. Throw [PersonalCapabilityUnavailable] to keep the dialog open
  /// with that reason; return false to stay open silently (the user backed
  /// out of a follow-up question).
  final AttachmentPreflight? preflight;

  /// Each attachment's accepted event ID (a merged chat keeps the newest
  /// outgoing message as its routing anchor).
  final void Function(String eventId, DateTime acceptedAt)? onAccepted;

  /// A merged chat: which source the attachments go through, switchable in
  /// the preview. The fields above are the initial source.
  final AttachmentSourceChoice? sourceChoice;

  const SendFileDialog({
    required this.room,
    required this.files,
    required this.outerContext,
    required this.threadLastEventId,
    required this.threadRootEventId,
    this.replyTo,
    this.initialCaption = '',
    this.composeContext,
    this.initialHd = false,
    this.sendAsFiles = false,
    this.preflight,
    this.onAccepted,
    this.sourceChoice,
    super.key,
  });

  @override
  SendFileDialogState createState() => SendFileDialogState();
}

enum _Kind { image, video, other }

enum _Quality {
  standard('Standard'),
  hd('HD'),
  original('Original file');

  final String label;
  const _Quality(this.label);
}

/// One picked item and its preview sources, created once (never in build).
class _Item {
  final XFile file;
  final String? mimeType;
  final _Kind kind;
  final ImageProvider? image;
  Future<Uint8List?>? videoFrame;

  /// Read once: a photo's header or a video's probe. A probe that failed is
  /// not kept, so the next look tries again.
  Future<MergedAttachmentMeasure> get measured => _measured ??= _measure();
  Future<MergedAttachmentMeasure>? _measured;

  Future<MergedAttachmentMeasure> _measure() async {
    var known = false;
    try {
      final result = await measureMergedAttachment(file);
      known = !isUnmeasuredVideo(result);
      return result;
    } finally {
      if (!known) _measured = null;
    }
  }

  /// Whether its location can be removed without encoding it again.
  late final Future<bool> cleanable = canCleanOriginal(
    file,
    video: kind == _Kind.video,
  );

  _Item(this.file, this.mimeType, this.kind, this.image);

  factory _Item.of(XFile file) {
    final mime =
        file.mimeType ??
        lookupMimeType(file.name) ??
        (file.path.isEmpty ? null : lookupMimeType(file.path));
    final kind = mime == null
        ? _Kind.other
        : mime.startsWith('image/')
        ? _Kind.image
        : mime.startsWith('video/')
        ? _Kind.video
        : _Kind.other;
    return _Item(
      file,
      mime,
      kind,
      kind == _Kind.image ? XFileImage(file) : null,
    );
  }
}

class SendFileDialogState extends State<SendFileDialog> {
  /// This send only: Standard when the preview opens, unless the share sheet
  /// or the "File" entry chose otherwise.
  late _Quality _quality = widget.sendAsFiles
      ? _Quality.original
      : widget.initialHd
      ? _Quality.hd
      : _Quality.standard;

  bool get _original => _quality == _Quality.original;

  /// Settings → "Send smaller": Standard has the Economy sizes.
  final bool _smaller = AppSettings.personalSmallerMedia.value;

  MediaProfile _profileOf(_Quality quality) => quality == _Quality.hd
      ? MediaProfile.hd
      : _smaller
      ? MediaProfile.economy
      : MediaProfile.standard;

  /// The sizes of [quality] for the destination's network, within what its
  /// bridge declares (`NetworkMediaProfiles`).
  MediaPreset _presetOf(_Quality quality) =>
      NetworkMediaProfiles.presetFor(_to.room, _profileOf(quality));

  MediaPreset get _preset => _presetOf(_quality);

  /// Whether the destination takes a photo or video as a plain file.
  bool get _takesFiles =>
      RoomCapabilities.composerOffers(_to.room, BridgeFeature.upload);

  Future<void> _chooseQuality() async {
    if (_locked) return;
    final estimates = _estimates();
    final networkLine = _networkLine();
    final chosen = await showNotionSheet<_Quality>(
      context: context,
      title: 'Quality',
      builder: (_) => _QualitySheet(
        selected: _quality,
        smaller: _smaller,
        showOriginal: _takesFiles || _original,
        estimates: estimates,
        networkLine: networkLine,
      ),
    );
    if (chosen == null || !mounted || _locked) return;
    setState(() {
      _quality = chosen;
      _problem = null;
    });
    _onCaptionChanged();
  }

  /// About how much is sent with each quality; one that cannot be told is
  /// left out.
  Future<Map<_Quality, int>> _estimates() async {
    final sums = <_Quality, int?>{for (final q in _Quality.values) q: 0};
    try {
      for (final item in _items) {
        final measured = await item.measured;
        for (final quality in _Quality.values) {
          final size = quality == _Quality.original || item.kind == _Kind.other
              ? measured.media.sizeBytes
              : estimatedSendSize(measured, _presetOf(quality));
          final sum = sums[quality];
          sums[quality] = sum == null || size == null ? null : sum + size;
        }
      }
    } catch (_) {
      return const {};
    }
    return {
      for (final MapEntry(:key, :value) in sums.entries)
        if (value != null) key: value,
    };
  }

  /// What HD comes to on this network, and why there may be no original.
  String _networkLine() {
    final network = bridgedNetworkLabel(_to.room);
    final hd = _presetOf(_Quality.hd);
    final video = switch (hd.videoMaxSide) {
      3840 => '4K',
      1920 => '1080p',
      1280 => '720p',
      final side => '$side px',
    };
    final limit = hd.videoMaxBytes;
    return '${network ?? 'This chat'}: HD photos up to ${hd.photoMaxSide} px, '
        'HD video up to $video'
        '${limit == null ? '' : ' and ${limit.sizeLabel}'}.'
        '${_takesFiles ? '' : ' It doesn’t take original files.'}';
  }

  /// Items whose location cannot be removed from the original and that the
  /// user was told about.
  final Set<_Item> _locationTold = {};

  Future<({int size, int kept})>? _originalInfo;

  /// The size of the originals and how many keep their location. Read once
  /// per selection, never on a rebuild (MD-06).
  Future<({int size, int kept})> _readOriginals() async {
    var size = 0, kept = 0;
    for (final item in List.of(_items)) {
      size += await item.file.length();
      if (item.kind == _Kind.other || await item.cleanable) continue;
      kept++;
      if (mounted) _locationTold.add(item);
    }
    return (size: size, kept: kept);
  }

  bool _sending = false;
  int _accepted = 0;
  String? _problem;
  int _page = 0;
  final PageController _pages = PageController();
  final FocusNode _captionFocus = FocusNode();

  /// One transaction per item; removing an item removes its own.
  final List<String> _transactionIds = [];

  /// The album the picked photos and videos form ([MediaAlbumBatch]); kept
  /// when "Send again" sends the rest.
  final String _albumId = const Uuid().v4();

  /// Videos up to this size are sent as they are.
  static const int minSizeToCompress = 20 * 1000;

  /// Long captions are allowed; a network that cannot carry one on media
  /// gets it as its own message ([CaptionFollowUp]).
  static const int maxCaptionLength = 4096;

  late final TextEditingController _labelTextController = TextEditingController(
    text: widget.initialCaption,
  );

  /// Mutable working copy of [SendFileDialog.files]. Editing an image
  /// replaces its entry with a new [XFile] whose bytes, mimetype and
  /// filename extension all reflect the edit result.
  late final List<_Item> _items = [
    for (final file in widget.files) _Item.of(file),
  ];

  List<XFile> get _files => [for (final item in _items) item.file];

  bool get _locked => _sending || _accepted > 0;

  /// The current destination; [SendFileDialog.sourceChoice] may replace it
  /// until the first attachment is accepted.
  late AttachmentDestination _to = AttachmentDestination(
    room: widget.room,
    replyTo: widget.replyTo,
    composeContext: widget.composeContext,
    preflight: widget.preflight,
    onAccepted: widget.onAccepted,
  );

  bool _choosingSource = false;

  Future<void> _chooseSource() async {
    final choice = widget.sourceChoice;
    if (choice == null || _locked || _choosingSource) return;
    setState(() => _choosingSource = true);
    try {
      final next = await choice.choose(context, _to.room);
      if (next == null || !mounted || _sending || _accepted > 0) return;
      setState(() {
        _to = next;
        _problem = null;
        if (_original && !_takesFiles) _quality = _Quality.standard;
        _split = _captionNeedsSplit(_labelTextController.text.trim());
      });
    } catch (_) {
      if (mounted) {
        setState(() => _problem = 'Couldn’t change the network. Try again.');
      }
    } finally {
      if (mounted) setState(() => _choosingSource = false);
    }
  }

  bool get _hasMedia => _items.any((item) => item.kind != _Kind.other);

  @override
  void initState() {
    super.initState();
    _transactionIds.addAll(_items.map((_) => const Uuid().v4()));
    _split = _captionNeedsSplit(_labelTextController.text.trim());
    _labelTextController.addListener(_onCaptionChanged);
  }

  /// Whether the caption goes out as its own message (BR-04); the preview
  /// rebuilds only when that changes, not per keystroke.
  bool _split = false;

  void _onCaptionChanged() {
    final split = _captionNeedsSplit(_labelTextController.text.trim());
    if (split != _split && mounted) setState(() => _split = split);
  }

  bool _captionNeedsSplit(String caption) {
    if (caption.isEmpty || _items.isEmpty) return false;
    final last = _items.last;
    return CaptionFollowUp.needsSplit(
      _to.room,
      mimeType: _sendMimeType(last),
      caption: caption,
    );
  }

  /// The type the bridge sees for [item].
  String _sendMimeType(_Item item) {
    final mime = item.mimeType ?? 'application/octet-stream';
    if (item.kind == _Kind.other || !_original) return mime;
    // The original as a file: the bridge checks it as a document.
    return 'application/octet-stream';
  }

  /// Plaintext renders of edited videos, by item: closed once the video was
  /// read for sending, replaced, removed, or the preview closes unsent.
  final Map<_Item, ManagedMediaFile> _edits = {};

  bool _canEdit(_Item item) => switch (item.kind) {
    _Kind.image => true,
    _Kind.video => canEditVideos && item.file.path.isNotEmpty,
    _Kind.other => false,
  };

  /// The tag of the preview at [index], which flies into the editor and
  /// back: by its slot (transaction), so an edit that replaces the item
  /// still lands on its preview.
  String _heroTag(int index) => 'send-preview-${_transactionIds[index]}';

  Future<void> _edit(int index) async {
    if (_locked || index >= _items.length) return;
    final item = _items[index];
    final _Item edited;
    if (item.kind == _Kind.image) {
      Uint8List bytes;
      try {
        bytes = await item.file.readAsBytes();
      } catch (_) {
        if (mounted) {
          setState(
            () => _problem = 'This image could not be opened. Select it again.',
          );
        }
        return;
      }
      if (!mounted) return;
      final result = await showPhotoEditor(
        context,
        bytes: bytes,
        heroTag: _heroTag(index),
      );
      if (!mounted || result == null) return;
      final name = editedFileName(item.file.name, result.format.extension);
      edited = _Item.of(
        XFile.fromData(
          result.bytes,
          mimeType: result.format.mimeType,
          name: name,
          path: name,
          length: result.bytes.length,
        ),
      );
    } else if (item.kind == _Kind.video && _canEdit(item)) {
      final result = await showVideoEditor(
        context,
        path: item.file.path,
        heroTag: _heroTag(index),
        // Sent as a file, the edit is not compressed afterwards.
        keepQuality: _original,
      );
      if (result == null) return;
      if (!mounted || _locked || !identical(_items[index], item)) {
        await result.lease.close();
        return;
      }
      edited = _Item(
        XFile(
          result.path,
          mimeType: 'video/mp4',
          name: editedFileName(item.file.name, 'mp4'),
        ),
        'video/mp4',
        _Kind.video,
        null,
      );
      _edits[edited] = result.lease;
    } else {
      return;
    }
    if (!identical(_items[index], item)) return;
    setState(() {
      _items[index] = edited;
      _originalInfo = null;
    });
    // An earlier render of this item is no longer shown or sent.
    unawaited(_edits.remove(item)?.close());
    _onCaptionChanged();
  }

  void _remove(int index) {
    if (_locked || index >= _items.length) return;
    if (_items.length == 1) {
      Navigator.of(context).pop();
      return;
    }
    unawaited(_edits.remove(_items[index])?.close());
    setState(() {
      _items.removeAt(index);
      _transactionIds.removeAt(index);
      _originalInfo = null;
      _page = _page.clamp(0, _items.length - 1);
    });
    if (_pages.hasClients) _pages.jumpToPage(_page);
    _onCaptionChanged();
  }

  void _goTo(int page) {
    if (page < 0 || page >= _items.length || !_pages.hasClients) return;
    final duration = NotionMotion.of(context, NotionMotion.medium);
    if (duration == Duration.zero) {
      _pages.jumpToPage(page);
    } else {
      _pages.animateToPage(
        page,
        duration: duration,
        curve: NotionMotion.standard,
      );
    }
  }

  Future<Uint8List?> _videoFrame(_Item item) =>
      item.videoFrame ??= _readVideoFrame(item.file);

  static Future<Uint8List?> _readVideoFrame(XFile file) async {
    if (!PlatformInfos.supportsVideoTranscode || file.path.isEmpty) {
      return null;
    }
    String? framePath;
    try {
      framePath = await LightCompressor().getVideoThumbnail(
        file.path,
        quality: 70,
      );
      final bytes = await XFile(framePath).readAsBytes();
      // Retain a bounded preview, rather than a full-resolution frame for
      // each visited video in a large selection.
      final small = await encodePhoto(
        MatrixImageFileResizeArguments(
          bytes: bytes,
          maxDimension: MediaQuality.photoEconomyMaxSide,
          fileName: 'video-preview.jpg',
          calcBlurhash: false,
        ),
      );
      return small?.bytes;
    } catch (_) {
      return null;
    } finally {
      if (framePath != null && framePath != file.path) {
        try {
          await cleanupRecordingOutput(ownedNativePath: framePath);
        } catch (_) {}
      }
    }
  }

  /// Telegram/Messenger: the dialog closes as soon as every attachment has
  /// its bubble in the chat. Compression, thumbnails, encryption and the
  /// upload continue in the background ([OutgoingMedia]); progress and any
  /// failure ("Not sent · Tap to retry") are shown in the bubble. Only a
  /// problem found before anything is shown keeps the dialog open.
  Future<void> _send() async {
    if (_sending || _choosingSource) return;
    final label = _labelTextController.text.trim();
    setState(() {
      _sending = true;
      _problem = null;
    });
    try {
      _to.composeContext?.validate();
      final preflight = _to.preflight;
      if (preflight != null) {
        final files = _files.skip(_accepted).toList();
        final compressTo = _original ? null : _preset;
        if (!await preflight(context, files, label, compressTo) || !mounted) {
          return;
        }
        _to.composeContext?.validate();
      }
      final proceed = await showTrustUserInRoomDialog(context, _to.room);
      if (!mounted || !proceed) return;
      _to.composeContext?.validate();
      // After the member list and device keys are loaded: a chat opened by a
      // share right after start would otherwise read "nobody".
      final reachable = await _to.room.confirmOtherPartyCanReceive();
      if (!mounted) return;
      _to.composeContext?.validate();
      if (!reachable) throw OtherPartyCanNotReceiveMessages();
      // Cached by the SDK (days); a network fetch only on first use.
      final clientConfig = await _to.room.client.getConfig();
      if (!mounted) return;
      _to.composeContext?.validate();
      final maxUploadSize = clientConfig.mUploadSize ?? 100 * 1000 * 1000;
      final original = _original;
      final preset = NetworkMediaProfiles.within(_preset, maxUploadSize);
      await _checkLimits(original ? null : preset, maxUploadSize);
      if (!mounted) return;
      _to.composeContext?.validate();
      // Telegram: one caption under the album, on its newest item (an
      // album only forms when the older items carry none). A network that
      // drops or limits captions gets it as a text right after the media.
      final split = _captionNeedsSplit(label);
      Future<String>? lastAccepted;
      // Photos and videos picked together go out as separate messages (no
      // bridge accepts one album message, see MediaAlbumBatch) and stay one
      // album in ChatLoom.
      final albumCount = original
          ? 0
          : _items.where((item) => item.kind != _Kind.other).length;

      for (var i = _accepted; i < _items.length; i++) {
        if (!mounted) return;
        _to.composeContext?.validate();
        final item = _items[i];
        final xfile = item.file;
        final mimeType = item.mimeType;
        final captioned = i == _items.length - 1 && label.isNotEmpty && !split;
        // The size is known before anything is read (MD-05).
        final size = await xfile.length();
        if (!mounted) return;
        final asDocument = original && item.kind != _Kind.other;
        final transcode = item.kind == _Kind.video && !original;
        // Photos and videos are measured once they are compressed.
        if ((asDocument || item.kind == _Kind.other) && size > maxUploadSize) {
          throw FileTooBigMatrixException(size, maxUploadSize);
        }
        final MatrixFile file;
        OutgoingMediaPrepare? prepare;
        Future<void> Function()? cancelPrepare;
        if (transcode) {
          // The bubble shows at once; the video is only read (or
          // re-encoded) when its job runs, one video at a time.
          file = PendingVideoFile(
            name: xfile.name,
            mimeType: mimeType,
            declaredSize: size,
          );
          final job = VideoPrepareJob();
          final shrink = size > minSizeToCompress;
          // An edited video's render lives until its bytes were read; a
          // failed preparation keeps it for Retry (the next start sweeps it).
          // Handed over to the send once its ticket exists (below).
          final edit = _edits[item];
          prepare = () async {
            final prepared = await xfile.prepareVideo(
              compress: shrink,
              maxUploadSize: maxUploadSize,
              job: job,
              profile: preset,
            );
            await edit?.close();
            return prepared;
          };
          cancelPrepare = () async {
            await job.cancel();
            await edit?.close();
          };
        } else {
          final clean = asDocument
              ? await cleanOriginal(xfile, video: item.kind == _Kind.video)
              : null;
          if (!mounted) return;
          if (asDocument && clean == null && _locationTold.add(item)) {
            throw const PersonalCapabilityUnavailable(
              'ChatLoom can’t remove the location from this file. Choose HD '
              'to send it without one, or send again to include it.',
            );
          }
          final bytes = clean ?? await xfile.readAsBytes();
          unawaited(_edits.remove(item)?.close());
          if (!mounted) return;
          if (asDocument) {
            // Sent deliberately as a file: the original without its location
            // and hidden data, never encoded again, as a document.
            file = MatrixDocumentFile(
              bytes: bytes,
              name: xfile.name,
              mimeType: mimeType,
            );
          } else {
            file = await withImageSize(
              MatrixFile(
                bytes: bytes,
                name: xfile.name,
                mimeType: mimeType,
              ).detectFileType,
            );
          }
        }
        if (!mounted) return;
        _to.composeContext?.validate();
        final albumIndex = albumCount > 1 && item.kind != _Kind.other
            ? _items.take(i).where((other) => other.kind != _Kind.other).length
            : null;
        final extra = <String, Object?>{
          if (captioned) 'body': label,
          if (albumIndex != null)
            ...MediaAlbumBatch.content(
              id: _albumId,
              index: albumIndex,
              count: albumCount,
            ),
        };
        final ticket = await OutgoingMedia.send(
          _to.room,
          file,
          txid: _transactionIds[i],
          inReplyTo: _to.replyTo,
          // The long side with the network's JPEG quality packed above it
          // (PhotoTarget; plain sides keep Economy q72, standard q80, HD
          // q85); stored with the bubble, so Retry keeps the same preset.
          shrinkImageMaxDimension: !original && file is MatrixImageFile
              ? (PlatformInfos.supportsCustomImageResizer
                    ? PhotoTarget.pack(preset)
                    // The SDK's own resizer reads a plain side only.
                    : preset.photoMaxSide)
              : null,
          extraContent: extra.isEmpty ? null : extra,
          threadRootEventId: widget.threadRootEventId,
          threadLastEventId: widget.threadLastEventId,
          prepare: prepare,
          cancelPrepare: cancelPrepare,
        );
        // The send owns an edited video's render from here.
        if (transcode) _edits.remove(item);
        lastAccepted = ticket.accepted;
        final onAccepted = _to.onAccepted;
        if (onAccepted != null) {
          unawaited(
            ticket.accepted.then(
              (id) => onAccepted(id, DateTime.now()),
              onError: (Object _) {},
            ),
          );
        }
        if (mounted) setState(() => _accepted = i + 1);
      }
      if (split && label.isNotEmpty && lastAccepted != null) {
        _sendCaptionAfter(lastAccepted, label);
      }
      if (mounted) {
        setState(() => _sending = false);
        Navigator.of(context).pop(AttachmentSendResult(label));
      }
    } on PersonalCapabilityUnavailable catch (error) {
      if (mounted) setState(() => _problem = error.reason);
    } on OtherPartyCanNotReceiveMessages catch (_) {
      if (mounted) {
        setState(
          () => _problem =
              'No one in this chat can read encrypted messages yet. Your selection and caption are kept.',
        );
      }
    } on FileTooBigMatrixException catch (_) {
      if (mounted) {
        setState(
          () => _problem =
              'This file is too large for the server. Your selection and caption are kept.',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _problem =
              'Attachments could not be prepared in this conversation. Your selection and caption are kept.',
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  /// Refuses what the server or the network will not take, before anything
  /// is shown in the chat or uploaded. What the bridge says nothing about is
  /// sent: only a merged chat asks first ([SendFileDialog.preflight]).
  Future<void> _checkLimits(MediaPreset? compressTo, int maxUploadSize) async {
    final items = _items.skip(_accepted).toList();
    for (final item in items) {
      final MergedAttachmentMeasure measured;
      try {
        measured = await item.measured;
      } catch (_) {
        // Reading it for the send says what is wrong with it.
        continue;
      }
      final name = _items.length > 1 ? item.file.name : null;
      final result = checkAttachment(
        _to.room,
        measured,
        compressTo: compressTo,
        name: name,
      );
      if (result.status == CapabilityStatus.unavailable) {
        throw PersonalCapabilityUnavailable(result.reason);
      }
      final size = measured.media.sizeBytes;
      if (compressTo == null &&
          item.kind != _Kind.other &&
          size != null &&
          size > maxUploadSize) {
        throw PersonalCapabilityUnavailable(
          '${name == null ? 'This original' : '“$name”'} is '
          '${size.sizeLabel} and your server takes up to '
          '${maxUploadSize.sizeLabel}. Choose HD or Standard instead.',
        );
      }
    }
  }

  /// The caption as its own message once the media's send ended, so it
  /// follows the media in the chat (Telegram, Instagram). It is not sent
  /// when the user cancelled the media.
  void _sendCaptionAfter(Future<String> media, String caption) {
    final room = _to.room;
    final thread = widget.threadRootEventId;
    Future<void> send() => CaptionFollowUp.send(room, caption, threadId: thread)
        .catchError((Object e) {
          Logs().w('Caption could not be sent', e.runtimeType);
        });
    unawaited(
      media.then<void>(
        (_) => send(),
        onError: (Object error) {
          if (!OutgoingMedia.isDiscard(error)) return send();
        },
      ),
    );
  }

  @override
  void dispose() {
    for (final edit in _edits.values) {
      unawaited(edit.close());
    }
    _edits.clear();
    _labelTextController.dispose();
    _pages.dispose();
    _captionFocus.dispose();
    super.dispose();
  }

  void _close() {
    if (_sending) return;
    Navigator.of(context).pop();
  }

  /// Esc closes; ← / → page while the caption is not being edited.
  KeyEventResult _pageKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _close();
      return KeyEventResult.handled;
    }
    if (_captionFocus.hasFocus) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.arrowLeft) {
      _goTo(_page - 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _goTo(_page + 1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _captionKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !PlatformInfos.isDesktop) {
      return KeyEventResult.ignored;
    }
    final enter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!enter || HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    unawaited(_send());
    return KeyEventResult.handled;
  }

  String _title() {
    if (_items.length > 1) return '${_page + 1} of ${_items.length}';
    return switch (_items.single.kind) {
      _Kind.image => 'Photo',
      _Kind.video => 'Video',
      _Kind.other => 'File',
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final tokens = context.notion;
    final current = _items[_page.clamp(0, _items.length - 1)];
    return PopScope(
      canPop: !_sending,
      child: Focus(
        autofocus: true,
        onKeyEvent: _pageKey,
        child: Scaffold(
          backgroundColor: NotionMediaColors.viewer,
          body: BackdropGroup(
            child: LayoutBuilder(
              builder: (context, viewport) => Column(
                children: [
                  _PreviewHeader(
                    title: _title(),
                    onClose: _sending ? null : _close,
                    closeLabel: l10n.cancel,
                    editLabel: current.kind == _Kind.video
                        ? 'Edit video'
                        : 'Edit photo',
                    onEdit: _canEdit(current) && !_locked
                        ? () => _edit(_page)
                        : null,
                    removeLabel: l10n.remove,
                    onRemove: _items.length > 1 && !_locked
                        ? () => _remove(_page)
                        : null,
                    quality: _hasMedia ? _quality.label : null,
                    onQuality: _locked ? null : _chooseQuality,
                  ),
                  Expanded(
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: PageView.builder(
                            controller: _pages,
                            itemCount: _items.length,
                            onPageChanged: (page) =>
                                setState(() => _page = page),
                            itemBuilder: (context, i) => _PreviewPage(
                              key: ObjectKey(_items[i]),
                              item: _items[i],
                              heroTag: _heroTag(i),
                              videoFrame: _items[i].kind == _Kind.video
                                  ? _videoFrame(_items[i])
                                  : null,
                            ),
                          ),
                        ),
                        if (PlatformInfos.isDesktop && _items.length > 1) ...[
                          if (_page > 0)
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: Padding(
                                padding: const EdgeInsets.all(NotionSpace.md),
                                child: NotionGlassPill(
                                  icon: Icons.chevron_left_rounded,
                                  tooltip: 'Previous',
                                  onPressed: () => _goTo(_page - 1),
                                ),
                              ),
                            ),
                          if (_page < _items.length - 1)
                            Align(
                              alignment: AlignmentDirectional.centerEnd,
                              child: Padding(
                                padding: const EdgeInsets.all(NotionSpace.md),
                                child: NotionGlassPill(
                                  icon: Icons.chevron_right_rounded,
                                  tooltip: 'Next',
                                  onPressed: () => _goTo(_page + 1),
                                ),
                              ),
                            ),
                        ],
                      ],
                    ),
                  ),
                  // Long captions, notices and large text must not put Send
                  // behind the keyboard. Keep some preview visible and let
                  // the footer scroll, initially at its caption/send edge.
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight:
                          (viewport.maxHeight -
                                  NotionSize.headerHeight -
                                  MediaQuery.paddingOf(context).top)
                              .clamp(0.0, double.infinity) *
                          .75,
                    ),
                    child: NotionGlassBar(
                      hairlineTop: true,
                      child: SingleChildScrollView(
                        reverse: true,
                        child: SafeArea(
                          top: false,
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                maxWidth: NotionSize.contentMaxWidth,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  NotionSpace.sm,
                                  NotionSpace.xs,
                                  NotionSpace.sm,
                                  NotionSpace.sm,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    if (_accepted > 0)
                                      _Notice(
                                        '$_accepted of ${_items.length} attachments are already in the chat. Send again for the rest.',
                                      ),
                                    if (_problem != null)
                                      Semantics(
                                        liveRegion: true,
                                        child: _Notice(
                                          _problem!,
                                          color: tokens.colors.danger,
                                        ),
                                      ),
                                    if (_split)
                                      const _Notice(CaptionFollowUp.notice),
                                    if (_items.length > 1)
                                      _ThumbnailStrip(
                                        items: _items,
                                        selected: _page,
                                        onSelect: _goTo,
                                      ),
                                    if (_original && _hasMedia)
                                      _OriginalNotice(
                                        count: _items.length,
                                        info: _originalInfo ??=
                                            _readOriginals(),
                                      ),
                                    if (widget.sourceChoice case final choice?)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          bottom: NotionSpace.xxs,
                                        ),
                                        child: choice.chip(
                                          context,
                                          _to.room,
                                          _locked || _choosingSource
                                              ? null
                                              : _chooseSource,
                                        ),
                                      ),
                                    Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.end,
                                      children: [
                                        Expanded(
                                          child: Focus(
                                            onKeyEvent: _captionKey,
                                            child: _CaptionField(
                                              controller: _labelTextController,
                                              focusNode: _captionFocus,
                                              readOnly: _locked,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: NotionSpace.xs),
                                        _SendButton(
                                          label: l10n.send,
                                          busy: _sending,
                                          onPressed: _sending || _choosingSource
                                              ? null
                                              : _send,
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Decodes an [XFile] for a preview without keeping its bytes: they are
/// read when the image is first shown and released after the decode. Wrap
/// it in a [ResizeImage] so only the displayed size is decoded (MD-06).
class XFileImage extends ImageProvider<XFileImage> {
  final XFile file;
  const XFileImage(this.file);

  @override
  Future<XFileImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(XFileImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(
        codec: _load(decode),
        scale: 1,
        debugLabel: 'send-preview',
      );

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    final bytes = await file.readAsBytes();
    return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
  }

  @override
  bool operator ==(Object other) =>
      other is XFileImage && identical(other.file, file);

  @override
  int get hashCode => identityHashCode(file);
}

class _PreviewHeader extends StatelessWidget {
  final String title;
  final VoidCallback? onClose, onEdit, onRemove;
  final String closeLabel, editLabel, removeLabel;

  /// The chosen quality; null when there is no photo or video.
  final String? quality;
  final VoidCallback? onQuality;

  const _PreviewHeader({
    required this.title,
    required this.onClose,
    required this.closeLabel,
    required this.onEdit,
    required this.editLabel,
    required this.onRemove,
    required this.removeLabel,
    this.quality,
    this.onQuality,
  });

  @override
  Widget build(BuildContext context) => NotionGlassBar(
    hairlineBottom: true,
    child: SafeArea(
      bottom: false,
      child: SizedBox(
        height: NotionSize.headerHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: NotionSpace.xxs),
          child: Row(
            children: [
              NotionIconButton(
                icon: Icons.close_rounded,
                label: closeLabel,
                onPressed: onClose,
              ),
              Expanded(
                child: NotionFadeThrough(
                  child: Text(
                    title,
                    key: ValueKey(title),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.notion.typography.headline,
                  ),
                ),
              ),
              if (quality case final quality?)
                ConstrainedBox(
                  // Leaves room for the title beside two more buttons.
                  constraints: BoxConstraints(
                    maxWidth: MediaQuery.sizeOf(context).width * .4,
                  ),
                  child: Tooltip(
                    message: 'Quality',
                    child: NotionButton.ghost(
                      icon: Icons.tune_rounded,
                      label: quality,
                      onPressed: onQuality,
                    ),
                  ),
                ),
              if (onEdit != null)
                NotionIconButton(
                  icon: Icons.edit_outlined,
                  label: editLabel,
                  onPressed: onEdit,
                ),
              if (onRemove != null)
                NotionIconButton(
                  icon: Icons.delete_outline_rounded,
                  label: removeLabel,
                  onPressed: onRemove,
                ),
              if (onEdit == null && onRemove == null && quality == null)
                const SizedBox(width: NotionSize.touchTarget),
            ],
          ),
        ),
      ),
    ),
  );
}

class _PreviewPage extends StatelessWidget {
  final _Item item;
  final Future<Uint8List?>? videoFrame;

  final String heroTag;

  const _PreviewPage({
    super.key,
    required this.item,
    required this.heroTag,
    this.videoFrame,
  });

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(NotionSpace.md),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final width = (constraints.maxWidth * dpr).ceil();
        final height = (constraints.maxHeight * dpr).ceil();
        final image = item.image;
        if (image != null) {
          return Center(
            child: Hero(
              tag: heroTag,
              createRectTween: NotionMediaHero.rectTween,
              child: ClipRRect(
                borderRadius: NotionRadius.mdAll,
                child: Image(
                  image: ResizeImage(
                    image,
                    width: width,
                    height: height,
                    policy: ResizeImagePolicy.fit,
                  ),
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                  errorBuilder: (context, error, _) =>
                      _FileCard(item: item, broken: true),
                ),
              ),
            ),
          );
        }
        final frame = videoFrame;
        if (frame == null) return Center(child: _FileCard(item: item));
        return FutureBuilder<Uint8List?>(
          future: frame,
          builder: (context, snapshot) {
            final bytes = snapshot.data;
            if (bytes == null) {
              return Center(child: _FileCard(item: item));
            }
            return Center(
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Hero(
                    tag: heroTag,
                    createRectTween: NotionMediaHero.rectTween,
                    child: ClipRRect(
                      borderRadius: NotionRadius.mdAll,
                      child: Image(
                        image: ResizeImage(
                          MemoryImage(bytes),
                          width: width,
                          height: height,
                          policy: ResizeImagePolicy.fit,
                        ),
                        fit: BoxFit.contain,
                      ),
                    ),
                  ),
                  const DecoratedBox(
                    decoration: ShapeDecoration(
                      shape: CircleBorder(),
                      color: NotionMediaColors.scrim,
                    ),
                    child: Padding(
                      padding: EdgeInsets.all(NotionSpace.sm),
                      child: Icon(
                        Icons.play_arrow_rounded,
                        color: NotionMediaColors.onScrim,
                        size: NotionSize.iconLg,
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    ),
  );
}

/// A file (or an unreadable image) in the preview: icon, name, size, type.
class _FileCard extends StatelessWidget {
  final _Item item;
  final bool broken;

  const _FileCard({required this.item, this.broken = false});

  @override
  Widget build(BuildContext context) {
    final colors = context.notion.colors;
    final type = item.file.name.contains('.')
        ? item.file.name.split('.').last.toUpperCase()
        : (item.mimeType ?? '');
    return SingleChildScrollView(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: NotionSize.dialogMaxWidth),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: NotionRadius.lgAll,
            border: Border.all(color: colors.border),
          ),
          child: Padding(
            padding: const EdgeInsets.all(NotionSpace.md),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  broken
                      ? Icons.broken_image_outlined
                      : switch (item.kind) {
                          _Kind.video => Icons.video_file_outlined,
                          _Kind.image => Icons.image_outlined,
                          _Kind.other =>
                            item.mimeType?.startsWith('audio/') ?? false
                                ? Icons.audio_file_outlined
                                : Icons.description_outlined,
                        },
                  size: NotionSize.iconLg,
                  color: colors.textSecondary,
                ),
                const SizedBox(width: NotionSpace.sm),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.file.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: context.notion.typography.body,
                      ),
                      FutureBuilder<int>(
                        future: _lengthOf(item.file),
                        builder: (context, size) => Text(
                          [
                            if (size.hasData) size.data!.toDouble().sizeString,
                            if (type.isNotEmpty) type,
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.notion.typography.footnoteMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static final _lengths = Expando<Future<int>>();

  /// Read once per file, not on every rebuild.
  static Future<int> _lengthOf(XFile file) =>
      _lengths[file] ??= file.length()..ignore();
}

class _ThumbnailStrip extends StatelessWidget {
  final List<_Item> items;
  final int selected;
  final ValueChanged<int> onSelect;

  const _ThumbnailStrip({
    required this.items,
    required this.selected,
    required this.onSelect,
  });

  static const double _side = NotionSize.touchTarget + NotionSpace.xs;

  @override
  Widget build(BuildContext context) {
    final colors = context.notion.colors;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final decode = (_side * dpr).ceil();
    return Padding(
      padding: const EdgeInsets.only(bottom: NotionSpace.xs),
      child: SizedBox(
        height: _side,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: items.length,
          separatorBuilder: (_, _) => const SizedBox(width: NotionSpace.xs),
          itemBuilder: (context, i) {
            final item = items[i];
            final image = item.image;
            final active = i == selected;
            return Semantics(
              button: true,
              selected: active,
              label: '${i + 1} of ${items.length}',
              child: NotionPressable(
                scale: NotionMotion.pressIcon,
                onTap: () => onSelect(i),
                child: AnimatedContainer(
                  duration: NotionMotion.of(context, NotionMotion.quick),
                  curve: NotionMotion.standard,
                  width: _side,
                  height: _side,
                  decoration: BoxDecoration(
                    borderRadius: NotionRadius.smAll,
                    border: Border.all(
                      color: active
                          ? context.notion.palette.accentFill
                          : colors.border,
                      width: active ? 2 : 1,
                    ),
                  ),
                  child: ClipRRect(
                    borderRadius: NotionRadius.smAll,
                    child: image == null
                        ? ColoredBox(
                            color: colors.surface,
                            child: Icon(
                              item.kind == _Kind.video
                                  ? Icons.videocam_outlined
                                  : Icons.description_outlined,
                              size: NotionSize.icon,
                              color: colors.textSecondary,
                            ),
                          )
                        : Image(
                            image: ResizeImage(
                              image,
                              width: decode,
                              height: decode,
                              policy: ResizeImagePolicy.fit,
                            ),
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => ColoredBox(
                              color: colors.surface,
                              child: Icon(
                                Icons.broken_image_outlined,
                                size: NotionSize.icon,
                                color: colors.textSecondary,
                              ),
                            ),
                          ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Standard, HD or Original file for this send, each with about how much it
/// sends, and what the chat's network makes of it. It is not a compression
/// question: it opens only from the header's quality button.
class _QualitySheet extends StatelessWidget {
  final _Quality selected;
  final bool smaller, showOriginal;
  final Future<Map<_Quality, int>> estimates;
  final String networkLine;

  const _QualitySheet({
    required this.selected,
    required this.smaller,
    required this.showOriginal,
    required this.estimates,
    required this.networkLine,
  });

  String _describe(_Quality quality) => switch (quality) {
    _Quality.standard when smaller => 'Smaller, as set in Settings',
    _Quality.standard => 'Quick to send',
    _Quality.hd => 'Sharper, larger',
    _Quality.original => 'Sent as a file, not compressed',
  };

  @override
  Widget build(BuildContext context) => FutureBuilder<Map<_Quality, int>>(
    future: estimates,
    builder: (context, sizes) => SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final quality in _Quality.values)
            if (quality != _Quality.original || showOriginal)
              NotionChoiceRow(
                title: quality.label,
                subtitle: switch (sizes.data?[quality]) {
                  final size? =>
                    '${_describe(quality)} · about ${size.sizeLabel}',
                  null => _describe(quality),
                },
                selected: quality == selected,
                onTap: () => Navigator.of(context).pop(quality),
              ),
          Padding(
            padding: const EdgeInsets.only(top: NotionSpace.xs),
            child: Text(
              networkLine,
              style: context.notion.typography.footnoteMuted,
            ),
          ),
        ],
      ),
    ),
  );
}

/// Above the caption while originals are sent: that they go out as files,
/// and any whose location stays in.
class _OriginalNotice extends StatelessWidget {
  final int count;
  final Future<({int size, int kept})> info;

  const _OriginalNotice({required this.count, required this.info});

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: info,
    builder: (context, snapshot) {
      final data = snapshot.data;
      final sent = count > 1
          ? 'Sent as files, not compressed'
          : 'Sent as a file, not compressed';
      if (data == null) return _Notice(sent);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Notice(
            '$sent${data.kept == 0 ? ', without location' : ''}'
            ' · ${data.size.sizeLabel}',
          ),
          if (data.kept > 0)
            _Notice(
              count > 1
                  ? 'ChatLoom can’t remove the location from ${data.kept} of '
                        '$count files. Choose HD to send them without one.'
                  : 'ChatLoom can’t remove the location from this file. '
                        'Choose HD to send it without one.',
              color: context.notion.colors.text,
            ),
        ],
      );
    },
  );
}

class _CaptionField extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool readOnly;

  const _CaptionField({
    required this.controller,
    required this.focusNode,
    required this.readOnly,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.notion.colors;
    const border = OutlineInputBorder(
      borderRadius: NotionRadius.fieldAll,
      borderSide: BorderSide.none,
    );
    return TextField(
      controller: controller,
      focusNode: focusNode,
      readOnly: readOnly,
      minLines: 1,
      maxLines: 5,
      maxLength: SendFileDialogState.maxCaptionLength,
      maxLengthEnforcement: MaxLengthEnforcement.enforced,
      keyboardType: TextInputType.multiline,
      textCapitalization: TextCapitalization.sentences,
      style: context.notion.typography.body,
      decoration: InputDecoration(
        hintText: 'Add a caption…',
        counterText: '',
        filled: true,
        fillColor: colors.surface,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: NotionSpace.md,
          vertical: NotionSpace.sm,
        ),
        border: border,
        enabledBorder: border,
        focusedBorder: border,
      ),
    );
  }
}

class _SendButton extends StatelessWidget {
  final String label;
  final bool busy;
  final VoidCallback? onPressed;

  const _SendButton({
    required this.label,
    required this.busy,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.notion.palette;
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        label: label,
        enabled: onPressed != null,
        child: NotionPressable(
          bounce: true,
          enabled: onPressed != null,
          child: Material(
            color: palette.accentFill,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onPressed,
              child: SizedBox.square(
                dimension: NotionSize.touchTarget,
                child: Center(
                  child: busy
                      ? NotionDelayedReveal(
                          placeholder: Icon(
                            Icons.send_rounded,
                            size: NotionSize.iconMd,
                            color: palette.onAccentFill,
                          ),
                          child: SizedBox.square(
                            dimension: NotionSize.iconMd,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: palette.onAccentFill,
                            ),
                          ),
                        )
                      : Icon(
                          Icons.send_rounded,
                          size: NotionSize.iconMd,
                          color: palette.onAccentFill,
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  final String text;
  final Color? color;

  const _Notice(this.text, {this.color});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: NotionSpace.xs),
    child: Text(
      text,
      style: context.notion.typography.footnoteMuted.copyWith(color: color),
    ),
  );
}
