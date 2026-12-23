import '../models/plan.dart';

enum TodoAction { add, edit, done, undone, remove, move }

/// A to-do as the assistant saw it.
class TodoRef {
  const TodoRef({
    required this.id,
    required this.text,
    required this.day,
    this.done = false,
    this.blockId,
  });

  final String id;
  final String text;

  /// The day whose list it is on.
  final DateTime day;
  final bool done;

  /// Set when it is one of that day's timed routine blocks: the plan item id.
  final String? blockId;
}

class TodoChange {
  const TodoChange(
    this.action, {
    this.target,
    this.text,
    this.day,
    this.reminder,
    this.clearReminder = false,
    this.priority,
    this.section,
    this.clearSection = false,
  });

  final TodoAction action;

  /// The to-do to change; null when adding.
  final TodoRef? target;
  final String? text;

  /// Where to add or move it.
  final DateTime? day;
  final DateTime? reminder;
  final bool clearReminder;
  final bool? priority;
  final String? section;
  final bool clearSection;
}

/// A checked set of to-do changes. Either all of them make sense or parsing
/// fails, so half an answer is never applied.
class TodoDraft {
  const TodoDraft(this.changes, this.labels);

  final List<TodoChange> changes;

  /// What the user reads, one line per change.
  final List<String> labels;

  bool get hasRemovals => changes.any((c) => c.action == TodoAction.remove);

  /// [refs] are the to-dos by the reference the assistant uses ("T1").
  factory TodoDraft.parse(
    List<dynamic> raw,
    Map<String, TodoRef> refs,
    List<String> sections,
    DateTime now,
  ) {
    if (raw.isEmpty || raw.length > 40) {
      throw const FormatException('Use 1 to 40 to-do changes.');
    }
    final today = dateOnly(now);
    final tomorrow = DateTime(today.year, today.month, today.day + 1);
    String dayName(DateTime day) =>
        isSamePlanDate(day, today) ? 'today' : 'tomorrow';

    DateTime parseDay(Object? value) {
      final text = value.toString().trim().toLowerCase();
      if (text == 'today') return today;
      if (text == 'tomorrow') return tomorrow;
      final date = DateTime.tryParse(text);
      if (date != null && isSamePlanDate(date, today)) return today;
      if (date != null && isSamePlanDate(date, tomorrow)) return tomorrow;
      throw const FormatException(
          'To-dos can be on today or tomorrow. For a later day use draft_blocks with a date.');
    }

    final changes = <TodoChange>[];
    final labels = <String>[];
    final touched = <String>{};
    for (final entry in raw) {
      if (entry is! Map) {
        throw const FormatException('Each change must be an object.');
      }
      final action = switch (entry['action'].toString().trim().toLowerCase()) {
        'add' || 'create' => TodoAction.add,
        'edit' || 'update' || 'rename' => TodoAction.edit,
        'done' || 'complete' || 'check' => TodoAction.done,
        'undone' || 'reopen' || 'uncheck' => TodoAction.undone,
        'remove' || 'delete' => TodoAction.remove,
        'move' => TodoAction.move,
        _ => throw const FormatException(
            'Use add, edit, done, undone, remove or move.'),
      };

      TodoRef? target;
      if (action != TodoAction.add) {
        target = refs[entry['reference'].toString().trim().toUpperCase()];
        if (target == null) {
          throw const FormatException(
              'Use the exact reference of a listed to-do, or ask the user which one.');
        }
        if (!touched.add(target.id)) {
          throw FormatException(
              'Put all changes to "${target.text}" in one entry.');
        }
      }

      String? text;
      if (entry['text'] != null) {
        text = entry['text'].toString().trim().replaceAll(RegExp(r'\s+'), ' ');
        if (text.isEmpty || text.length > 180) {
          throw const FormatException('A to-do needs 1 to 180 characters.');
        }
      }
      if (action == TodoAction.add && text == null) {
        throw const FormatException('A new to-do needs text.');
      }
      if (target?.blockId != null &&
          (action == TodoAction.move ||
              (action == TodoAction.edit && text != null))) {
        throw FormatException(
            '"${target!.text}" is a timed block. Change it with draft_blocks and its index.');
      }

      final DateTime? day = switch (action) {
        TodoAction.add => parseDay(entry['day'] ?? 'today'),
        TodoAction.move => parseDay(entry['day'] ?? 'tomorrow'),
        _ => null,
      };
      if (action == TodoAction.move && isSamePlanDate(day!, target!.day)) {
        throw FormatException(
            '"${target.text}" is already on ${dayName(day)}\'s list.');
      }

      final settings = action == TodoAction.add || action == TodoAction.edit;
      DateTime? reminder;
      var clearReminder = false;
      final rawReminder = entry['reminder']?.toString().trim().toLowerCase();
      if (settings && rawReminder != null && rawReminder.isNotEmpty) {
        if (rawReminder == 'none') {
          clearReminder = action == TodoAction.edit;
        } else {
          final m =
              RegExp(r'^([01]?\d|2[0-3]):([0-5]\d)$').firstMatch(rawReminder);
          if (m == null) {
            throw const FormatException('Use HH:mm or none for a reminder.');
          }
          final on = day ?? target!.day;
          reminder = DateTime(on.year, on.month, on.day, int.parse(m[1]!),
              int.parse(m[2]!));
          if (!reminder.isAfter(now)) {
            throw FormatException('The reminder time $rawReminder has passed.');
          }
        }
      }

      String? section;
      var clearSection = false;
      final rawSection = entry['section']?.toString().trim();
      if (settings && rawSection != null && rawSection.isNotEmpty) {
        if (rawSection.toLowerCase() == 'none') {
          clearSection = action == TodoAction.edit;
        } else {
          section = sections
              .where((s) => s.toLowerCase() == rawSection.toLowerCase())
              .firstOrNull;
          if (section == null) {
            throw FormatException(sections.isEmpty
                ? 'There are no sections. Leave section out.'
                : 'Use one of these sections: ${sections.join(', ')}.');
          }
        }
      }
      final priority = settings && entry['priority'] != null
          ? entry['priority'].toString().toLowerCase() == 'true'
          : null;
      if (action == TodoAction.edit &&
          text == null &&
          reminder == null &&
          !clearReminder &&
          section == null &&
          !clearSection &&
          priority == null) {
        throw const FormatException('An edit needs something to change.');
      }

      changes.add(TodoChange(action,
          target: target,
          text: text,
          day: day,
          reminder: reminder,
          clearReminder: clearReminder,
          priority: priority,
          section: section,
          clearSection: clearSection));
      final details = [
        if (reminder != null)
          'reminder ${reminder.hour.toString().padLeft(2, '0')}:${reminder.minute.toString().padLeft(2, '0')}',
        if (clearReminder) 'no reminder',
        if (section != null) section,
        if (clearSection) 'no section',
        if (priority == true) 'priority',
        if (priority == false && action == TodoAction.edit) 'not priority',
      ];
      final label = switch (action) {
        TodoAction.add => 'Add ${dayName(day!)}: $text',
        TodoAction.edit => text == null
            ? 'Change: ${target!.text}'
            : 'Change: ${target!.text} → $text',
        TodoAction.done => 'Done: ${target!.text}',
        TodoAction.undone => 'Open again: ${target!.text}',
        TodoAction.remove => 'Remove: ${target!.text}',
        TodoAction.move => 'Move to ${dayName(day!)}: ${target!.text}',
      };
      labels.add(details.isEmpty ? label : '$label (${details.join(', ')})');
    }

    // The same open to-do twice on one day would merge into one on sync.
    final changed = {
      for (final c in changes)
        if (c.target != null) c.target!.id: c,
    };
    final seen = <String>{};
    void check(DateTime day, String text) {
      if (!seen.add('${dayName(day)}:${text.toLowerCase()}')) {
        throw FormatException(
            '"$text" is already on ${dayName(day)}\'s list. Edit that one instead.');
      }
    }

    for (final ref in refs.values) {
      if (!changed.containsKey(ref.id) && !ref.done) {
        seen.add('${dayName(ref.day)}:${ref.text.trim().toLowerCase()}');
      }
    }
    for (final c in changes) {
      switch (c.action) {
        case TodoAction.add:
          check(c.day!, c.text!);
        case TodoAction.move:
          check(c.day!, c.target!.text.trim());
        case TodoAction.edit when c.text != null:
          check(c.target!.day, c.text!);
        default:
          break;
      }
    }
    return TodoDraft(changes, labels);
  }
}
