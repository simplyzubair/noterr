import 'package:intl/intl.dart';

import '../models/coach.dart';
import '../models/note.dart';
import '../models/plan.dart';
import 'calendar_service.dart';
import 'weekly_summary.dart';

final _times = RegExp(r'^(\d\d):(\d\d)–(\d\d):(\d\d)');

/// Start and end of a timed block, in minutes after midnight.
(int, int)? blockMinutes(String text) {
  final m = _times.firstMatch(text);
  if (m == null) return null;
  return (
    int.parse(m[1]!) * 60 + int.parse(m[2]!),
    int.parse(m[3]!) * 60 + int.parse(m[4]!),
  );
}

String clock(int minutes) =>
    '${(minutes ~/ 60).toString().padLeft(2, '0')}:${(minutes % 60).toString().padLeft(2, '0')}';

/// How long after its end an unticked block counts as missed.
const missedAfterMinutes = 10;

/// Nothing is moved to end later than this (22:00).
const dayEndMinutes = 22 * 60;

/// Today's blocks from the routine that ended without being ticked. A block
/// the user retyped by hand is theirs, so it is left out.
List<ChecklistItem> missedBlocks(
    Plan? routine, Iterable<ChecklistItem> board, DateTime now) {
  if (routine == null || !routine.isActive) return const [];
  final minute = now.hour * 60 + now.minute;
  return [
    for (final task in board)
      if (!task.done && task.planId == routine.id)
        if (_blockOf(routine, task, now) != null)
          if (blockMinutes(task.text) case (_, final end)
              when end + missedAfterMinutes <= minute)
            task,
  ];
}

PlanItem? _blockOf(Plan routine, ChecklistItem task, DateTime day) =>
    routine.itemsFor(day).where((item) {
      return item.id == task.planItemId && item.textOn(day) == task.text;
    }).firstOrNull;

final _pause = RegExp(
    r'\b(break|rest|lunch|dinner|breakfast|meal|nap|prayer|namaz|salah)\b',
    caseSensitive: false);

/// Whether a block is a pause, such as lunch or a prayer, and not work.
bool isPause(String text) => _pause.hasMatch(text);

/// Only one-off work blocks move by themselves, and only once. Repeating
/// blocks (gym, school run) and pauses are tied to their time, and a block
/// already moved today needs a decision, not another silent move.
bool canMoveByItself(Plan routine, ChecklistItem task, DateTime now) {
  final item = _blockOf(routine, task, now);
  return item != null &&
      item.cadence == PlanCadence.once &&
      item.dayOverrides.isEmpty &&
      !isPause(task.text);
}

class MoveResult {
  const MoveResult(this.plan, this.moved, this.noRoom);
  final Plan plan;

  /// New texts, e.g. "15:00–16:00  Write draft".
  final List<String> moved;
  final List<ChecklistItem> noRoom;
}

/// Puts [tasks] into the next free times today, around the other blocks and
/// the calendar.
MoveResult moveBlocks(
  Plan routine,
  List<ChecklistItem> tasks,
  DateTime now, {
  Iterable<CalendarEvent> events = const [],
}) {
  final day = dateOnly(now);
  final moving = {for (final task in tasks) task.planItemId};
  final busy = <(int, int)>[
    for (final item in routine.itemsFor(day))
      if (!moving.contains(item.id))
        if (blockMinutes(item.textOn(day)) case final slot?) slot,
    for (final event in events)
      if (event.blocksTime && event.isOn(day)) _onDay(event, day),
  ];
  final earliest = ((now.hour * 60 + now.minute + 5) / 5).ceil() * 5;
  final items = [...routine.items];
  final moved = <String>[];
  final noRoom = <ChecklistItem>[];
  for (final task in tasks) {
    final index = items.indexWhere((item) => item.id == task.planItemId);
    final slot = blockMinutes(task.text);
    if (index == -1 || slot == null) continue;
    final length = slot.$2 - slot.$1;
    var start = earliest;
    busy.sort((a, b) => a.$1.compareTo(b.$1));
    for (final (from, to) in busy) {
      if (from < start + length && start < to) start = (to / 5).ceil() * 5;
    }
    if (start + length > dayEndMinutes) {
      noRoom.add(task);
      continue;
    }
    busy.add((start, start + length));
    final text =
        '${clock(start)}–${clock(start + length)}  ${taskTitle(task.text)}';
    items[index] = items[index].copyWith(dayOverrides: {
      ...items[index].dayOverrides,
      DateFormat('yyyy-MM-dd', 'en_US').format(day): text,
    });
    moved.add(text);
  }
  return MoveResult(routine.copyWith(items: items), moved, noRoom);
}

/// The minutes after midnight that [event] takes up on [day].
(int, int) eventSlot(CalendarEvent event, DateTime day) => _onDay(event, day);

(int, int) _onDay(CalendarEvent event, DateTime day) {
  int minutes(DateTime at) {
    if (at.isBefore(day)) return 0;
    if (!at.isBefore(DateTime(day.year, day.month, day.day + 1))) return 1440;
    return at.hour * 60 + at.minute;
  }

  return (minutes(event.start), minutes(event.end));
}

/// A calendar event in the way of a block on [day], if any.
CalendarEvent? clashingEvent(
    Iterable<CalendarEvent> events, DateTime day, int start, int end) {
  for (final event in events) {
    if (!event.blocksTime || !event.isOn(day)) continue;
    final (from, to) = _onDay(event, day);
    if (from < end && start < to) return event;
  }
  return null;
}

// ── Check-ins ───────────────────────────────────────────────────────────────

enum CheckInKind { missed, review, goal, stuck, planDay, wrapUp }

class CheckIn {
  const CheckIn(this.kind, this.key, this.title, this.prompt, {this.task});
  final CheckInKind kind;

  /// Stays the same for one situation, so closing it keeps it closed.
  final String key;
  final String title;

  /// What to ask the assistant.
  final String prompt;
  final ChecklistItem? task;
}

/// The week a review written at [now] is about: last week until Wednesday,
/// this week from Thursday on.
DateTime reviewWeek(DateTime now) {
  final monday = mondayOf(now);
  return now.weekday <= DateTime.wednesday
      ? DateTime(monday.year, monday.month, monday.day - 7)
      : monday;
}

/// What deserves the user's attention now, most pressing first. Worked out on
/// the device; nothing is sent anywhere. The evening wrap-up needs to know
/// whether [tomorrowPlanned]; without it there is none.
List<CheckIn> checkIns({
  required DateTime now,
  required Iterable<Note> notes,
  required Plan? routine,
  required List<ChecklistItem> board,
  required List<Goal> goals,
  required List<TimeEntry> time,
  required bool reviewWritten,
  bool? tomorrowPlanned,
}) {
  final today = dateOnly(now);
  final day = DateFormat('yyyy-MM-dd', 'en_US').format(today);
  final open =
      board.where((i) => !i.done && i.text.trim().isNotEmpty).toList();
  // Steps belong to their to-do, so they aren't counted as tasks of their own.
  final steps = stepIdsIn(board);
  final tasks = open.where((i) => !steps.contains(i.id)).toList();
  final result = <CheckIn>[
    for (final task in missedBlocks(routine, board, now))
      CheckIn(
        CheckInKind.missed,
        'missed:${task.id}:${task.text}',
        '“${taskTitle(task.text)}” was planned until ${clock(blockMinutes(task.text)!.$2)}. Is it done?',
        'I missed “${taskTitle(task.text)}” today. Help me decide whether to move it, shrink it or drop it.',
        task: task,
      ),
  ];

  if (now.weekday == DateTime.monday ||
      (now.weekday == DateTime.sunday && now.hour >= 17)) {
    final week = WeeklySummary.compute(notes, reviewWeek(now), until: now);
    if (!reviewWritten && week.total > 0) {
      result.add(CheckIn(CheckInKind.review, 'review:${week.isoWeek}',
          'Look back at your week: ${week.done} of ${week.total} tasks done.', ''));
    }
  }

  final weekAgo = now.subtract(const Duration(days: 7));
  for (final goal in goals.where((g) => !g.isDone)) {
    final target = goal.targetDate;
    final left = target == null
        ? null
        : DateTime.utc(target.year, target.month, target.day)
            .difference(DateTime.utc(today.year, today.month, today.day))
            .inDays;
    final idle = goal.createdAt.isBefore(weekAgo) &&
        !time.any((t) => t.goalId == goal.id && t.start.isAfter(weekAgo)) &&
        !(routine?.items.any((i) =>
                i.goalId == goal.id &&
                (i.scheduledDate == null ||
                    !i.scheduledDate!.isBefore(dateOnly(weekAgo)))) ??
            false);
    final String title;
    if (left != null && left < 0) {
      title = 'The date for “${goal.title}” has passed (${goal.progress}% done).';
    } else if (left != null && left <= 7) {
      title = '“${goal.title}” is due '
          '${left == 0 ? 'today' : left == 1 ? 'tomorrow' : 'in $left days'} (${goal.progress}% done).';
    } else if (idle) {
      title = 'No time spent on “${goal.title}” this week.';
    } else {
      continue;
    }
    result.add(CheckIn(CheckInKind.goal, 'goal:${goal.id}:$day', title,
        '$title Help me plan the next concrete step and find time for it.'));
  }

  final stuck = [
    for (final task in open)
      if (daysOpen(notes, task, now) case final days when days >= 4)
        (task, days),
  ]..sort((a, b) => b.$2.compareTo(a.$2));
  if (stuck.isNotEmpty) {
    final (task, days) = stuck.first;
    result.add(CheckIn(
      CheckInKind.stuck,
      'stuck:${taskKey(task.text)}:$day',
      '“${taskTitle(task.text)}” has been open for $days days.',
      '“${taskTitle(task.text)}” has been open for $days days. Help me find out why, and break it into a small first step or drop it.',
      task: task,
    ));
  }

  // A block carried over from another day still shows its old time.
  final timed = open.any((i) =>
      blockMinutes(i.text) != null &&
      (i.scheduledFor == null || isSamePlanDate(i.scheduledFor!, today)));
  // Tasks left from an earlier day that have no time today yet.
  final left = [
    for (final task in tasks)
      if (task.carriedFrom != null &&
          (task.scheduledFor == null ||
              !isSamePlanDate(task.scheduledFor!, today)))
        task,
  ];
  final morning = now.hour >= 5 && now.hour < 14;
  if (morning && left.isNotEmpty) {
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    final fromYesterday = left
        .every((t) => isSamePlanDate(t.carriedFrom!.toLocal(), yesterday));
    final one = left.length == 1;
    result.add(CheckIn(
        CheckInKind.planDay,
        'plan:$day',
        '${left.length} ${one ? 'task' : 'tasks'} left from '
            '${fromYesterday ? 'yesterday' : 'earlier days'}. '
            'Plan ${one ? 'it' : 'them'} into today?',
        leftoverPrompt));
  } else if (morning && tasks.length >= 2 && !timed) {
    result.add(CheckIn(CheckInKind.planDay, 'plan:$day',
        '${tasks.length} tasks today and no times yet.', planDayPrompt));
  }

  // In the evening: plan what is left for tomorrow, unless that is done.
  if (now.hour >= 18 && tomorrowPlanned == false && tasks.isNotEmpty) {
    final total = board
        .where((i) => i.text.trim().isNotEmpty && !steps.contains(i.id))
        .length;
    final done = total - tasks.length;
    final one = tasks.length == 1;
    result.add(CheckIn(
        CheckInKind.wrapUp,
        'wrapup:$day',
        done > 0
            ? 'You did $done of $total today. Plan the ${tasks.length} left for tomorrow?'
            : '${tasks.length} ${one ? 'task' : 'tasks'} left today. Plan ${one ? 'it' : 'them'} for tomorrow?',
        wrapUpPrompt));
  }
  return result;
}

const planDayPrompt =
    'Plan the rest of my day so I can really do it. Most important first, with breaks. Break big tasks into small steps. Say what can wait.';

const leftoverPrompt =
    'Plan my day. Start with the tasks left from before. Make it doable, with breaks. Break big tasks into small steps. Say what can wait.';

const wrapUpPrompt =
    'Wrap up my day. In one short line, say what I finished. My open tasks move to tomorrow by themselves: plan them into tomorrow, most important first, with breaks. Say what can wait.';

/// Asks the assistant to make a day that is too full fit.
String tooFullPrompt(String over) =>
    'Today is too full by about $over. Help me move or shrink tasks so it fits. Most important first.';

/// Questions about one to-do, from its Ask AI menu or the chat about it.
const explainPrompt = 'Explain this to-do in a few short, easy bullets.';
const stepsPrompt = 'Break this to-do into small, easy steps.';
const firstStepPrompt = 'What is the very first small step for this?';

/// The facts a weekly review is written from.
Map<String, dynamic> reviewFacts({
  required Iterable<Note> notes,
  required DateTime week,
  required DateTime now,
  required List<Goal> goals,
  required List<TimeEntry> time,
}) {
  final summary = WeeklySummary.compute(notes, week, until: now);
  final end = DateTime(week.year, week.month, week.day + 7);
  int minutes(int seconds) => (seconds / 60).round();
  return {
    'week': summary.isoWeek,
    'tasks': summary.total,
    'done': summary.done,
    'days': [
      for (final d in summary.days)
        {
          'day': DateFormat('EEEE', 'en_US').format(d.day),
          'tasks': d.total,
          'done': d.done,
          'new': d.added,
        },
    ],
    'stillOpen': summary.pendingTasks.take(40).toList(),
    'focusMinutesPerTask': {
      for (final e in timeByTask(time, week, end).take(25))
        e.key: minutes(e.value),
    },
    'goals': [
      for (final goal in goals)
        {
          'goal': goal.title,
          'progressPercent': goal.progress,
          if (goal.targetDate != null)
            'due': DateFormat('yyyy-MM-dd', 'en_US').format(goal.targetDate!),
          'focusMinutes': minutes([
            for (final t in time)
              if (t.goalId == goal.id &&
                  !t.start.toLocal().isBefore(week) &&
                  t.start.toLocal().isBefore(end))
                t.seconds,
          ].fold(0, (a, b) => a + b)),
        },
    ],
  };
}
