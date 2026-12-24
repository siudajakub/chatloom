// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:math';

import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/suggestions/suggestion_context.dart';
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart' show SuggestionLimits;

import 'conversation_source.dart';

enum ReplySuggestionState { closed, loading, ready, failed }

/// The reply suggestions of one composer: asked for with "Suggest replies" in
/// the "+" menu, shown above the field, and gone as soon as they no longer
/// fit (typing, sending, another chat or reply, a new message, an app lock).
/// A chosen text only fills the field; sending stays with the user.
class ReplySuggestionController extends ChangeNotifier {
  ReplySuggestionController(this._host);

  ConversationComposerHost _host;

  ReplySuggestionState get state => _state;
  ReplySuggestionState _state = ReplySuggestionState.closed;

  List<String> get suggestions => _suggestions;
  List<String> _suggestions = const [];

  /// A code of `SuggestionErrors` or [SuggestionProblems].
  String? get error => _error;
  String? _error;

  /// Everything shown for this conversation so far, for "other ones".
  final _seen = <String>[];

  /// Names the running request; an answer to an older one is dropped.
  int _run = 0;
  bool _disposed = false;
  Object? _place;
  Room? _target;
  TextEditingController? _field;
  StreamSubscription<Event>? _messages;

  static Object _placeOf(ConversationComposerHost host) => (
    host.room.id,
    host.room.client.userID,
    host.replyEvent?.eventId,
    host.editEvent?.eventId,
    host.activeThreadId,
    PersonalPrivacy.surfaceLockGeneration,
  );

  static List<Room> _sourcesOf(ConversationComposerHost host) {
    final Object source = host;
    if (source is! ConversationTimelineSource) return [host.room];
    return [
      for (final id in source.conversationRoomIds)
        ?host.room.client.getRoomById(id),
    ];
  }

  /// The messages of an open thread, which may be older than the newest ones
  /// of its chat.
  static List<SuggestionEvent> _threadOf(ConversationComposerHost host) {
    final Object source = host;
    if (host.activeThreadId == null || source is! ConversationTimelineSource) {
      return const [];
    }
    return [
      for (final event in source.conversationEvents ?? const <Event>[])
        if (source.timelineFor(event) case final timeline?)
          (event: event, timeline: timeline),
    ];
  }

  /// Whether the "+" menu offers suggestions in [host] now.
  static bool offered(ConversationComposerHost host) {
    if (host.editEvent != null || host.sendController.text.trim().isNotEmpty) {
      return false;
    }
    final service = SuggestionService.of(host.room.client);
    return service.available &&
        service.allowsConversation(host.room, _sourcesOf(host));
  }

  /// Asks for suggestions; each call is one paid request.
  void start() {
    if (_disposed ||
        _state == ReplySuggestionState.loading ||
        !_host.composerEnabled ||
        !offered(_host)) {
      return;
    }
    // Asked again with some still in view: other ones.
    if (_state == ReplySuggestionState.closed) _seen.clear();
    _ask();
  }

  /// Other suggestions than the ones shown so far, or another try.
  void refresh() {
    if (_state == ReplySuggestionState.ready ||
        _state == ReplySuggestionState.failed) {
      _ask();
    }
  }

  void _ask() {
    _release();
    final host = _host;
    final run = ++_run;
    final room = _target = host.room;
    final sources = _sourcesOf(host);
    _place = _placeOf(host);
    _field = host.sendController..addListener(_typed);
    final ids = {room.id, for (final source in sources) source.id};
    _messages = room.client.onTimelineEvent.stream.listen((event) {
      if (ids.contains(event.room.id) && _isMessage(event)) close();
    });
    _state = ReplySuggestionState.loading;
    _error = null;
    notifyListeners();
    unawaited(_wait(run, room, sources, host));
  }

  Future<void> _wait(
    int run,
    Room room,
    List<Room> sources,
    ConversationComposerHost host,
  ) async {
    List<String>? texts;
    String? error;
    try {
      texts = await SuggestionService.of(room.client).suggest(
        SuggestionAsk(
          target: room,
          sources: sources,
          replyTo: host.replyEvent,
          threadId: host.activeThreadId,
          thread: _threadOf(host),
          avoid: List.of(_seen),
        ),
      );
    } on SuggestionException catch (failure) {
      error = failure.code;
    } catch (_) {
      error = '';
    }
    if (_disposed || run != _run || _state != ReplySuggestionState.loading) {
      return;
    }
    if (error == SuggestionProblems.cancelled || _place != _placeOf(_host)) {
      close();
      return;
    }
    _suggestions = texts ?? const [];
    _error = error;
    _state = error == null
        ? ReplySuggestionState.ready
        : ReplySuggestionState.failed;
    _seen.addAll(_suggestions);
    const most = 4 * SuggestionLimits.suggestions;
    if (_seen.length > most) _seen.removeRange(0, _seen.length - most);
    notifyListeners();
  }

  static bool _isMessage(Event event) =>
      const {
        EventTypes.Message,
        EventTypes.Sticker,
        EventTypes.Encrypted,
        PollEventContent.startType,
      }.contains(event.type) &&
      !const {
        RelationshipTypes.edit,
        RelationshipTypes.reaction,
      }.contains(event.relationshipType);

  void _typed() {
    if (_field?.text.trim().isNotEmpty ?? false) close();
  }

  /// Puts [text] into the field, cursor at its end. Never over a typed text.
  void use(String text) {
    final host = _host;
    final fits =
        _state == ReplySuggestionState.ready &&
        _suggestions.contains(text) &&
        _place == _placeOf(host) &&
        host.composerEnabled &&
        host.sendController.text.trim().isEmpty;
    close();
    if (!fits) return;
    host.sendController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    host.onInputBarChanged(text);
    host.inputFocus.requestFocus();
  }

  void close() {
    if (_close() && !_disposed) notifyListeners();
  }

  bool _close() {
    if (_state == ReplySuggestionState.closed) return false;
    _release();
    _run++;
    _state = ReplySuggestionState.closed;
    _suggestions = const [];
    _error = null;
    return true;
  }

  /// Ends what follows the conversation, and the request if one runs.
  void _release() {
    _field?.removeListener(_typed);
    _field = null;
    unawaited(_messages?.cancel());
    _messages = null;
    if (_target case final target?
        when _state == ReplySuggestionState.loading) {
      SuggestionService.of(target.client).cancel(target);
    }
    _target = null;
  }

  /// The composer is being rebuilt, for [host]. Does not notify: whoever
  /// shows the suggestions is part of that rebuild.
  void hostChanged(ConversationComposerHost host) {
    _host = host;
    if (_state == ReplySuggestionState.closed) return;
    if (_place != _placeOf(host) || !host.composerEnabled) _close();
  }

  /// The app lock changed: suggestions do not outlive it.
  void lockChanged() {
    if (_state != ReplySuggestionState.closed && _place != _placeOf(_host)) {
      close();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _close();
    super.dispose();
  }
}

/// The suggestions above the composer.
class ReplySuggestionStrip extends StatefulWidget {
  const ReplySuggestionStrip({super.key, required this.controller});

  final ReplySuggestionController controller;

  /// Longer lists scroll, so that the conversation stays in view.
  static const double maxListHeight = 216;

  @override
  State<ReplySuggestionStrip> createState() => _ReplySuggestionStripState();
}

typedef _View = ({
  ReplySuggestionState state,
  List<String> suggestions,
  String? error,
});

class _ReplySuggestionStripState extends State<ReplySuggestionStrip> {
  /// What was shown last, kept while the strip closes.
  _View? _shown;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final controller = widget.controller;
      final visible = controller.state != ReplySuggestionState.closed;
      if (visible) {
        _shown = (
          state: controller.state,
          suggestions: controller.suggestions,
          error: controller.error,
        );
      }
      final shown = _shown;
      return NotionSizeReveal(
        visible: visible,
        alignment: AlignmentDirectional.bottomStart,
        child: shown == null
            ? const SizedBox(width: double.infinity)
            : _strip(context, shown, interactive: visible),
      );
    },
  );

  Widget _strip(
    BuildContext context,
    _View shown, {
    required bool interactive,
  }) {
    final notion = context.notion;
    final controller = widget.controller;
    final loading = shown.state == ReplySuggestionState.loading;
    final failed = shown.state == ReplySuggestionState.failed;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: NotionSpace.xs,
        vertical: NotionSpace.xxs,
      ),
      // A click here keeps the focus in the field.
      child: TextFieldTapRegion(
        child: Semantics(
          container: true,
          explicitChildNodes: true,
          label: 'Reply suggestions',
          child: DecoratedBox(
            key: const ValueKey('reply-suggestions'),
            decoration: BoxDecoration(
              color: notion.colors.surface,
              borderRadius: NotionRadius.lgAll,
              border: Border.all(color: notion.colors.border),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const SizedBox(width: NotionSpace.sm),
                      Icon(
                        Icons.auto_awesome_outlined,
                        size: NotionSize.iconSm,
                        color: notion.colors.textSecondary,
                      ),
                      const SizedBox(width: NotionSpace.xs),
                      Expanded(
                        child: Text(
                          'Suggested replies',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: notion.typography.captionMuted,
                        ),
                      ),
                      NotionIconButton(
                        icon: Icons.refresh,
                        label: failed ? 'Try again' : 'Other suggestions',
                        onPressed: interactive && !loading
                            ? controller.refresh
                            : null,
                      ),
                      NotionIconButton(
                        icon: Icons.close,
                        label: 'Close suggestions',
                        onPressed: interactive ? controller.close : null,
                      ),
                    ],
                  ),
                  AnimatedSize(
                    duration: NotionMotion.of(context, NotionMotion.medium),
                    curve: NotionMotion.standard,
                    alignment: Alignment.topCenter,
                    child: NotionFadeThrough(
                      child: KeyedSubtree(
                        key: ValueKey(
                          Object.hash(
                            shown.state,
                            Object.hashAll(shown.suggestions),
                          ),
                        ),
                        child: switch (shown.state) {
                          ReplySuggestionState.ready => _list(
                            context,
                            shown.suggestions,
                            interactive: interactive,
                          ),
                          ReplySuggestionState.failed => _note(
                            Text(
                              suggestionErrorText(shown.error ?? ''),
                              style: notion.typography.callout,
                            ),
                          ),
                          _ => _note(
                            Semantics(
                              label: 'Getting suggestions',
                              child: const ExcludeSemantics(
                                child: NotionShimmerLines(),
                              ),
                            ),
                          ),
                        },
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

  Widget _note(Widget child) => Semantics(
    liveRegion: true,
    container: true,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(
        NotionSpace.sm,
        0,
        NotionSpace.sm,
        NotionSpace.sm,
      ),
      child: child,
    ),
  );

  Widget _list(
    BuildContext context,
    List<String> suggestions, {
    required bool interactive,
  }) => ConstrainedBox(
    constraints: BoxConstraints(
      maxHeight: min(
        ReplySuggestionStrip.maxListHeight,
        MediaQuery.sizeOf(context).height * .3,
      ),
    ),
    child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
        NotionSpace.xxs,
        0,
        NotionSpace.xxs,
        NotionSpace.xxs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final text in suggestions)
            Semantics(
              button: true,
              onTapHint: 'put it in the message field',
              child: InkWell(
                borderRadius: NotionRadius.rowAll,
                onTap: interactive ? () => widget.controller.use(text) : null,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: NotionSize.touchTarget,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: NotionSpace.xs,
                      vertical: NotionSpace.xs,
                    ),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(text, style: context.notion.typography.body),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}
