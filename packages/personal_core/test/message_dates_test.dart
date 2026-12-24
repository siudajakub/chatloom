// SPDX-License-Identifier: AGPL-3.0-or-later
// Fictional sentences only.
import 'package:personal_core/personal_core.dart';
import 'package:test/test.dart';

/// Tuesday 22 December 2026, 10:00 local; the moment messages are sent and
/// read unless a case says otherwise.
final _sent = DateTime(2026, 12, 22, 10);

String _stamp(DateTime at) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${at.year}-${two(at.month)}-${two(at.day)} '
      '${two(at.hour)}:${two(at.minute)}';
}

String? _found(String text, {DateTime? sentAt, DateTime? now}) {
  final sent = sentAt ?? _sent;
  final date = findMessageDate(text, sentAt: sent, now: now ?? sent);
  return date == null ? null : _stamp(date.at);
}

const _dates = {
  // Days.
  'Wyślę to jutro': '2026-12-23 09:00',
  'I will send it tomorrow': '2026-12-23 09:00',
  'Oddzwonię pojutrze': '2026-12-24 09:00',
  "I'll call the day after tomorrow": '2026-12-24 09:00',
  'Zadzwonię do jutra': '2026-12-23 09:00',
  'Wyślę dziś wieczorem': '2026-12-22 18:00',
  'Wieczorem podeślę zdjęcia': '2026-12-22 18:00',
  "I'll send it tonight": '2026-12-22 18:00',
  "I'll do it this evening": '2026-12-22 18:00',
  "I'll check this afternoon": '2026-12-22 15:00',
  'Jutro rano zadzwonię': '2026-12-23 09:00',
  'Jutro po południu zadzwonię': '2026-12-23 15:00',
  'Jutro wieczorem zadzwonię': '2026-12-23 18:00',
  "I'll call tomorrow morning": '2026-12-23 09:00',
  "I'll call tomorrow afternoon": '2026-12-23 15:00',
  "I'll call on Friday evening": '2026-12-25 18:00',
  // Weekdays.
  'W piątek podeślę umowę': '2026-12-25 09:00',
  'w piatek podesle umowe': '2026-12-25 09:00',
  'We wtorek oddzwonię': '2026-12-29 09:00',
  'Zrobię to na środę': '2026-12-23 09:00',
  'W niedzielę zadzwonię': '2026-12-27 09:00',
  'W ten czwartek wpadnę': '2026-12-24 09:00',
  'Call me on Friday': '2026-12-25 09:00',
  "I'll send it Friday": '2026-12-25 09:00',
  "I'll send it on Tuesday": '2026-12-29 09:00',
  'Podeślij to do piątku': '2026-12-25 09:00',
  'Please send it by Friday': '2026-12-25 09:00',
  'Piątek o 15 pasuje?': '2026-12-25 15:00',
  'Zadzwonię w pt o 15': '2026-12-25 15:00',
  'Wyślę w pon. rano': '2026-12-28 09:00',
  'Piątek 25.12 o 19 u nas': '2026-12-25 19:00',
  'Dinner Friday, 25 December at 7 pm': '2026-12-25 19:00',
  // Relative.
  'Zadzwonię za 2 godziny': '2026-12-22 12:00',
  'Zadzwonię za dwie godziny': '2026-12-22 12:00',
  'Oddzwonię za godzinę': '2026-12-22 11:00',
  'Będę za pół godziny': '2026-12-22 10:30',
  'Dam znać za 45 minut': '2026-12-22 10:45',
  'Wyślę za tydzień': '2026-12-29 09:00',
  'Dam znać za 3 dni': '2026-12-25 09:00',
  "I'll reply in 3 days": '2026-12-25 09:00',
  "I'll call you in an hour": '2026-12-22 11:00',
  "I'll check in 2 weeks": '2027-01-05 09:00',
  "I'll call in half an hour": '2026-12-22 10:30',
  'Dam znać za 3 dni o 15': '2026-12-25 15:00',
  // Calendar dates.
  'Wyślę 28 grudnia': '2026-12-28 09:00',
  'Wyślę to 28.12': '2026-12-28 09:00',
  'Wyślę do 28.12.': '2026-12-28 09:00',
  'Wyślę do 30.12.2026': '2026-12-30 09:00',
  "I'll send it on 28 December": '2026-12-28 09:00',
  "I'll send it on December 28th": '2026-12-28 09:00',
  "I'll send it by the 28th of December": '2026-12-28 09:00',
  'Zapłacę 5 stycznia': '2027-01-05 09:00',
  'Zapłacę do 5.01': '2027-01-05 09:00',
  'W poniedziałek 28.12 o 12:30 podpisanie': '2026-12-28 12:30',
  // Clock times.
  'Zadzwoń o 15': '2026-12-22 15:00',
  'Zadzwoń o 15:30': '2026-12-22 15:30',
  'Zadzwoń o 15.30': '2026-12-22 15:30',
  'Spotkanie o godz. 15:30': '2026-12-22 15:30',
  'Spotkajmy się o siedemnastej': '2026-12-22 17:00',
  'Mecz jutro o dwudziestej pierwszej': '2026-12-23 21:00',
  'Jutro o 8 mam pociąg': '2026-12-23 08:00',
  'Jutro o 8 wieczorem': '2026-12-23 20:00',
  'Jutro o 3 po południu': '2026-12-23 15:00',
  'Jutro 15:30 pasuje?': '2026-12-23 15:30',
  'W piątek, 9:30 w biurze': '2026-12-25 09:30',
  'Jutro w południe': '2026-12-23 12:00',
  'Podeślij do 17:00': '2026-12-22 17:00',
  'Call me at 3 pm': '2026-12-22 15:00',
  'Call me at 3 p.m. please': '2026-12-22 15:00',
  'Call me Friday at 3': '2026-12-25 15:00',
  'Tomorrow at 10:15 works': '2026-12-23 10:15',
  'Tomorrow 3pm?': '2026-12-23 15:00',
  'Send it by 5 pm': '2026-12-22 17:00',
  'Dinner tonight at 8': '2026-12-22 20:00',
  'Lunch at noon tomorrow': '2026-12-23 12:00',
  '15:30 jutro?': '2026-12-23 15:30',
  // Weeks.
  'Odezwę się w przyszłym tygodniu': '2026-12-28 09:00',
  "I'll check next week": '2026-12-28 09:00',
  // Around other text.
  'Nie ma sprawy, wyślę jutro': '2026-12-23 09:00',
  'Nie zapomnij jutro zadzwonić': '2026-12-23 09:00',
  "Don't forget to call me tomorrow": '2026-12-23 09:00',
  "Got it, I'll send the files tomorrow": '2026-12-23 09:00',
  'Wyślę ci to jutro mailem': '2026-12-23 09:00',
  'No to jutro o 15': '2026-12-23 15:00',
  'Byłem u nich. Jutro zadzwonię.': '2026-12-23 09:00',
  'Wygrali 3:1! Jutro zadzwonię': '2026-12-23 09:00',
  'Wersja v2.12 gotowa, jutro wyślę': '2026-12-23 09:00',
  'Jutro oddam ci 15 zł': '2026-12-23 09:00',
  '"Wracam w piątek" - jutro mu odpiszę': '2026-12-23 09:00',
  '> w piątek o 15?\nJutro zadzwonię': '2026-12-23 09:00',
  'Jutro wyślę https://example.invalid/2026/12/28': '2026-12-23 09:00',
};

const _refusals = [
  // No date, or none that is certain.
  '',
  'Dzięki, super!',
  'Zadzwonię później',
  'Odezwę się po świętach',
  'Kiedyś zadzwonię',
  "I'll do it soon",
  'Wyślę dzisiaj',
  "I'll send it today",
  'Zadzwonię rano',
  'Wyślę w grudniu',
  'Wpadnę w weekend',
  'Może jutro zadzwonię',
  "Maybe I'll call tomorrow",
  'Jeśli jutro nie pada, zadzwonię',
  'Wyślę jutro, o ile zdążę',
  'Wyślę dziś rano',
  // Two dates, a range, an alternative.
  'W piątek albo w sobotę',
  'Piątek albo sobota',
  'Dziś nie, jutro zadzwonię, w piątek wyślę',
  'Jutro lub pojutrze zadzwonię',
  'Friday or Saturday works',
  'Jutro o 15 lub 16',
  'Jutro o 15 czy 16?',
  'Tomorrow between 3 and 5 pm',
  'Tomorrow 3 to 5 pm',
  'Jutro 10-12',
  'Jutro 15:00-16:00',
  'Jutro 15:00 – 16:00',
  'Jutro od 15 do 17',
  '27-28 grudnia wyjazd',
  '27 i 28 grudnia wyjazd',
  'Urlop od 28 grudnia do 2 stycznia',
  'Wyjazd 28.12-30.12',
  'Jutro o 15. Spotkanie o 17.',
  'Zadzwonię za dzień lub dwa',
  'Zadzwonię za 2-3 dni',
  'Od jutra mam urlop',
  "I'm away until Friday",
  // Vague times beside a day never fall back to the morning.
  'Zadzwonię jutro po 15',
  'Zadzwonię jutro około 15',
  'Jutro ok. 15',
  'Jutro 15 pasuje?',
  'Call me tomorrow around 3 pm',
  'Zadzwonię jutro o wpół do ósmej',
  'Jutro o 3',
  'Jutro 9.30 pasuje',
  'Dinner tomorrow at 8',
  'Tomorrow night',
  // Past and habit.
  'W piątek byłem u lekarza',
  'Zaczęło się o 15',
  'Przyjechali jutro o 15',
  'Last Friday was fun',
  'Wczoraj o 15 dzwonili',
  'Wysłałeś to w piątek o 15?',
  'We called them on Friday at 3',
  'Trening co piątek o 18',
  'Every Friday at 3 pm',
  'Zawsze w piątek o 15',
  'W środy mam basen',
  'We meet on Fridays at 3 pm',
  'W zeszły piątek o 15',
  'W przyszły piątek zadzwonię',
  "I'll call next Friday",
  // Numbers that are no date and no time.
  'Kosztuje 15.30 zł',
  'Kosztuje 28.12',
  r'It is $15 at 20% off',
  'Wydanie v2.12 jest gotowe',
  'Python 3.12 jest szybszy',
  'Wygrali 3:1',
  'Zadzwoń pod 600-123-456',
  'Call +48 600 123 456',
  'Chodzi o 15 osób',
  'Rozmawiali o 28 grudnia',
  'Chodzi o 15 grudnia',
  'Otwarte 24/7',
  'Mieszkam na ul. 3 maja 12',
  'Czas 1:02:03',
  'Termin 2026-12-28 o 15:00',
  'Czwartek 25.12 o 19',
  "It's 3 pm already",
  'Nagranie 12:30',
  'I may 5 times try',
  'Za godzinę pracy płacę 50 zł',
  '31.02 to nie data',
  // Refusals and cancellations.
  'Nie dzwoń jutro',
  "Don't call me tomorrow",
  "I can't make it tomorrow at 3 pm",
  'Jutro o 15 nie ma mnie w domu',
  'Spotkanie w piątek o 15 odwołane',
  'The call on Friday at 3 pm is cancelled',
  // Not the writer's words.
  '> Zadzwonię jutro o 15',
  'Napisał: „zadzwonię jutro o 15”',
  '`jutro o 15`',
  'https://example.invalid/jutro?t=15:30',
];

void main() {
  group('finds one certain date', () {
    for (final MapEntry(key: text, value: at) in _dates.entries) {
      test(text, () => expect(_found(text), at));
    }
  });

  group('refuses', () {
    for (final text in _refusals) {
      test(text.isEmpty ? '(empty)' : text, () => expect(_found(text), isNull));
    }
    test('a very long text', () {
      expect(_found('Jutro o 15. ${'bla ' * 300}'), isNull);
    });
  });

  group('calendar', () {
    test('a clock time that has passed names nothing', () {
      expect(_found('Zadzwoń o 9'), isNull);
      expect(
        _found('Zadzwoń o 15', sentAt: DateTime(2026, 12, 22, 16)),
        isNull,
      );
    });
    test('the weekday of the message is next week', () {
      expect(
        _found('W piątek o 15', sentAt: DateTime(2026, 12, 25, 10)),
        '2027-01-01 15:00',
      );
    });
    test('31 December', () {
      final sent = DateTime(2026, 12, 31, 20);
      expect(_found('Zadzwonię jutro', sentAt: sent), '2027-01-01 09:00');
      expect(_found('Zadzwonię pojutrze', sentAt: sent), '2027-01-02 09:00');
      expect(_found('Wyślę 2 stycznia', sentAt: sent), '2027-01-02 09:00');
      expect(_found('Wyślę za tydzień', sentAt: sent), '2027-01-07 09:00');
    });
    test('a past date without a year is next year only when near', () {
      expect(_found('Wyślę 10 marca'), isNull);
      expect(_found('Wyślę 1.02'), isNull);
      expect(_found('Zapłacę do 1.02'), '2027-02-01 09:00');
    });
    test('29 February', () {
      expect(
        _found('Wyślę 29 lutego', sentAt: DateTime(2028, 2, 20, 10)),
        '2028-02-29 09:00',
      );
      expect(
        _found('Wyślę 29 lutego', sentAt: DateTime(2027, 2, 20, 10)),
        isNull,
      );
    });
    test('clock changes keep the wall clock', () {
      // Europe: 28 March and 31 October 2027; true in every time zone.
      expect(
        _found('Zadzwonię jutro', sentAt: DateTime(2027, 3, 27, 12)),
        '2027-03-28 09:00',
      );
      expect(
        _found('W poniedziałek o 15', sentAt: DateTime(2027, 3, 27, 12)),
        '2027-03-29 15:00',
      );
      expect(
        _found('Zadzwonię jutro', sentAt: DateTime(2027, 10, 30, 12)),
        '2027-10-31 09:00',
      );
      expect(
        _found('Wyślę za tydzień', sentAt: DateTime(2027, 10, 30, 12)),
        '2027-11-06 09:00',
      );
    });
    test('after midnight "tomorrow" is ambiguous', () {
      expect(
        _found('Zadzwonię jutro', sentAt: DateTime(2026, 12, 22, 0, 30)),
        isNull,
      );
    });
    test('is read from when it was sent, not from now', () {
      const text = 'Zadzwonię jutro';
      expect(_found(text, now: DateTime(2026, 12, 23, 8)), '2026-12-23 09:00');
      expect(_found(text, now: DateTime(2026, 12, 24, 10)), isNull);
      expect(
        _found('Zadzwonię w piątek', now: DateTime(2026, 12, 24, 10)),
        '2026-12-25 09:00',
      );
    });
  });

  test('reports the range, appointments and deadlines', () {
    const text = 'Hej, zadzwoń w piątek o 15 do mnie';
    final date = findMessageDate(text, sentAt: _sent, now: _sent)!;
    expect(text.substring(date.start, date.end), 'w piątek o 15');
    expect(date.exactTime, isTrue);
    expect(date.deadline, isFalse);
    final due = findMessageDate('Otwarte do 21:00', sentAt: _sent, now: _sent)!;
    expect(due.deadline, isTrue);
    expect(
      findMessageDate('Wyślę jutro', sentAt: _sent, now: _sent)!.exactTime,
      isFalse,
    );
  });

  group('cues', () {
    MessageDateHint hint(String text) => readMessageDate(text, sentAt: _sent)!;
    const promises = [
      'Wyślę to jutro',
      'Dam znać w piątek',
      'Oddzwonię jutro',
      "I'll send it tomorrow",
      "I'll definitely call tomorrow",
      'I will let you know on Friday',
      "I'm going to pay on Friday",
    ];
    const requests = [
      'Zadzwoń jutro',
      'Podeślij to do piątku',
      'Daj znać jutro',
      'Nie zapomnij jutro zadzwonić',
      'Czy możesz jutro zadzwonić',
      'Możesz jutro zadzwonić?',
      'Can you call me tomorrow?',
      "Don't forget to call tomorrow",
      'Please send it by Friday',
      'Let me know by Friday',
      'Call me on Friday',
      'Send the file by Friday',
    ];
    const neither = [
      'Do zobaczenia jutro',
      'See you tomorrow',
      "I'll be in the office tomorrow",
      "I'll see you tomorrow",
      'Jutro możesz spać dłużej',
      'He will call me on Friday',
      'Book club on Friday',
      'Jutro mamy wolne',
      'Zadzwoń do mnie. Jutro mam wolne.',
    ];
    for (final text in promises) {
      test('promise: $text', () {
        expect(hint(text).promise, isTrue);
        expect(hint(text).request, isFalse);
      });
    }
    for (final text in requests) {
      test('request: $text', () {
        expect(hint(text).request, isTrue);
        expect(hint(text).promise, isFalse);
      });
    }
    for (final text in neither) {
      test('neither: $text', () {
        expect(hint(text).promise, isFalse);
        expect(hint(text).request, isFalse);
      });
    }
  });

  group('reminder time', () {
    MessageDate date(DateTime at, {bool exact = true}) =>
        MessageDate(at: at, exactTime: exact, start: 0, end: 0);
    test('an hour before an appointment, 15 minutes when that is close', () {
      expect(
        reminderTimeFor(date(DateTime(2026, 12, 25, 15)), _sent),
        DateTime(2026, 12, 25, 14),
      );
      expect(
        reminderTimeFor(date(DateTime(2026, 12, 22, 11, 30)), _sent),
        DateTime(2026, 12, 22, 10, 30),
      );
      expect(
        reminderTimeFor(date(DateTime(2026, 12, 22, 11)), _sent),
        DateTime(2026, 12, 22, 10, 45),
      );
    });
    test('a day without a time is reminded at its morning', () {
      final at = DateTime(2026, 12, 25, 9);
      expect(reminderTimeFor(date(at, exact: false), _sent), at);
    });
    test('only from 30 minutes to 60 days ahead', () {
      expect(
        reminderTimeFor(date(DateTime(2026, 12, 22, 10, 29)), _sent),
        isNull,
      );
      expect(reminderTimeFor(date(DateTime(2026, 12, 21)), _sent), isNull);
      expect(reminderTimeFor(date(DateTime(2027, 3)), _sent), isNull);
    });
  });
}
