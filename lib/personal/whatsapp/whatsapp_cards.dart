// SPDX-License-Identifier: AGPL-3.0-or-later
import 'package:flutter/foundation.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' show parseFragment;
import 'package:matrix/matrix.dart';
import 'package:personal_core/personal_core.dart';

import '../untrusted_text.dart';

/// Bigger messages are never an event or an invite of the bridge.
const _maxHtml = 64 * 1024;
const _maxDepth = 40;

/// Plain text of [node]: line breaks and paragraphs kept, markup dropped.
String _textOf(dom.Node node, [int depth = 0]) {
  if (depth > _maxDepth) return '';
  if (node is dom.Text) return node.data;
  if (node is! dom.Element && node is! dom.DocumentFragment) return '';
  final tag = node is dom.Element ? node.localName : null;
  if (tag == 'br') return '\n';
  final inner = [
    for (final child in node.nodes) _textOf(child, depth + 1),
  ].join();
  return switch (tag) {
    'p' || 'div' || 'blockquote' || 'pre' || 'ul' || 'ol' => '\n$inner\n',
    'li' => '\n• $inner',
    _ => inner,
  };
}

DateTime? _time(dom.Element? element) {
  final value = element?.attributes['datetime'];
  if (value == null || value.length > 40) return null;
  final time = DateTime.tryParse(value);
  return time == null || time.year < 2000 || time.year > 2100
      ? null
      : time.toLocal();
}

/// A WhatsApp event message. The bridge has no machine-readable copy of it,
/// so this reads the bridge's own fixed layout (mautrix-whatsapp
/// `eventMessageTemplate`) and gives up on anything else: the message then
/// stays the text the bridge wrote.
@immutable
class WhatsAppEventCard {
  const WhatsAppEventCard({
    required this.title,
    required this.start,
    this.end,
    this.location,
    this.description,
    this.joinLink,
    this.canceled = false,
  });

  final String title;

  /// In the device's time zone.
  final DateTime start;
  final DateTime? end;
  final String? location;
  final String? description;

  /// A checked `http(s)` address; opened only on a tap.
  final String? joinLink;
  final bool canceled;

  static const _canceled = '(Canceled)';
  static const _location = 'Location: ';
  static const _join = 'Join link: ';

  static WhatsAppEventCard? of(Event event) =>
      event.messageType == MessageTypes.Text
      ? parse(event.content['formatted_body'])
      : null;

  static WhatsAppEventCard? parse(Object? html) {
    if (html is! String ||
        html.length > _maxHtml ||
        !html.trimLeft().startsWith('<h4>')) {
      return null;
    }
    final nodes = parseFragment(html).nodes
        .where((node) => node is! dom.Text || node.data.trim().isNotEmpty)
        .toList();
    if (nodes.length < 2) return null;
    final heading = nodes[0], times = nodes[1];
    if (heading is! dom.Element ||
        heading.localName != 'h4' ||
        times is! dom.Element ||
        times.localName != 'p' ||
        !times.text.trimLeft().startsWith('Start time:')) {
      return null;
    }
    final mark = heading.children.lastOrNull;
    var canceled = false;
    if (mark != null &&
        mark.localName == 'span' &&
        mark.text.trim() == _canceled) {
      canceled = true;
      mark.remove();
    }
    final title = plainLine(_textOf(heading));
    final marks = times.querySelectorAll('time');
    final start = _time(marks.firstOrNull);
    if (title == null || start == null) return null;
    final end = marks.length > 1 ? _time(marks[1]) : null;

    final rest = nodes.sublist(2);
    String? location;
    if (rest.firstOrNull case final dom.Element first
        when first.localName == 'p' && first.text.startsWith(_location)) {
      location = plainLine(first.text.substring(_location.length));
      rest.removeAt(0);
    }
    String? joinLink;
    if (rest.lastOrNull case final dom.Element last
        when last.localName == 'p' && last.text.startsWith(_join)) {
      final href = last.querySelector('a')?.attributes['href'];
      if (href != null && WhatsAppUrlAction.isValidUrl(href)) {
        joinLink = href;
        rest.removeLast();
      }
    }
    return WhatsAppEventCard(
      title: title,
      start: start,
      end: end != null && end.isAfter(start) ? end : null,
      location: location,
      description: plainParagraphs(rest.map(_textOf).join()),
      joinLink: joinLink,
      canceled: canceled,
    );
  }

  @override
  String toString() => 'WhatsAppEventCard(redacted)';
}

/// An invite to a WhatsApp group, with the bridge's own way to accept it
/// (mautrix-whatsapp: a reply to the invite with `<prefix> accept`).
@immutable
class WhatsAppGroupInvite {
  const WhatsAppGroupInvite({
    required this.groupName,
    required this.community,
    this.caption,
    this.expires,
    this.acceptCommand,
  });

  /// Null when the invite does not name the group.
  final String? groupName;
  final bool community;

  /// What the sender wrote with the invite.
  final String? caption;

  /// In the device's time zone; null when the invite does not say.
  final DateTime? expires;

  /// The reply that accepts it, read from the bridge's instructions (its
  /// command prefix is a setting). Null when the bridge says it cannot.
  final String? acceptCommand;

  bool expiredAt(DateTime now) => expires != null && !expires!.isAfter(now);

  static const contentKey = 'fi.mau.whatsapp.invite';
  static final _instructions = RegExp(
    r'<code>(![A-Za-z0-9_-]{1,16}) accept</code> to accept the invite\.\s*$',
  );

  static WhatsAppGroupInvite? of(Event event) =>
      event.messageType == MessageTypes.Text ? parse(event.content) : null;

  static WhatsAppGroupInvite? parse(Map<String, Object?> content) {
    final meta = content[contentKey];
    final html = content['formatted_body'];
    if (meta is! Map || html is! String || html.length > _maxHtml) return null;
    final rule = html.lastIndexOf(RegExp('<hr ?/?>'));
    if (rule < 0) return null;
    final prefix = _instructions.firstMatch(html.substring(rule))?[1];
    final raw = meta['expiration'];
    final seconds = raw is int
        ? raw
        : raw is String && raw.length <= 12
        ? int.tryParse(raw)
        : null;
    return WhatsAppGroupInvite(
      groupName: plainLine(meta['group_name']),
      community: meta['is_parent_group'] == true,
      caption: plainParagraphs(_textOf(parseFragment(html.substring(0, rule)))),
      // Up to the year 2100, so a bad number never throws.
      expires: seconds != null && seconds > 0 && seconds < 4102444800
          ? DateTime.fromMillisecondsSinceEpoch(seconds * 1000)
          : null,
      acceptCommand: prefix == null ? null : '$prefix accept',
    );
  }

  @override
  String toString() => 'WhatsAppGroupInvite(redacted)';
}
