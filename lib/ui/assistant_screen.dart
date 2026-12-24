import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:speech_to_text/speech_to_text.dart';
import '../controllers/noterr_controller.dart';
import '../models/coach.dart';
import '../models/note.dart';
import '../models/plan.dart';
import 'focus_session.dart';
import 'ai_connection_dialog.dart';
import '../services/calendar_service.dart';
import '../services/day_coach.dart';
import '../services/day_fit.dart';
import '../services/evening_reminder_service.dart';
import '../services/routine_assistant.dart';
import '../services/todo_draft.dart';
import 'day_fit_bar.dart';
import 'progress_screen.dart';

// Owned by the unlocked workspace and released when the user locks Noterr.
class AssistantSession {
  final focus = FocusSession();
  final calendar = CalendarService();
  final messages = <Map<String, String>>[];
  AiConnection? connection;
  RoutineDraft? draft;
  TodoDraft? todos;

  /// Answers to tap for the assistant's last question.
  List<String> choices = const [];
  DateTime? revision;
  bool aloud = false;
  bool loaded = false;
  bool autoSave = true;
  String goals = '';
  String? recommendedId;
  String? checkIn;

  /// Send [checkIn] straight away: the user tapped a button that says so.
  bool sendNow = false;

  /// The id of the to-do the user is asking about, shown as a chip.
  String? topic;
}

class AssistantScreen extends StatefulWidget {
  const AssistantScreen(
      {super.key,
      required this.controller,
      required this.session,
      this.client});

  /// Replaced in tests.
  final http.Client? client;
  final AssistantSession session;
  final NoterrController controller;
  @override
  State<AssistantScreen> createState() => _AssistantScreenState();
}

class _AssistantScreenState extends State<AssistantScreen> {
  final input = TextEditingController();
  late final inputFocus = FocusNode(onKeyEvent: _onKey);
  final speech = SpeechToText();
  final voice = FlutterTts();
  late final client = widget.client ?? http.Client();
  bool busy = false, listening = false;
  AssistantSession get session => widget.session;
  List<Map<String, String>> get messages => session.messages;
  bool get aloud => session.aloud;
  Plan? get routine =>
      widget.controller.plans.where((p) => p.id == routineId).firstOrNull;

  @override
  void initState() {
    super.initState();
    // "Chat about it": the to-do is set and the user types the question.
    if (session.topic != null && session.checkIn == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) inputFocus.requestFocus();
      });
    }
    if (session.checkIn != null) {
      input.text = session.checkIn!;
      session.checkIn = null;
      if (session.sendNow) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(send());
        });
      }
      session.sendNow = false;
    }
    if (!session.loaded) {
      final memory = widget.controller.assistantMemory;
      session.goals = memory['goals'] as String? ?? '';
      session.autoSave = memory['autoSave'] as bool? ?? true;
      session.connection ??= AiConnection.fromJson(memory['connection']);
      for (final message in (memory['messages'] as List? ?? const [])) {
        messages.add(Map<String, String>.from(message));
      }
      session.loaded = true;
    }
  }

  Future<void> preferences() async {
    var goals = session.goals;
    var save = session.autoSave;
    final memory = widget.controller.assistantMemory;
    final oldUrl = memory['calendarUrl'] as String? ?? '';
    var url = oldUrl;
    var calendarAi = memory['calendarAi'] == true;
    var obsidianAi = memory['obsidianAi'] == true;
    var autoMove = memory['autoMove'] != false;
    final facts = _facts.toList();
    final oldRules = _rules.join('\n');
    var rules = oldRules;
    final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => StatefulBuilder(
            builder: (context, refresh) => AlertDialog(
                    insetPadding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 22),
                    title: const Text('Planning memory'),
                    content: SingleChildScrollView(
                        child:
                            Column(mainAxisSize: MainAxisSize.min, children: [
                      const SizedBox(height: 8),
                      TextFormField(
                          initialValue: goals,
                          minLines: 3,
                          maxLines: 8,
                          maxLength: 4000,
                          decoration: const InputDecoration(
                              labelText: 'Goals, habits and limits',
                              hintText: 'Keep evenings free for family'),
                          onChanged: (value) => goals = value),
                      const SizedBox(height: 6),
                      TextFormField(
                          initialValue: rules,
                          minLines: 2,
                          maxLines: 8,
                          decoration: const InputDecoration(
                              labelText: 'How the AI should work',
                              helperText:
                                  'One rule per line. The AI adds rules as it learns.',
                              helperMaxLines: 2,
                              hintText: 'Keep answers short'),
                          onChanged: (value) => rules = value),
                      const SizedBox(height: 14),
                      SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Save plans automatically'),
                          value: save,
                          onChanged: (value) => refresh(() => save = value)),
                      SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('Move missed blocks'),
                          subtitle: const Text(
                              'Puts a missed one-time block into the next free time today, once.'),
                          value: autoMove,
                          onChanged: (value) =>
                              refresh(() => autoMove = value)),
                      const SizedBox(height: 14),
                      TextFormField(
                          initialValue: url,
                          autocorrect: false,
                          keyboardType: TextInputType.url,
                          decoration: const InputDecoration(
                              labelText: 'Private calendar link (read-only)',
                              helperMaxLines: 3,
                              helperText:
                                  'Google Calendar on the web: Settings, your calendar, “Secret address in iCal format”.'),
                          onChanged: (value) =>
                              refresh(() => url = value.trim())),
                      SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('AI can see my calendar'),
                          subtitle: const Text(
                              'Sends event names and times for the next two weeks to your provider.'),
                          value: calendarAi && url.isNotEmpty,
                          onChanged: url.isEmpty
                              ? null
                              : (value) => refresh(() => calendarAi = value)),
                      SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('AI can use my Obsidian notes'),
                          subtitle: Text(widget.controller.hasObsidianSync
                              ? 'Sends short parts of matching notes and this week’s daily notes to your provider.'
                              : 'Set your Obsidian folder first.'),
                          value: obsidianAi &&
                              widget.controller.hasObsidianSync,
                          onChanged: widget.controller.hasObsidianSync
                              ? (value) => refresh(() => obsidianAi = value)
                              : null),
                      if (facts.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        const Align(
                            alignment: Alignment.centerLeft,
                            child: Text('Remembered about you')),
                        for (final fact in facts.toList())
                          ListTile(
                              contentPadding: EdgeInsets.zero,
                              dense: true,
                              title: Text(fact),
                              trailing: IconButton(
                                  tooltip: 'Forget',
                                  icon: const Icon(Icons.close, size: 18),
                                  onPressed: () =>
                                      refresh(() => facts.remove(fact)))),
                      ],
                      const SizedBox(height: 12),
                      const Text(
                          'Your notes stay encrypted. Your AI provider sees your goals, rules, saved facts, recent chat, routine, and to-dos for today and tomorrow.'),
                    ])),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Cancel')),
                      FilledButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: const Text('Save')),
                    ])));
    if (!mounted || accepted != true) return;
    if (url.isNotEmpty && CalendarService.parseUrl(url) == null) {
      notice('That calendar link doesn’t look right. It should start with https.');
      url = oldUrl;
    }
    setState(() {
      session.goals = goals;
      session.autoSave = save;
    });
    await widget.controller.rememberPlanning({
      'goals': goals,
      'autoSave': save,
      'autoMove': autoMove,
      'calendarUrl': url,
      'calendarAi': calendarAi && url.isNotEmpty,
      'obsidianAi': obsidianAi,
      'facts': facts,
      if (rules != oldRules) 'rules': _cleanRules(rules.split('\n')),
    });
    if (url == oldUrl) return;
    if (url.isEmpty) {
      session.calendar.clear();
      return;
    }
    try {
      await session.calendar.load(url, force: true);
      notice('Calendar connected.');
    } catch (_) {
      notice('Couldn’t read that calendar. Check the link.');
    }
  }

  List<String> get _facts =>
      (widget.controller.assistantMemory['facts'] as List? ?? const [])
          .whereType<String>()
          .toList();

  List<String> get _rules =>
      (widget.controller.assistantMemory['rules'] as List? ?? const [])
          .whereType<String>()
          .toList();

  static List<String> _cleanRules(List<String> lines) => _merge(const [], [
        for (final line in lines)
          if (line.trim() case final text when text.isNotEmpty)
            text.length > 200 ? text.substring(0, 200) : text,
      ], 30);

  /// [saved] plus [added] without doubles; the oldest go when it gets full.
  static List<String> _merge(List<String> saved, List<String> added, int max) {
    final all = [...saved];
    final known = saved.map((line) => line.toLowerCase()).toSet();
    for (final line in added) {
      if (known.add(line.toLowerCase())) all.add(line);
    }
    return all.sublist(all.length > max ? all.length - max : 0);
  }

  Future<void> _learn(
      List<String> facts, List<String> rules, List<String> forget) {
    List<String> keep(List<String> saved) =>
        saved.where((line) => !forget.contains(line)).toList();
    return widget.controller.rememberPlanning({
      'facts': _merge(keep(_facts), facts, 60),
      'rules': _merge(keep(_rules), rules, 30),
    });
  }

  /// Everything the assistant may use for [question]. The calendar and
  /// Obsidian are read only when the user switched them on.
  Future<PlanningContext> _planningContext(String question,
      List<ChecklistItem> tasks, List<ChecklistItem> tomorrow) async {
    final now = DateTime.now();
    final memory = widget.controller.assistantMemory;
    final url = memory['calendarUrl'] as String? ?? '';
    var events = const <CalendarEvent>[];
    if (memory['calendarAi'] == true && url.isNotEmpty) {
      try {
        events = await session.calendar.load(url);
      } catch (_) {
        events = session.calendar.events;
        notice(events.isEmpty
            ? 'Couldn’t read your calendar. Planning without it.'
            : 'Couldn’t refresh your calendar. Using the last copy.');
      }
    }
    var notes = '';
    if (memory['obsidianAi'] == true && widget.controller.hasObsidianSync) {
      try {
        notes = await widget.controller.obsidian
            .notesFor(question, now)
            .timeout(const Duration(seconds: 10));
      } catch (_) {
        notice('Couldn’t read your Obsidian notes this time.');
      }
    }
    final today = dateOnly(now);
    final next = DateTime(today.year, today.month, today.day + 1);
    final parents = {...parentIdsIn(tasks), ...parentIdsIn(tomorrow)};
    final all = [...tasks, ...tomorrow];
    final topic = all.indexWhere((task) => task.id == session.topic);
    final energy = widget.controller.energyToday;
    final time = widget.controller.timeEntries;
    return PlanningContext(
      energy: energy,
      fit: dayFit(
          board: tasks,
          now: now,
          energy: energy,
          time: time,
          // Only the calendar the AI may see.
          events: events),
      pace: guessPace(widget.controller.notes, time, now),
      facts: _facts,
      rules: _rules,
      goals: widget.controller.goals,
      events: [
        for (final event in events)
          if (event.end.isAfter(today)) event,
      ],
      notes: notes,
      taskIds: {
        for (final (i, task) in tasks.indexed)
          if (!task.done && !NoterrController.hasTimeOn(task, now)) i: task.id,
      },
      sections: widget.controller.taskSections,
      todos: {
        for (final (i, task) in all.indexed)
          i: _todoRef(task, i < tasks.length ? today : next, parents[task.id]),
      },
      topic: topic == -1 ? null : topic,
    );
  }

  TodoRef _todoRef(ChecklistItem task, DateTime day, String? parentId) =>
      TodoRef(
        id: task.id,
        text: task.text.trim(),
        day: day,
        done: task.done,
        blockId:
            NoterrController.hasTimeOn(task, day) ? task.planItemId : null,
        parentId: parentId,
      );

  /// The to-do the user is asking about, while it is on today's or
  /// tomorrow's list.
  ChecklistItem? get _topicTask {
    final id = session.topic;
    if (id == null) return null;
    final now = DateTime.now();
    return [
      ...?widget.controller.todayTodoNote?.checklist,
      ...?widget.controller
          .boardFor(DateTime(now.year, now.month, now.day + 1))
          ?.checklist,
    ].where((task) => task.id == id && task.text.trim().isNotEmpty).firstOrNull;
  }

  static bool get _desktop => const {
        TargetPlatform.macOS,
        TargetPlatform.windows,
        TargetPlatform.linux
      }.contains(defaultTargetPlatform);

  /// On a computer Enter sends and Shift+Enter starts a new line. Phone
  /// keyboards have no Shift+Enter, so there Enter stays a new line.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final enter = event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    // While a word is still being composed, Enter only confirms that word.
    if (!_desktop ||
        !enter ||
        event is KeyUpEvent ||
        input.value.isComposingRangeValid) {
      return KeyEventResult.ignored;
    }
    if (HardwareKeyboard.instance.isShiftPressed) {
      final value = input.value;
      final at = value.selection.isValid
          ? value.selection
          : TextSelection.collapsed(offset: value.text.length);
      input.value = TextEditingValue(
          text: value.text.replaceRange(at.start, at.end, '\n'),
          selection: TextSelection.collapsed(offset: at.start + 1));
    } else if (event is KeyDownEvent) {
      unawaited(send());
    }
    return KeyEventResult.handled;
  }

  Future<void> ask(String text) async {
    if (busy || listening) return;
    input.text = text;
    await send();
  }

  /// Plans the day, after asking once a day how the user feels.
  Future<void> _planDay() async {
    if (widget.controller.energyToday == null) {
      final energy = await askEnergy(context);
      if (!mounted) return;
      if (energy != null) await widget.controller.setEnergyToday(energy);
      if (!mounted) return;
    }
    await ask(planDayPrompt);
  }

  @override
  void dispose() {
    if (busy && messages.lastOrNull?['role'] == 'user') messages.removeLast();
    client.close();
    if (speech.isListening) speech.cancel();
    voice.stop();
    input.dispose();
    inputFocus.dispose();
    super.dispose();
  }

  void notice(String text) {
    if (mounted)
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> configure() async {
    final result = await showDialog<AiConnection>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.26),
      builder: (_) => AiConnectionDialog(connection: session.connection),
    );
    if (!mounted || result == null) return;
    final next = result.key.isEmpty ? null : result;
    setState(() => session.connection = next);
    await widget.controller.rememberPlanning({'connection': next?.toJson()});
  }

  Future<void> dictate() async {
    try {
      if (listening) {
        await speech.stop();
        return;
      }
      await voice.stop();
      if (!mounted) return;
      final ready = await speech.initialize(onStatus: (s) {
        if (mounted) setState(() => listening = s == 'listening');
      }, onError: (_) {
        if (mounted) setState(() => listening = false);
        notice('Couldn’t hear you. Check microphone access or type instead.');
      });
      if (!mounted) return;
      if (!ready) {
        notice('Speech recognition is unavailable. Check permissions.');
        return;
      }
      final prefix = input.text.trim();
      await speech.listen(onResult: (result) {
        if (!mounted || busy) return;
        final text = '$prefix ${result.recognizedWords}'.trim();
        input.value = TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length));
      });
    } catch (_) {
      notice('Microphone unavailable. You can still type.');
    }
  }

  Future<void> speak(String text) async {
    try {
      await voice.stop();
      if (mounted && aloud) await voice.speak(text);
    } catch (_) {
      notice('Voice playback unavailable.');
    }
  }

  Future<void> send() async {
    final text = input.text.trim();
    if (text.isEmpty || busy || listening) return;
    if (session.connection == null) await configure();
    if (!mounted || session.connection == null || !widget.controller.isUnlocked)
      return;
    final current = routine;
    if (current?.isActive == false) {
      notice('Resume My routine under Plans first.');
      return;
    }
    final todayTasks = widget.controller.todayTodoNote?.checklist
            .where((item) => item.text.trim().isNotEmpty)
            .toList() ??
        [];
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    final tomorrowTasks = widget.controller
            .boardFor(tomorrow)
            ?.checklist
            .where((item) => item.text.trim().isNotEmpty)
            .toList() ??
        [];
    TodoDraft? todos;
    var choices = const <String>[];
    final spent = {
      for (final entry in timeByTask(widget.controller.timeEntries,
          DateTime(2000), DateTime.now().add(const Duration(days: 1))))
        entry.key.toLowerCase(): entry.value ~/ 60,
    };
    final all = [...todayTasks, ...tomorrowTasks];
    final position = {for (final (i, task) in all.indexed) task.id: i};
    final parents = {
      ...parentIdsIn(todayTasks),
      ...parentIdsIn(tomorrowTasks)
    };
    final usual = usualMinutes(widget.controller.timeEntries, now);
    Map<String, dynamic> details(ChecklistItem task) => {
          if (task.sectionId != null) 'section': task.sectionId,
          if (task.minutes != null) 'minutes': task.minutes,
          if (task.minutes == null && usual[taskKey(task.text)] != null)
            'usualMinutes': usual[taskKey(task.text)],
          if (position[parents[task.id]] case final at?) 'stepOf': 'T${at + 1}',
        };
    final remembered = <String>[];
    final rules = <String>[];
    final forgotten = <String>[];
    String? recommendation;
    final user = {'role': 'user', 'content': text};
    setState(() {
      busy = true;
      // A change that was never confirmed is dropped; keep the chat honest.
      if (_hasDraft) {
        messages.last['content'] =
            '${messages.last["content"]}\n\nNot saved.';
      }
      messages.add(user);
      input.clear();
      session.draft = null;
      session.todos = null;
      session.choices = const [];
    });
    try {
      final extras = await _planningContext(text, todayTasks, tomorrowTasks);
      if (!mounted) return;
      final (answer, proposal) = await RoutineAssistant(client).reply(
          session.connection!,
          current,
          messages.reversed.take(31).toList().reversed.toList(),
          goals: session.goals,
          extras: extras,
          onRemember: remembered.addAll,
          onRules: rules.addAll,
          onForget: forgotten.addAll,
          onTodos: (draft) => todos = draft,
          onQuestion: (options) => choices = options,
          onSuggestion: (index) => recommendation = todayTasks[index].id,
          tasks: [
            for (final task in todayTasks)
              {
                'day': 'today',
                'task': task.text,
                'done': task.done,
                'priority': task.isFocus,
                ...details(task),
                if (task.carriedFrom != null && !task.done) ...{
                  'leftOver': true,
                  'daysOpen':
                      daysOpen(widget.controller.notes, task, DateTime.now()),
                },
                if ((spent[taskKey(task.text)] ?? 0) > 0)
                  'minutesSpent': spent[taskKey(task.text)],
              },
            for (final task in tomorrowTasks)
              {
                'day': dayKey(tomorrow),
                'task': task.text,
                'done': task.done,
                ...details(task),
              }
          ]);
      if (!mounted) return;
      session.recommendedId = recommendation;
      session.revision = current?.updatedAt;
      session.draft = proposal;
      session.todos = todos;
      session.choices = choices;
      final summary = [
        answer,
        if (proposal != null) ...proposal.changes,
        if (todos != null) todos!.labels.join('\n'),
        if (forgotten.isNotEmpty) 'Forgot: ${forgotten.join('; ')}',
        if (remembered.isNotEmpty) 'Remembered: ${remembered.join('; ')}',
        if (rules.isNotEmpty) 'Learned: ${rules.join('; ')}',
      ].join('\n\n');
      messages.add({'role': 'assistant', 'content': summary});
      if (remembered.isNotEmpty || rules.isNotEmpty || forgotten.isNotEmpty) {
        await _learn(remembered, rules, forgotten);
      }
      // Taking something away always waits for a tap.
      if (session.autoSave && !_removesSomething) {
        await _saveDraft();
      }
      if (mounted && aloud) speak(messages.last['content']!);
    } catch (error) {
      if (!mounted) return;
      if (messages.lastOrNull?['role'] != 'user') {
        notice('Check Plans to confirm the change.');
        return;
      }
      messages.removeLast();
      input.text = text;
      notice(error is StateError &&
              error.message.startsWith('Provider returned')
          ? error.message
          : error is FormatException
              ? 'The provider sent an unreadable reply. Your message is ready to retry.'
              : 'Couldn’t reach the provider. Check your connection and retry.');
    } finally {
      if (mounted) {
        setState(() => busy = false);
        // The box is off while the reply loads; put the cursor back.
        if (_desktop) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) inputFocus.requestFocus();
          });
        }
        if (messages.lastOrNull?['role'] == 'assistant') await _saveHistory();
      }
    }
  }

  Future<void> _saveHistory() async {
    try {
      await widget.controller.rememberPlanning(
          {'messages': messages.reversed.take(200).toList().reversed.toList()});
    } catch (_) {
      notice('Could not save chat memory.');
    }
  }

  Future<void> apply() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await _saveDraft();
      await _saveHistory();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  bool get _hasDraft => session.draft != null || session.todos != null;

  bool get _removesSomething =>
      session.draft?.removesBlocks == true ||
      session.todos?.hasRemovals == true;

  Future<void> discard() async {
    if (busy) return;
    setState(() {
      session.draft = null;
      session.todos = null;
      messages.last['content'] =
          '${messages.last["content"]}\n\nNot saved. Nothing was changed.';
    });
    await _saveHistory();
  }

  Future<void> _saveTodos() async {
    final todos = session.todos;
    if (todos == null || !mounted || !widget.controller.isUnlocked) return;
    try {
      final focused = session.focus.task?.id;
      if (focused != null &&
          todos.changes.any((c) =>
              c.target?.id == focused &&
              const {TodoAction.done, TodoAction.remove, TodoAction.move}
                  .contains(c.action))) {
        session.focus.stop();
      }
      final applied = await widget.controller.applyTodos(todos.changes);
      unawaited(EveningReminderService.instance.reschedule());
      if (!mounted) return;
      session.todos = null;
      final missing = todos.changes.length - applied;
      messages.last['content'] = '${messages.last["content"]}\n\n'
          '${applied == 0 ? 'Nothing was changed: these to-dos are no longer there.' : 'To-do list updated.'}'
          '${applied > 0 && missing > 0 ? ' $missing no longer there, skipped.' : ''}';
    } catch (_) {
      notice('Couldn’t confirm the change. Check your list.');
    }
  }

  Future<void> _saveDraft() async {
    if (!_hasDraft || !widget.controller.isUnlocked) return;
    if (session.draft == null) return _saveTodos();
    if (routine?.updatedAt != session.revision) {
      notice('Your routine changed. Ask for a fresh plan.');
      return;
    }
    try {
      final plan = session.draft!.plan;
      final previous = routine;
      final now = DateTime.now();
      final changed = plan.itemsFor(now).where((item) {
        final old = previous?.items.where((i) => i.id == item.id).firstOrNull;
        return old?.textOn(now) != item.textOn(now);
      }).toList()
        ..sort((a, b) => a.textOn(now).compareTo(b.textOn(now)));
      await widget.controller.savePlan(plan);
      await widget.controller.linkBlocks(session.draft!.links);
      await widget.controller.dropBlocks(session.draft!.droppedToday);
      if (session.recommendedId == null) {
        for (final item in changed) {
          final task = widget.controller.openTasksToday
              .where((t) => t.planId == plan.id && t.planItemId == item.id)
              .firstOrNull;
          if (task != null) {
            session.recommendedId = task.id;
            break;
          }
        }
      }
      if (!mounted) return;
      session.draft = null;
      messages.last['content'] =
          '${messages.last["content"]}\n\nSaved to My routine.';
    } catch (_) {
      notice('Couldn’t confirm the save. Check Plans.');
      return;
    }
    await _saveTodos();
  }

  Widget _starters(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final topic = _topicTask;
    final ideas = topic != null
        ? [
            (Icons.lightbulb_outline_rounded, explainPrompt),
            if (!topic.done && topic.parentId == null)
              (Icons.format_list_numbered_rounded, stepsPrompt),
            (Icons.flag_outlined, firstStepPrompt),
            (Icons.schedule_rounded, 'How long will this take me?'),
          ]
        : const [
            (Icons.calendar_today_outlined, 'Plan my day with me.'),
            (Icons.schedule_rounded, 'Move my walk to 6 pm just for today.'),
            (
              Icons.center_focus_strong_rounded,
              'Add a focus block every weekday morning.'
            ),
            (Icons.checklist_rounded, 'Clean up my to-dos with me.'),
          ];
    return LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                    minHeight:
                        (box.maxHeight - 40).clamp(0.0, double.infinity)),
                child: Center(
                    child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 510),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    if (box.maxHeight >= 420) ...[
                      Container(
                          height: 52,
                          width: 52,
                          decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(15),
                              gradient: const LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [
                                    Color(0xFF42B5FF),
                                    Color(0xFF1474F5),
                                    Color(0xFF755CE8)
                                  ]),
                              boxShadow: [
                                BoxShadow(
                                    color:
                                        colors.primary.withValues(alpha: .18),
                                    blurRadius: 14,
                                    offset: const Offset(0, 5))
                              ]),
                          child: const Icon(Icons.auto_awesome_rounded,
                              size: 29, color: Colors.white)),
                      const SizedBox(height: 18),
                    ],
                    Text(topic != null ? 'Ask about this to-do' : 'What changed today?',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.headlineSmall?.copyWith(
                            fontSize: box.maxWidth < 400 ? 21 : 26,
                            letterSpacing: -.6,
                            fontWeight: FontWeight.w700)),
                    const SizedBox(height: 8),
                    Text(
                        session.autoSave
                            ? 'Changes save by themselves.'
                            : 'You check changes before saving.',
                        style: theme.textTheme.bodySmall,
                        textAlign: TextAlign.center),
                    const SizedBox(height: 24),
                    Material(
                        color: colors.surfaceContainerLowest,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                            side: BorderSide(color: colors.outlineVariant)),
                        child: Column(children: [
                          for (final (index, idea) in ideas.indexed) ...[
                            if (index != 0) const Divider(indent: 52),
                            ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 4),
                              leading: Icon(idea.$1,
                                  size: 20, color: colors.primary),
                              minLeadingWidth: 20,
                              title: Text(idea.$2,
                                  style: theme.textTheme.bodyMedium),
                              trailing: Icon(Icons.north_west_rounded,
                                  size: 16, color: colors.onSurfaceVariant),
                              // A to-do's questions are complete: send them.
                              onTap: () => topic != null
                                  ? ask(idea.$2)
                                  : input.text = idea.$2,
                            ),
                          ],
                        ])),
                  ]),
                )),
              ),
            ));
  }

  Widget _composer(ColorScheme colors) {
    final compact = MediaQuery.sizeOf(context).width < 500;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final gap = compact ? 10.0 : 16.0;
    final radius = BorderRadius.circular(22);
    return Padding(
      padding: EdgeInsets.only(
          top: keyboard ? 6 : 14,
          bottom: keyboard
              ? 8
              : compact
                  ? 16
                  : 24),
      child: Row(children: [
        IconButton.filledTonal(
          style: IconButton.styleFrom(
            fixedSize: const Size.square(44),
            backgroundColor: listening
                ? colors.errorContainer
                : colors.surfaceContainerLowest,
            foregroundColor: listening ? colors.error : colors.onSurface,
            side: BorderSide(color: colors.outlineVariant),
          ),
          tooltip: listening ? 'Stop listening' : 'Dictate',
          onPressed: busy ? null : dictate,
          icon: Icon(listening ? Icons.stop_circle : Icons.mic_none_rounded,
              size: 23),
        ),
        SizedBox(width: gap),
        Expanded(
            child: TextField(
          controller: input,
          focusNode: inputFocus,
          enabled: !busy && !listening,
          minLines: 1,
          maxLines: 4,
          style: const TextStyle(fontSize: 15, height: 1.4),
          decoration: InputDecoration(
            hintText: listening ? 'Listening…' : 'Ask, plan or add a to-do',
            hintMaxLines: 1,
            hintStyle: TextStyle(fontSize: 14, color: colors.onSurfaceVariant),
            isDense: true,
            contentPadding: EdgeInsets.symmetric(
                horizontal: compact ? 14 : 18, vertical: 13),
            filled: true,
            fillColor: colors.surfaceContainerLowest,
            enabledBorder: OutlineInputBorder(
                borderRadius: radius,
                borderSide: BorderSide(color: colors.outlineVariant)),
            disabledBorder: OutlineInputBorder(
                borderRadius: radius,
                borderSide: BorderSide(color: colors.outlineVariant)),
            focusedBorder: OutlineInputBorder(
                borderRadius: radius,
                borderSide: BorderSide(color: colors.primary, width: 1.5)),
          ),
        )),
        SizedBox(width: gap),
        IconButton.filled(
          style: IconButton.styleFrom(fixedSize: const Size.square(44)),
          tooltip: 'Send',
          onPressed: busy || listening ? null : send,
          icon: Icon(Icons.arrow_upward_rounded,
              size: 23,
              color: busy || listening
                  ? colors.onSurfaceVariant
                  : colors.onPrimary),
        ),
      ]),
    );
  }

  Widget _recommendation() {
    return ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) {
          final task = widget.controller.openTasksToday
              .where((task) => task.id == session.recommendedId)
              .firstOrNull;
          if (task == null) return const SizedBox.shrink();
          return Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Divider(),
                    const SizedBox(height: 12),
                    Text(task.text,
                        style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 10),
                    Wrap(spacing: 8, runSpacing: 6, children: [
                      FilledButton.icon(
                          onPressed: () => session.focus.start(context, task),
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: const Text('Start focus')),
                      TextButton(
                          onPressed: () async {
                            if (session.focus.task?.id == task.id)
                              session.focus.stop();
                            await widget.controller.toggleTodayTask(task);
                          },
                          child: const Text('Mark done')),
                    ]),
                  ]));
        });
  }

  Widget _conversation(ColorScheme colors) {
    final hasDraft = _hasDraft && !busy;
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.symmetric(vertical: 16),
      itemCount: messages.length + (hasDraft ? 1 : 0),
      itemBuilder: (context, index) {
        if (hasDraft && index == 0) {
          return Wrap(spacing: 10, runSpacing: 6, children: [
            FilledButton(
                onPressed: apply,
                child: Text(_removesSomething
                    ? 'Remove and save'
                    : 'Save these changes')),
            TextButton(onPressed: discard, child: const Text('Don’t change')),
          ]);
        }
        final message =
            messages[messages.length - 1 - index + (hasDraft ? 1 : 0)];
        final fromUser = message['role'] == 'user';
        return Align(
          alignment: fromUser ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            constraints: BoxConstraints(
                maxWidth: MediaQuery.sizeOf(context).width < 540
                    ? MediaQuery.sizeOf(context).width * .82
                    : 540),
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            margin: const EdgeInsets.only(bottom: 16),
            decoration: BoxDecoration(
              color: fromUser
                  ? colors.primaryContainer
                  : colors.surfaceContainerLowest,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText(message['content']!,
                      style: Theme.of(context).textTheme.bodyMedium),
                  if (!busy &&
                      !fromUser &&
                      index == 0 &&
                      session.recommendedId != null)
                    _recommendation(),
                  if (!busy &&
                      !fromUser &&
                      index == (hasDraft ? 1 : 0) &&
                      session.choices.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Wrap(spacing: 8, runSpacing: 8, children: [
                        for (final choice in session.choices)
                          ActionChip(
                              label: Text(choice),
                              onPressed: () => ask(choice)),
                      ]),
                    ),
                ]),
          ),
        );
      },
    );
  }

  Widget _shortcuts() {
    final topic = _topicTask;
    if (topic != null) {
      return Wrap(
        alignment: WrapAlignment.center,
        spacing: 12,
        runSpacing: 8,
        children: [
          TextButton.icon(
            onPressed: () => ask(explainPrompt),
            icon: const Icon(Icons.lightbulb_outline_rounded, size: 16),
            label: const Text('Explain'),
          ),
          if (!topic.done && topic.parentId == null)
            TextButton.icon(
              onPressed: () => ask(stepsPrompt),
              icon: const Icon(Icons.format_list_numbered_rounded, size: 16),
              label: const Text('Break into steps'),
            ),
          TextButton.icon(
            onPressed: () => ask(firstStepPrompt),
            icon: const Icon(Icons.flag_outlined, size: 16),
            label: const Text('First step'),
          ),
        ],
      );
    }
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 12,
      runSpacing: 8,
      children: [
        TextButton.icon(
          onPressed: busy || listening ? null : _planDay,
          icon: const Icon(Icons.auto_awesome_rounded, size: 16),
          label: const Text('Plan my day'),
        ),
        TextButton.icon(
          onPressed: () => input.text =
              'What should I do next? Pick one task and give me the first step.',
          icon: const Icon(Icons.bolt_rounded, size: 16),
          label: const Text('What’s next?'),
        ),
        TextButton.icon(
          onPressed: () => input.text =
              'Plan tomorrow with my open tasks and goals. Leave some free time.',
          icon: const Icon(Icons.calendar_today_outlined, size: 16),
          label: const Text('Plan tomorrow'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
        appBar: AppBar(
            title: const Text('Plan my day', overflow: TextOverflow.ellipsis),
            actions: [
              IconButton(
                  tooltip: 'Goals and time',
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                          builder: (_) =>
                              ProgressScreen(controller: widget.controller))),
                  icon: const Icon(Icons.flag_outlined)),
              IconButton(
                  tooltip: 'Planning memory',
                  onPressed: busy ? null : preferences,
                  icon: const Icon(Icons.tune)),
              IconButton(
                  tooltip: aloud ? 'Mute replies' : 'Read replies aloud',
                  onPressed: () {
                    setState(() => session.aloud = !aloud);
                    if (!aloud) {
                      voice.stop();
                    } else if (messages.isNotEmpty && !busy && !listening) {
                      speak(messages.last['content']!);
                    }
                  },
                  icon: Icon(
                      aloud ? Icons.volume_up : Icons.volume_off_outlined)),
              if (session.connection != null &&
                  MediaQuery.sizeOf(context).width > 540)
                TextButton.icon(
                    onPressed: busy ? null : configure,
                    icon: const Icon(Icons.key_rounded, size: 17),
                    label: Text(session.connection!.provider.label))
              else
                IconButton(
                    tooltip: 'AI provider and key',
                    onPressed: busy ? null : configure,
                    icon: const Icon(Icons.key_outlined)),
            ]),
        body: SafeArea(
            child: Center(
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 760),
                    child: Padding(
                        padding: EdgeInsets.symmetric(
                            horizontal: MediaQuery.sizeOf(context).width < 500
                                ? 14
                                : 28),
                        child: Column(children: [
                          const SizedBox(height: 12),
                          FocusBar(session.focus, controller: widget.controller,
                              onBlocked: (prompt) {
                            final current = input.text.trim();
                            setState(() => session.topic = session.focus.task?.id);
                            input.text =
                                current.isEmpty ? prompt : '$current\n$prompt';
                          }),
                          ListenableBuilder(
                              listenable: widget.controller,
                              builder: (context, _) {
                                final tasks = widget.controller.openTasksToday;
                                if (tasks.isEmpty)
                                  return const SizedBox.shrink();
                                // Steps sit under their to-do and don't
                                // count as tasks of their own.
                                final steps = stepIdsIn(widget.controller
                                        .todayTodoNote?.checklist ??
                                    const []);
                                final left = tasks
                                    .where((t) => !steps.contains(t.id))
                                    .length;
                                final count = left == 0 ? tasks.length : left;
                                if (MediaQuery.viewInsetsOf(context).bottom > 0)
                                  return const SizedBox.shrink();
                                return ExpansionTile(
                                    backgroundColor:
                                        colors.surfaceContainerLowest,
                                    collapsedBackgroundColor:
                                        colors.surfaceContainerLowest,
                                    shape: RoundedRectangleBorder(
                                        borderRadius:
                                            BorderRadius.circular(14)),
                                    collapsedShape: RoundedRectangleBorder(
                                        borderRadius:
                                            BorderRadius.circular(14)),
                                    tilePadding: const EdgeInsets.symmetric(
                                        horizontal: 18),
                                    title: Text(count == 1
                                        ? '1 task left today'
                                        : '$count tasks left today'),
                                    children: [
                                      ConstrainedBox(
                                          constraints: BoxConstraints(
                                              maxHeight:
                                                  (MediaQuery.sizeOf(context)
                                                              .height *
                                                          .25)
                                                      .clamp(60, 180)),
                                          child: ListView(
                                              shrinkWrap: true,
                                              children: [
                                                for (final task in tasks)
                                                  ListTile(
                                                      contentPadding:
                                                          EdgeInsets.only(
                                                              left: steps.contains(
                                                                      task.id)
                                                                  ? 40
                                                                  : 16,
                                                              right: 16),
                                                      title: Text(task.text),
                                                      // Ask about this one.
                                                      onTap: () => setState(() =>
                                                          session.topic =
                                                              task.id),
                                                      leading: IconButton(
                                                          tooltip: 'Mark done',
                                                          icon: const Icon(Icons
                                                              .check_box_outline_blank),
                                                          onPressed: () async {
                                                            if (session.focus
                                                                    .task?.id ==
                                                                task.id)
                                                              session.focus
                                                                  .stop();
                                                            await widget
                                                                .controller
                                                                .toggleTodayTask(
                                                                    task);
                                                          }),
                                                      trailing: IconButton(
                                                          tooltip:
                                                              'Start Pomodoro',
                                                          icon: const Icon(Icons
                                                              .play_circle_outline),
                                                          onPressed: () =>
                                                              session.focus
                                                                  .start(
                                                                      context,
                                                                      task))),
                                              ]))
                                    ]);
                              }),
                          ListenableBuilder(
                              listenable: widget.controller,
                              builder: (context, _) {
                                final task = _topicTask;
                                if (task == null) return const SizedBox.shrink();
                                return Padding(
                                    padding: const EdgeInsets.only(top: 10),
                                    child: Align(
                                        alignment: Alignment.centerLeft,
                                        child: InputChip(
                                            avatar: const Icon(
                                                Icons.chat_bubble_outline_rounded,
                                                size: 16),
                                            label: ConstrainedBox(
                                                constraints:
                                                    const BoxConstraints(
                                                        maxWidth: 420),
                                                child: Text(
                                                    'About: ${task.text.trim()}',
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis)),
                                            deleteButtonTooltipMessage:
                                                'Stop asking about this to-do',
                                            onDeleted: () => setState(
                                                () => session.topic = null))));
                              }),
                          Expanded(
                              child: messages.isEmpty
                                  ? _starters(context)
                                  : _conversation(colors)),
                          if (busy) const LinearProgressIndicator(),
                          if (!busy &&
                              MediaQuery.viewInsetsOf(context).bottom == 0 &&
                              MediaQuery.sizeOf(context).height > 460)
                            _shortcuts(),
                          _composer(colors),
                        ]))))));
  }
}
