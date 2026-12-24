// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/pages/chat/conversation_message_gestures.dart';
import 'package:chatloom/pages/chat/conversation_motion.dart';
import 'package:chatloom/personal/copy_notice.dart';
import 'package:chatloom/personal/media_transcript.dart';
import 'package:chatloom/personal/own_sender.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/ui/notion_transcribe_button.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

/// Width of the transcript's leading rule; the caption row below starts at
/// the same inset as the transcript text.
const double _ruleWidth = 2;
const double _textInset = _ruleWidth + NotionSpace.xs;

const _syncRequiredMessage =
    'Connect private sync in Settings. Only audio from the selected message is sent to OpenAI.';
const _startFailedMessage = 'Couldn’t start transcription. Try again.';
const _briefFailedMessage = 'Couldn’t summarize this message.';

const _busyStates = {
  JobState.waitingSync,
  JobState.waitingKeys,
  JobState.queued,
  JobState.processing,
};

/// Short, human reason for a failed or skipped transcription job. Never an
/// error code: the panel shows it next to a Retry button.
String transcriptionErrorText(String? errorCode) => switch (errorCode) {
  'protected_media' ||
  'invalid_round_format' ||
  'invalid_media_format' ||
  'not_audio' => 'This media can’t be transcribed',
  'no_audio_track' => 'This video has no sound',
  'media_conversion_failed' ||
  'invalid_audio_duration' ||
  'empty_audio' => 'Couldn’t read the audio',
  'empty_transcript' => 'No speech detected',
  'source_too_large' || 'audio_chunk_too_large' => 'Too large to transcribe',
  'local_source_unavailable' ||
  'local_source_busy' ||
  'source_status_unknown' ||
  'source_unavailable' ||
  'room_unavailable' => 'Couldn’t load the audio',
  'auto_skipped_duration' => 'Too long to transcribe automatically',
  'auto_skipped_size' ||
  'auto_skipped_size_cap' ||
  'auto_skipped_unknown_size' => 'Too large to transcribe automatically',
  'auto_skipped_budget' => 'Daily limit for automatic transcripts reached',
  'invalid_language' => 'This language isn’t supported',
  final String code when code.startsWith('openai_') =>
    'Transcription service unavailable',
  _ => 'Couldn’t transcribe this message',
};

/// A busy job the worker cannot finish until something outside it changes;
/// the panel then says so under its placeholder. Ordinary progress (queued,
/// processing, a quick retry) has no text at all.
String? transcriptionDelayText(TranscriptionJob job) =>
    job.state == JobState.waitingKeys
    ? 'Waiting for this message to decrypt'
    : null;

/// Failures the worker tries again by itself after a pause (the worker's
/// `transientRetryCodes`, plus `transcription_failed` for an unclassified
/// error before anything was sent to the provider). The worker publishes
/// such a job as queued with the code until its retries are used up; only
/// then does it fail.
const _retriedCodes = {
  'local_source_unavailable',
  'local_source_busy',
  'source_unavailable',
  'room_unavailable',
  'openai_rate_limited',
  'openai_unavailable',
  'openai_unreachable',
  'source_policy_unknown',
  'transcription_failed',
};

/// True while the worker waits to try [job] again after a transient failure
/// (a dropped connection, a busy source or provider), or to check its source
/// again. It is still on its way: the panel keeps the placeholder, never an
/// error, and only a wait longer than the shimmer says so (calmly).
bool transcriptionRetrying(TranscriptionJob job) => switch (job.state) {
  JobState.queued => _retriedCodes.contains(job.errorCode),
  JobState.waitingSync => job.errorCode == 'source_status_unknown',
  _ => false,
};

/// Transcription controls and result for one voice note, audio, round or
/// video message (also media sent as a file).
///
/// Listens to [PersonalClient] but rebuilds only when this event's job (or
/// its automatic-pending flag) actually changes, so a timeline full of voice
/// messages does not rebuild on every private-sync notification. Renders
/// nothing for media the paired worker cannot transcribe, and for automatic
/// jobs that found no audio track (a silent clip).
///
/// Telegram-style: while a transcript is on its way (automatic, or asked for
/// with Transcribe) the bubble shows shimmering placeholder lines and no
/// status text, then the text fades in at the same place. Only a failure,
/// a skipped limit or a job stuck on missing keys is explained in words.
class TranscriptPanel extends StatefulWidget {
  final Event event;

  /// Text colour of the surrounding bubble; the panel derives its lines and
  /// fills from it. Defaults to `onSurface`.
  final Color? foregroundColor;

  /// Plays the message from a moment (a tap on a point of the brief); null
  /// where there is no player beside the panel.
  final ValueChanged<Duration>? onPlayFrom;

  /// Test seam; production resolves the account's [PersonalClient].
  final PersonalClient? personalClient;

  const TranscriptPanel({
    super.key,
    required this.event,
    this.foregroundColor,
    this.onPlayFrom,
    @visibleForTesting this.personalClient,
  });

  /// Cheap, synchronous pre-check for bubbles that add a transcript slot:
  /// true when [event] carries speech media at all (the panel itself then
  /// checks what the paired worker supports).
  static bool mayTranscribe(Event event) =>
      !event.redacted && PersonalClient.autoTranscriptionKind(event) != null;
  @override
  State<TranscriptPanel> createState() => _TranscriptPanelState();
}

enum _Phase { idle, busy, done, error }

const _failedStates = {JobState.failed, JobState.unknown, JobState.conflict};

class _TranscriptPanelState extends State<TranscriptPanel> {
  late PersonalClient personal;
  String? _id;
  TranscriptionJob? _job;
  Object? _signature;
  bool _requesting = false;

  /// This panel asked for a brief and waits for it.
  bool _summarizing = false;

  /// The brief's "Full transcript" is open.
  bool _fullText = false;

  /// Per-message language choice; null entry in [_hasOverride] = synced default.
  bool _hasOverride = false;
  String? _languageOverride;

  String? get _language =>
      _hasOverride ? _languageOverride : personal.transcriptionDefaultLanguage;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  @override
  void didUpdateWidget(covariant TranscriptPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.event.eventId != widget.event.eventId ||
        oldWidget.event.room.client != widget.event.room.client ||
        oldWidget.personalClient != widget.personalClient) {
      personal.removeListener(_onPersonalChanged);
      _hasOverride = false;
      _languageOverride = null;
      _summarizing = false;
      _fullText = false;
      _attach();
    }
  }

  void _attach() {
    personal =
        widget.personalClient ?? PersonalClient.of(widget.event.room.client);
    try {
      _id = personal.transcriptId(widget.event);
    } catch (_) {
      _id = null;
    }
    _job = _id == null ? null : personal.transcripts[_id];
    _signature = _signatureOf();
    personal.addListener(_onPersonalChanged);
    // Hydrate the local replica once if nothing has yet. A full load() would
    // re-validate the journal and notify every panel on screen.
    if (!personal.ready) {
      unawaited(personal.loadLocal().catchError((_) {}));
    }
  }

  Object _signatureOf() {
    final job = _id == null ? null : personal.transcripts[_id];
    return (
      job?.state,
      job?.text,
      job?.language,
      job?.errorCode,
      job?.estimatedCostUsd,
      job?.gist,
      // Replaced only when the job itself is.
      job?.brief,
      job != null && personal.transcriptBriefPending(job.id),
      job != null && personal.isTranscriptCancellationPending(job.id),
      job == null && _autoPending(),
      job == null && _offered(),
      personal.transcriptionDefaultLanguage,
    );
  }

  bool _offered() {
    try {
      return personal.transcribableKind(widget.event) != null;
    } catch (_) {
      return false;
    }
  }

  bool _autoPending() {
    try {
      return personal.autoTranscriptPending(widget.event);
    } catch (_) {
      return false;
    }
  }

  void _onPersonalChanged() {
    if (!mounted) return;
    final next = _signatureOf();
    if (next == _signature) return;
    final previous = _job;
    setState(() {
      _signature = next;
      _job = _id == null ? null : personal.transcripts[_id];
      if (previous?.text != _job?.text) _fullText = false;
    });
    if (_summarizing && !personal.transcriptBriefPending(_id!)) {
      _summarizing = false;
      final job = _job;
      // `already_exists`: another device asked first, its brief is coming.
      if (job?.state == JobState.done &&
          job!.errorCode != 'already_exists' &&
          _briefOf(job) == null) {
        _snack(_briefFailedMessage);
      }
    }
  }

  static TranscriptBrief? _briefOf(TranscriptionJob job) {
    final text = job.text;
    return text == null
        ? null
        : TranscriptBrief.tryParse(job.brief, text: text);
  }

  Future<void> _summarize() async {
    final id = _id;
    try {
      await personal.summarizeTranscript(widget.event);
      _summarizing =
          mounted && id == _id && personal.transcriptBriefPending(id!);
    } catch (_) {
      _snack(_briefFailedMessage);
    }
  }

  /// Plays the message from where the words of [point] are spoken.
  void _playPoint(TranscriptionJob job, BriefPoint point) {
    final timing = MediaTranscript.of(
      job,
    )?.timingFor(null, declared: declaredMediaDuration(widget.event));
    final start = point.start;
    if (timing == null || start == null) return;
    final position = transcriptPositionAt(timing, job.text!, start);
    if (position != null) widget.onPlayFrom?.call(position);
  }

  @override
  void dispose() {
    personal.removeListener(_onPersonalChanged);
    super.dispose();
  }

  Future<void> _copy(String text, String notice) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    await showCopiedNotice(context, notice);
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _request([String? language]) async {
    if (_requesting) return;
    setState(() => _requesting = true);
    try {
      await personal.transcribe(widget.event, language: language ?? _language);
    } on StateError catch (error) {
      _snack(
        error.message == 'Audio is unavailable'
            ? 'This audio can’t be transcribed.'
            : _failureMessage(),
      );
    } catch (_) {
      _snack(_failureMessage());
    } finally {
      if (mounted) {
        setState(() {
          _requesting = false;
          _job = _id == null ? null : personal.transcripts[_id];
          _signature = _signatureOf();
        });
      }
    }
  }

  /// Private sync is only blamed when it is actually not connected.
  String _failureMessage() =>
      personal.ready ? _startFailedMessage : _syncRequiredMessage;

  Future<void> _cancel(TranscriptionJob job) async {
    try {
      await personal.cancelTranscript(job.id);
    } catch (_) {
      _snack(
        'Cancellation was not confirmed. Check the transcription state before retrying.',
      );
    }
  }

  void _selectLanguage(String? language) => setState(() {
    _hasOverride = true;
    _languageOverride = language;
  });

  /// Transcript ⋯: Transcribe again (then its language), Summarize (an older
  /// transcript without a brief) and Copy.
  Future<void> _menu(
    BuildContext anchor,
    TranscriptionJob job,
    String? summary,
  ) async {
    final text = job.text!;
    final summarizable =
        _briefOf(job) == null &&
        personal.transcriptBriefsAvailable &&
        !personal.transcriptBriefPending(job.id) &&
        transcriptWantsBrief(text) &&
        // The rest of a long transcript is still on its way.
        !text.endsWith(transcriptPreviewSuffix);
    final action = await showNotionMenu<String>(
      anchor,
      semanticLabel: 'Transcript options',
      entries: [
        const NotionMenuEntry(
          key: ValueKey('transcript-again'),
          value: 'again',
          label: 'Transcribe again',
          icon: Icons.refresh_rounded,
        ),
        if (summarizable)
          const NotionMenuEntry(
            key: ValueKey('transcript-summarize'),
            value: 'summarize',
            label: 'Summarize',
            icon: Icons.short_text_rounded,
          ),
        if (summary != null)
          const NotionMenuEntry(
            key: ValueKey('transcript-copy-summary'),
            value: 'copy-summary',
            label: 'Copy summary',
            icon: Icons.short_text_rounded,
          ),
        NotionMenuEntry(
          key: const ValueKey('transcript-copy'),
          value: 'copy',
          label: summary == null ? 'Copy' : 'Copy transcript',
          icon: Icons.copy_rounded,
        ),
      ],
    );
    if (!mounted || !anchor.mounted) return;
    switch (action) {
      case 'copy':
        await _copy(text, 'Transcript copied');
      case 'copy-summary':
        await _copy(summary!, 'Summary copied');
      case 'summarize':
        await _summarize();
      case 'again':
        final choice = await showTranscriptionLanguageMenu(
          anchor,
          selected: job.language,
        );
        if (choice == null || !mounted) return;
        _selectLanguage(choice.code);
        await _request(choice.code);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.event.redacted) return const SizedBox.shrink();
    final foreground =
        widget.foregroundColor ?? Theme.of(context).colorScheme.onSurface;
    final job = _job;
    if (job == null && !_offered()) return const SizedBox.shrink();
    // A silent clip found by automatic work is not worth a line of UI.
    if (job != null &&
        job.automatic &&
        job.state == JobState.cancelled &&
        job.errorCode == 'no_audio_track') {
      return const SizedBox.shrink();
    }
    final busy =
        _requesting ||
        (job == null && _autoPending()) ||
        (job != null && _busyStates.contains(job.state));
    final hasText = job?.state == JobState.done && (job?.text ?? '').isNotEmpty;
    final phase = busy
        ? _Phase.busy
        : hasText
        ? _Phase.done
        : _failed(job)
        ? _Phase.error
        : _Phase.idle;

    final child = switch (phase) {
      _Phase.busy => _busy(job, foreground),
      _Phase.done => _done(job!, foreground),
      _Phase.error => _error(job!, foreground),
      _Phase.idle => _idle(job, foreground),
    };
    // The panel grows to the new phase while the phases fade through
    // (placeholder → text, or an error). Every busy step (pending, queued,
    // processing) is one phase, so the placeholder never restarts.
    // Keep the timeline selection recognizer out of this message surface.
    // Copy remains available in Transcript options.
    return SelectionContainer.disabled(
      child: Padding(
        padding: const EdgeInsets.only(top: NotionSpace.xxs),
        child: AnimatedSize(
          duration: ConversationMotion.sizeDuration(
            context,
            NotionMotion.medium,
          ),
          alignment: AlignmentDirectional.topStart,
          curve: NotionMotion.emphasized,
          child: NotionFadeThrough(
            duration: NotionMotion.short,
            child: KeyedSubtree(key: ValueKey(phase), child: child),
          ),
        ),
      ),
    );
  }

  Widget _caption(String text, Color foreground) => Text(
    text,
    style: NotionType.caption.copyWith(
      color: foreground.withValues(alpha: .72),
      height: 1.35,
    ),
  );

  /// Failed, unknown or skipped by a limit. A job switched off by the user
  /// or the operator (kind or automatic transcription off) is not an error:
  /// the plain Transcribe button stays.
  static bool _failed(TranscriptionJob? job) {
    if (job == null) return false;
    final code = job.errorCode;
    if (code == 'auto_disabled' || code == 'auto_skipped_kind') return false;
    if (_failedStates.contains(job.state)) return true;
    return job.state == JobState.cancelled &&
        (code?.startsWith('auto_skipped_') ?? false);
  }

  /// A transcript on its way: shimmering placeholder lines where the text
  /// will appear, no status words. A request this device made by hand can
  /// be cancelled (it may be a long video); automatic work cannot.
  Widget _busy(TranscriptionJob? job, Color foreground) {
    final manual =
        job != null && !job.automatic && _busyStates.contains(job.state);
    final cancelling =
        job != null && personal.isTranscriptCancellationPending(job.id);
    final delay = job == null ? null : transcriptionDelayText(job);
    final retrying = job != null && transcriptionRetrying(job);
    return Semantics(
      key: const ValueKey('transcript-busy'),
      container: true,
      liveRegion: true,
      label: delay ?? 'Transcribing',
      child: Padding(
        padding: const EdgeInsetsDirectional.only(
          start: _textInset,
          top: NotionSpace.xxs,
          bottom: NotionSpace.xxs,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // One row in every busy step, so the placeholder keeps its
            // animation when a job appears or a cancel button joins it.
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: ExcludeSemantics(
                    child: TranscriptBusyLines(
                      color: foreground,
                      // A delay already explains itself below.
                      explainLongWait: delay == null,
                      // A quick retry stays silent; a longer back-off
                      // says what is happening instead of "Transcribing…".
                      waitText: retrying
                          ? TranscriptBusyLines.retryWaitText
                          : TranscriptBusyLines.longWaitText,
                      caption: (text) => _caption(text, foreground),
                    ),
                  ),
                ),
                if (manual)
                  IconButton(
                    key: const ValueKey('transcribe-cancel'),
                    tooltip: 'Cancel transcription',
                    style: IconButton.styleFrom(
                      foregroundColor: foreground.withValues(alpha: .72),
                      disabledForegroundColor: foreground.withValues(
                        alpha: .38,
                      ),
                      minimumSize: const Size.square(32),
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: cancelling ? null : () => _cancel(job),
                    icon: const Icon(
                      Icons.close_rounded,
                      size: NotionSize.iconSm,
                    ),
                  ),
              ],
            ),
            if (delay != null)
              ExcludeSemantics(child: _caption(delay, foreground)),
          ],
        ),
      ),
    );
  }

  Widget _idle(TranscriptionJob? job, Color foreground) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      NotionTranscribeSplitButton(
        label: job?.state == JobState.done ? 'Transcribe again' : 'Transcribe',
        language: _language,
        foregroundColor: foreground,
        onTranscribe: _request,
        onLanguageSelected: _selectLanguage,
      ),
      if (job?.state == JobState.done)
        _caption('No speech detected', foreground),
    ],
  );

  Widget _error(TranscriptionJob job, Color foreground) {
    final reason = switch (job.state) {
      JobState.unknown => 'The result is unknown. Retrying may cost again.',
      JobState.conflict =>
        'Changed on another device. Check the result before retrying.',
      _ => transcriptionErrorText(job.errorCode),
    };
    // A limit is not a failure: asking by hand simply transcribes it.
    final skipped = job.state == JobState.cancelled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          liveRegion: true,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                skipped
                    ? Icons.info_outline_rounded
                    : Icons.error_outline_rounded,
                size: NotionSize.iconSm,
                color: foreground.withValues(alpha: .72),
              ),
              const SizedBox(width: NotionSpace.xxs),
              Flexible(child: _caption(reason, foreground)),
            ],
          ),
        ),
        NotionTranscribeSplitButton(
          label: skipped ? 'Transcribe' : 'Retry',
          icon: skipped ? Icons.notes_rounded : Icons.refresh_rounded,
          language: _language,
          foregroundColor: foreground,
          onTranscribe: _request,
          onLanguageSelected: _selectLanguage,
        ),
      ],
    );
  }

  Widget _done(TranscriptionJob job, Color foreground) {
    final text = job.text!;
    final cost = job.estimatedCostUsd;
    final brief = _briefOf(job);
    final lead = normalizeTranscriptGist(job.gist);
    // The asks of an own message are for the others: only its dates matter.
    final own =
        brief != null &&
        OwnSenderResolver.of(widget.event.room.client).isOwnEvent(widget.event);
    final points = [
      for (final point in brief?.points ?? const <BriefPoint>[])
        if (!own || point.kind == BriefPointKind.date) point,
    ];
    final summarized = brief != null && (lead != null || points.isNotEmpty);
    final caption = personal.transcriptBriefPending(job.id)
        ? 'Summarizing…'
        : '${summarized && !_fullText ? 'Summary' : 'Transcript'} · '
              '${notionTranscriptionLanguageCode(job.language)}';
    return Column(
      key: const ValueKey('transcript-done'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsetsDirectional.only(
            start: _textInset - _ruleWidth,
          ),
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(
                color: foreground.withValues(alpha: .3),
                width: _ruleWidth,
              ),
            ),
          ),
          child: summarized
              ? _TranscriptBriefCard(
                  key: const ValueKey('transcript-brief'),
                  lead: lead,
                  points: points,
                  text: text,
                  foreground: foreground,
                  expanded: _fullText,
                  onToggle: () => setState(() => _fullText = !_fullText),
                  onPoint: widget.onPlayFrom != null && brief.located
                      ? (point) => _playPoint(job, point)
                      : null,
                )
              : _ExpandableTranscript(
                  key: ValueKey(job.id),
                  text: text,
                  foreground: foreground,
                ),
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Padding(
                padding: const EdgeInsetsDirectional.only(start: _textInset),
                // The caption is text: a double tap on it reacts, too.
                child: ConversationMessageChromeTap(
                  child: Tooltip(
                    message: cost == null
                        ? caption
                        : 'Estimated cost: \$${cost.toStringAsFixed(4)}',
                    child: _caption(caption, foreground),
                  ),
                ),
              ),
            ),
            // A glass menu; "Transcribe again" opens the language list as a
            // second step in the same place (no cascading submenu on a phone).
            Builder(
              builder: (anchor) => IconButton(
                key: const ValueKey('transcript-menu'),
                tooltip: 'Transcript options',
                style: IconButton.styleFrom(
                  foregroundColor: foreground.withValues(alpha: .72),
                  minimumSize: const Size.square(32),
                  tapTargetSize: MaterialTapTargetSize.padded,
                ),
                onPressed: () => _menu(
                  anchor,
                  job,
                  summarized
                      ? [
                          ?lead,
                          for (final point in points) '• ${point.text}',
                        ].join('\n')
                      : null,
                ),
                icon: const Icon(
                  Icons.more_horiz_rounded,
                  size: NotionSize.icon,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// The transcript's text style inside a bubble.
TextStyle _transcriptStyle(BuildContext context, Color foreground) {
  final style = DefaultTextStyle.of(
    context,
  ).style.merge(NotionType.callout.copyWith(color: foreground));
  return MediaQuery.boldTextOf(context)
      ? style.copyWith(fontWeight: FontWeight.bold)
      : style;
}

/// The short version of a longer note: its main point, then the asks, dates
/// and decisions, each playing its moment on a tap. The whole transcript
/// opens below them.
class _TranscriptBriefCard extends StatelessWidget {
  final String? lead;
  final List<BriefPoint> points;
  final String text;
  final Color foreground;
  final bool expanded;
  final VoidCallback onToggle;
  final ValueChanged<BriefPoint>? onPoint;

  const _TranscriptBriefCard({
    super.key,
    required this.lead,
    required this.points,
    required this.text,
    required this.foreground,
    required this.expanded,
    required this.onToggle,
    required this.onPoint,
  });

  Widget _point(BriefPoint point, TextStyle style, double lineHeight) {
    final (icon, name) = switch (point.kind) {
      BriefPointKind.ask => (Icons.help_outline_rounded, 'Asks'),
      BriefPointKind.date => (Icons.schedule_outlined, 'Date'),
      BriefPointKind.decision => (Icons.check_rounded, 'Decided'),
      BriefPointKind.info => (null, null),
    };
    // Without a place (words said twice) there is no moment to play.
    final play = onPoint == null || point.start == null
        ? null
        : () => onPoint!(point);
    return Semantics(
      container: true,
      button: play != null,
      label: name == null ? point.text : '$name: ${point.text}',
      hint: play == null ? null : 'Plays from here',
      onTap: play,
      excludeSemantics: true,
      child: ConversationMessageChromeTap(
        child: NotionTapTarget(
          behavior: HitTestBehavior.opaque,
          onTap: play,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: NotionSpace.xxs),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  // As high as the first line, also at a larger text size.
                  height: lineHeight,
                  width: NotionSize.iconSm + NotionSpace.xs,
                  alignment: AlignmentDirectional.centerStart,
                  child: icon == null
                      ? null
                      : Icon(
                          icon,
                          size: NotionSize.iconSm,
                          color: foreground.withValues(alpha: .72),
                        ),
                ),
                Expanded(child: Text(point.text, style: style)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final style = _transcriptStyle(context, foreground);
    final lineHeight =
        MediaQuery.textScalerOf(context).scale(NotionType.callout.fontSize!) *
        NotionType.callout.height!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (lead case final lead?)
          Text(lead, key: const ValueKey('transcript-lead'), style: style),
        for (final point in points) _point(point, style, lineHeight),
        _TranscriptToggle(
          label: expanded ? 'Hide transcript' : 'Full transcript',
          expanded: expanded,
          foreground: foreground,
          onPressed: onToggle,
        ),
        if (expanded)
          Text(text, key: const ValueKey('transcript-text'), style: style),
      ],
    );
  }
}

/// Opens and closes the whole transcript.
class _TranscriptToggle extends StatelessWidget {
  final String label;
  final bool expanded;
  final Color foreground;
  final VoidCallback onPressed;

  const _TranscriptToggle({
    required this.label,
    required this.expanded,
    required this.foreground,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) => TextButtonTheme(
    data: TextButtonThemeData(
      style:
          TextButtonTheme.of(context).style?.copyWith(
            foregroundColor: WidgetStatePropertyAll(foreground),
            minimumSize: const WidgetStatePropertyAll(
              Size(NotionSize.touchTarget, NotionSize.touchTarget),
            ),
          ) ??
          TextButton.styleFrom(
            foregroundColor: foreground,
            minimumSize: const Size.square(NotionSize.touchTarget),
          ),
    ),
    child: Semantics(
      expanded: expanded,
      child: NotionButton.ghost(
        key: const ValueKey('transcript-expand'),
        label: label,
        icon: expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
        onPressed: onPressed,
      ),
    ),
  );
}

/// Counts rendered lines at the bubble's actual width and accessibility scale.
/// The threshold is five lines, but a long transcript previews only three.
class _ExpandableTranscript extends StatefulWidget {
  final String text;
  final Color foreground;

  const _ExpandableTranscript({
    super.key,
    required this.text,
    required this.foreground,
  });

  @override
  State<_ExpandableTranscript> createState() => _ExpandableTranscriptState();
}

class _ExpandableTranscriptState extends State<_ExpandableTranscript> {
  bool _expanded = false;

  @override
  void didUpdateWidget(covariant _ExpandableTranscript oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final defaults = DefaultTextStyle.of(context);
    final style = _transcriptStyle(context, widget.foreground);
    final textScaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final locale = Localizations.maybeLocaleOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: widget.text, style: style),
          textDirection: direction,
          textScaler: textScaler,
          locale: locale,
          maxLines: 5,
          textWidthBasis: defaults.textWidthBasis,
          textHeightBehavior: defaults.textHeightBehavior,
        )..layout(maxWidth: constraints.maxWidth);
        final collapsible = painter.didExceedMaxLines;
        painter.dispose();
        final collapsed = collapsible && !_expanded;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.text,
              key: const ValueKey('transcript-text'),
              style: style,
              textScaler: textScaler,
              locale: locale,
              maxLines: collapsed ? 3 : null,
              overflow: collapsed ? TextOverflow.ellipsis : TextOverflow.clip,
            ),
            if (collapsible)
              _TranscriptToggle(
                label: _expanded ? 'Show less' : 'Show more',
                expanded: _expanded,
                foreground: widget.foreground,
                onPressed: () => setState(() => _expanded = !_expanded),
              ),
          ],
        );
      },
    );
  }
}

/// The transcript placeholder: shimmering lines for at most
/// [NotionMotion.loopCap]; a wait longer than that (a queued job while the
/// worker is offline) rests on static lines with a calm "Transcribing…"
/// caption, so no frame is drawn while nothing changes.
class TranscriptBusyLines extends StatefulWidget {
  const TranscriptBusyLines({
    super.key,
    required this.color,
    required this.caption,
    this.explainLongWait = true,
    this.waitText = longWaitText,
  });

  final Color color;
  final Widget Function(String text) caption;
  final bool explainLongWait;

  /// Caption once the shimmer rests ([longWaitText] or [retryWaitText]).
  final String waitText;

  /// Caption of a long wait.
  static const longWaitText = 'Transcribing…';

  /// Caption of a long wait while the worker backs off before trying again
  /// after a transient failure.
  static const retryWaitText = 'Trying again shortly…';

  @override
  State<TranscriptBusyLines> createState() => _TranscriptBusyLinesState();
}

class _TranscriptBusyLinesState extends State<TranscriptBusyLines> {
  bool _rested = false;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      NotionShimmerLines(
        color: widget.color,
        onRest: () {
          if (mounted) setState(() => _rested = true);
        },
      ),
      if (_rested && widget.explainLongWait) widget.caption(widget.waitText),
    ],
  );
}
