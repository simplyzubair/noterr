import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';

import '../controllers/noterr_controller.dart';
import '../models/coach.dart';
import '../services/day_coach.dart';
import '../services/routine_assistant.dart';
import '../services/weekly_summary.dart';

/// Goals, tracked time and the weekly review.
class ProgressScreen extends StatefulWidget {
  const ProgressScreen({super.key, required this.controller, this.client});

  final NoterrController controller;

  /// Replaced in tests.
  final http.Client? client;

  @override
  State<ProgressScreen> createState() => _ProgressScreenState();
}

class _ProgressScreenState extends State<ProgressScreen> {
  late final _client = widget.client ?? http.Client();
  bool _writing = false;

  NoterrController get _controller => widget.controller;

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }

  void _notice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _writeReview() async {
    final connection =
        AiConnection.fromJson(_controller.assistantMemory['connection']);
    if (connection == null) {
      _notice('Connect an AI first: open Assistant and tap the key.');
      return;
    }
    final now = DateTime.now();
    final week = reviewWeek(now);
    final facts = reviewFacts(
      notes: _controller.notes,
      week: week,
      now: now,
      goals: _controller.goals,
      time: _controller.timeEntries,
    );
    if (facts['tasks'] == 0) {
      _notice('No tasks in that week to look back at.');
      return;
    }
    setState(() => _writing = true);
    try {
      final text = await RoutineAssistant(_client).review(connection, facts);
      if (!mounted) return;
      await _controller.saveWeeklyReview(facts['week'] as String, text);
    } on StateError catch (error) {
      _notice(error.message);
    } catch (_) {
      _notice('Couldn’t write the review. Check your connection and retry.');
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  Future<void> _editGoal([Goal? goal]) async {
    final result = await showDialog<(Goal?,)>(
      context: context,
      builder: (_) => _GoalDialog(goal: goal),
    );
    if (result == null) return;
    final (changed,) = result;
    if (changed != null) {
      await _controller.saveGoal(changed);
    } else if (goal != null) {
      await _controller.deleteGoal(goal);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final heading =
        theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700);
    return Scaffold(
      appBar: AppBar(title: const Text('Goals and time')),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: _controller,
          builder: (context, _) {
            final now = DateTime.now();
            final today = DateTime(now.year, now.month, now.day);
            final tomorrow = DateTime(now.year, now.month, now.day + 1);
            final monday = mondayOf(now);
            final entries = _controller.timeEntries;
            final week = timeByTask(entries, monday, tomorrow);
            int total(List<MapEntry<String, int>> list) =>
                list.fold(0, (sum, e) => sum + e.value);
            final isoWeek =
                WeeklySummary.compute(const [], reviewWeek(now)).isoWeek;
            final review = _controller.weeklyReview(isoWeek);
            final goals = _controller.goals;
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    Row(children: [
                      Expanded(child: Text('Goals', style: heading)),
                      TextButton.icon(
                        onPressed: _editGoal,
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('Add goal'),
                      ),
                    ]),
                    if (goals.isEmpty)
                      Text('Add a goal and the assistant plans towards it.',
                          style: muted),
                    for (final goal in goals)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        onTap: () => _editGoal(goal),
                        title: Text(goal.title),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const SizedBox(height: 6),
                            LinearProgressIndicator(
                                value: goal.progress / 100),
                            const SizedBox(height: 6),
                            Text([
                              goal.isDone ? 'Reached' : '${goal.progress}%',
                              if (goal.targetDate != null)
                                'by ${DateFormat('d MMM y').format(goal.targetDate!)}',
                              if (_goalSeconds(goal, entries) case final s
                                  when s > 0)
                                '${formatDuration(s)} focused',
                            ].join(' · ')),
                          ],
                        ),
                      ),
                    const Divider(height: 40),
                    Text('Focus time', style: heading),
                    const SizedBox(height: 8),
                    Text('Today: ${formatDuration(total(timeByTask(entries, today, tomorrow)))}'
                        '   This week: ${formatDuration(total(week))}'),
                    if (week.isEmpty) ...[
                      const SizedBox(height: 6),
                      Text('Start a focus timer on a task to track its time.',
                          style: muted),
                    ],
                    for (final entry in week.take(12))
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: Text(entry.key),
                        trailing: Text(formatDuration(entry.value)),
                      ),
                    const Divider(height: 40),
                    Row(children: [
                      Expanded(
                          child: Text('Weekly review · $isoWeek',
                              style: heading)),
                      FilledButton.tonal(
                        onPressed: _writing ? null : _writeReview,
                        child: Text(_writing
                            ? 'Writing…'
                            : review == null
                                ? 'Write review'
                                : 'Write again'),
                      ),
                    ]),
                    const SizedBox(height: 10),
                    if (_writing) const LinearProgressIndicator(),
                    if (review != null)
                      SelectableText(review.body,
                          style: theme.textTheme.bodyMedium)
                    else
                      Text(
                          'Sends this week’s task names, focus time and goals to your AI provider.',
                          style: muted),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  int _goalSeconds(Goal goal, List<TimeEntry> entries) => entries
      .where((entry) => entry.goalId == goal.id)
      .fold(0, (sum, entry) => sum + entry.seconds);
}

/// Returns `(goal,)` to save, `(null,)` to delete, or null when cancelled.
class _GoalDialog extends StatefulWidget {
  const _GoalDialog({this.goal});
  final Goal? goal;

  @override
  State<_GoalDialog> createState() => _GoalDialogState();
}

class _GoalDialogState extends State<_GoalDialog> {
  late final _title = TextEditingController(text: widget.goal?.title);
  late DateTime? _date = widget.goal?.targetDate;
  late double _progress = (widget.goal?.progress ?? 0).toDouble();

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final first = DateTime(now.year - 1);
    final current = _date;
    final picked = await showDatePicker(
      context: context,
      initialDate:
          current == null || current.isBefore(first) ? now : current,
      firstDate: first,
      lastDate: DateTime(now.year + 20),
    );
    if (picked != null && mounted) setState(() => _date = picked);
  }

  void _save() {
    final title = _title.text.trim();
    if (title.isEmpty) return;
    final base = widget.goal ?? Goal(title: title);
    Navigator.pop(context, (
      base.copyWith(
        title: title,
        targetDate: _date,
        clearTargetDate: _date == null,
        progress: _progress.round(),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final date = _date;
    return AlertDialog(
      title: Text(widget.goal == null ? 'Add goal' : 'Edit goal'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(height: 8),
          TextField(
            controller: _title,
            autofocus: widget.goal == null,
            maxLength: 120,
            decoration: const InputDecoration(
                labelText: 'Goal', hintText: 'Get 5 new clients'),
            onSubmitted: (_) => _save(),
          ),
          Row(children: [
            Expanded(
              child: TextButton.icon(
                onPressed: _pickDate,
                icon: const Icon(Icons.event_outlined, size: 18),
                label: Text(date == null
                    ? 'Set a date'
                    : DateFormat('d MMM y').format(date)),
              ),
            ),
            if (date != null)
              IconButton(
                tooltip: 'Remove date',
                onPressed: () => setState(() => _date = null),
                icon: const Icon(Icons.close, size: 18),
              ),
          ]),
          Row(children: [
            Expanded(
              child: Slider(
                value: _progress,
                max: 100,
                divisions: 20,
                onChanged: (value) => setState(() => _progress = value),
              ),
            ),
            Text('${_progress.round()}%'),
          ]),
        ]),
      ),
      actions: [
        if (widget.goal != null)
          TextButton(
            onPressed: () => Navigator.pop(context, const (null,)),
            child: const Text('Delete'),
          ),
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
