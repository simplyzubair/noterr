import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

class CalendarEvent {
  const CalendarEvent({
    required this.title,
    required this.start,
    required this.end,
    this.allDay = false,
    this.free = false,
  });

  final String title;

  /// Local times.
  final DateTime start;
  final DateTime end;
  final bool allDay;

  /// The event is marked "free" in the calendar.
  final bool free;

  /// Whether nothing else should be planned at this time.
  bool get blocksTime => !allDay && !free && end.isAfter(start);

  bool isOn(DateTime day) {
    final from = DateTime(day.year, day.month, day.day);
    final to = DateTime(day.year, day.month, day.day + 1);
    return start.isBefore(to) &&
        (end.isAfter(from) || (start == end && !start.isBefore(from)));
  }
}

/// Reads a private iCal link (Google Calendar's "secret address"). Read-only:
/// nothing is ever sent to the calendar.
class CalendarService {
  CalendarService({http.Client? client}) : _client = client ?? http.Client();

  static const _maxBytes = 10 * 1024 * 1024;
  static const _keepFor = Duration(minutes: 15);

  final http.Client _client;
  String? _url;
  DateTime? _loadedAt;
  DateTime? _failedAt;
  List<CalendarEvent> _events = const [];

  /// Events from the last successful load: yesterday to two weeks ahead.
  List<CalendarEvent> get events => _events;

  /// True once the calendar at the current link has been read.
  bool get isLoaded => _loadedAt != null;

  static Uri? parseUrl(String raw) {
    final uri = Uri.tryParse(
        raw.trim().replaceFirst(RegExp('^webcal:', caseSensitive: false), 'https:'));
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return null;
    return uri;
  }

  void clear() {
    _url = null;
    _loadedAt = null;
    _failedAt = null;
    _events = const [];
  }

  /// Loads the calendar unless it was read a moment ago. Throws when it can't;
  /// events read earlier from the same link are kept.
  Future<List<CalendarEvent>> load(String url, {bool force = false}) async {
    if (url.trim().isEmpty) {
      clear();
      return _events;
    }
    if (url != _url) {
      clear();
      _url = url;
    }
    final now = DateTime.now();
    if (!force &&
        _loadedAt != null &&
        now.difference(_loadedAt!) < _keepFor) {
      return _events;
    }
    if (!force &&
        _failedAt != null &&
        now.difference(_failedAt!) < const Duration(minutes: 3)) {
      throw StateError('The calendar could not be read a moment ago.');
    }
    final uri = parseUrl(url);
    if (uri == null) throw const FormatException('Use an https calendar link.');
    _failedAt = now; // Until it works.
    final text = await _download(uri).timeout(const Duration(seconds: 25));
    if (!text.contains('BEGIN:VCALENDAR')) {
      throw const FormatException('That link is not a calendar.');
    }
    final parsed = parseIcs(
      text,
      DateTime(now.year, now.month, now.day - 1),
      DateTime(now.year, now.month, now.day + 15),
    );
    if (url != _url) return _events; // The link changed while loading.
    _events = parsed;
    _loadedAt = now;
    _failedAt = null;
    return parsed;
  }

  Future<String> _download(Uri uri) async {
    final response = await _client.send(http.Request('GET', uri));
    if (response.statusCode != 200) {
      throw StateError('Calendar returned ${response.statusCode}.');
    }
    final bytes = <int>[];
    await for (final chunk in response.stream) {
      bytes.addAll(chunk);
      if (bytes.length > _maxBytes) {
        throw const FormatException('That calendar is too large.');
      }
    }
    return utf8.decode(bytes, allowMalformed: true);
  }
}

// ── iCalendar parsing ───────────────────────────────────────────────────────

class _Prop {
  _Prop(this.params, this.value);
  final Map<String, String> params;
  final String value;
}

/// A date from the file: [wall] holds the clock time as written (in a UTC
/// DateTime, so adding days never trips over daylight saving).
class _When {
  _When(this.wall, this.zone, this.dateOnly);
  final DateTime wall;

  /// "UTC", a zone name, or null for this device's own time.
  final String? zone;
  final bool dateOnly;

  DateTime get local => _toLocal(wall, zone);
}

final _unknownZones = <String>{};

tz.Location? _location(String name) {
  if (_unknownZones.contains(name)) return null;
  try {
    return tz.getLocation(name);
  } catch (_) {
    // Not loaded yet, or another part of the app loaded the shorter list.
    tz_data.initializeTimeZones();
    try {
      return tz.getLocation(name);
    } catch (_) {
      _unknownZones.add(name);
      return null;
    }
  }
}

DateTime _toLocal(DateTime w, String? zone) {
  if (zone == 'UTC') return w.toLocal();
  final location = zone == null ? null : _location(zone);
  if (location == null) {
    return DateTime(w.year, w.month, w.day, w.hour, w.minute, w.second);
  }
  final at = tz.TZDateTime(
      location, w.year, w.month, w.day, w.hour, w.minute, w.second);
  return DateTime.fromMillisecondsSinceEpoch(at.millisecondsSinceEpoch);
}

_When? _parseWhen(String value, Map<String, String> params) {
  final m = RegExp(r'^(\d{4})(\d\d)(\d\d)(?:T(\d\d)(\d\d)(\d\d)?(Z)?)?$')
      .firstMatch(value.trim());
  if (m == null) return null;
  int n(int i) => int.parse(m[i] ?? '0');
  return _When(
    DateTime.utc(n(1), n(2), n(3), n(4), n(5), n(6)),
    m[7] != null ? 'UTC' : params['TZID'],
    m[4] == null,
  );
}

Duration? _parseDuration(String value) {
  final m = RegExp(
          r'^\+?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$')
      .firstMatch(value.trim());
  if (m == null) return null;
  int n(int i) => int.parse(m[i] ?? '0');
  return Duration(
      days: n(1) * 7 + n(2), hours: n(3), minutes: n(4), seconds: n(5));
}

String _unescape(String value) => value.replaceAllMapped(
    RegExp(r'\\(.)'), (m) => m[1] == 'n' || m[1] == 'N' ? ' ' : m[1]!);

final _line = RegExp(r'^([A-Za-z0-9-]+)((?:;[^:;=]+=(?:"[^"]*"|[^:;]*))*):(.*)$');
final _param = RegExp(r';([^:;=]+)=("[^"]*"|[^:;]*)');

/// Events of an iCalendar file that touch `[from, to)`, repeats included.
List<CalendarEvent> parseIcs(String text, DateTime from, DateTime to) {
  final unfolded = text.replaceAll(RegExp(r'\r?\n[ \t]'), '');
  final events = <Map<String, List<_Prop>>>[];
  final stack = <String>[];
  for (final line in const LineSplitter().convert(unfolded)) {
    final m = _line.firstMatch(line);
    if (m == null) continue;
    final name = m[1]!.toUpperCase();
    if (name == 'BEGIN') {
      stack.add(m[3]!.trim().toUpperCase());
      if (stack.last == 'VEVENT') events.add({});
    } else if (name == 'END') {
      if (stack.isNotEmpty) stack.removeLast();
    } else if (stack.isNotEmpty && stack.last == 'VEVENT') {
      final params = {
        for (final p in _param.allMatches(m[2]!))
          p[1]!.toUpperCase(): p[2]!.replaceAll('"', ''),
      };
      events.last.putIfAbsent(name, () => []).add(_Prop(params, m[3]!));
    }
  }

  _When? when(Map<String, List<_Prop>> e, String name) {
    final p = e[name]?.first;
    return p == null ? null : _parseWhen(p.value, p.params);
  }

  // A changed or cancelled copy of one repeat replaces the original.
  final replaced = <String, Set<DateTime>>{};
  for (final e in events) {
    final id = when(e, 'RECURRENCE-ID');
    final uid = e['UID']?.first.value;
    if (id != null && uid != null) {
      replaced.putIfAbsent(uid, () => {}).add(id.local);
    }
  }

  final out = <CalendarEvent>[];
  for (final e in events) {
    if (e['STATUS']?.first.value.trim().toUpperCase() == 'CANCELLED') continue;
    final start = when(e, 'DTSTART');
    if (start == null) continue;
    final end = when(e, 'DTEND');
    final Duration length;
    if (end != null) {
      // Same zone: compare the written clocks. Different zones (a flight):
      // compare the real moments.
      length = end.zone == start.zone
          ? end.wall.difference(start.wall)
          : end.local.difference(start.local);
    } else {
      length = _parseDuration(e['DURATION']?.first.value ?? '') ??
          (start.dateOnly ? const Duration(days: 1) : Duration.zero);
    }
    final title = _unescape(e['SUMMARY']?.first.value ?? '').trim();
    final free =
        e['TRANSP']?.first.value.trim().toUpperCase() == 'TRANSPARENT';
    final rule = e['RRULE']?.first.value;
    final isOverride = e.containsKey('RECURRENCE-ID');
    final skipped = <DateTime>{
      if (!isOverride) ...?replaced[e['UID']?.first.value],
      for (final p in e['EXDATE'] ?? const <_Prop>[])
        for (final v in p.value.split(','))
          if (_parseWhen(v, p.params) case final w?) w.local,
    };
    final Iterable<DateTime> walls = rule == null || isOverride
        ? [start.wall]
        : _repeats(start, rule,
            DateTime.utc(to.year, to.month, to.day + 1));
    for (final wall in walls) {
      final at = _toLocal(wall, start.zone);
      if (skipped.contains(at)) continue;
      final until = start.dateOnly
          ? _toLocal(wall.add(length), null)
          : at.add(length);
      if (!at.isBefore(to)) continue;
      if (!until.isAfter(from) && !(until == at && !at.isBefore(from))) {
        continue;
      }
      out.add(CalendarEvent(
        title: title.isEmpty ? 'Busy' : title,
        start: at,
        end: until,
        allDay: start.dateOnly,
        free: free,
      ));
    }
  }
  return out..sort((a, b) => a.start.compareTo(b.start));
}

const _weekdays = {
  'MO': 1, 'TU': 2, 'WE': 3, 'TH': 4, 'FR': 5, 'SA': 6, 'SU': 7, //
};

/// Clock times of a repeating event from its first one up to [limit].
Iterable<DateTime> _repeats(_When first, String raw, DateTime limit) sync* {
  final rule = {
    for (final part in raw.trim().toUpperCase().split(';'))
      if (part.contains('='))
        part.substring(0, part.indexOf('=')):
            part.substring(part.indexOf('=') + 1),
  };
  List<int> numbers(String key) => (rule[key] ?? '')
      .split(',')
      .map((v) => int.tryParse(v))
      .whereType<int>()
      .toList();
  final start = first.wall;
  final freq = rule['FREQ'];
  final interval = (int.tryParse(rule['INTERVAL'] ?? '') ?? 1).clamp(1, 1000);
  final count = int.tryParse(rule['COUNT'] ?? '');
  final byMonthDay = numbers('BYMONTHDAY');
  final byMonth = numbers('BYMONTH');
  final positions = numbers('BYSETPOS');
  final byDay = [
    for (final m in RegExp(r'([+-]?\d+)?(MO|TU|WE|TH|FR|SA|SU)')
        .allMatches(rule['BYDAY'] ?? ''))
      (int.tryParse(m[1] ?? ''), _weekdays[m[2]]!),
  ];
  final weekStart = _weekdays[rule['WKST']] ?? 1;

  final end = _parseWhen(rule['UNTIL'] ?? '', const {});
  bool pastEnd(DateTime wall) {
    if (end == null) return false;
    if (end.dateOnly) {
      return DateTime.utc(wall.year, wall.month, wall.day).isAfter(end.wall);
    }
    return end.zone == null
        ? wall.isAfter(end.wall)
        : _toLocal(wall, first.zone).isAfter(end.local);
  }

  DateTime at(int year, int month, int day) => DateTime.utc(
      year, month, day, start.hour, start.minute, start.second);

  List<DateTime> inMonth(int year, int month) {
    final length = DateTime.utc(year, month + 1, 0).day;
    if (byMonthDay.isNotEmpty) {
      return [
        for (final d in byMonthDay)
          if (d.abs() <= length && d != 0)
            at(year, month, d > 0 ? d : length + d + 1),
      ].where((d) => byDay.isEmpty || byDay.any((b) => b.$2 == d.weekday)).toList();
    }
    if (byDay.isNotEmpty) {
      final days = <DateTime>[];
      for (final (nth, weekday) in byDay) {
        final all = [
          for (var d = 1; d <= length; d++)
            if (at(year, month, d).weekday == weekday) at(year, month, d),
        ];
        if (nth == null) {
          days.addAll(all);
        } else if (nth != 0 && nth.abs() <= all.length) {
          days.add(nth > 0 ? all[nth - 1] : all[all.length + nth]);
        }
      }
      return days;
    }
    return start.day <= length ? [at(year, month, start.day)] : const [];
  }

  var made = 0;
  for (var p = 0;; p += interval) {
    final DateTime period;
    List<DateTime> found;
    switch (freq) {
      case 'DAILY':
        period = at(start.year, start.month, start.day + p);
        found = byDay.isEmpty || byDay.any((b) => b.$2 == period.weekday)
            ? [period]
            : const [];
      case 'WEEKLY':
        period = at(start.year, start.month,
            start.day - (start.weekday - weekStart) % 7 + p * 7);
        final days =
            byDay.isEmpty ? [start.weekday] : [for (final b in byDay) b.$2];
        found = [
          for (final d in days)
            at(period.year, period.month, period.day + (d - weekStart) % 7),
        ];
      case 'MONTHLY':
        period = DateTime.utc(start.year, start.month + p);
        found = inMonth(period.year, period.month);
      case 'YEARLY':
        period = DateTime.utc(start.year + p);
        found = [
          for (final m in byMonth.isEmpty ? [start.month] : byMonth)
            ...inMonth(period.year, m),
        ];
      default:
        yield start;
        return;
    }
    if (period.isAfter(limit)) return;
    if (byMonth.isNotEmpty) {
      found = found.where((d) => byMonth.contains(d.month)).toList();
    }
    found = found.toSet().toList()..sort();
    if (positions.isNotEmpty) {
      found = [
        for (final i in positions)
          if (i != 0 && i.abs() <= found.length)
            found[i > 0 ? i - 1 : found.length + i],
      ]..sort();
    }
    for (final d in found) {
      if (d.isBefore(start)) continue;
      if (d.isAfter(limit) || pastEnd(d)) return;
      yield d;
      if (count != null && ++made >= count) return;
    }
  }
}
