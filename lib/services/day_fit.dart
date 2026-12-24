import 'dart:math' as math;

import '../models/coach.dart';
import '../models/note.dart';
import '../models/plan.dart';
import 'calendar_service.dart';
import 'day_coach.dart';

/// How the user feels today. It sets how much focused work a day can hold.
enum Energy {
  low('Low', 180),
  ok('OK', 300),
  high('High', 360);

  const Energy(this.label, this.focusMinutes);
  final String label;

  /// About how many minutes of focused work fit in a day like this.
  final int focusMinutes;

  static Energy? fromName(Object? name) =>
      Energy.values.where((energy) => energy.name == name).firstOrNull;
}

/// The energy the user chose for [day], from the planning memory. Null when
/// it was not chosen that day.
Energy? energyOn(Map<String, dynamic> memory, DateTime day) {
  final saved = memory['energy'];
  if (saved is! Map || saved['day'] != formatNoteDate(dateOnly(day))) {
    return null;
  }
  return Energy.fromName(saved['level']);
}

/// What the planning memory keeps for [energy] chosen on [day].
Map<String, dynamic> energyMemory(Energy? energy, DateTime day) => {
      'energy': energy == null
          ? null
          : {'day': formatNoteDate(dateOnly(day)), 'level': energy.name},
    };

/// A to-do without a time guess counts as this many minutes.
const defaultTaskMinutes = 30;

/// [minutes] rounded to 5, and at least 5.
int roundMinutes(num minutes) => math.max(5, (minutes / 5).round() * 5);

/// What the timer saw for each task on earlier days, by [taskKey]: the middle
/// of its last five days with at least 5 minutes, rounded to 5 minutes.
Map<String, int> usualMinutes(Iterable<TimeEntry> entries, DateTime now) {
  final today = dateOnly(now);
  final perDay = <String, Map<DateTime, int>>{};
  for (final entry in entries) {
    final at = entry.start.toLocal();
    final day = DateTime(at.year, at.month, at.day);
    if (!day.isBefore(today)) continue;
    final days = perDay.putIfAbsent(taskKey(entry.task), () => {});
    days[day] = (days[day] ?? 0) + entry.seconds;
  }
  return {
    for (final MapEntry(:key, :value) in perDay.entries)
      if (_middle([
        for (final day in (value.keys.toList()..sort((a, b) => b.compareTo(a))))
          if (value[day]! >= 5 * 60) value[day]!,
      ].take(5).toList())
          case final seconds?)
        key: roundMinutes(seconds / 60),
  };
}

int? _middle(List<int> values) {
  if (values.isEmpty) return null;
  final sorted = [...values]..sort();
  return sorted[sorted.length ~/ 2];
}

/// Seconds the timer saw today for [item], by its id or by its words.
int secondsToday(Iterable<TimeEntry> entries, ChecklistItem item, DateTime now) {
  final today = dateOnly(now);
  final key = taskKey(item.text);
  var seconds = 0;
  for (final entry in entries) {
    final at = entry.start.toLocal();
    if (!isSamePlanDate(DateTime(at.year, at.month, at.day), today)) continue;
    if (entry.taskId == item.id || taskKey(entry.task) == key) {
      seconds += entry.seconds;
    }
  }
  return seconds;
}

/// How much longer than guessed finished to-dos really took, from the timer:
/// 1.3 means about a third longer. Null with fewer than three examples.
double? guessPace(
    Iterable<Note> notes, Iterable<TimeEntry> entries, DateTime now) {
  final byTask = <String, int>{};
  for (final entry in entries) {
    byTask[entry.taskId] = (byTask[entry.taskId] ?? 0) + entry.seconds;
  }
  final oldest = DateTime(now.year, now.month, now.day - 30);
  final ratios = <(DateTime, double)>[];
  for (final note in notes) {
    if (note.isDeleted ||
        !note.supportsChecklist ||
        (note.boardName != 'Today' && note.boardName != 'History') ||
        note.dayKey.isBefore(oldest)) {
      continue;
    }
    for (final item in note.checklist) {
      final guess = item.minutes;
      final seconds = byTask[item.id] ?? 0;
      if (!item.done || guess == null || seconds < 5 * 60) continue;
      ratios.add((note.dayKey, seconds / 60 / guess));
    }
  }
  if (ratios.length < 3) return null;
  ratios.sort((a, b) => b.$1.compareTo(a.$1));
  final recent = [for (final (_, ratio) in ratios.take(10)) ratio]..sort();
  return recent[recent.length ~/ 2].clamp(0.5, 3.0);
}

enum FitLevel { fits, tight, tooFull }

/// Whether today's to-dos without a time fit in the time that is left.
class DayFit {
  const DayFit({
    required this.work,
    required this.room,
    required this.unknown,
    required this.free,
    required this.focused,
    required this.energy,
  });

  /// Minutes the open to-dos without a time still need.
  final int work;

  /// Minutes the user can really still give them today.
  final int room;

  /// Open to-dos without a time guess, each counted as [defaultTaskMinutes].
  final int unknown;

  /// Minutes until the day ends that no event or timed block takes up.
  final int free;

  /// Minutes the timer saw today.
  final int focused;
  final Energy energy;

  /// Minutes too many; zero or less when it fits.
  int get over => work - room;

  FitLevel get level => work > room
      ? FitLevel.tooFull
      : work * 5 > room * 4
          ? FitLevel.tight
          : FitLevel.fits;

  /// The same day for someone with [other] energy.
  DayFit withEnergy(Energy other) => DayFit(
        work: work,
        room: _room(free, focused, other),
        unknown: unknown,
        free: free,
        focused: focused,
        energy: other,
      );
}

int _room(int free, int focused, Energy energy) => math.max(
    0, math.min((free * _usableShare).round(), energy.focusMinutes - focused));

/// About a quarter of free time goes to meals, rest and getting around.
const _usableShare = 0.75;

/// How today's open to-dos without a time fit in the rest of the day: the
/// free time until [dayEndMinutes], less a quarter for breaks, and no more
/// focused work than [energy] allows. Null when there is nothing to fit or
/// the day is over.
DayFit? dayFit({
  required List<ChecklistItem> board,
  required DateTime now,
  Energy? energy,
  Iterable<TimeEntry> time = const [],
  Iterable<CalendarEvent> events = const [],
  Map<String, int>? usual,
}) {
  final minute = now.hour * 60 + now.minute;
  if (minute >= dayEndMinutes) return null;
  final today = dateOnly(now);
  final learned = usual ?? usualMinutes(time, now);
  final steps = stepsByParent(board);
  final stepIds = {
    for (final list in steps.values)
      for (final step in list) step.id,
  };
  final busy = <(int, int)>[
    for (final event in events)
      if (event.blocksTime && event.isOn(today)) eventSlot(event, today),
  ];
  var work = 0;
  var unknown = 0;
  var open = 0;
  for (final item in board) {
    if (item.done || item.text.trim().isEmpty || stepIds.contains(item.id)) {
      continue;
    }
    final slot = blockMinutes(item.text);
    if (slot != null && hasTimeToday(item, today)) {
      // Already has its time today: it only takes up the clock.
      busy.add(slot);
      continue;
    }
    open++;
    var guess = item.minutes ??
        learned[taskKey(item.text)] ??
        (slot == null ? null : slot.$2 - slot.$1);
    if (guess == null) {
      unknown++;
      guess = defaultTaskMinutes;
    }
    final own = [
      for (final step in steps[item.id] ?? const <ChecklistItem>[])
        if (step.text.trim().isNotEmpty) step,
    ];
    if (own.isNotEmpty) {
      // What is left is the share of its steps still open.
      work += roundMinutes(guess * own.where((s) => !s.done).length / own.length);
    } else {
      final spent = secondsToday(time, item, now) ~/ 60;
      work += math.max(guess - spent, math.min(guess, 10));
    }
  }
  if (open == 0) return null;
  final free = (dayEndMinutes - minute) - _covered(busy, minute, dayEndMinutes);
  final focused = [
    for (final entry in time)
      if (isSamePlanDate(entry.start.toLocal(), today)) entry.seconds,
  ].fold(0, (sum, seconds) => sum + seconds) ~/
      60;
  final level = energy ?? Energy.ok;
  return DayFit(
    work: work,
    room: _room(free, focused, level),
    unknown: unknown,
    free: free,
    focused: focused,
    energy: level,
  );
}

/// Whether [item] is one of [day]'s own timed routine blocks.
bool hasTimeToday(ChecklistItem item, DateTime day) =>
    item.planId == routineId &&
    item.scheduledFor != null &&
    isSamePlanDate(item.scheduledFor!, day);

/// Minutes of [from]–[to] that [slots] cover, counting overlaps once.
int _covered(List<(int, int)> slots, int from, int to) {
  final clipped = [
    for (final (start, end) in slots)
      if (math.min(end, to) > math.max(start, from))
        (math.max(start, from), math.min(end, to)),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  var covered = 0;
  var reached = from;
  for (final (start, end) in clipped) {
    if (end <= reached) continue;
    covered += end - math.max(start, reached);
    reached = end;
  }
  return covered;
}
