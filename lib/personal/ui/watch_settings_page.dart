// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/config/setting_keys.dart';
import 'package:chatloom/personal/message_notification.dart'
    show personalAppLockConfigured;
import 'package:chatloom/personal/ui/notion_settings_body.dart';
import 'package:chatloom/personal/ui/person_sheets.dart'
    show showPersonTextDialog;
import 'package:chatloom/personal/wear/watch_bridge.dart';
import 'package:chatloom/personal/wear/watch_settings.dart';
import 'package:chatloom/personal/wear/watch_transport.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/widgets/settings_switch_list_tile.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Settings › Watch: ChatLoom on a Wear OS watch, through this phone.
class WatchSettingsPage extends StatefulWidget {
  const WatchSettingsPage({super.key, this.watches, this.appLockSet});

  /// Test seams for the platform lookups.
  @visibleForTesting
  final Future<List<WatchNode>?> Function()? watches;
  @visibleForTesting
  final Future<bool> Function()? appLockSet;

  @override
  State<WatchSettingsPage> createState() => _WatchSettingsPageState();
}

class _WatchSettingsPageState extends State<WatchSettingsPage> {
  List<WatchNode>? _watches;
  bool _loaded = false;
  bool _locked = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final (watches, locked) = await (
      (widget.watches ?? WatchBridge.watches)(),
      (widget.appLockSet ?? personalAppLockConfigured)(),
    ).wait;
    if (!mounted) return;
    setState(() {
      _watches = watches;
      _locked = locked;
      _loaded = true;
    });
  }

  Future<void> _saveReplies(List<String> replies) async {
    try {
      await WatchSettings.setQuickReplies(replies);
      if (mounted) setState(() {});
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not save this setting. Try again.'),
        ),
      );
    }
  }

  /// Edits the reply at [index], or adds one.
  Future<void> _edit([int? index]) async {
    final replies = WatchSettings.quickReplies;
    final text = await showPersonTextDialog(
      context,
      title: index == null ? 'New quick reply' : 'Edit quick reply',
      initial: index == null ? '' : replies[index],
      hint: 'Short text to send with one tap',
      confirmLabel: 'Save',
      maxLength: WatchSettings.maxQuickReplyLength,
    );
    if (text == null || text.trim().isEmpty || !mounted) return;
    await _saveReplies([
      ...replies.take(index ?? replies.length),
      text,
      if (index != null) ...replies.skip(index + 1),
    ]);
  }

  /// What the watch shows while the phone's app lock is on.
  static String _lockText(WatchNode watch) => KnownWatches.isSecure(watch.id)
      ? 'Has a screen lock · Shows your chats'
      : 'No screen lock seen · Chats stay hidden';

  @override
  Widget build(BuildContext context) {
    final watches = _watches;
    final replies = WatchSettings.quickReplies;
    final enabled = WatchSettings.enabled;
    return NotionSettingsScaffold(
      title: 'Watch',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsSwitchListTile.adaptive(
            title: 'ChatLoom on the watch',
            subtitle:
                'Read, answer and record voice messages on a Wear OS watch. '
                'Everything goes through this phone, which must be on and '
                'online.',
            setting: AppSettings.personalWatchEnabled,
            onChanged: (_) {
              WatchBridge.settingsChanged();
              setState(() {});
            },
          ),
          if (_locked) ...[
            const SizedBox(height: NotionSpace.xs),
            const NotionCallout(
              icon: Icons.lock_outline,
              title: 'Your app lock also protects the watch',
              message:
                  'Chats appear only on a watch that has its own screen lock. '
                  'Without one the watch shows just the number of unread '
                  'chats.',
            ),
          ],
          const NotionSettingsSection('Your watches'),
          if (!_loaded)
            const NotionListRow(
              leading: Icon(Icons.watch_outlined),
              title: 'Looking for watches…',
            )
          else if (watches == null || watches.isEmpty)
            NotionListRow(
              leading: const Icon(Icons.watch_off_outlined),
              title: 'No watch with ChatLoom',
              subtitle: watches == null
                  ? 'This phone can’t look for watches'
                  : 'Install ChatLoom on the watch paired with this phone',
            )
          else
            for (final watch in watches)
              NotionListRow(
                key: ValueKey('watch-${watch.id}'),
                leading: const Icon(Icons.watch_outlined),
                title: watch.name,
                subtitle: [
                  watch.nearby ? 'Connected' : 'Not connected',
                  if (_locked) _lockText(watch),
                ].join(' · '),
              ),
          const NotionSettingsSection('Quick replies'),
          for (final (index, reply) in replies.indexed)
            NotionListRow(
              key: ValueKey('quick-reply-$reply'),
              title: reply,
              onTap: enabled ? () => _edit(index) : null,
              trailing: NotionIconButton(
                icon: Icons.close,
                label: 'Remove “$reply”',
                onPressed: enabled
                    ? () => _saveReplies([...replies]..removeAt(index))
                    : null,
              ),
            ),
          if (replies.length < WatchSettings.maxQuickReplies)
            NotionListRow(
              key: const ValueKey('quick-reply-add'),
              leading: const Icon(Icons.add),
              title: 'Add a reply',
              onTap: enabled ? _edit : null,
            ),
          if (!listEquals(replies, WatchSettings.defaultQuickReplies))
            NotionListRow(
              key: const ValueKey('quick-reply-reset'),
              leading: const Icon(Icons.restart_alt),
              title: 'Restore the standard replies',
              onTap: enabled
                  ? () => _saveReplies(WatchSettings.defaultQuickReplies)
                  : null,
            ),
        ],
      ),
    );
  }
}
