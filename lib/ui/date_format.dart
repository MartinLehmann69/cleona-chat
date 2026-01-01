import 'package:cleona/core/i18n/app_locale.dart';

bool _isSameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

String _hhmm(DateTime dt) =>
    '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

String _weekday(AppLocale locale, int weekday) =>
    locale.get('weekday_$weekday');

String _weekdayShort(AppLocale locale, int weekday) =>
    locale.get('weekday_short_$weekday');

/// The month name as it stands inside a date after the day number
/// (`month_in_date_N`): genitive where the language declines it (pl "9
/// lipca", ru "9 июля"), lower case where the language writes it so (hu
/// "július 9.", fr "9 juillet"). Not for standalone month headings.
String monthInDate(AppLocale locale, int month) =>
    locale.get('month_in_date_$month');

/// Label for a date separator in the chat message list.
/// Today → "Heute", Yesterday → "Gestern", this week → weekday name,
/// this year → `date_day_month` ("9. Juli"), older → `calendar_date_medium`
/// ("9. Juli 2025").
String formatDateSeparator(DateTime dt, AppLocale locale) {
  final now = DateTime.now();
  if (_isSameDay(dt, now)) return locale.get('date_today');

  final yesterday = now.subtract(const Duration(days: 1));
  if (_isSameDay(dt, yesterday)) return locale.get('date_yesterday');

  final daysAgo = DateTime(now.year, now.month, now.day)
      .difference(DateTime(dt.year, dt.month, dt.day))
      .inDays;
  if (daysAgo >= 2 && daysAgo <= 6) return _weekday(locale, dt.weekday);

  // Field order comes from the locale's pattern, never from the code:
  // de "9. Juli", en "July 9", hu "Július 9.", ja "7月9日" (S436 B-6).
  final fields = {
    'day': '${dt.day}',
    'month': monthInDate(locale, dt.month),
    'm': '${dt.month}',
  };
  if (dt.year == now.year) return locale.tr('date_day_month', fields);
  return locale.tr('calendar_date_medium', {...fields, 'year': '${dt.year}'});
}

/// Day and month in digits, without the year, in the locale's order
/// (`calendar_date_short`): de "9.7.", en "7/9", ja "7月9日".
String formatDayMonthNumeric(DateTime dt, AppLocale locale) =>
    locale.tr('calendar_date_short', {'day': '${dt.day}', 'm': '${dt.month}'});

/// Full date in digits in the locale's order (`archive_date_pattern`, day
/// and month two digits, year four): de "09.07.2025", en "07/09/2025",
/// sv "2025-07-09".
String formatDateNumeric(DateTime dt, AppLocale locale) =>
    locale.tr('archive_date_pattern', {
      'd': dt.day.toString().padLeft(2, '0'),
      'm': dt.month.toString().padLeft(2, '0'),
      'y': dt.year.toString().padLeft(4, '0'),
    });

/// Clock time "14:30" (24 h, as everywhere else in the app).
String formatHourMinute(DateTime dt) => _hhmm(dt);

/// Full date and clock time in the locale's order (`date_time_pattern`):
/// de "23.12.2026 15:07", en "12/23/2026 15:07".
String formatDateTimeNumeric(DateTime dt, AppLocale locale) =>
    locale.tr('date_time_pattern',
        {'date': formatDateNumeric(dt, locale), 'time': _hhmm(dt)});

/// Time under a chat bubble (S436 B-5, owner S437 E-6 "4 b"): a message of
/// today shows only "07:47"; any other day — yesterday included — shows the
/// date before the time ("20.11. 07:47", en "11/20 07:47"), with the year
/// when it is not this year ("20.11.2025 07:47"). Field order of the date
/// and the order of date and time come from the language
/// (`calendar_date_short` / `archive_date_pattern`, `date_time_pattern`).
/// [now] is for tests.
String formatBubbleTime(DateTime dt, AppLocale locale, {DateTime? now}) {
  final today = now ?? DateTime.now();
  if (_isSameDay(dt, today)) return _hhmm(dt);
  return locale.tr('date_time_pattern', {
    'date': dt.year == today.year
        ? formatDayMonthNumeric(dt, locale)
        : formatDateNumeric(dt, locale),
    'time': _hhmm(dt),
  });
}

/// Age of a past moment for a status line ("Last sync: 5 min ago"):
/// under a minute `relative_just_now`, under an hour minutes, under a day
/// hours (`relative_time_ago` around `unit_minutes_short` /
/// `unit_hours_short`), after that the full date ([formatDateNumeric], as
/// before) and the time. [now] is for tests.
String formatRelativePast(DateTime dt, AppLocale locale, {DateTime? now}) {
  final current = now ?? DateTime.now();
  final diff = current.difference(dt);
  if (diff.inMinutes < 1) return locale.get('relative_just_now');
  if (diff.inMinutes < 60) {
    return locale.tr('relative_time_ago', {
      't': locale.tr('unit_minutes_short', {'count': '${diff.inMinutes}'}),
    });
  }
  if (diff.inHours < 24) {
    return locale.tr('relative_time_ago', {
      't': locale.tr('unit_hours_short', {'count': '${diff.inHours}'}),
    });
  }
  return locale.tr('date_time_pattern',
      {'date': formatDateNumeric(dt, locale), 'time': _hhmm(dt)});
}

/// Compact timestamp for the conversation list.
/// Today → "14:30", Yesterday → "Gestern", 2-6 days → "Mo",
/// this year → [formatDayMonthNumeric], older → [formatDateNumeric].
String formatConversationTime(DateTime dt, AppLocale locale) {
  final now = DateTime.now();
  if (_isSameDay(dt, now)) return _hhmm(dt);

  final yesterday = now.subtract(const Duration(days: 1));
  if (_isSameDay(dt, yesterday)) return locale.get('date_yesterday');

  final daysAgo = DateTime(now.year, now.month, now.day)
      .difference(DateTime(dt.year, dt.month, dt.day))
      .inDays;
  if (daysAgo >= 2 && daysAgo <= 6) return _weekdayShort(locale, dt.weekday);

  if (dt.year == now.year) return formatDayMonthNumeric(dt, locale);
  return formatDateNumeric(dt, locale);
}

/// Whether two messages need a date separator between them.
bool needsDateSeparator(DateTime? prev, DateTime current) =>
    prev == null || !_isSameDay(prev, current);
