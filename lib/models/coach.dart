import 'package:uuid/uuid.dart';

import 'note.dart';

/// "09:00–10:00  Write draft" -> "Write draft".
String taskTitle(String text) =>
    text.replaceFirst(RegExp(r'^\d\d:\d\d–\d\d:\d\d\s+'), '').trim();

String taskKey(String text) => taskTitle(text).toLowerCase();

class Goal {
  Goal({
    String? id,
    required this.title,
    this.targetDate,
    this.progress = 0,
    DateTime? createdAt,
  })  : id = id ?? const Uuid().v4(),
        createdAt = (createdAt ?? DateTime.now()).toUtc();

  factory Goal.fromJson(Map<String, dynamic> json) => Goal(
        id: json['id'] as String?,
        title: json['title'] as String? ?? '',
        targetDate: DateTime.tryParse(json['targetDate'] as String? ?? ''),
        progress: ((json['progress'] as num?)?.toInt() ?? 0).clamp(0, 100),
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? ''),
      );

  final String id;
  final String title;

  /// Local day the goal should be reached.
  final DateTime? targetDate;
  final int progress;
  final DateTime createdAt;

  bool get isDone => progress >= 100;

  Goal copyWith({
    String? title,
    DateTime? targetDate,
    bool clearTargetDate = false,
    int? progress,
  }) =>
      Goal(
        id: id,
        title: title ?? this.title,
        targetDate: clearTargetDate ? null : targetDate ?? this.targetDate,
        progress: progress ?? this.progress,
        createdAt: createdAt,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'targetDate': targetDate?.toIso8601String(),
        'progress': progress,
        'createdAt': createdAt.toIso8601String(),
      };
}

/// One stretch of focused work.
class TimeEntry {
  TimeEntry({
    required this.taskId,
    required this.task,
    required DateTime start,
    required this.seconds,
    this.goalId,
  }) : start = start.toUtc();

  factory TimeEntry.fromJson(Map<String, dynamic> json) => TimeEntry(
        taskId: json['taskId'] as String? ?? '',
        task: json['task'] as String? ?? '',
        start: DateTime.parse(json['start'] as String),
        seconds: (json['seconds'] as num).toInt(),
        goalId: json['goalId'] as String?,
      );

  final String taskId;
  final String task;
  final DateTime start;
  final int seconds;
  final String? goalId;

  Map<String, dynamic> toJson() => {
        'taskId': taskId,
        'task': task,
        'start': start.toIso8601String(),
        'seconds': seconds,
        if (goalId != null) 'goalId': goalId,
      };
}

/// Seconds per task title for work started in `[from, to)`, longest first.
List<MapEntry<String, int>> timeByTask(
    Iterable<TimeEntry> entries, DateTime from, DateTime to) {
  final names = <String, String>{};
  final totals = <String, int>{};
  for (final entry in entries) {
    final at = entry.start.toLocal();
    if (at.isBefore(from) || !at.isBefore(to)) continue;
    final key = taskKey(entry.task);
    names.putIfAbsent(key, () => taskTitle(entry.task));
    totals[key] = (totals[key] ?? 0) + entry.seconds;
  }
  return [for (final e in totals.entries) MapEntry(names[e.key]!, e.value)]
    ..sort((a, b) => b.value.compareTo(a.value));
}

String formatDuration(int seconds) {
  final minutes = (seconds / 60).round();
  if (minutes < 60) return '$minutes min';
  final rest = minutes % 60;
  return rest == 0 ? '${minutes ~/ 60} h' : '${minutes ~/ 60} h $rest min';
}

/// Days in the last two weeks on which [item] sat unfinished on a day board.
int daysOpen(Iterable<Note> notes, ChecklistItem item, DateTime now) {
  final today = DateTime(now.year, now.month, now.day);
  final oldest = DateTime(now.year, now.month, now.day - 14);
  final key = taskKey(item.text);
  final days = <DateTime>{};
  for (final note in notes) {
    if (note.isDeleted ||
        !note.supportsChecklist ||
        (note.boardName != 'Today' && note.boardName != 'History')) {
      continue;
    }
    final day = note.dayKey;
    if (day.isBefore(oldest) || day.isAfter(today)) continue;
    if (note.checklist.any((i) => !i.done && taskKey(i.text) == key)) {
      days.add(day);
    }
  }
  return days.length;
}
