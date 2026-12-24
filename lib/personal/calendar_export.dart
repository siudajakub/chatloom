// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:convert';
import 'dart:math';

import 'package:chatloom/personal/media/media_store.dart';
import 'package:chatloom/personal/media/open_file.dart';
import 'package:chatloom/utils/platform_infos.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// An event on its way to the system calendar. Text comes from a message,
/// already cleaned and bounded by its parser.
@immutable
class CalendarEntry {
  const CalendarEntry({
    required this.title,
    required this.start,
    this.end,
    this.location,
    this.description,
  });

  final String title;
  final DateTime start;
  final DateTime? end;
  final String? location;
  final String? description;

  /// One iCalendar (RFC 5545) event: UTC times, escaped text, CRLF lines of
  /// at most 75 bytes. A missing end stays missing.
  String toIcs({required String uid, required DateTime now}) {
    final lines = [
      'BEGIN:VCALENDAR',
      'VERSION:2.0',
      'PRODID:-//ChatLoom//EN',
      'BEGIN:VEVENT',
      'UID:$uid',
      'DTSTAMP:${_utc(now)}',
      'DTSTART:${_utc(start)}',
      if (end case final end?) 'DTEND:${_utc(end)}',
      'SUMMARY:${_escape(title)}',
      if (location case final location?) 'LOCATION:${_escape(location)}',
      if (description case final text?) 'DESCRIPTION:${_escape(text)}',
      'END:VEVENT',
      'END:VCALENDAR',
    ];
    return [for (final line in lines) '${_fold(line)}\r\n'].join();
  }

  static String _utc(DateTime time) {
    final utc = time.toUtc();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}${two(utc.month)}'
        '${two(utc.day)}T${two(utc.hour)}${two(utc.minute)}'
        '${two(utc.second)}Z';
  }

  static String _escape(String text) => text
      .replaceAll(r'\', r'\\')
      .replaceAll(';', r'\;')
      .replaceAll(',', r'\,')
      .replaceAll(RegExp(r'\r\n?|\n'), r'\n');

  static String _fold(String line) {
    final result = StringBuffer();
    var used = 0;
    for (final rune in line.runes) {
      final char = String.fromCharCode(rune);
      final size = utf8.encode(char).length;
      if (used + size > 75) {
        result.write('\r\n ');
        used = 1;
      }
      result.write(char);
      used += size;
    }
    return result.toString();
  }
}

/// Lets widget tests show the entry on a Linux host. Null: the platform.
@visibleForTesting
bool? debugCalendarExportSupported;

bool get calendarExportSupported =>
    debugCalendarExportSupported ??
    (PlatformInfos.isAndroid || PlatformInfos.isMacOS);

/// Opens the system calendar with [entry] filled in; the person saves it
/// there, so ChatLoom needs no calendar permission. Android: the calendar
/// app's own "new event" screen; Mac: a short-lived `.ics` copy, like any
/// file opened from a chat. False when no app takes it.
Future<bool> addToSystemCalendar(CalendarEntry entry) async {
  if (PlatformInfos.isAndroid) {
    try {
      return await MediaStore.channel
              .invokeMethod<bool>('insertCalendarEvent', {
                'title': entry.title,
                'start': entry.start.millisecondsSinceEpoch,
                'end': entry.end?.millisecondsSinceEpoch,
                'location': entry.location,
                'description': entry.description,
              }) ==
          true;
    } on MissingPluginException {
      return false;
    }
  }
  if (!PlatformInfos.isMacOS) return false;
  final random = Random.secure();
  final uid = [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
  final copy = await (await OpenedFileCopies.shared()).create(
    utf8.encode(entry.toIcs(uid: uid, now: DateTime.now())),
    'event.ics',
  );
  final opened = await openWithSystemApp(copy.file, 'text/calendar');
  if (!opened) await copy.delete();
  return opened;
}
