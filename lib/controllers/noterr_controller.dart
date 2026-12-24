import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';

import '../models/coach.dart';
import '../models/note.dart';
import '../models/plan.dart';
import '../services/day_fit.dart';
import '../services/local_vault.dart';
import '../services/obsidian_sync_service.dart';
import '../services/remote_sync_service.dart';
import '../services/vault_crypto.dart';
import '../services/todo_draft.dart';
import '../services/weekly_summary.dart';
import '../services/widget_publisher.dart';

enum SyncState { offline, idle, syncing, error }

enum PlanOccurrenceStatus { upcoming, today, completed, missed }

const _templateBoardName = 'System';
const _templateNoteTitle = '__noterr_templates_v1';
const _taskSectionsNoteTitle = '__noterr_task_sections_v1';
const _planBoardName = 'Plans';
const _planTag = 'noterr-plan-v1';
const Map<String, List<String>> _defaultTemplates = {
  'work': [
    'Choose today\'s one priority',
    'Clear urgent messages',
    'Deep work block',
    'Follow up before closing work',
  ],
  'calls': [
    'List people to call',
    'Make the important call first',
    'Send recap or next step',
  ],
  'shopping': [
    'Check pantry/fridge',
    'List essentials',
    'Buy only what is needed',
  ],
  'prayer': ['Fajr', 'Dhuhr', 'Asr', 'Maghrib', 'Isha', 'Quran / reflection'],
  'project': [
    'Define next milestone',
    'Pick one blocker',
    'Ship one small improvement',
    'Write next action',
  ],
};

class DueChecklistReminder {
  const DueChecklistReminder({required this.note, required this.item});

  final Note note;
  final ChecklistItem item;

  String get key =>
      '${note.id}:${item.id}:${item.reminderAt?.toIso8601String()}';
}

class NoterrController extends ChangeNotifier {
  NoterrController({
    required LocalVault localVault,
    required RemoteSyncService remote,
    required WidgetPublisher widgetPublisher,
    ObsidianSyncService? obsidianSync,
  })  : _localVault = localVault,
        _remote = remote,
        _widgetPublisher = widgetPublisher,
        _obsidian = obsidianSync ?? ObsidianSyncService();

  final LocalVault _localVault;
  final RemoteSyncService _remote;
  final WidgetPublisher _widgetPublisher;
  final ObsidianSyncService _obsidian;

  final List<Note> _notes = [];
  final Set<String> _dirtyNoteIds = {};
  SecretKey? _key;
  StreamSubscription<RemoteNoteEnvelope>? _remoteSub;
  Timer? _syncTimer;
  Timer? _dailyTimer;
  Timer? _obsidianPollTimer;
  Timer? _cloudRetryTimer;
  bool _obsidianSyncRunning = false;
  // The first sync after joining compares every note with the server, so a
  // device that synced before (or with another server) uploads what the
  // server is missing instead of trusting its old "last pulled" time.
  bool _needsFullSync = true;
  Future<void>? _syncInFlight;
  String? _weeklyRunKey;
  String _deviceId = '';
  String? _activeVaultSalt;
  DateTime? _lastPulledAt;
  DateTime? _lastSyncAt;
  DateTime? _lastPushAt;
  DateTime? _lastRemoteEventAt;
  int _lastPulledCount = 0;
  int _lastPushedCount = 0;
  SyncState _syncState = SyncState.offline;
  String? _error;
  final _allDone = StreamController<int>.broadcast();

  /// Fires with the number of tasks when a change made here ticks the last
  /// open task on today's list. Changes from other devices don't count.
  Stream<int> get allDoneToday => _allDone.stream;

  bool get isUnlocked => _key != null;
  bool get hasCloud => _remote.isAvailable;
  bool get isSignedIn => !hasCloud || _remote.currentUserId != null;
  SyncState get syncState => _syncState;
  String? get error => _error;
  String get deviceId => _deviceId;
  List<String> get taskSections {
    final note = _notes
        .where((n) => n.title == _taskSectionsNoteTitle && !n.isDeleted)
        .firstOrNull;
    if (note == null) return const [];
    try {
      return List.unmodifiable(
        uniqueSectionNames((jsonDecode(note.body) as List).whereType<String>()),
      );
    } catch (_) {
      return const [];
    }
  }

  /// Trimmed, non-empty names, each once. "Work" and "work" are the same
  /// section (tasks match sections without case), so only the first stays.
  @visibleForTesting
  static List<String> uniqueSectionNames(Iterable<String> names) {
    final seen = <String>{};
    return [
      for (final name in names.map((s) => s.trim()))
        if (name.isNotEmpty && seen.add(name.toLowerCase())) name,
    ];
  }

  Future<void> setTaskSections(List<String> sections) async {
    final taskSections = uniqueSectionNames(sections);
    final validIds = taskSections.map((s) => s.toLowerCase()).toSet();
    for (final note in _notes.where((n) => n.supportsChecklist)) {
      var changed = false;
      final items = note.checklist.map((item) {
        final section = item.sectionId;
        if (section != null && !validIds.contains(section.toLowerCase())) {
          changed = true;
          return item.copyWith(clearSectionId: true);
        }
        return item;
      }).toList();
      if (changed) {
        await updateNote(note.copyWith(checklist: items));
      }
    }
    final existing = _notes
        .where((n) => n.title == _taskSectionsNoteTitle && !n.isDeleted)
        .firstOrNull;
    final note = (existing ??
            Note.blank(_deviceId, type: NoteType.note).copyWith(
              title: _taskSectionsNoteTitle,
              boardName: _templateBoardName,
              isArchived: true,
              popOnDesktop: false,
              showOnMobileWidget: false,
            ))
        .copyWith(body: jsonEncode(taskSections));
    await updateNote(note);
  }

  Future<void> renameTaskSection(String oldName, String newName) async {
    for (final note in _notes.where((n) => n.supportsChecklist)) {
      var changed = false;
      final items = note.checklist.map((item) {
        if (item.sectionId?.toLowerCase() == oldName.toLowerCase()) {
          changed = true;
          return item.copyWith(sectionId: newName);
        }
        return item;
      }).toList();
      if (changed) await updateNote(note.copyWith(checklist: items));
    }
  }

  String? get syncAccountId => _remote.currentUserId;
  DateTime? get lastSyncAt => _lastSyncAt;
  DateTime? get lastPushAt => _lastPushAt;
  DateTime? get lastRemoteEventAt => _lastRemoteEventAt;
  int get lastPulledCount => _lastPulledCount;
  int get lastPushedCount => _lastPushedCount;

  /// Returns true if this device has never set a PIN / passphrase.
  Future<bool> isFirstTimeSetup() =>
      _localVault.hasSavedPassphrase().then((v) => !v);

  // ── Obsidian sync ──────────────────────────────────────────────────────────
  ObsidianSyncService get obsidian => _obsidian;
  bool get hasObsidianSync => _obsidian.isConfigured;

  Future<void> saveObsidianConfig(ObsidianSyncConfig config) async {
    await _obsidian.saveConfig(config);
    // Immediately write every note to the new vault if unlocked.
    unawaited(_obsidianSyncAll());
    _startObsidianPollTimer();
    notifyListeners();
  }

  Future<void> clearObsidianConfig() async {
    _obsidianPollTimer?.cancel();
    await _obsidian.clearConfig();
    notifyListeners();
  }

  List<Note> get notes => List.unmodifiable(_notes);

  List<Plan> get plans {
    final values = <Plan>[];
    for (final note in _notes) {
      if (note.isDeleted ||
          note.boardName != _planBoardName ||
          !note.tags.contains(_planTag)) {
        continue;
      }
      try {
        values.add(
          Plan.fromJson(
            Map<String, dynamic>.from(jsonDecode(note.body) as Map),
          ),
        );
      } catch (_) {
        // Keep a malformed imported plan from affecting the daily board.
      }
    }
    values.sort((a, b) {
      if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });
    return List.unmodifiable(values);
  }

  List<PlanOccurrence> planOccurrences(
    DateTime start,
    DateTime end, {
    bool activeOnly = true,
  }) {
    final first = dateOnly(start);
    final last = dateOnly(end);
    if (last.isBefore(first)) return const [];
    final result = <PlanOccurrence>[];
    for (final plan in plans) {
      if (activeOnly && !plan.isActive) continue;
      var date = first;
      while (!date.isAfter(last)) {
        for (final item in plan.itemsFor(date)) {
          result.add(PlanOccurrence(plan: plan, item: item, date: date));
        }
        date = date.add(const Duration(days: 1));
      }
    }
    result.sort((a, b) {
      final dateOrder = a.date.compareTo(b.date);
      if (dateOrder != 0) return dateOrder;
      return a.item.text.toLowerCase().compareTo(b.item.text.toLowerCase());
    });
    return result;
  }

  PlanOccurrenceStatus planOccurrenceStatus(PlanOccurrence occurrence) {
    final matchingItems = _notes
        .where((note) => !note.isDeleted)
        .expand((note) => note.checklist)
        .where((item) {
      return item.planId == occurrence.plan.id &&
          item.planItemId == occurrence.item.id &&
          item.scheduledFor != null &&
          isSamePlanDate(item.scheduledFor!, occurrence.date);
    });
    if (matchingItems.any((item) => item.done)) {
      return PlanOccurrenceStatus.completed;
    }
    final today = dateOnly(DateTime.now());
    if (occurrence.date.isBefore(today)) return PlanOccurrenceStatus.missed;
    if (isSamePlanDate(occurrence.date, today)) {
      return PlanOccurrenceStatus.today;
    }
    return PlanOccurrenceStatus.upcoming;
  }

  Plan? planById(String? id) {
    if (id == null) return null;
    return plans.where((plan) => plan.id == id).firstOrNull;
  }

  Map<String, List<String>> get templates {
    final saved = _templateNote;
    if (saved == null || saved.body.trim().isEmpty) {
      return Map.unmodifiable(_defaultTemplates);
    }
    try {
      final raw = jsonDecode(saved.body) as Map<String, dynamic>;
      final parsed = raw.map((key, value) {
        final items = ((value as List?) ?? const [])
            .whereType<String>()
            .map((item) => item.trim())
            .where((item) => item.isNotEmpty)
            .toList();
        return MapEntry(key, items);
      })
        ..removeWhere((_, items) => items.isEmpty);
      if (parsed.isEmpty) return Map.unmodifiable(_defaultTemplates);
      return Map.unmodifiable(parsed);
    } catch (_) {
      return Map.unmodifiable(_defaultTemplates);
    }
  }

  Note? get _templateNote {
    for (final note in _notes) {
      if (!note.isDeleted &&
          note.boardName == _templateBoardName &&
          note.title == _templateNoteTitle) {
        return note;
      }
    }
    return null;
  }

  Note? _planNoteById(String id) {
    for (final note in _notes) {
      if (note.isDeleted ||
          note.boardName != _planBoardName ||
          !note.tags.contains(_planTag)) {
        continue;
      }
      try {
        final plan = Plan.fromJson(
          Map<String, dynamic>.from(jsonDecode(note.body) as Map),
        );
        if (plan.id == id) return note;
      } catch (_) {}
    }
    return null;
  }

  Future<void> savePlan(Plan value) async {
    final plan = value.copyWith(updatedAt: DateTime.now().toUtc());
    final encoded = const JsonEncoder.withIndent('  ').convert(plan.toJson());
    final existing = _planNoteById(plan.id);
    final previous = plan.id == routineId ? planById(plan.id) : null;
    if (existing == null) {
      final note = Note.blank(_deviceId, type: NoteType.note).copyWith(
        title: plan.title,
        body: encoded,
        boardName: _planBoardName,
        tags: [_planTag, 'plan:${plan.id}'],
        isArchived: true,
        isPinned: false,
        popOnDesktop: false,
        showOnMobileWidget: false,
      );
      _notes.add(note);
      await _persistAndPush(note);
    } else {
      await updateNote(
        existing.copyWith(
          title: plan.title,
          body: encoded,
          tags: [_planTag, 'plan:${plan.id}'],
          isArchived: true,
          popOnDesktop: false,
          showOnMobileWidget: false,
        ),
      );
    }
    final board = todayTodoNote;
    if (previous != null && board != null) {
      final day = board.dayKey;
      final before = {
        for (final item in previous.itemsFor(day)) item.id: item.textOn(day)
      };
      final after = {
        for (final item in plan.itemsFor(day)) item.id: item.textOn(day)
      };
      var changed = false;
      final tasks = board.checklist.map((task) {
        final text = after[task.planItemId];
        if (task.done ||
            task.planId != plan.id ||
            text == null ||
            text == task.text ||
            task.text != before[task.planItemId]) return task;
        changed = true;
        final start = routineStart(text, day);
        if (task.reminderAt != null &&
            task.reminderAt != routineStart(task.text, day)) {
          return task.copyWith(text: text);
        }
        return task.copyWith(
            text: text,
            reminderAt: start,
            clearReminder: start == null || !start.isAfter(DateTime.now()),
            reminderDone: false);
      }).toList();
      if (changed) await updateNote(board.copyWith(checklist: tasks));
    }
    await _materializePlanItemsForToday();
  }

  Future<void> setPlanActive(Plan plan, bool active) async {
    await savePlan(plan.copyWith(isActive: active));
    if (!active) await _removePendingPlanTasksFromToday(plan.id);
  }

  Future<void> deletePlan(Plan plan) async {
    final note = _planNoteById(plan.id);
    if (note == null) return;
    await _removePendingPlanTasksFromToday(plan.id);
    await softDeleteNote(note);
  }

  Future<void> _removePendingPlanTasksFromToday(String planId) async {
    final today = todayTodoNote;
    if (today == null) return;
    final pending = today.checklist
        .where((item) => item.planId == planId && !item.done)
        .toList();
    if (pending.isEmpty) return;
    await updateNote(
      today.copyWith(
        checklist: today.checklist
            .where((item) => item.planId != planId || item.done)
            .toList(),
        deletedChecklistItemKeys: _deletedChecklistKeys(today, pending),
      ),
    );
  }

  List<Note> visibleNotes({
    String query = '',
    String? boardName,
    String? tag,
    bool archived = false,
    bool trash = false,
  }) {
    return _notes.where((note) {
      if (trash) return note.isDeleted && note.matchesQuery(query);
      if (archived != note.isArchived) return false;
      if (note.isDeleted) return false;
      if (boardName != null &&
          boardName.isNotEmpty &&
          note.boardName != boardName) {
        return false;
      }
      if (tag != null && tag.isNotEmpty && !note.tags.contains(tag)) {
        return false;
      }
      return note.matchesQuery(query);
    }).toList()
      ..sort((a, b) {
        if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
        return b.updatedAt.compareTo(a.updatedAt);
      });
  }

  List<String> get allTags {
    final tags = _notes.expand((note) => note.tags).toSet().toList();
    tags.sort();
    return tags;
  }

  List<String> get allBoards {
    final boards = _notes
        .where((note) => !note.isDeleted)
        .map(
          (note) => note.boardName.trim().isEmpty ? 'Personal' : note.boardName,
        )
        .toSet()
        .toList();
    if (boards.isEmpty) boards.add('Personal');
    boards.sort();
    return boards;
  }

  Note? get todayTodoNote {
    final now = DateTime.now();
    return _notes.where((note) {
      return !note.isDeleted &&
          !note.isArchived &&
          note.supportsChecklist &&
          note.boardName == 'Today' &&
          _isSameLocalDay(note.dayKey, now);
    }).firstOrNull;
  }

  List<Note> get stickyNotes {
    return _notes.where((note) {
      return !note.isDeleted &&
          !note.isArchived &&
          note.id != todayTodoNote?.id &&
          !_isFutureDailyBoard(note) &&
          note.type != NoteType.checklist;
    }).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  List<Note> get workspaceItems {
    final daily = todayTodoNote;
    return daily == null ? const [] : [daily];
  }

  List<Note> get historyNotes {
    final oldest = DateTime.now().toUtc().subtract(const Duration(days: 365));
    return _notes.where((note) {
      return !note.isDeleted &&
          note.isArchived &&
          note.boardName == 'History' &&
          note.createdAt.isAfter(oldest);
    }).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  List<DueChecklistReminder> get dueChecklistReminders {
    final now = DateTime.now().toUtc();
    final reminders = <DueChecklistReminder>[];
    for (final note in _notes) {
      if (note.isDeleted || note.isArchived) continue;
      for (final item in note.checklist) {
        final dueAt = item.reminderAt;
        if (item.done || item.reminderDone || dueAt == null) continue;
        if (!dueAt.toUtc().isAfter(now)) {
          reminders.add(DueChecklistReminder(note: note, item: item));
        }
      }
    }
    reminders.sort((a, b) => a.item.reminderAt!.compareTo(b.item.reminderAt!));
    return reminders;
  }

  // ── Weekly summary ───────────────────────────────────────────────────────

  static const weeklySummaryBoard = 'Weekly Summary';

  /// Writes the weekly summary as a Noterr note and an Obsidian page.
  ///
  /// From Sunday 06:00 it summarises the current week so far (Monday to
  /// today). From Monday on, it writes the finished Monday-to-Sunday summary
  /// for the week before, once, and tags it `final`. Safe to call often.
  Future<void> maybeWriteWeeklySummary({DateTime? now}) async {
    if (_key == null) return;
    final at = now ?? DateTime.now();
    final bool isFinal;
    final DateTime weekStart;
    if (at.weekday == DateTime.sunday) {
      if (at.hour < 6) return;
      weekStart = mondayOf(at);
      isFinal = false;
    } else {
      weekStart = mondayOf(at).subtract(const Duration(days: 7));
      isFinal = true;
    }
    final summary = WeeklySummary.compute(
      _notes,
      weekStart,
      until: isFinal ? null : at,
    );
    final runKey = '${summary.isoWeek}:${isFinal ? 'final' : _dayOnly(at)}';
    if (_weeklyRunKey == runKey) return;
    _weeklyRunKey = runKey;

    final title = 'Week ${summary.isoWeek}';
    final existing = _notes.where((note) {
      return !note.isDeleted &&
          note.boardName == weeklySummaryBoard &&
          note.title == title;
    }).firstOrNull;
    if (isFinal && existing != null && existing.tags.contains('final')) return;
    // Nothing happened that week (for example a fresh install): no page.
    if (summary.total == 0 && existing == null) return;

    final body = summary.toPlainText();
    final tags = ['weekly-summary', if (isFinal) 'final'];
    if (existing == null) {
      final note = Note.blank(_deviceId, type: NoteType.note).copyWith(
        title: title,
        body: body,
        boardName: weeklySummaryBoard,
        tags: tags,
        colorHex: 'E3F2FD',
        popOnDesktop: false,
        showOnMobileWidget: false,
      );
      _notes.add(note);
      await _persistAndPush(note);
    } else if (existing.body != body || !listEquals(existing.tags, tags)) {
      await updateNote(existing.copyWith(body: body, tags: tags));
    }

    if (_obsidian.isConfigured) {
      try {
        await _obsidian.writeWeeklySummary(
          summary.isoWeek,
          summary.toMarkdown(),
        );
      } catch (e) {
        debugPrint('[WeeklySummary] Obsidian write failed: $e');
      }
    }
  }

  // ── Planning the next day ────────────────────────────────────────────────

  /// The day an evening planning session is for. Reminders run from 21:00 to
  /// 00:00; the midnight one belongs to the evening before, so before 04:00
  /// the target is the day that has just started.
  DateTime get planningTargetDay {
    final now = DateTime.now();
    final today = _dayOnly(now);
    return now.hour < 4 ? today : today.add(const Duration(days: 1));
  }

  List<String> routineFor(DateTime day) {
    final plan = planById(routineId);
    if (plan == null || !plan.isActive) return [];
    return plan.itemsFor(day).map((i) => i.textOn(day)).toList()..sort();
  }

  /// The daily board for [planningTargetDay], if it exists yet.
  Note? get plannedDayNote => _dailyBoardFor(planningTargetDay);

  /// True once the user has written at least one task for the target day.
  /// Tasks carried over automatically don't count; they aren't a plan.
  bool get hasPlannedNextDay => isDayPlanned(planningTargetDay);

  /// Whether the user wrote any task of their own for [day], or timed
  /// blocks were planned for that day alone (for example by the assistant).
  bool isDayPlanned(DateTime day) {
    final routine = planById(routineId);
    if (routine != null &&
        routine.isActive &&
        routine.items.any((item) =>
            item.cadence == PlanCadence.once &&
            item.scheduledDate != null &&
            isSamePlanDate(item.scheduledDate!, day) &&
            item.occursOn(day, routine))) {
      return true;
    }
    final board = _dailyBoardFor(day);
    if (board == null) return false;
    return board.checklist.any(
      (item) => _isOwnPlannedTask(item) && item.text.trim().isNotEmpty,
    );
  }

  /// A task the user typed for that day, as opposed to one carried over from
  /// an earlier day or generated by a Plan.
  bool _isOwnPlannedTask(ChecklistItem item) =>
      item.carriedFrom == null && item.planId == null;

  /// The user's own tasks already planned for [planningTargetDay].
  List<String> get plannedOwnTasks {
    final board = plannedDayNote;
    if (board == null) return const [];
    return board.checklist
        .where((i) => _isOwnPlannedTask(i) && i.text.trim().isNotEmpty)
        .map((i) => i.text.trim())
        .toList();
  }

  /// Open tasks on today's board, shown at planning time so they can be
  /// ticked off before they carry over to the next day.
  List<ChecklistItem> get openTasksToday {
    final today = todayTodoNote;
    if (today == null) return const [];
    return today.checklist
        .where((item) => !item.done && item.text.trim().isNotEmpty)
        .toList();
  }

  /// Gets or creates the board for [planningTargetDay]. Written straight
  /// away, with its own [Note.noteDate], so a plan made at 21:00 is safe even
  /// if the app is killed overnight.
  Future<Note> ensurePlannedDayNote() async {
    return _ensureBoardFor(planningTargetDay);
  }

  /// The list for [day], if there is one yet.
  Note? boardFor(DateTime day) => _dailyBoardFor(day);

  Future<Note> _ensureBoardFor(DateTime day) async {
    final existing = _dailyBoardFor(day);
    if (existing != null) return existing;
    if (_isSameLocalDay(day, DateTime.now())) return ensureTodayTodoNote();
    final board = _newTodayBoard(day);
    _notes.add(board);
    await _persistAndPush(board);
    return board;
  }

  /// Replaces the user's own tasks on the planned board with [texts], keeping
  /// carried-over and Plan-generated ones. Blank lines and duplicates are
  /// dropped.
  Future<void> savePlannedTasks(List<String> texts) async {
    final board = await ensurePlannedDayNote();
    final carried =
        board.checklist.where((item) => !_isOwnPlannedTask(item)).toList();
    final seen = carried.map((i) => i.text.trim().toLowerCase()).toSet();
    final ownByText = {
      for (final item in board.checklist.where(_isOwnPlannedTask))
        item.text.trim().toLowerCase(): item,
    };
    final own = <ChecklistItem>[];
    for (final raw in texts) {
      final text = raw.trim();
      final key = text.toLowerCase();
      if (text.isEmpty || !seen.add(key)) continue;
      own.add(ownByText[key] ?? ChecklistItem(text: text));
    }
    await updateNote(board.copyWith(checklist: [...own, ...carried]));
  }

  Note? _dailyBoardFor(DateTime day) {
    return _notes.where((note) {
      return !note.isDeleted &&
          !note.isArchived &&
          _isDailyBoard(note) &&
          _isSameLocalDay(note.dayKey, day);
    }).firstOrNull;
  }

  Future<Note> ensureTodayTodoNote() async {
    await _rollDailyBoardIfNeeded();
    var note = todayTodoNote;
    final now = DateTime.now();
    final title = _dailyTitle(now);
    if (note != null) {
      if (note.title != title) {
        final updated = _touch(note.copyWith(title: title));
        await _persistAndPush(updated);
        note = updated;
      }
    } else {
      note = _newTodayBoard(now);
      _notes.add(note);
      await _persistAndPush(note);
    }
    return _materializePlanItems(note, now);
  }

  Future<void> _materializePlanItemsForToday() async {
    await ensureTodayTodoNote();
  }

  Future<Note> _materializePlanItems(Note note, DateTime value) async {
    final date = dateOnly(value);
    final activePlans = plans.where(
      (plan) => plan.isActive && plan.isInRange(date),
    );
    final occurrences = <PlanOccurrence>[
      for (final plan in activePlans)
        for (final item in plan.itemsFor(date))
          PlanOccurrence(plan: plan, item: item, date: date),
    ];
    if (occurrences.isEmpty) return note;

    final checklist = [...note.checklist];
    final existingIds = checklist.map((item) => item.id).toSet();
    final existingTexts = checklist
        .where((item) => !item.done)
        .map((item) => item.text.trim().toLowerCase())
        .where((text) => text.isNotEmpty)
        .toSet();
    final deletedIds = note.deletedChecklistItemKeys
        .where((key) => key.startsWith('id:'))
        .map((key) => key.substring(3))
        .toSet();
    var changed = false;
    for (final occurrence in occurrences) {
      final id = occurrence.id;
      final text = occurrence.item.textOn(date).trim();
      final start =
          occurrence.plan.id == routineId ? routineStart(text, date) : null;
      final reminder =
          start != null && start.isAfter(DateTime.now()) ? start : null;
      final carriedIndex = checklist.indexWhere((item) {
        return !item.done &&
            item.planId == occurrence.plan.id &&
            item.planItemId == occurrence.item.id;
      });
      if (carriedIndex != -1) {
        final current = checklist[carriedIndex];
        if (!existingIds.contains(id) &&
            !deletedIds.contains(id) &&
            (current.scheduledFor == null ||
                !isSamePlanDate(current.scheduledFor!, date))) {
          checklist[carriedIndex] = ChecklistItem(
            id: id,
            text: occurrence.plan.id == routineId ? text : current.text,
            done: current.done,
            isFocus: current.isFocus,
            carriedFrom: current.carriedFrom,
            reminderAt:
                occurrence.plan.id == routineId ? reminder : current.reminderAt,
            reminderDone:
                occurrence.plan.id != routineId && current.reminderDone,
            planId: occurrence.plan.id,
            planItemId: occurrence.item.id,
            scheduledFor: date,
            sectionId: current.sectionId,
            minutes: current.minutes,
          );
          _moveSteps(checklist, current.id, id);
          existingIds
            ..remove(current.id)
            ..add(id);
          changed = true;
        }
        continue;
      }
      if (text.isEmpty ||
          existingIds.contains(id) ||
          deletedIds.contains(id) ||
          existingTexts.contains(text.toLowerCase())) {
        continue;
      }
      // A block planned ahead for a to-do with the same words takes that
      // to-do's place, so the to-do isn't listed twice. Only for to-dos from
      // before today; a block made today is linked to its task by the
      // assistant itself.
      final same = occurrence.plan.id == routineId
          ? sameTaskForBlock(checklist, text, date,
              plannedAhead: dateOnly(note.createdAt.toLocal()).isBefore(date))
          : -1;
      if (same != -1) {
        final task = checklist[same];
        checklist[same] = ChecklistItem(
          id: id,
          text: text,
          isFocus: task.isFocus,
          carriedFrom: task.carriedFrom,
          reminderAt: reminder,
          planId: occurrence.plan.id,
          planItemId: occurrence.item.id,
          scheduledFor: date,
          sectionId: task.sectionId,
          minutes: task.minutes,
        );
        _moveSteps(checklist, task.id, id);
        existingIds
          ..remove(task.id)
          ..add(id);
        existingTexts.add(text.toLowerCase());
        changed = true;
        continue;
      }
      checklist.add(
        ChecklistItem(
          id: id,
          text: text,
          reminderAt: reminder,
          planId: occurrence.plan.id,
          planItemId: occurrence.item.id,
          scheduledFor: date,
        ),
      );
      existingIds.add(id);
      existingTexts.add(text.toLowerCase());
      changed = true;
    }
    if (!changed) return note;

    final updated = _touch(note.copyWith(checklist: checklist));
    await _persistAndPush(updated);
    return updated;
  }

  /// The open to-do that a new routine block with [text] on [day] stands
  /// for: same words, not a step, with no time of its own that day, and left
  /// from an earlier day or on a list written [plannedAhead] of the day.
  /// -1 when there is none.
  @visibleForTesting
  static int sameTaskForBlock(
      List<ChecklistItem> items, String text, DateTime day,
      {bool plannedAhead = false}) {
    final key = taskKey(text);
    final steps = stepIdsIn(items);
    return items.indexWhere((item) =>
        !item.done &&
        !steps.contains(item.id) &&
        (plannedAhead || item.carriedFrom != null) &&
        taskKey(item.text) == key &&
        (item.planId == null ||
            (item.planId == routineId && !hasTimeOn(item, day))));
  }

  Future<void> addTodayNote(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final note = await ensureTodayTodoNote();
    final body = note.body.trim();
    final nextBody = body.isEmpty ? trimmed : '$body\n\n$trimmed';
    await updateNote(note.copyWith(body: nextBody));
  }

  Future<void> addTodayTask(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final note = await ensureTodayTodoNote();
    await updateNote(
      note.copyWith(
        checklist: [
          ...note.checklist,
          ChecklistItem(text: trimmed),
        ],
        deletedChecklistItemKeys: _reviveChecklistText(
          note.deletedChecklistItemKeys,
          trimmed,
        ),
      ),
    );
  }

  Future<ChecklistItem> addTodayTaskAfter(ChecklistItem item) async {
    final note = await ensureTodayTodoNote();
    final items = [...note.checklist];
    final next = ChecklistItem(text: '');
    final index = items.indexWhere((current) => current.id == item.id);
    if (index == -1) {
      items.add(next);
    } else {
      items.insert(index + 1, next);
    }
    await updateNote(
      note.copyWith(
        checklist: items,
        deletedChecklistItemKeys: _reviveChecklistText(
          note.deletedChecklistItemKeys,
          next.text,
        ),
      ),
    );
    return next;
  }

  Future<void> updateTodayTask(ChecklistItem item, String text) async {
    final note = await ensureTodayTodoNote();
    await updateNote(
      note.copyWith(
        checklist: note.checklist
            .map(
              (current) => current.id == item.id
                  ? current.copyWith(text: text)
                  : current,
            )
            .toList(),
      ),
    );
  }

  Future<void> toggleTodayTask(ChecklistItem item) async {
    final note = await ensureTodayTodoNote();
    await updateNote(
      note.copyWith(checklist: withToggled(note.checklist, item.id)),
    );
  }

  Future<void> removeTodayTask(ChecklistItem item) async {
    final note = await ensureTodayTodoNote();
    await updateNote(
      note.copyWith(
        checklist:
            note.checklist.where((current) => current.id != item.id).toList(),
        deletedChecklistItemKeys: _deletedChecklistKeys(note, [item]),
      ),
    );
  }

  Future<ChecklistItem> addChecklistItem(Note note, {String text = ''}) async {
    final next = ChecklistItem(text: text);
    await updateNote(
      note.copyWith(
        checklist: [...note.checklist, next],
        deletedChecklistItemKeys: _reviveChecklistText(
          note.deletedChecklistItemKeys,
          text,
        ),
      ),
    );
    return next;
  }

  Future<ChecklistItem> addChecklistItemAfter(
    Note note,
    ChecklistItem item,
  ) async {
    // After a step comes another step of the same to-do, and a new to-do
    // stays in the section it was typed in.
    final next = ChecklistItem(
      text: '',
      parentId: item.parentId,
      sectionId: item.sectionId,
    );
    final items = [...note.checklist];
    final index = items.indexWhere((current) => current.id == item.id);
    if (index == -1) {
      items.add(next);
    } else {
      items.insert(index + 1, next);
    }
    await updateNote(
      note.copyWith(
        checklist: items,
        deletedChecklistItemKeys: _reviveChecklistText(
          note.deletedChecklistItemKeys,
          next.text,
        ),
      ),
    );
    return next;
  }

  Future<void> updateChecklistItem(
    Note note,
    ChecklistItem item,
    String text, {
    String? sectionId,
    bool changeSection = false,
  }) {
    return updateNote(
      note.copyWith(
        checklist: note.checklist
            .map(
              (current) => current.id == item.id
                  ? current.copyWith(
                      text: text,
                      sectionId: sectionId,
                      clearSectionId: changeSection && sectionId == null,
                    )
                  : current,
            )
            .toList(),
        deletedChecklistItemKeys: _reviveChecklistText(
          note.deletedChecklistItemKeys,
          text,
        ),
      ),
    );
  }

  /// Sets how long [item] is guessed to take, or clears it with null.
  Future<void> setTaskMinutes(Note note, ChecklistItem item, int? minutes) {
    return updateNote(note.copyWith(checklist: [
      for (final current in note.checklist)
        current.id == item.id
            ? current.copyWith(minutes: minutes, clearMinutes: minutes == null)
            : current,
    ]));
  }

  /// How the user said they feel today; null until they say.
  Energy? get energyToday => energyOn(assistantMemory, DateTime.now());

  Future<void> setEnergyToday(Energy? energy) =>
      rememberPlanning(energyMemory(energy, DateTime.now()));

  Future<void> toggleFocusTask(Note note, ChecklistItem item) {
    final shouldFocus = !item.isFocus;
    return updateNote(
      note.copyWith(
        checklist: note.checklist
            .map(
              (current) => current.id == item.id
                  ? current.copyWith(isFocus: shouldFocus)
                  : current.copyWith(isFocus: false),
            )
            .toList(),
      ),
    );
  }

  Future<void> setChecklistReminder(
    Note note,
    ChecklistItem item,
    DateTime? dueAt,
  ) {
    return updateNote(
      note.copyWith(
        checklist: note.checklist
            .map(
              (current) => current.id == item.id
                  ? current.copyWith(
                      reminderAt: dueAt?.toUtc(),
                      clearReminder: dueAt == null,
                      reminderDone: false,
                    )
                  : current,
            )
            .toList(),
      ),
    );
  }

  Future<void> dismissChecklistReminder(Note note, ChecklistItem item) {
    return updateNote(
      note.copyWith(
        checklist: note.checklist
            .map(
              (current) => current.id == item.id
                  ? current.copyWith(reminderDone: true)
                  : current,
            )
            .toList(),
      ),
    );
  }

  Future<void> toggleChecklistItem(Note note, ChecklistItem item) {
    return updateNote(
      note.copyWith(checklist: withToggled(note.checklist, item.id)),
    );
  }

  /// Points the steps of the to-do [from] at the to-do [to] instead.
  static void _moveSteps(List<ChecklistItem> items, String from, String to) {
    for (var i = 0; i < items.length; i++) {
      if (items[i].parentId == from && items[i].id != to) {
        items[i] = items[i].copyWith(parentId: to);
      }
    }
  }

  Future<void> removeChecklistItem(Note note, ChecklistItem item) {
    final deletedKeys = _deletedChecklistKeys(note, [item]);
    return updateNote(
      note.copyWith(
        checklist:
            note.checklist.where((current) => current.id != item.id).toList(),
        deletedChecklistItemKeys: deletedKeys,
      ),
    );
  }

  /// Hidden notes that hold the assistant's data. They sync encrypted like any
  /// other note but are never copied to Obsidian.
  static const _assistantTags = {
    'assistant-memory',
    'assistant-goals',
    'time-log',
  };

  Iterable<Note> _assistantNotes(String tag) => _notes.where((note) =>
      !note.isDeleted &&
      note.boardName == _templateBoardName &&
      note.tags.contains(tag));

  Note _newAssistantNote(String tag, String title) =>
      Note.blank(_deviceId, type: NoteType.note).copyWith(
          boardName: _templateBoardName,
          title: title,
          tags: [tag],
          isArchived: true,
          isPinned: false,
          popOnDesktop: false,
          showOnMobileWidget: false);

  static List<Map<String, dynamic>> _jsonList(Note note) {
    try {
      return [
        for (final entry in jsonDecode(note.body) as List)
          Map<String, dynamic>.from(entry as Map),
      ];
    } catch (_) {
      return const [];
    }
  }

  // ── Goals ────────────────────────────────────────────────────────────────

  List<Goal> get goals {
    final note = _assistantNotes('assistant-goals').firstOrNull;
    if (note == null) return const [];
    return _jsonList(note).map(Goal.fromJson).toList();
  }

  Future<void> saveGoal(Goal goal) {
    final list = goals.toList();
    final index = list.indexWhere((g) => g.id == goal.id);
    index == -1 ? list.add(goal) : list[index] = goal;
    return _saveGoals(list);
  }

  Future<void> deleteGoal(Goal goal) =>
      _saveGoals(goals.where((g) => g.id != goal.id).toList());

  Future<void> _saveGoals(List<Goal> list) async {
    if (!isUnlocked) return;
    final note = _assistantNotes('assistant-goals').firstOrNull ??
        _newAssistantNote('assistant-goals', 'Goals');
    await updateNote(note.copyWith(
        body: jsonEncode([for (final goal in list) goal.toJson()])));
  }

  // ── Time tracking ────────────────────────────────────────────────────────

  List<TimeEntry> get timeEntries {
    final entries = <TimeEntry>[];
    for (final note in _assistantNotes('time-log')) {
      for (final json in _jsonList(note)) {
        try {
          entries.add(TimeEntry.fromJson(json));
        } catch (_) {
          // Skip a damaged entry, keep the rest.
        }
      }
    }
    return entries;
  }

  /// Each device writes its own note per month, so two devices tracking time
  /// can never overwrite each other.
  Future<void> logTime(ChecklistItem task, DateTime start, int seconds) async {
    if (!isUnlocked || seconds <= 0) return;
    final month = start.toUtc().toIso8601String().substring(0, 7);
    final title = 'Time $month $_deviceId';
    final note = _assistantNotes('time-log')
            .where((note) => note.title == title)
            .firstOrNull ??
        _newAssistantNote('time-log', title);
    final entry = TimeEntry(
      taskId: task.id,
      task: taskTitle(task.text),
      start: start,
      seconds: seconds,
      goalId: planById(task.planId)
          ?.items
          .where((item) => item.id == task.planItemId)
          .firstOrNull
          ?.goalId,
    );
    await updateNote(
        note.copyWith(body: jsonEncode([..._jsonList(note), entry.toJson()])));
  }

  // ── Weekly review ────────────────────────────────────────────────────────

  Note? weeklyReview(String isoWeek) => _notes
      .where((note) =>
          !note.isDeleted &&
          note.boardName == weeklySummaryBoard &&
          note.title == 'Review $isoWeek')
      .firstOrNull;

  Future<void> saveWeeklyReview(String isoWeek, String text) async {
    if (!isUnlocked) return;
    final note = weeklyReview(isoWeek) ??
        Note.blank(_deviceId, type: NoteType.note).copyWith(
          title: 'Review $isoWeek',
          boardName: weeklySummaryBoard,
          tags: ['weekly-review'],
          colorHex: 'E3F2FD',
          popOnDesktop: false,
          showOnMobileWidget: false,
        );
    await updateNote(note.copyWith(body: text));
    if (!_obsidian.isConfigured) return;
    try {
      await _obsidian.writeWeeklyReview(isoWeek, text);
    } catch (e) {
      debugPrint('[WeeklyReview] Obsidian write failed: $e');
    }
  }

  /// Applies the assistant's checked changes to today's and tomorrow's lists,
  /// each list in one save. Returns how many were applied: a to-do that is
  /// gone by now (ticked off a list elsewhere, or a new day) is skipped.
  Future<int> applyTodos(List<TodoChange> changes) async {
    if (!isUnlocked) return 0;
    final today = dateOnly(DateTime.now());
    final tomorrow = DateTime(today.year, today.month, today.day + 1);
    bool current(DateTime? day) =>
        day == null || isSamePlanDate(day, today) || isSamePlanDate(day, tomorrow);
    final valid = changes
        .where((c) => current(c.day) && current(c.target?.day))
        .toList();
    final days = {
      for (final c in valid) ...[
        if (c.day != null) dateOnly(c.day!),
        if (c.target != null) dateOnly(c.target!.day),
      ],
    };
    for (final day in days) {
      isSamePlanDate(day, today)
          ? await ensureTodayTodoNote()
          : await _ensureBoardFor(day);
    }

    // No waiting from here to the save, so nothing can change in between.
    final boards = {for (final day in days) day: _dailyBoardFor(day)!};
    final lists = {
      for (final e in boards.entries) e.key: [...e.value.checklist],
    };
    final deleted = {
      for (final e in boards.entries)
        e.key: e.value.deletedChecklistItemKeys.toSet(),
    };
    final touched = <DateTime>{};

    void drop(DateTime day, ChecklistItem item) {
      lists[day]!.removeWhere((i) => i.id == item.id);
      deleted[day]!.addAll(_checklistItemKeys(item));
    }

    void put(DateTime day, ChecklistItem item, int? at, bool? priority) {
      final list = lists[day]!;
      if (priority == true) {
        for (var i = 0; i < list.length; i++) {
          if (list[i].isFocus) list[i] = list[i].copyWith(isFocus: false);
        }
      }
      final next = priority == null ? item : item.copyWith(isFocus: priority);
      at == null ? list.add(next) : list[at] = next;
    }

    var applied = 0;
    for (final c in valid) {
      if (c.action == TodoAction.add) {
        final day = dateOnly(c.day!);
        put(
            day,
            ChecklistItem(
                text: c.text!,
                reminderAt: c.reminder?.toUtc(),
                sectionId: c.section,
                minutes: c.minutes),
            null,
            c.priority);
        touched.add(day);
        applied++;
        continue;
      }
      final day = dateOnly(c.target!.day);
      final index = lists[day]!.indexWhere((i) => i.id == c.target!.id);
      if (index == -1) continue;
      final item = lists[day]![index];
      switch (c.action) {
        case TodoAction.edit:
          put(
              day,
              item.copyWith(
                text: c.text,
                reminderAt: c.reminder?.toUtc(),
                clearReminder: c.clearReminder,
                reminderDone:
                    c.reminder != null || c.clearReminder ? false : null,
                sectionId: c.section,
                clearSectionId: c.clearSection,
                minutes: c.minutes,
              ),
              index,
              c.priority);
        case TodoAction.done:
          lists[day] = withDone(lists[day]!, item.id, true);
        case TodoAction.undone:
          lists[day] = withDone(lists[day]!, item.id, false);
        case TodoAction.remove:
          drop(day, item);
        case TodoAction.move:
          final to = dateOnly(c.day!);
          // Its steps go with it, ticked or not.
          final steps =
              stepsByParent(lists[day]!)[item.id] ?? const <ChecklistItem>[];
          final moved = ChecklistItem(
              text: item.text,
              sectionId: item.sectionId,
              minutes: item.minutes);
          drop(day, item);
          put(to, moved, null, null);
          for (final step in steps) {
            drop(day, step);
            put(
                to,
                ChecklistItem(
                    text: step.text,
                    done: step.done,
                    sectionId: step.sectionId,
                    minutes: step.minutes,
                    parentId: moved.id),
                null,
                null);
          }
          touched.add(to);
        case TodoAction.steps:
          // Ticked elsewhere in the meantime: new open steps would not fit.
          if (item.done) continue;
          final list = lists[day]!;
          if (c.minutes != null) list[index] = item.copyWith(minutes: c.minutes);
          var at = index;
          for (var i = 0; i < list.length; i++) {
            if (list[i].parentId == item.id && i > at) at = i;
          }
          list.insertAll(at + 1, [
            for (final text in c.steps)
              ChecklistItem(
                  text: text, parentId: item.id, sectionId: item.sectionId),
          ]);
        case TodoAction.add:
          break;
      }
      touched.add(day);
      applied++;
    }

    for (final day in touched) {
      final keys = deleted[day]!;
      for (final item in lists[day]!) {
        keys.removeAll(_checklistItemKeys(item));
      }
      await updateNote(boards[day]!.copyWith(
          checklist: lists[day], deletedChecklistItemKeys: keys.toList()));
    }
    return applied;
  }

  /// Takes the open tasks of removed routine blocks off today's list.
  Future<void> dropBlocks(Set<String> blockIds) async {
    final board = todayTodoNote;
    if (board == null || blockIds.isEmpty) return;
    final gone = board.checklist
        .where((i) =>
            !i.done &&
            i.planId == routineId &&
            blockIds.contains(i.planItemId))
        .toList();
    if (gone.isEmpty) return;
    await updateNote(board.copyWith(
      checklist: board.checklist.where((i) => !gone.contains(i)).toList(),
      deletedChecklistItemKeys: _deletedChecklistKeys(board, gone),
    ));
  }

  /// Whether [item] is one of [day]'s own routine blocks. A block carried over
  /// from an earlier day needs a new time like any other task.
  static bool hasTimeOn(ChecklistItem item, DateTime day) =>
      hasTimeToday(item, day);

  /// Whether the notes here are up to date enough to change on their own.
  bool get isFresh {
    if (!hasCloud) return true;
    final at = _lastSyncAt;
    return at != null &&
        DateTime.now().toUtc().difference(at.toUtc()) <
            const Duration(minutes: 2);
  }

  /// Turns open tasks into the timed blocks made for them, so a planned task
  /// isn't listed twice. [taskByBlock] maps plan item ids to task ids.
  Future<void> linkBlocks(Map<String, String> taskByBlock) async {
    final board = todayTodoNote;
    if (board == null || taskByBlock.isEmpty) return;
    final items = [...board.checklist];
    final replaced = <ChecklistItem>[];
    final now = DateTime.now();
    taskByBlock.forEach((blockId, taskId) {
      final task = items
          .where((i) => i.id == taskId && !i.done && !hasTimeOn(i, now))
          .firstOrNull;
      final block = items
          .where((i) => i.planId == routineId && i.planItemId == blockId)
          .firstOrNull;
      if (task == null || block == null) return;
      items.remove(block);
      items[items.indexOf(task)] = block.copyWith(
        sectionId: task.sectionId,
        isFocus: task.isFocus,
        carriedFrom: task.carriedFrom,
        minutes: task.minutes,
      );
      _moveSteps(items, task.id, block.id);
      replaced.add(task);
    });
    if (replaced.isEmpty) return;
    final keys = _deletedChecklistKeys(board, replaced).toSet();
    for (final item in items) {
      keys.removeAll(_checklistItemKeys(item));
    }
    await updateNote(board.copyWith(
        checklist: items, deletedChecklistItemKeys: keys.toList()));
  }

  Note? get _assistantMemory => _assistantNotes('assistant-memory').firstOrNull;

  Map<String, dynamic> get assistantMemory {
    final note = _assistantMemory;
    if (note == null) return {};
    return jsonDecode(note.body) as Map<String, dynamic>;
  }

  Future<void> rememberPlanning(Map<String, dynamic> changes) async {
    if (!isUnlocked) return;
    final note = _assistantMemory ??
        _newAssistantNote('assistant-memory', 'Planning memory');
    await updateNote(
        note.copyWith(body: jsonEncode({...assistantMemory, ...changes})));
  }

  static List<ChecklistItem> previousTasks(Note board, DateTime cutoff) {
    if (board.isDeleted ||
        !board.supportsChecklist ||
        (board.boardName != 'Today' && board.boardName != 'History')) return [];
    if (board.dayKey.isBefore(cutoff)) return board.checklist;
    if (board.dayKey.isAfter(cutoff)) return [];
    return board.checklist
        .where((item) =>
            item.carriedFrom?.toLocal().isBefore(cutoff) == true ||
            item.scheduledFor?.isBefore(cutoff) == true)
        .toList();
  }

  int previousTaskCount(DateTime cutoff) => _notes.fold(
      0, (count, note) => count + previousTasks(note, cutoff).length);

  Future<void> clearPreviousTasks(DateTime cutoff) async {
    if (!isUnlocked || cutoff.isAfter(dateOnly(DateTime.now()))) return;
    for (final note in _notes.toList()) {
      final removed = previousTasks(note, cutoff);
      if (removed.isEmpty) continue;
      final ids = removed.map((item) => item.id).toSet();
      final remaining =
          note.checklist.where((item) => !ids.contains(item.id)).toList();
      final keys = _deletedChecklistKeys(note, removed).toSet();
      for (final item in remaining) {
        keys.remove('text:${item.text.trim().toLowerCase()}');
      }
      _replace(_touch(note.copyWith(
          checklist: remaining, deletedChecklistItemKeys: keys.toList())));
      _dirtyNoteIds.add(note.id);
    }
    await _saveLocal();
    await _publishWidget();
    notifyListeners();
    await syncNow();
    if (hasObsidianSync) unawaited(_obsidianSyncAll());
  }

  Future<void> clearDoneTodayTasks() async {
    final note = await ensureTodayTodoNote();
    final done = note.checklist.where((item) => item.done).toList();
    await updateNote(
      note.copyWith(
        checklist: note.checklist.where((item) => !item.done).toList(),
        deletedChecklistItemKeys: _deletedChecklistKeys(note, done),
      ),
    );
  }

  Future<void> applyTemplate(String name) async {
    final tasks = templates[name] ?? const <String>[];
    for (final task in tasks) {
      await addTodayTask(task);
    }
  }

  Future<void> saveTemplate(String name, List<String> tasks) async {
    final key = name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '_');
    final cleaned = tasks
        .map((task) => task.trim())
        .where((task) => task.isNotEmpty)
        .toList();
    if (key.isEmpty || cleaned.isEmpty) return;
    final nextTemplates = Map<String, List<String>>.from(templates)
      ..[key] = cleaned;
    await _saveTemplates(nextTemplates);
  }

  Future<void> deleteTemplate(String name) async {
    final nextTemplates = Map<String, List<String>>.from(templates)
      ..remove(name);
    if (nextTemplates.isEmpty) {
      nextTemplates.addAll(_defaultTemplates);
    }
    await _saveTemplates(nextTemplates);
  }

  Future<void> resetTemplates() {
    return _saveTemplates(Map<String, List<String>>.from(_defaultTemplates));
  }

  Future<void> _saveTemplates(Map<String, List<String>> value) async {
    final encoded = const JsonEncoder.withIndent('  ').convert(value);
    final existing = _templateNote;
    if (existing == null) {
      final note = Note.blank(_deviceId, type: NoteType.note).copyWith(
        title: _templateNoteTitle,
        body: encoded,
        boardName: _templateBoardName,
        isArchived: true,
        popOnDesktop: false,
        showOnMobileWidget: false,
      );
      _notes.add(note);
      await _persistAndPush(note);
      return;
    }
    await updateNote(existing.copyWith(body: encoded));
  }

  List<Note> dueReminderNotes(DateTime now) {
    return _notes.where((note) {
      final dueAt = note.reminder.dueAt;
      return !note.isDeleted &&
          !note.reminder.completed &&
          dueAt != null &&
          !dueAt.toUtc().isAfter(now.toUtc());
    }).toList()
      ..sort((a, b) => a.reminder.dueAt!.compareTo(b.reminder.dueAt!));
  }

  Future<void> signOut() async {
    _syncTimer?.cancel();
    _dailyTimer?.cancel();
    _obsidianPollTimer?.cancel();
    _cloudRetryTimer?.cancel();
    await _remoteSub?.cancel();
    await _localVault.clearSavedPassphrase();
    await _remote.closeSyncProfile();
    _key = null;
    _notes.clear();
    notifyListeners();
  }

  Future<void> lock() async {
    _syncTimer?.cancel();
    _dailyTimer?.cancel();
    _obsidianPollTimer?.cancel();
    _cloudRetryTimer?.cancel();
    await _remoteSub?.cancel();
    _key = null;
    _notes.clear();
    _syncState = hasCloud ? SyncState.idle : SyncState.offline;
    notifyListeners();
  }

  Future<void> unlock(String passphrase) async {
    if (passphrase.trim().isEmpty) {
      throw ArgumentError('Enter a sync passkey.');
    }
    final cleanPassphrase = passphrase.trim();
    _deviceId = await _localVault.getOrCreateDeviceId();
    if (hasCloud) {
      final cachedSalt = await _localVault.readCachedVaultSalt();
      if (cachedSalt != null) {
        try {
          await _openLocalVault(cleanPassphrase, cachedSalt);
          await _finishUnlock(cleanPassphrase);
          return;
        } catch (_) {
          // Older builds may have cached the wrong salt. Retry online below.
        }
      }

      // The cloud account comes from the PIN, so a mistyped PIN would sign
      // in to a new, empty account. If this device already has notes, refuse
      // a PIN that can't open them.
      if (await _localVault.hasVault() &&
          await _loadWithOtherSalt(cleanPassphrase, '', [cachedSalt]) == null) {
        throw StateError('Wrong PIN.');
      }

      // First device to sync: the cloud adopts this vault's salt, so its
      // notes open as they are.
      final fallbackSalt =
          cachedSalt ?? await _localVault.getOrCreateLocalSalt();
      final String cloudSalt;
      try {
        await _remote.openSyncProfile(cleanPassphrase, vaultSalt: fallbackSalt);
        cloudSalt = await _remote.getOrCreateVaultSalt();
      } catch (_) {
        // Sync server unreachable (offline, server down). Open this device's
        // notes now; _finishUnlock retries the cloud in the background.
        await _openLocalVault(cleanPassphrase, fallbackSalt);
        await _finishUnlock(cleanPassphrase);
        return;
      }
      await _localVault.saveCachedVaultSalt(cloudSalt);
      await _openLocalVault(
        cleanPassphrase,
        cloudSalt,
        allowEmptyCloudRecovery: true,
        migrateFromSalts: [cachedSalt],
      );
      await _finishUnlock(cleanPassphrase);
      return;
    }

    // A vault first written by a build that had cloud sync was encrypted with
    // the salt cached from the server, not the local one. Such a vault opens
    // only with that cached salt, so try it before giving up, otherwise every
    // passphrase looks wrong here.
    final salt = await _localVault.getOrCreateLocalSalt();
    try {
      await _openLocalVault(cleanPassphrase, salt);
    } catch (_) {
      final cachedSalt = await _localVault.readCachedVaultSalt();
      if (cachedSalt == null || cachedSalt == salt) rethrow;
      await _openLocalVault(cleanPassphrase, cachedSalt);
    }
    await _finishUnlock(cleanPassphrase);
  }

  Future<void> _openLocalVault(
    String passphrase,
    String salt, {
    bool allowEmptyCloudRecovery = false,
    List<String?> migrateFromSalts = const [],
  }) async {
    _key = await VaultCrypto.deriveKey(passphrase: passphrase, salt: salt);
    _activeVaultSalt = salt;
    LocalVaultSnapshot snapshot;
    try {
      snapshot = await _localVault.load(_key!);
    } catch (_) {
      if (!allowEmptyCloudRecovery) {
        _key = null;
        _activeVaultSalt = null;
        rethrow;
      }
      await _localVault.backUpVault(suffix: 'local-only-backup');
      // The cloud uses a different salt than this device's vault, which is
      // normal for the second device to join sync. Open the vault with the
      // salt it was written with, then re-lock it under the cloud's salt and
      // upload everything, instead of starting this device empty.
      final migrated = await _loadWithOtherSalt(
        passphrase,
        salt,
        migrateFromSalts,
      );
      if (migrated != null) {
        snapshot = LocalVaultSnapshot(
          notes: migrated.notes,
          lastPulledAt: null,
        );
        _dirtyNoteIds.addAll(migrated.notes.map((note) => note.id));
      } else {
        snapshot = const LocalVaultSnapshot(notes: [], lastPulledAt: null);
      }
    }
    _notes
      ..clear()
      ..addAll(snapshot.notes);
    _lastPulledAt = snapshot.lastPulledAt;
    if (_dirtyNoteIds.isNotEmpty) await _saveLocal();
    _syncState = hasCloud ? SyncState.idle : SyncState.offline;
    notifyListeners();
  }

  Future<LocalVaultSnapshot?> _loadWithOtherSalt(
    String passphrase,
    String cloudSalt,
    List<String?> candidates,
  ) async {
    final tried = <String>{cloudSalt};
    for (final candidate in [
      ...candidates,
      await _localVault.getOrCreateLocalSalt(),
    ]) {
      if (candidate == null || !tried.add(candidate)) continue;
      try {
        final key = await VaultCrypto.deriveKey(
          passphrase: passphrase,
          salt: candidate,
        );
        return await _localVault.load(key);
      } catch (_) {
        // Not this one.
      }
    }
    return null;
  }

  /// Takes in what the other devices did before this one tidies its day.
  /// This device's copy can be days old (the phone app is rarely open, a PC
  /// was off, an update restarted it). Rolling the day over from that copy
  /// brought back tasks already done or deleted elsewhere. Offline it is
  /// skipped, and the next sync puts things right.
  Future<void> _pullBeforeFirstRoll(String passphrase) async {
    final key = _key;
    final salt = _activeVaultSalt;
    if (!hasCloud || key == null || salt == null) return;
    try {
      await () async {
        await _remote.openSyncProfile(passphrase, vaultSalt: salt);
        // Another salt means this vault is re-locked first, later on.
        if (await _remote.getOrCreateVaultSalt() != salt) return;
        final remoteNotes = await _remote.pullNotes(key);
        if (identical(_key, key)) _merge(remoteNotes);
      }()
          .timeout(const Duration(seconds: 8));
    } catch (_) {
      // Offline or slow: start with what this device has.
    }
  }

  Future<void> _finishUnlock(String passphrase) async {
    await _pullBeforeFirstRoll(passphrase);
    await ensureTodayTodoNote();
    if (!hasCloud || _remote.currentUserId != null) {
      _subscribeRemote();
    }
    _startDailyTimer();
    await _localVault.savePassphrase(passphrase);
    await _widgetPublisher.configureLiveWidgetSync(
      passphrase,
      vaultSalt: _activeVaultSalt,
    );
    await _publishWidget();
    // Load Obsidian config and start sync.
    await _obsidian.loadConfig();
    unawaited(_obsidianSyncAll());
    _startObsidianPollTimer();
    unawaited(maybeWriteWeeklySummary());
    if (hasCloud) {
      unawaited(_finishCloudUnlock(passphrase));
    }
  }

  Future<void> _finishCloudUnlock(String passphrase) async {
    try {
      final previousSalt = _activeVaultSalt;
      final previousCachedSalt = await _localVault.readCachedVaultSalt();
      // First device to sync: the cloud adopts the salt this vault already
      // uses, so nothing needs re-locking.
      final fallbackSalt =
          previousSalt ?? previousCachedSalt ?? VaultCrypto.randomSalt();
      await _remote.openSyncProfile(passphrase, vaultSalt: fallbackSalt);
      final salt = await _remote.getOrCreateVaultSalt();
      await _localVault.saveCachedVaultSalt(salt);
      await _widgetPublisher.configureLiveWidgetSync(
        passphrase,
        vaultSalt: salt,
      );
      if (_activeVaultSalt != salt) {
        await _openLocalVault(
          passphrase,
          salt,
          allowEmptyCloudRecovery: true,
          migrateFromSalts: [previousSalt, previousCachedSalt],
        );
      }
      _needsFullSync = true;
      await syncNow();
      _subscribeRemote();
      _startSyncTimer();
    } catch (error) {
      _setError(error.toString());
      // Offline or server down: keep trying, so the device joins sync as soon
      // as it can reach the server.
      _cloudRetryTimer?.cancel();
      if (_key != null) {
        _cloudRetryTimer = Timer(
          const Duration(minutes: 1),
          () => unawaited(_finishCloudUnlock(passphrase)),
        );
      }
    }
  }

  Future<bool> unlockSavedDevice() async {
    final passphrase = await _localVault.readSavedPassphrase();
    if (passphrase == null || passphrase.trim().isEmpty) return false;
    try {
      await unlock(passphrase);
      return true;
    } catch (_) {
      rethrow;
    }
  }

  void _startSyncTimer() {
    _syncTimer?.cancel();
    if (!hasCloud || _key == null) return;
    // Short, so a change made on one device shows on the others in seconds.
    // A check that finds nothing new is one small request and changes nothing.
    _syncTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      unawaited(syncNow(quiet: true));
    });
  }

  void _startDailyTimer() {
    _dailyTimer?.cancel();
    if (_key == null) return;
    _dailyTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(ensureTodayTodoNote());
      unawaited(maybeWriteWeeklySummary());
    });
  }

  void _startObsidianPollTimer() {
    _obsidianPollTimer?.cancel();
    if (!_obsidian.isConfigured || _key == null) return;
    _obsidianPollTimer = Timer.periodic(
      const Duration(minutes: 2),
      (_) => unawaited(_obsidianPoll()),
    );
  }

  /// Push Noterr → Obsidian daily note.
  Future<void> _obsidianPush(Note note) async {
    if (!_obsidian.isConfigured) return;
    try {
      // Write to the note's own day, so tomorrow's plan lands in tomorrow's file.
      await _obsidian.push(note, note.dayKey);
    } catch (e) {
      debugPrint('[ObsidianSync] push error: $e');
    }
  }

  /// Mirror a non-daily note to Obsidian's Notes folder (one-way).
  Future<void> _obsidianExport(Note note) async {
    if (!_obsidian.isConfigured) return;
    try {
      await _obsidian.exportNote(note);
    } catch (e) {
      debugPrint('[ObsidianSync] export error: $e');
    }
  }

  bool _isObsidianExportable(Note note) =>
      !_isDailyBoard(note) &&
      !note.tags.any(_assistantTags.contains) &&
      note.title != _taskSectionsNoteTitle &&
      note.boardName != 'History' &&
      note.boardName != weeklySummaryBoard;

  /// Brings Obsidian up to date with every note, including ones that arrived
  /// from other devices through sync: today's and tomorrow's boards go to
  /// their daily files, everything else to the Notes folder. Unchanged files
  /// aren't rewritten.
  Future<void> _obsidianSyncAll() async {
    if (!_obsidian.isConfigured || _key == null || _obsidianSyncRunning) return;
    _obsidianSyncRunning = true;
    try {
      await _obsidianWriteDays();
      for (final note in List<Note>.of(_notes)) {
        if (_isObsidianExportable(note)) await _obsidianExport(note);
      }
    } catch (e) {
      debugPrint('[ObsidianSync] sync-all error: $e');
    } finally {
      _obsidianSyncRunning = false;
    }
  }

  /// How far back day files are filled in.
  static const _obsidianBackfillDays = 60;

  /// Writes a file for every day from the first daily board (at most
  /// [_obsidianBackfillDays] back) up to the newest planned day, so the vault
  /// never misses a day: days with a board get its tasks (past days from their
  /// archived History board, which another device may have made), days on
  /// which no device opened Noterr get a "no activity" file listing the tasks
  /// still open. Unchanged files aren't rewritten.
  Future<void> _obsidianWriteDays() async {
    final today = _dayOnly(DateTime.now());
    final oldest = today.subtract(const Duration(days: _obsidianBackfillDays));
    final byDay = <DateTime, Note>{};
    for (final note in _notes) {
      if (note.isDeleted || !note.supportsChecklist) continue;
      if (!_isDailyBoard(note) && note.boardName != 'History') continue;
      final day = note.dayKey;
      if (day.isBefore(oldest)) continue;
      final current = byDay[day];
      // A live board beats an archived copy; otherwise the newest edit wins.
      final better = current == null ||
          (current.isArchived && !note.isArchived) ||
          (current.isArchived == note.isArchived &&
              note.updatedAt.isAfter(current.updatedAt));
      if (better) byDay[day] = note;
    }
    if (byDay.isEmpty) return;

    final days = byDay.keys.toList()..sort();
    final last = days.last.isAfter(today) ? days.last : today;
    List<String> openTasks = const [];
    for (var day = days.first;
        !day.isAfter(last);
        day = DateTime(day.year, day.month, day.day + 1)) {
      final board = byDay[day];
      if (board != null) {
        await _obsidian.push(board, day);
        openTasks = board.checklist
            .where((i) => !i.done && i.text.trim().isNotEmpty)
            .map((i) => i.text.trim())
            .toList();
      } else if (day.isBefore(today)) {
        await _obsidian.writeNoActivityDay(day, openTasks);
      }
    }
  }

  /// Poll Obsidian daily note → Noterr (pick up external edits).
  Future<void> _obsidianPoll() async {
    if (!_obsidian.isConfigured || _key == null) return;
    final today = todayTodoNote;
    if (today == null) return;
    try {
      final result = await _obsidian.pull(today, DateTime.now());
      if (!result.hasChanges) return;

      Note updated = today;
      final fileAt = result.fileModified;
      final deletedKeys = today.deletedChecklistItemKeys.toSet();

      // Merge new body lines
      if (result.addedBodyLines.isNotEmpty) {
        final extra = result.addedBodyLines.join('\n');
        final body = updated.body.trim();
        updated = updated.copyWith(
          body: body.isEmpty ? extra : '$body\n\n$extra',
        );
      }

      // Add new tasks
      // Add new tasks, but never one deleted in Noterr: the file still has
      // it after a restart or an update, and it kept coming back.
      final newItems = result.addedTasks
          .where(
            (t) => !deletedKeys.contains('text:${t.text.trim().toLowerCase()}'),
          )
          .map((t) => ChecklistItem(text: t.text, done: t.done))
          .toList();
      if (newItems.isNotEmpty) {
        updated = updated.copyWith(
          checklist: [...updated.checklist, ...newItems],
        );
      }

      // Take a tick or untick from Obsidian only when the file was written
      // after the task last changed here. An older file would undo a tick.
      if (result.updatedTasks.isNotEmpty) {
        final byText = {
          for (final t in result.updatedTasks) t.text.toLowerCase(): t,
        };
        final checklist = updated.checklist.map((item) {
          final obsTask = byText[item.text.trim().toLowerCase()];
          if (obsTask == null) return item;
          if (!obsidianIsNewer(fileAt, item.doneChangedAt ?? today.updatedAt)) {
            return item;
          }
          return item.copyWith(done: obsTask.done);
        }).toList();
        updated = updated.copyWith(checklist: checklist);
      }

      if (identical(updated, today) ||
          jsonEncode(updated.toJson()) == jsonEncode(today.toJson())) {
        return;
      }
      await updateNote(updated);
    } catch (e) {
      debugPrint('[ObsidianSync] poll error: $e');
    }
  }

  /// Whether an Obsidian file written at [fileAt] is newer than a change
  /// made in Noterr at [changedAt].
  @visibleForTesting
  static bool obsidianIsNewer(DateTime? fileAt, DateTime changedAt) =>
      fileAt != null && fileAt.isAfter(changedAt);

  Future<Note> createNote({
    String boardName = 'Personal',
    NoteType type = NoteType.note,
    String? title,
    String? body,
  }) async {
    final note = Note.blank(_deviceId, type: type).copyWith(
      boardName: boardName,
      title: title?.trim().isNotEmpty == true
          ? title!.trim()
          : switch (type) {
              NoteType.note => 'Sticky note',
              NoteType.checklist => 'Checklist',
              NoteType.full => 'Full note',
            },
      body: body,
    );
    _notes.add(note);
    await _persistAndPush(note);
    return note;
  }

  Future<void> updateNote(Note note) async {
    final current = _findNote(note.id);
    final bodyWasCleared = current != null &&
        current.body.trim().isNotEmpty &&
        note.body.trim().isEmpty &&
        note.supportsBody;
    final revision = current != null && current.revision > note.revision
        ? current.revision
        : note.revision;
    final changed = note.copyWith(
      updatedAt: _stampAfter(note.updatedAt, current?.updatedAt),
      revision: revision + 1,
      deviceId: _deviceId,
      bodyClearedAt: bodyWasCleared ? DateTime.now().toUtc() : null,
    );
    _replace(changed);
    _checkAllDone(current, changed);
    await _persistAndPush(changed);
  }

  /// Tells [allDoneToday] when [after] is today's list with every task done
  /// and [before] still had open ones. Deleting the last open task is not
  /// finishing it, so more tasks must be done than before.
  void _checkAllDone(Note? before, Note after) {
    if (before == null ||
        !_isDailyBoard(after) ||
        after.isDeleted ||
        !_isSameLocalDay(after.dayKey, DateTime.now())) {
      return;
    }
    (int, int) count(Note note) {
      // Steps follow their to-do, so each to-do counts once.
      final steps = stepIdsIn(note.checklist);
      final tasks = note.checklist
          .where((i) => i.text.trim().isNotEmpty && !steps.contains(i.id));
      return (tasks.length, tasks.where((i) => i.done).length);
    }

    final (total, done) = count(after);
    final (oldTotal, oldDone) = count(before);
    if (total > 0 && done == total && oldDone < oldTotal && done > oldDone) {
      _allDone.add(total);
    }
  }

  Future<void> archiveNote(Note note, bool archived) {
    return updateNote(note.copyWith(isArchived: archived));
  }

  Future<void> softDeleteNote(Note note) {
    return updateNote(
      note.copyWith(isDeleted: true, deletedAt: DateTime.now().toUtc()),
    );
  }

  Future<void> restoreNote(Note note) {
    return updateNote(note.copyWith(isDeleted: false));
  }

  Future<void> snoozeReminder(Note note, Duration duration) {
    return updateNote(
      note.copyWith(
        reminder: NoteReminder(
          dueAt: DateTime.now().toUtc().add(duration),
          repeatRule: note.reminder.repeatRule,
        ),
      ),
    );
  }

  Future<void> dismissReminder(Note note) {
    return updateNote(
      note.copyWith(
        reminder: NoteReminder(
          dueAt: note.reminder.dueAt,
          repeatRule: note.reminder.repeatRule,
          completed: true,
        ),
      ),
    );
  }

  /// Pulls what other devices changed and pushes what this one still owes.
  /// [quiet] is the background check: it leaves the screen alone unless
  /// something really changed.
  Future<void> syncNow({bool quiet = false}) {
    final running = _syncInFlight;
    if (running != null) return running;
    final run = _runSync(quiet: quiet);
    _syncInFlight = run;
    return run.whenComplete(() => _syncInFlight = null);
  }

  Future<void> _runSync({required bool quiet}) async {
    final key = _key;
    if (!hasCloud || key == null) return;
    if (quiet && _remote.currentUserId == null) return;
    if (!quiet) _setSync(SyncState.syncing);
    try {
      final fullSync = _needsFullSync || _lastPulledAt == null;
      final since =
          fullSync ? null : _lastPulledAt!.subtract(const Duration(seconds: 5));
      final startedAt = DateTime.now().toUtc();
      final remoteNotes = await _remote.pullNotes(key, since: since);
      if (!identical(_key, key)) return;
      final pulledAt = _remote.lastServerTime ?? startedAt;
      final remoteIds = remoteNotes.map((note) => note.id).toSet();
      final changed = _merge(remoteNotes);
      if (quiet && !fullSync && !changed && _dirtyNoteIds.isEmpty) {
        _lastPulledAt = pulledAt;
        _lastSyncAt = DateTime.now().toUtc();
        if (_syncState == SyncState.error) _setSync(SyncState.idle);
        return;
      }
      _lastPulledCount = remoteNotes.length;
      await _rollDailyBoardIfNeeded();
      await _materializePlanItemsForToday();
      final notesToPush = _notes
          .where(
            (note) =>
                _dirtyNoteIds.contains(note.id) ||
                (fullSync && !remoteIds.contains(note.id)),
          )
          .toList();
      var pushed = 0;
      for (final note in notesToPush) {
        await _remote.pushNote(note, key, _deviceId);
        _dirtyNoteIds.remove(note.id);
        pushed++;
      }
      _lastPushedCount = pushed;
      _needsFullSync = false;
      _lastPulledAt = pulledAt;
      _lastSyncAt = DateTime.now().toUtc();
      await _saveLocal();
      await _publishWidget();
      _setSync(SyncState.idle);
      // Notes from other devices land in Obsidian too.
      if (changed) unawaited(_obsidianSyncAll());
    } catch (error) {
      // A background check that keeps failing (offline) reports it once.
      if (!quiet || _syncState != SyncState.error) _setError(error.toString());
    }
  }

  Future<void> saveNow() async {
    await ensureTodayTodoNote();
    await _saveLocal();
    await _publishWidget();
    notifyListeners();
    if (hasCloud) {
      await syncNow();
    }
  }

  void _subscribeRemote() {
    final key = _key;
    if (!hasCloud || key == null) return;
    _remoteSub?.cancel();
    _remoteSub = _remote.watchNoteEnvelopes().listen((envelope) async {
      if (envelope.deviceId == _deviceId) return;
      try {
        final payload = EncryptedPayload(
          cipherText: envelope.encryptedPayload,
          nonce: envelope.nonce,
          mac: envelope.mac,
        );
        final json = await VaultCrypto.decryptJson(payload, key);
        final note = Note.fromJson(json);
        _merge([note]);
        await _rollDailyBoardIfNeeded();
        await _materializePlanItemsForToday();
        _lastRemoteEventAt = DateTime.now().toUtc();
        await _saveLocal();
        await _publishWidget();
        notifyListeners();
      } catch (error) {
        _setError(error.toString());
      }
    });
  }

  Future<void> _persistAndPush(Note note) async {
    _replace(note);
    await _saveLocal();
    await _publishWidget();
    notifyListeners();
    // Push to Obsidian if this is the today daily note.
    if (_isDailyBoard(note) && !note.isDeleted && !note.isArchived) {
      unawaited(_obsidianPush(note));
    } else if (note.boardName == 'History' &&
        note.supportsChecklist &&
        !note.isDeleted) {
      // A day just ended: write its final state to that day's file.
      unawaited(_obsidianPush(note));
    } else if (_isObsidianExportable(note)) {
      unawaited(_obsidianExport(note));
    }
    if (!hasCloud || _key == null) return;
    try {
      _setSync(SyncState.syncing);
      await _remote.pushNote(note, _key!, _deviceId);
      _dirtyNoteIds.remove(note.id);
      _lastPushAt = DateTime.now().toUtc();
      _lastPushedCount = 1;
      _setSync(SyncState.idle);
    } catch (error) {
      _dirtyNoteIds.add(note.id);
      _setError(error.toString());
    }
  }

  void _replace(Note note) {
    final index = _notes.indexWhere((item) => item.id == note.id);
    if (index == -1) {
      _notes.add(note);
    } else {
      _notes[index] = note;
    }
  }

  /// Takes in notes from the server. Returns whether any note here changed.
  bool _merge(List<Note> incoming) {
    var changed = false;
    for (final note in incoming) {
      final index = _notes.indexWhere((item) => item.id == note.id);
      if (index == -1) {
        _notes.add(note);
        changed = true;
        continue;
      }
      final current = _notes[index];
      final merged = _mergeNote(current, note);
      if (identical(merged, current)) continue;
      _notes[index] = merged;
      changed = changed ||
          jsonEncode(merged.toJson()) != jsonEncode(current.toJson());
    }
    return changed;
  }

  /// What this device keeps when it holds [current] and the server sends
  /// [incoming].
  @visibleForTesting
  Note mergeCopies(Note current, Note incoming) =>
      _mergeNote(current, incoming);

  Note _mergeNote(Note current, Note incoming) {
    final incomingWins = _noteWins(incoming, current);
    final other = incomingWins ? current : incoming;
    var winner = incomingWins ? incoming : current;
    // Revisions only ever go up, so a device still on an older version of the
    // app (which trusts the revision) accepts this copy too.
    if (other.revision > winner.revision) {
      winner = winner.copyWith(revision: other.revision);
    }
    // The server holds an older copy than this device: it still needs ours.
    if (!incomingWins && current.updatedAt.isAfter(incoming.updatedAt)) {
      _dirtyNoteIds.add(current.id);
    }
    if (winner.isDeleted || other.isDeleted) return winner;
    if (!_isDayBoard(winner) || !_isDayBoard(other)) return winner;

    // A day's board keeps the tasks of both copies, so a task added on one
    // device while the other was offline isn't lost. Everything else, the
    // text included, comes from the copy changed last.
    final deletedKeys = {
      ...winner.deletedChecklistItemKeys,
      ...other.deletedChecklistItemKeys,
    }.where((key) => key.trim().isNotEmpty).toSet();
    final checklist = mergeChecklists([
      winner.checklist,
      other.checklist,
    ], deletedKeys);
    final Note merged;
    if (!_isDailyBoard(winner)) {
      // A day that already ended on one device: keep its newest ticks.
      merged = winner.copyWith(
        checklist: checklist,
        deletedChecklistItemKeys: deletedKeys.toList(),
      );
    } else {
      merged = winner.copyWith(
        type: NoteType.full,
        checklist: checklist,
        deletedChecklistItemKeys: deletedKeys.toList(),
        bodyClearedAt: _latestDate(winner.bodyClearedAt, other.bodyClearedAt),
        isPinned: true,
        popOnDesktop: true,
        showOnMobileWidget: true,
      );
    }
    if (_sameBoardContent(merged, incoming)) return merged;
    // This copy now holds more than the server's. Send it back as the newest
    // change, or the other devices and the phone widget never see it.
    _dirtyNoteIds.add(merged.id);
    return merged.copyWith(
      updatedAt: _stampAfter(merged.updatedAt, incoming.updatedAt),
      revision: merged.revision + 1,
      deviceId: _deviceId,
    );
  }

  bool _sameBoardContent(Note a, Note b) {
    String tasks(Note note) => jsonEncode(
          note.checklist
              .where((item) => item.text.trim().isNotEmpty)
              .map((item) => item.toJson())
              .toList(),
        );
    return a.body.trim() == b.body.trim() && tasks(a) == tasks(b);
  }

  /// The last change wins, whichever device made it. Each device counts its
  /// own revisions, so a revision only settles two copies with the same time.
  bool _noteWins(Note candidate, Note current) {
    return candidate.updatedAt.isAfter(current.updatedAt) ||
        (candidate.updatedAt.isAtSameMomentAs(current.updatedAt) &&
            candidate.revision > current.revision);
  }

  bool _isDailyBoard(Note note) {
    return note.boardName == 'Today' && note.supportsChecklist;
  }

  /// A day's board, still open (Today) or already ended (History).
  bool _isDayBoard(Note note) {
    return (note.boardName == 'Today' || note.boardName == 'History') &&
        note.supportsChecklist;
  }

  /// Joins the checklists of several copies of one board. A task is matched
  /// by id or text; the first copy decides its place and text, and the copy
  /// ticked or unticked most recently decides whether it is done.
  @visibleForTesting
  static List<ChecklistItem> mergeChecklists(
    List<List<ChecklistItem>> boards,
    Set<String> deletedKeys,
  ) {
    final indexByKey = <String, int>{};
    final out = <ChecklistItem>[];
    for (final board in boards) {
      for (final item in board) {
        if (item.text.trim().isEmpty) continue;
        final keys = _itemKeys(item);
        if (keys.any(deletedKeys.contains)) continue;
        final index = keys
            .map((key) => indexByKey[key])
            .firstWhere((i) => i != null, orElse: () => null);
        if (index == null) {
          for (final key in keys) {
            indexByKey[key] = out.length;
          }
          out.add(item);
          continue;
        }
        final kept = out[index];
        final keptAt = kept.doneChangedAt;
        final itemAt = item.doneChangedAt;
        if (itemAt != null && (keptAt == null || itemAt.isAfter(keptAt))) {
          out[index] = kept.copyWith(done: item.done, doneChangedAt: itemAt);
        }
      }
    }
    return out;
  }

  static List<String> _itemKeys(ChecklistItem item) {
    final text = item.text.trim().toLowerCase();
    return [if (text.isNotEmpty) 'text:$text', 'id:${item.id}'];
  }

  bool _isFutureDailyBoard(Note note) {
    return _isDailyBoard(note) && note.dayKey.isAfter(_dayOnly(DateTime.now()));
  }

  Future<void> _rollDailyBoardIfNeeded() async {
    final now = DateTime.now();
    final staleBoards = _notes.where((note) {
      return !note.isDeleted &&
          !note.isArchived &&
          note.boardName == 'Today' &&
          note.dayKey.isBefore(_dayOnly(now));
    }).toList();

    final carryTasks = <ChecklistItem>[];
    final carryBodies = <String>[];
    DateTime? bodyClearedAt;
    final missed = staleBoards.isEmpty && todayTodoNote == null;
    final bodySources = missed
        ? _notes
            .where(
              (note) =>
                  !note.isDeleted &&
                  note.isArchived &&
                  note.boardName == 'History' &&
                  note.dayKey.isBefore(_dayOnly(now)),
            )
            .toList()
        : staleBoards;
    final body = bodyToCarry(bodySources, todayTodoNote, now);
    if (body != null) carryBodies.add(body);
    for (final board in staleBoards) {
      bodyClearedAt = _latestDate(bodyClearedAt, board.bodyClearedAt);
      carryTasks.addAll(
        board.checklist
            .where((item) => !item.done && item.text.trim().isNotEmpty)
            .map((item) => item.copyWith(carriedFrom: board.dayKey.toUtc())),
      );
      await _persistAndPush(
        _touch(
          board.copyWith(
            title: _historyTitle(board.dayKey),
            boardName: 'History',
            isArchived: true,
            isPinned: false,
            popOnDesktop: false,
            showOnMobileWidget: false,
          ),
        ),
      );
    }
    if (missed) {
      carryTasks.addAll(_missedCarryTasksFromLatestHistory(now));
    }

    if (carryTasks.isNotEmpty || carryBodies.isNotEmpty) {
      final today = todayTodoNote ?? _newTodayBoard(now);
      final mergedBody = _mergeBodyParts([today.body, ...carryBodies]);
      final mergedTasks = [
        ...today.checklist,
        ...carriedCopies(today.checklist, carryTasks, now),
      ];
      await _persistAndPush(
        _touch(
          today.copyWith(
            body: mergedBody,
            checklist: mergedTasks,
            bodyClearedAt: bodyClearedAt,
          ),
        ),
      );
    }

    await _mergeDuplicateTodayBoards(now);
    await _dropCarriedTasksDoneAtSource();
    await _deleteHistoryOlderThan365Days();
  }

  /// The copies of [carried] tasks that go onto [today]'s list: each with a
  /// new id, and none whose text is on the list already. A step keeps
  /// pointing at its to-do, by that to-do's id on today's list. A step whose
  /// to-do stayed behind (it was done) becomes a normal to-do.
  @visibleForTesting
  static List<ChecklistItem> carriedCopies(
    List<ChecklistItem> today,
    List<ChecklistItem> carried,
    DateTime now,
  ) {
    final idByText = {
      for (final item in today) item.text.trim().toLowerCase(): item.id,
    };
    final newIds = <String, String>{};
    final copies = <ChecklistItem>[];
    for (final item in carried) {
      final existing = idByText[item.text.trim().toLowerCase()];
      if (existing != null) {
        newIds[item.id] = existing;
        continue;
      }
      final copy = ChecklistItem(
        text: item.text,
        carriedFrom: item.carriedFrom ?? now,
        reminderAt: item.reminderAt,
        isFocus: item.isFocus,
        planId: item.planId,
        planItemId: item.planItemId,
        scheduledFor: item.scheduledFor,
        parentId: item.parentId,
        sectionId: item.sectionId,
        minutes: item.minutes,
      );
      newIds[item.id] = copy.id;
      copies.add(copy);
    }
    return [
      for (final copy in copies)
        if (copy.parentId == null)
          copy
        else if (newIds[copy.parentId] case final id?)
          copy.copyWith(parentId: id)
        else
          copy.copyWith(clearParentId: true),
    ];
  }

  /// A device can roll the day over before a late tick from another device
  /// reaches it, and so carry a task that was in fact done. Once that tick
  /// arrives, the source day shows it done: take the carried copy off today.
  Future<void> _dropCarriedTasksDoneAtSource() async {
    final today = todayTodoNote;
    if (today == null) return;
    final dropped = today.checklist
        .where((item) => carriedTaskDoneAtSource(item, _notes))
        .toList();
    if (dropped.isEmpty) return;
    final droppedIds = dropped.map((item) => item.id).toSet();
    await _persistAndPush(
      _touch(
        today.copyWith(
          checklist: today.checklist
              .where((item) => !droppedIds.contains(item.id))
              .toList(),
          deletedChecklistItemKeys: {
            ...today.deletedChecklistItemKeys,
            for (final id in droppedIds) 'id:$id',
          }.toList(),
        ),
      ),
    );
  }

  /// Whether [item] is an open task carried from a day whose board shows the
  /// same task done, or deleted.
  @visibleForTesting
  static bool carriedTaskDoneAtSource(ChecklistItem item, List<Note> notes) {
    final from = item.carriedFrom?.toLocal();
    if (item.done || from == null) return false;
    final text = item.text.trim().toLowerCase();
    if (text.isEmpty) return false;
    return notes.any((note) {
      final day = note.dayKey;
      if (note.isDeleted ||
          note.boardName != 'History' ||
          day.year != from.year ||
          day.month != from.month ||
          day.day != from.day) {
        return false;
      }
      final sameTask = note.checklist.where(
        (source) => source.text.trim().toLowerCase() == text,
      );
      if (sameTask.any((source) => source.done)) return true;
      // Deleted there, and not written again afterwards.
      return sameTask.isEmpty &&
          note.deletedChecklistItemKeys.contains('text:$text');
    });
  }

  List<ChecklistItem> _missedCarryTasksFromLatestHistory(DateTime now) {
    final latestHistory = _notes.where((note) {
      return !note.isDeleted &&
          note.isArchived &&
          note.boardName == 'History' &&
          note.supportsChecklist &&
          note.dayKey.isBefore(_dayOnly(now));
    }).toList()
      ..sort(_byDayThenCreatedDesc);

    // Only the last day counts: an older day's open task may have been done
    // on a later day.

    if (latestHistory.isEmpty) return const [];
    final source = latestHistory.first;
    final today = todayTodoNote;
    final existingTexts = today?.checklist
            .map((item) => item.text.trim().toLowerCase())
            .where((text) => text.isNotEmpty)
            .toSet() ??
        <String>{};
    return source.checklist
        .where((item) {
          final text = item.text.trim();
          return !item.done &&
              text.isNotEmpty &&
              !existingTexts.contains(text.toLowerCase());
        })
        .map((item) => item.copyWith(carriedFrom: source.dayKey.toUtc()))
        .toList();
  }

  /// The "Today notes" text to copy into a new day, or null.
  ///
  /// Only the most recent earlier day counts. If its text was deleted, it
  /// stays deleted: an older day's text never comes back. Text the user
  /// deleted from today's board isn't copied in again either.
  @visibleForTesting
  static String? bodyToCarry(List<Note> earlier, Note? today, DateTime now) {
    final startOfToday = DateTime(now.year, now.month, now.day);
    final clearedToday = today?.bodyClearedAt;
    if (clearedToday != null &&
        !clearedToday.toLocal().isBefore(startOfToday)) {
      return null;
    }
    final days = earlier
        .where(
          (note) =>
              !note.isDeleted &&
              note.supportsBody &&
              note.dayKey.isBefore(startOfToday),
        )
        .toList();
    if (days.isEmpty) return null;
    final lastDay =
        days.map((note) => note.dayKey).reduce((a, b) => a.isAfter(b) ? a : b);
    final boards = days.where((note) => note.dayKey == lastDay).toList();
    // On that day, a copy last saved before the text was deleted (on any
    // device) is old and doesn't count.
    final clearedAt = boards
        .map((note) => note.bodyClearedAt)
        .whereType<DateTime>()
        .fold<DateTime?>(
          null,
          (a, b) => a == null || b.isAfter(a) ? b : a,
        );
    final seen = <String>{};
    final parts = <String>[];
    for (final board in boards) {
      final text = board.body.trim();
      if (text.isEmpty) continue;
      if (clearedAt != null && !board.updatedAt.isAfter(clearedAt)) continue;
      if (seen.add(text.toLowerCase())) parts.add(text);
    }
    return parts.isEmpty ? null : parts.join('\n\n');
  }

  Future<void> _mergeDuplicateTodayBoards(DateTime now) async {
    final boards = _notes.where((note) {
      return !note.isDeleted &&
          !note.isArchived &&
          note.boardName == 'Today' &&
          _isSameLocalDay(note.dayKey, now);
    }).toList();
    if (boards.length < 2) return;

    boards.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final keeper = boards.first;
    final duplicateBoards = boards.skip(1).toList();
    final bodyClearedAt = boards
        .map((note) => note.bodyClearedAt)
        .whereType<DateTime>()
        .fold<DateTime?>(null, _latestDate);
    final body = keeper.body.trim().isEmpty
        ? ''
        : _mergeBodyParts([
            keeper.body,
            ...duplicateBoards
                .where((note) => !_wasBodyClearedAfter(note, bodyClearedAt))
                .map((note) => note.body),
          ]);
    final deletedKeys = boards
        .expand((note) => note.deletedChecklistItemKeys)
        .where((key) => key.trim().isNotEmpty)
        .toSet();
    final checklist = mergeChecklists(
      boards.map((board) => board.checklist).toList(),
      deletedKeys,
    );

    await _persistAndPush(
      _touch(
        keeper.copyWith(
          title: _dailyTitle(now),
          type: NoteType.full,
          body: body,
          checklist: checklist,
          deletedChecklistItemKeys: deletedKeys.toList(),
          bodyClearedAt: bodyClearedAt,
          isPinned: true,
          popOnDesktop: true,
          showOnMobileWidget: true,
        ),
      ),
    );

    for (final duplicate in duplicateBoards) {
      await _persistAndPush(
        _touch(
          duplicate.copyWith(
            isDeleted: true,
            deletedAt: DateTime.now().toUtc(),
            popOnDesktop: false,
            showOnMobileWidget: false,
          ),
        ),
      );
    }
  }

  Future<void> _deleteHistoryOlderThan365Days() async {
    final oldest = DateTime.now().toUtc().subtract(const Duration(days: 365));
    final oldHistory = _notes.where((note) {
      return !note.isDeleted &&
          note.isArchived &&
          note.boardName == 'History' &&
          note.createdAt.isBefore(oldest);
    }).toList();
    for (final note in oldHistory) {
      await _persistAndPush(
        _touch(
          note.copyWith(
            isDeleted: true,
            deletedAt: DateTime.now().toUtc(),
            popOnDesktop: false,
            showOnMobileWidget: false,
          ),
        ),
      );
    }
  }

  Note _touch(Note note) {
    return note.copyWith(
      updatedAt: _stampAfter(note.updatedAt),
      revision: note.revision + 1,
      deviceId: _deviceId,
    );
  }

  /// The time of a change made now. The last change wins on every device, so
  /// it must be later than the copy it changes even when that copy came from
  /// a device whose clock runs ahead of this one.
  DateTime _stampAfter(DateTime previous, [DateTime? other]) {
    final latest = other != null && other.isAfter(previous) ? other : previous;
    final now = DateTime.now().toUtc();
    return now.isAfter(latest)
        ? now
        : latest.toUtc().add(const Duration(milliseconds: 1));
  }

  Future<void> _saveLocal() async {
    final key = _key;
    if (key == null) return;
    await _localVault.save(_notes, key, lastPulledAt: _lastPulledAt);
  }

  // A board planned for tomorrow must not show on today's widget.
  Future<void> _publishWidget() => _widgetPublisher.publish(
        _notes.where((note) => !_isFutureDailyBoard(note)).toList(),
      );

  void _setSync(SyncState state) {
    _syncState = state;
    if (state != SyncState.error) _error = null;
    notifyListeners();
  }

  void _setError(String error) {
    _syncState = SyncState.error;
    _error = error;
    notifyListeners();
  }

  String _mergeBodyParts(Iterable<String> parts) {
    final seen = <String>{};
    final merged = <String>[];
    for (final part in parts) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final key = trimmed.toLowerCase();
      if (seen.add(key)) merged.add(trimmed);
    }
    return merged.join('\n\n');
  }

  List<String> _deletedChecklistKeys(Note note, Iterable<ChecklistItem> items) {
    final keys = note.deletedChecklistItemKeys
        .where((key) => key.trim().isNotEmpty)
        .toSet();
    for (final item in items) {
      keys.addAll(_checklistItemKeys(item));
    }
    return keys.toList();
  }

  List<String> _checklistItemKeys(ChecklistItem item) {
    final text = item.text.trim().toLowerCase();
    return [if (text.isNotEmpty) 'text:$text', 'id:${item.id}'];
  }

  List<String> _reviveChecklistText(List<String> deletedKeys, String text) {
    final key = 'text:${text.trim().toLowerCase()}';
    if (key == 'text:') return deletedKeys;
    return deletedKeys.where((deletedKey) => deletedKey != key).toList();
  }

  bool _wasBodyClearedAfter(Note note, DateTime? marker) {
    if (marker == null) return false;
    final clearedAt = note.bodyClearedAt;
    if (clearedAt == null) return false;
    // Body was cleared after the marker if bodyClearedAt is at or after marker.
    return !clearedAt.isBefore(marker);
  }

  DateTime? _latestDate(DateTime? current, DateTime? candidate) {
    if (current == null) return candidate;
    if (candidate == null) return current;
    return candidate.isAfter(current) ? candidate : current;
  }

  Note? _findNote(String id) {
    for (final note in _notes) {
      if (note.id == id) return note;
    }
    return null;
  }

  Note _newTodayBoard(DateTime now) {
    final previous = _latestDailyStickySettings;
    return Note.blank(_deviceId, type: NoteType.full).copyWith(
      title: _dailyTitle(now),
      noteDate: _dayOnly(now),
      boardName: 'Today',
      isPinned: true,
      popOnDesktop: previous?.popOnDesktop ?? true,
      showOnMobileWidget: previous?.showOnMobileWidget ?? true,
      isAlwaysOnTop: previous?.isAlwaysOnTop ?? false,
      colorHex: previous?.colorHex ?? 'F2F2F2',
      opacity: previous?.opacity ?? 1,
      bounds: previous?.bounds,
    );
  }

  Note? get _latestDailyStickySettings {
    final candidates = _notes.where((note) {
      return !note.isDeleted &&
          note.supportsChecklist &&
          (note.boardName == 'Today' || note.boardName == 'History') &&
          note.bounds != null;
    }).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return candidates.firstOrNull;
  }

  bool _isSameLocalDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  DateTime _dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  int _byDayThenCreatedDesc(Note a, Note b) {
    final byDay = b.dayKey.compareTo(a.dayKey);
    return byDay != 0 ? byDay : b.createdAt.compareTo(a.createdAt);
  }

  String _dailyTitle(DateTime date) {
    return _dateLabel(date);
  }

  String _historyTitle(DateTime date) {
    return _dateLabel(date);
  }

  String _dateLabel(DateTime date) {
    return DateFormat('d MMM yyyy').format(date);
  }

  @override
  void dispose() {
    unawaited(_allDone.close());
    _syncTimer?.cancel();
    _dailyTimer?.cancel();
    _obsidianPollTimer?.cancel();
    _cloudRetryTimer?.cancel();
    _remoteSub?.cancel();
    super.dispose();
  }
}
