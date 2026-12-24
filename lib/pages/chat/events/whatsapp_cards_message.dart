// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';

import 'package:chatloom/personal/calendar_export.dart';
import 'package:chatloom/personal/copy_notice.dart';
import 'package:chatloom/personal/immediate_outbox.dart';
import 'package:chatloom/personal/personal_client.dart';
import 'package:chatloom/personal/reminder_list.dart';
import 'package:chatloom/personal/ui/reminders_page.dart';
import 'package:chatloom/personal/whatsapp/whatsapp_cards.dart';
import 'package:chatloom/ui/notion/notion.dart';
import 'package:chatloom/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:chatloom/utils/url_launcher.dart';
import 'package:flutter/services.dart';
import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

/// "Friday, October 24, 2026 · 18:00".
String _when(BuildContext context, DateTime time) =>
    '${MaterialLocalizations.of(context).formatFullDate(time)} · '
    '${_clock(context, time)}';

String _clock(BuildContext context, DateTime time) =>
    MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(time),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );

void _say(BuildContext context, String text) => ScaffoldMessenger.maybeOf(
  context,
)?.showSnackBar(SnackBar(content: Text(text)));

/// An icon with its text, wrapping, inside a card.
class _CardLine extends StatelessWidget {
  const _CardLine({
    required this.icon,
    required this.text,
    required this.color,
    this.style = NotionType.body,
  });

  final IconData icon;
  final String text;
  final Color color;
  final TextStyle style;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: NotionSpace.xs,
    children: [
      Icon(icon, size: NotionSize.icon, color: color.withValues(alpha: .72)),
      Expanded(
        child: Text(text, style: style.copyWith(color: color)),
      ),
    ],
  );
}

/// Text someone else wrote: links open on a tap, nothing is previewed.
class _CardText extends StatelessWidget {
  const _CardText({
    required this.text,
    required this.textColor,
    required this.linkColor,
  });

  final String text;
  final Color textColor;
  final Color linkColor;

  @override
  Widget build(BuildContext context) => Linkify(
    text: text,
    textScaleFactor: MediaQuery.textScalerOf(context).scale(1),
    style: NotionType.body.copyWith(color: textColor),
    options: const LinkifyOptions(humanize: false),
    linkStyle: NotionType.body.copyWith(
      color: linkColor,
      decoration: TextDecoration.underline,
      decorationColor: linkColor,
    ),
    onOpen: (link) => UrlLauncher(context, link.url).launchUrl(),
  );
}

/// A WhatsApp event: title, local time, place, "Remind me" and "Add to
/// calendar".
class WhatsAppEventMessage extends StatelessWidget {
  const WhatsAppEventMessage({
    super.key,
    required this.event,
    required this.card,
    required this.textColor,
    required this.linkColor,
    this.original,
    this.backgroundColor,
    this.clock = DateTime.now,
    this.addToCalendar = addToSystemCalendar,
  });

  final Event event;

  /// The message itself when [event] shows its latest edit: a reminder opens
  /// the chat there, the edit has no row of its own.
  final Event? original;

  final WhatsAppEventCard card;
  final Color textColor;
  final Color linkColor;
  final Color? backgroundColor;

  /// The message a reminder opens the chat at.
  String get reminderAnchor => (original ?? event).eventId;

  /// Test seams.
  final DateTime Function() clock;
  final Future<bool> Function(CalendarEntry entry) addToCalendar;

  /// An hour before the start, or closer to it when that has passed.
  static DateTime? reminderTime(DateTime start, DateTime now) {
    for (final lead in const [
      Duration(hours: 1),
      Duration(minutes: 15),
      Duration.zero,
    ]) {
      final at = start.subtract(lead);
      if (reminderTimeValid(at, now)) return at;
    }
    return null;
  }

  Future<void> _remind(BuildContext context, DateTime at) async {
    try {
      await requestConversationReminder(
        context,
        PersonalClient.of(event.room.client),
        event.room,
        isCurrent: () => context.mounted,
        anchorEventId: reminderAnchor,
        suggestedAt: at,
      );
    } catch (_) {
      if (!context.mounted) return;
      _say(
        context,
        'The reminder could not be saved. Check private sync and try again.',
      );
    }
  }

  Future<void> _calendar(BuildContext context) async {
    final link = card.joinLink;
    var added = false;
    try {
      added = await addToCalendar(
        CalendarEntry(
          title: card.title,
          start: card.start,
          end: card.end,
          location: card.location,
          description: link == null
              ? card.description
              : [?card.description, 'Join: $link'].join('\n\n'),
        ),
      );
    } catch (error) {
      Logs().w('calendar_export_failed', error.runtimeType.toString());
    }
    if (!added && context.mounted) {
      _say(context, 'No calendar app on this device could open this event.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final end = card.end;
    final sameDay =
        end != null && DateUtils.isSameDay(card.start.toLocal(), end.toLocal());
    final when = end == null
        ? _when(context, card.start)
        : '${_when(context, card.start)} – '
              '${sameDay ? _clock(context, end) : _when(context, end)}';
    final remindAt = card.canceled || !event.status.isSent
        ? null
        : reminderTime(card.start, clock());
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: NotionBubble.mediaMaxWidth),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: NotionSpace.xs,
        children: [
          Text(
            card.title,
            style: NotionType.bodyStrong.copyWith(
              color: textColor,
              decoration: card.canceled ? TextDecoration.lineThrough : null,
            ),
          ),
          if (card.canceled)
            _CardLine(
              icon: Icons.event_busy_outlined,
              text: 'Canceled',
              color: textColor,
              style: NotionType.bodyStrong,
            ),
          _CardLine(icon: Icons.event_outlined, text: when, color: textColor),
          if (card.location case final location?)
            _CardLine(
              icon: Icons.place_outlined,
              text: location,
              color: textColor,
            ),
          if (card.description case final description?)
            _CardText(
              text: description,
              textColor: textColor,
              linkColor: linkColor,
            ),
          if (card.joinLink case final link?)
            NotionWhatsAppActions(
              actions: [NotionMessageUrlAction(label: 'Join link', url: link)],
              textColor: textColor,
              linkColor: linkColor,
              backgroundColor: backgroundColor,
              onOpen: (url) => UrlLauncher(context, url).launchUrl(),
              onCopy: (url) async {
                await Clipboard.setData(ClipboardData(text: url));
                if (context.mounted) {
                  await showCopiedNotice(context, 'Link copied');
                }
              },
            ),
          if (remindAt != null)
            NotionButton.ghost(
              key: const ValueKey('event-remind'),
              label: 'Remind me',
              icon: Icons.alarm_outlined,
              foreground: textColor,
              onPressed: () => _remind(context, remindAt),
            ),
          if (!card.canceled &&
              calendarExportSupported &&
              event.personalMediaExportAllowed)
            NotionButton.ghost(
              key: const ValueKey('event-calendar'),
              label: 'Add to calendar',
              icon: Icons.edit_calendar_outlined,
              foreground: textColor,
              onPressed: () => _calendar(context),
            ),
        ],
      ),
    );
  }
}

/// An invite to a WhatsApp group. "Join" asks first, then replies to the
/// invite with the bridge's own accept command; nothing joins by itself.
class WhatsAppInviteMessage extends StatefulWidget {
  const WhatsAppInviteMessage({
    super.key,
    required this.event,
    required this.invite,
    required this.own,
    required this.textColor,
    required this.linkColor,
    this.original,
    this.clock = DateTime.now,
  });

  final Event event;

  /// The message itself when [event] shows its latest edit; "Join" replies
  /// to it.
  final Event? original;
  final WhatsAppGroupInvite invite;

  /// The bridge refuses invites this account sent.
  final bool own;
  final Color textColor;
  final Color linkColor;
  final DateTime Function() clock;

  @override
  State<WhatsAppInviteMessage> createState() => _WhatsAppInviteMessageState();
}

class _WhatsAppInviteMessageState extends State<WhatsAppInviteMessage> {
  bool _busy = false;
  bool _asked = false;

  String get _name => widget.invite.groupName ?? 'this group';

  Future<void> _join(String command) async {
    final event = widget.event;
    final room = event.room;
    final community = widget.invite.community;
    setState(() => _busy = true);
    try {
      final confirmed = await showNotionConfirmDialog(
        context: context,
        title: 'Join $_name?',
        message:
            'You join this WhatsApp ${community ? 'community' : 'group'} with '
            'your own number, which its members can see.',
        confirmLabel: 'Join',
      );
      if (!confirmed || !mounted) return;
      if (widget.invite.expiredAt(widget.clock())) {
        _say(context, 'This invite has expired.');
        return;
      }
      final personal = PersonalClient.of(room.client);
      final result = await personal.sendImmediate(
        room,
        command,
        replyTo: widget.original ?? event,
        // No draft holds a copy of the command.
        onDurable: (attempt) =>
            unawaited(personal.markImmediateConsumed(attempt.actionId)),
      );
      if (result.state == ImmediateSendState.accepted) {
        await personal.completeImmediate(result.actionId);
      }
      if (!mounted) return;
      if (result.state == ImmediateSendState.failed) {
        _say(context, 'Couldn’t ask WhatsApp to join. Try again.');
        return;
      }
      // Unknown: the message in the chat shows it and offers a retry.
      setState(() => _asked = true);
    } catch (error) {
      Logs().w('whatsapp_invite_failed', error.runtimeType.toString());
      if (mounted) _say(context, 'Couldn’t ask WhatsApp to join. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final invite = widget.invite;
    final color = widget.textColor;
    final expires = invite.expires;
    final expired = invite.expiredAt(widget.clock());
    final command = invite.acceptCommand;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: NotionBubble.mediaMaxWidth),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: NotionSpace.xs,
        children: [
          if (invite.caption case final caption?)
            _CardText(
              text: caption,
              textColor: color,
              linkColor: widget.linkColor,
            ),
          _CardLine(
            icon: Icons.group_add_outlined,
            text: invite.groupName ?? 'A WhatsApp group',
            color: color,
            style: NotionType.bodyStrong,
          ),
          Text(
            [
              invite.community
                  ? 'WhatsApp community invite'
                  : 'WhatsApp group invite',
              if (expired)
                'Expired'
              else if (expires != null)
                'Expires ${_when(context, expires)}',
            ].join(' · '),
            style: NotionType.caption.copyWith(
              color: color.withValues(alpha: .72),
            ),
          ),
          if (command == null)
            Text(
              'Open WhatsApp to accept this invite.',
              style: NotionType.caption.copyWith(color: color),
            )
          else if (_asked)
            Text(
              'Asked WhatsApp to join. Its answer appears in this chat, and '
              'the group in your inbox.',
              style: NotionType.caption.copyWith(color: color),
            )
          else if (!widget.own &&
              !expired &&
              widget.event.status.isSent &&
              widget.event.room.canSendDefaultMessages)
            NotionButton(
              key: const ValueKey('invite-join'),
              label: 'Join',
              icon: Icons.group_add_outlined,
              foreground: color,
              busy: _busy,
              onPressed: () => _join(command),
            ),
        ],
      ),
    );
  }
}
