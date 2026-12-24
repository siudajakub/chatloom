// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/conversation_classification.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/privacy.dart';
import 'package:chatloom/personal/suggestions/suggestion_service.dart';
import 'package:chatloom/personal/sync_changes.dart';
import 'package:chatloom/personal/ui/notion_network_filter.dart';
import 'package:chatloom/personal/ui/notion_settings_body.dart';
import 'package:chatloom/personal/ui/notion_settings_load.dart';
import 'package:chatloom/personal/ui/sync_changes_section.dart';
import 'package:chatloom/personal/ui/worker_status_row.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:personal_core/personal_core.dart';

/// False also for settings a newer app wrote: this one would lose some.
bool canEditSuggestionPolicy(PersonalClient personal) {
  final saved = personal.values[suggestionPolicyEntity];
  return !kIsWeb &&
      personal.ready &&
      !personal.conflicts.containsKey(suggestionPolicyEntity) &&
      (saved == null || saved['version'] == SuggestionPolicy.version);
}

/// Settings › Reply suggestions. Saved as private journal metadata, so it
/// applies to every paired device.
class SuggestionSettingsPage extends StatefulWidget {
  const SuggestionSettingsPage({super.key, required this.personal});

  final PersonalClient personal;

  @override
  State<SuggestionSettingsPage> createState() => _SuggestionSettingsPageState();
}

class _SuggestionSettingsPageState extends State<SuggestionSettingsPage> {
  PersonalClient get personal => widget.personal;

  late final _style = TextEditingController(text: _saved);

  /// The instruction the editor started from.
  late String _base = _saved;

  String get _saved => suggestionPolicyOf(personal).effectiveStyle;

  /// Text the user has not saved yet stays, whatever arrives meanwhile.
  bool get _edited => _style.text.trim() != _base;
  bool get _tooLong =>
      _style.text.trim().length > SuggestionLimits.maxStyleChars;

  @override
  void initState() {
    super.initState();
    personal.addListener(_personalChanged);
    PersonalPageLoad.request(context, personal);
  }

  @override
  void dispose() {
    personal.removeListener(_personalChanged);
    _style.dispose();
    super.dispose();
  }

  void _personalChanged() {
    if (!mounted) return;
    setState(() {
      final saved = _saved;
      if (saved == _base) return;
      if (!_edited) _style.text = saved;
      _base = saved;
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
      _personalChanged();
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not save this setting. Try again.'),
        ),
      );
    }
  }

  void _save(SuggestionPolicy policy) => unawaited(
    _run(() => personal.put(suggestionPolicyEntity, policy.toJson())),
  );

  void _saveStyle() {
    final text = _style.text.trim();
    final own = text == defaultSuggestionStyle ? '' : text;
    if (own.isEmpty) _style.text = defaultSuggestionStyle;
    FocusScope.of(context).unfocus();
    _save(suggestionPolicyOf(personal).copyWith(style: own));
  }

  /// Bridge ids by the network the app shows; both are saved.
  Map<String, Set<String>> _networks(SuggestionPolicy policy) {
    final rooms = personal.client.rooms;
    final classifier = ConversationClassifier(rooms);
    final groups = <String, Set<String>>{};
    final known = <String>{};
    void add(String network, String raw) {
      known.add(raw);
      (groups[network] ??= {network}).add(raw);
    }

    for (final room in rooms) {
      if (room.isSpace || PersonalPrivacy.isJournal(room)) continue;
      final raw = PersonalClient.networkOf(room);
      if (raw == 'unknown' || known.contains(raw)) continue;
      add(canonicalNetwork(raw) ?? classifier.classify(room).network, raw);
    }
    for (final raw in policy.networksOff) {
      if (!known.contains(raw) && !groups.containsKey(raw)) {
        add(canonicalNetwork(raw) ?? 'other', raw);
      }
    }
    return groups;
  }

  @override
  Widget build(BuildContext context) {
    final type = context.notion.typography;
    final policy = suggestionPolicyOf(personal);
    final editable = canEditSuggestionPolicy(personal);
    final groups = _networks(policy);
    final networks = groups.keys.toList()
      ..sort((a, b) => notionNetworkLabel(a).compareTo(notionNetworkLabel(b)));
    final changes = SyncChanges.of(personal);
    final pending = changes.pending
        .where((change) => change.entity == suggestionPolicyEntity)
        .firstOrNull;
    final conflict = changes.conflicts
        .where((change) => change.entity == suggestionPolicyEntity)
        .firstOrNull;
    final missing =
        personal.workerOnline &&
        !SuggestionService.offeredBy(personal.workerReadiness);
    return NotionSettingsScaffold(
      title: 'Reply suggestions',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          WorkerStatusRow(personal: personal),
          NotionSizeReveal(
            visible: missing,
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: NotionSpace.xs),
              child: NotionCallout(
                icon: Icons.info_outline,
                title: 'Not set up on your server',
                message: 'The background service needs an update or an OpenRouter key before it can suggest replies.',
              ),
            ),
          ),
          NotionSettingsToggle(
            key: const ValueKey('suggestions-enabled'),
            title: 'Suggest replies',
            subtitle: 'Adds "Suggest replies" to the + menu of a chat, also on your watch',
            value: policy.enabled,
            onChanged: editable
                ? (value) => _save(policy.copyWith(enabled: value))
                : null,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: NotionSpace.xs),
            child: Text(
              'Nothing leaves this device until you ask. Then up to '
              '${SuggestionLimits.maxMessages} recent messages of that chat go '
              'encrypted to your own server, and from there to an AI provider '
              'through OpenRouter. Only providers that keep no data are used. '
              'Chats with disappearing messages and view-once media are never '
              'included.\n\n'
              'A suggestion only fills the message field. It is never sent by '
              'itself.',
              style: type.calloutMuted,
            ),
          ),
          const NotionSectionHeader(title: 'How to write'),
          ListenableBuilder(
            listenable: _style,
            builder: (context, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                NotionTextField(
                  key: const ValueKey('suggestions-style'),
                  label: 'Your instruction',
                  controller: _style,
                  enabled: editable && policy.enabled,
                  minLines: 4,
                  maxLines: 12,
                  keyboardType: TextInputType.multiline,
                  helper:
                      '${_style.text.trim().length} of '
                      '${SuggestionLimits.maxStyleChars} characters',
                  error: _tooLong
                      ? 'Too long: at most ${SuggestionLimits.maxStyleChars} characters'
                      : null,
                ),
                const SizedBox(height: NotionSpace.xs),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: NotionSpace.xs,
                  runSpacing: NotionSpace.xs,
                  children: [
                    NotionButton.ghost(
                      label: 'Reset to default',
                      onPressed:
                          editable &&
                              policy.enabled &&
                              _style.text.trim() != defaultSuggestionStyle
                          ? () => _style.text = defaultSuggestionStyle
                          : null,
                    ),
                    NotionButton.primary(
                      label: 'Save',
                      onPressed:
                          editable && policy.enabled && _edited && !_tooLong
                          ? _saveStyle
                          : null,
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (networks.isNotEmpty) ...[
            const NotionSectionHeader(title: 'Networks'),
            for (final network in networks)
              NotionSettingsToggle(
                key: ValueKey('suggestions-network-$network'),
                title: notionNetworkLabel(network),
                value: !groups[network]!.any(policy.networksOff.contains),
                onChanged: editable && policy.enabled
                    ? (value) => _save(
                        policy.copyWith(
                          networksOff: value
                              ? policy.networksOff.difference(groups[network]!)
                              : policy.networksOff.union(groups[network]!),
                        ),
                      )
                    : null,
              ),
          ],
          NotionSizeReveal(
            visible: pending != null,
            child: pending == null
                ? const SizedBox.shrink()
                : SyncPendingRow(
                    personal: personal,
                    change: pending,
                    run: _run,
                    title: 'Your latest change',
                  ),
          ),
          NotionSizeReveal(
            visible: conflict != null,
            child: conflict == null
                ? const SizedBox.shrink()
                : SyncConflictTile(
                    personal: personal,
                    conflict: conflict,
                    run: _run,
                    title: 'Changed on another device too',
                  ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: NotionSpace.sm),
            child: Text(
              'Turn a single chat off in its Visibility & notifications settings.',
              style: type.footnoteMuted,
            ),
          ),
        ],
      ),
    );
  }
}
