import 'package:collection/collection.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

class StickyBounds {
  const StickyBounds({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  factory StickyBounds.defaults() =>
      const StickyBounds(x: 80, y: 80, width: 320, height: 260);

  factory StickyBounds.fromJson(Map<String, dynamic>? json) {
    if (json == null) return StickyBounds.defaults();
    return StickyBounds(
      x: (json['x'] as num?)?.toDouble() ?? 80,
      y: (json['y'] as num?)?.toDouble() ?? 80,
      width: (json['width'] as num?)?.toDouble() ?? 320,
      height: (json['height'] as num?)?.toDouble() ?? 260,
    );
  }

  final double x;
  final double y;
  final double width;
  final double height;

  Map<String, dynamic> toJson() => {
        'x': x,
        'y': y,
        'width': width,
        'height': height,
      };
}

/// The longest time guess a to-do can have: 8 hours.
const maxTaskMinutes = 480;

class ChecklistItem {
  ChecklistItem({
    String? id,
    required this.text,
    this.done = false,
    this.doneChangedAt,
    this.isFocus = false,
    this.carriedFrom,
    this.reminderAt,
    this.reminderDone = false,
    this.planId,
    this.planItemId,
    this.scheduledFor,
    this.sectionId,
    this.parentId,
    this.minutes,
  }) : id = id ?? _uuid.v4();

  factory ChecklistItem.fromJson(Map<String, dynamic> json) => ChecklistItem(
        id: json['id'] as String?,
        text: json['text'] as String? ?? '',
        done: json['done'] as bool? ?? false,
        doneChangedAt: json['doneChangedAt'] == null
            ? null
            : DateTime.tryParse(json['doneChangedAt'] as String)?.toUtc(),
        isFocus: json['isFocus'] as bool? ?? false,
        carriedFrom: json['carriedFrom'] == null
            ? null
            : DateTime.tryParse(json['carriedFrom'] as String)?.toUtc(),
        reminderAt: json['reminderAt'] == null
            ? null
            : DateTime.tryParse(json['reminderAt'] as String)?.toUtc(),
        reminderDone: json['reminderDone'] as bool? ?? false,
        planId: json['planId'] as String?,
        planItemId: json['planItemId'] as String?,
        scheduledFor: json['scheduledFor'] == null
            ? null
            : DateTime.tryParse(json['scheduledFor'] as String),
        sectionId: json['sectionId'] as String?,
        parentId: json['parentId'] as String?,
        minutes: _minutesFrom(json['minutes']),
      );

  /// A time guess from JSON, or null when it is missing or makes no sense.
  static int? _minutesFrom(Object? value) {
    final minutes = value is num ? value.round() : null;
    return minutes != null && minutes > 0 && minutes <= maxTaskMinutes
        ? minutes
        : null;
  }

  final String id;
  final String text;
  final bool done;

  /// When [done] last changed. Sync keeps the newest tick of a task, so a
  /// tick on one device isn't undone by an older copy from another.
  final DateTime? doneChangedAt;
  final bool isFocus;
  final DateTime? carriedFrom;
  final DateTime? reminderAt;
  final bool reminderDone;
  final String? planId;
  final String? planItemId;
  final DateTime? scheduledFor;
  final String? sectionId;

  /// Set on a step: the id of the to-do it belongs to, on the same list.
  /// Older versions drop it, and the step then stays as a normal to-do.
  final String? parentId;

  /// How long the user or the assistant guesses it takes, in minutes.
  /// Older versions drop it, and the to-do then has no guess.
  final int? minutes;

  bool get isFromPlan => planId != null && planItemId != null;

  ChecklistItem copyWith({
    String? text,
    bool? done,
    DateTime? doneChangedAt,
    bool? isFocus,
    DateTime? carriedFrom,
    bool clearCarriedFrom = false,
    DateTime? reminderAt,
    bool clearReminder = false,
    bool? reminderDone,
    String? planId,
    String? planItemId,
    DateTime? scheduledFor,
    String? sectionId,
    bool clearSectionId = false,
    String? parentId,
    bool clearParentId = false,
    int? minutes,
    bool clearMinutes = false,
  }) =>
      ChecklistItem(
        id: id,
        text: text ?? this.text,
        done: done ?? this.done,
        doneChangedAt: doneChangedAt ??
            (done != null && done != this.done
                ? DateTime.now().toUtc()
                : this.doneChangedAt),
        isFocus: isFocus ?? this.isFocus,
        carriedFrom: clearCarriedFrom ? null : carriedFrom ?? this.carriedFrom,
        reminderAt: clearReminder ? null : reminderAt ?? this.reminderAt,
        reminderDone: reminderDone ?? this.reminderDone,
        planId: planId ?? this.planId,
        planItemId: planItemId ?? this.planItemId,
        scheduledFor: scheduledFor ?? this.scheduledFor,
        sectionId: clearSectionId ? null : sectionId ?? this.sectionId,
        parentId: clearParentId ? null : parentId ?? this.parentId,
        minutes: clearMinutes ? null : minutes ?? this.minutes,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'text': text,
        'done': done,
        'doneChangedAt': doneChangedAt?.toIso8601String(),
        'isFocus': isFocus,
        'carriedFrom': carriedFrom?.toIso8601String(),
        'reminderAt': reminderAt?.toIso8601String(),
        'reminderDone': reminderDone,
        'planId': planId,
        'planItemId': planItemId,
        'scheduledFor': scheduledFor?.toIso8601String(),
        'sectionId': sectionId,
        // Only on steps, so every other to-do is saved exactly as before.
        if (parentId != null) 'parentId': parentId,
        if (minutes != null) 'minutes': minutes,
      };
}

/// Steps by the id of their to-do. A step points at another to-do on the
/// same list that is not a step itself. Anything else stands on its own, so
/// a lost or odd link never hides a task.
Map<String, List<ChecklistItem>> stepsByParent(Iterable<ChecklistItem> items) {
  final byId = {for (final item in items) item.id: item};
  final steps = <String, List<ChecklistItem>>{};
  for (final item in items) {
    final parent = byId[item.parentId];
    if (parent == null ||
        parent.id == item.id ||
        byId.containsKey(parent.parentId)) {
      continue;
    }
    steps.putIfAbsent(parent.id, () => []).add(item);
  }
  return steps;
}

/// Step id to the id of its to-do, for the steps in [items].
Map<String, String> parentIdsIn(Iterable<ChecklistItem> items) => {
      for (final entry in stepsByParent(items).entries)
        for (final step in entry.value) step.id: entry.key,
    };

/// The ids of the steps in [items]. Leaving them out counts each to-do once,
/// however many steps it has.
Set<String> stepIdsIn(Iterable<ChecklistItem> items) =>
    parentIdsIn(items).keys.toSet();

/// [items] with the to-do [id] ticked ([done]) or opened again. Ticking a
/// to-do ticks its open steps, ticking its last open step ticks the to-do,
/// and opening a step opens its to-do again.
List<ChecklistItem> withDone(List<ChecklistItem> items, String id, bool done) {
  final list = [...items];
  final index = list.indexWhere((item) => item.id == id);
  if (index == -1) return list;
  void set(int at, bool value) {
    if (list[at].done != value) list[at] = list[at].copyWith(done: value);
  }

  set(index, done);
  final steps = stepsByParent(list);
  final own = steps[id];
  if (own != null) {
    if (done) {
      for (final step in own) {
        set(list.indexWhere((item) => item.id == step.id), true);
      }
    }
    return list;
  }
  final parentId = list[index].parentId;
  final siblings = steps[parentId];
  if (siblings == null || !siblings.any((step) => step.id == id)) return list;
  final parent = list.indexWhere((item) => item.id == parentId);
  if (!done) {
    set(parent, false);
  } else if (siblings.every((step) => step.done || step.text.trim().isEmpty)) {
    set(parent, true);
  }
  return list;
}

/// [items] with the to-do [id] ticked if it was open, or opened if it was
/// ticked, following the rules of [withDone].
List<ChecklistItem> withToggled(List<ChecklistItem> items, String id) {
  final current = items.where((item) => item.id == id).firstOrNull;
  return current == null ? [...items] : withDone(items, id, !current.done);
}

class NoteReminder {
  const NoteReminder({
    required this.dueAt,
    this.repeatRule,
    this.completed = false,
  });

  factory NoteReminder.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const NoteReminder(dueAt: null);
    return NoteReminder(
      dueAt: json['dueAt'] == null
          ? null
          : DateTime.tryParse(json['dueAt'] as String),
      repeatRule: json['repeatRule'] as String?,
      completed: json['completed'] as bool? ?? false,
    );
  }

  final DateTime? dueAt;
  final String? repeatRule;
  final bool completed;

  bool get isSet => dueAt != null;

  Map<String, dynamic> toJson() => {
        'dueAt': dueAt?.toIso8601String(),
        'repeatRule': repeatRule,
        'completed': completed,
      };
}

class NoteAttachment {
  NoteAttachment({
    String? id,
    required this.name,
    required this.mimeType,
    this.localPath,
    this.remotePath,
    this.sizeBytes = 0,
  }) : id = id ?? _uuid.v4();

  factory NoteAttachment.fromJson(Map<String, dynamic> json) => NoteAttachment(
        id: json['id'] as String?,
        name: json['name'] as String? ?? 'Attachment',
        mimeType: json['mimeType'] as String? ?? 'application/octet-stream',
        localPath: json['localPath'] as String?,
        remotePath: json['remotePath'] as String?,
        sizeBytes: json['sizeBytes'] as int? ?? 0,
      );

  final String id;
  final String name;
  final String mimeType;
  final String? localPath;
  final String? remotePath;
  final int sizeBytes;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'mimeType': mimeType,
        'localPath': localPath,
        'remotePath': remotePath,
        'sizeBytes': sizeBytes,
      };
}

enum NoteType {
  note,
  checklist,
  full;

  static NoteType fromJson(String? value) {
    return NoteType.values.firstWhere(
      (type) => type.name == value,
      orElse: () => NoteType.full,
    );
  }

  String get label {
    return switch (this) {
      NoteType.note => 'Note',
      NoteType.checklist => 'Checklist',
      NoteType.full => 'Full Editor',
    };
  }
}

class Note {
  Note({
    String? id,
    this.type = NoteType.full,
    required this.title,
    required this.body,
    required this.colorHex,
    required this.createdAt,
    required this.updatedAt,
    required this.deviceId,
    this.noteDate,
    this.revision = 1,
    this.boardName = 'Personal',
    this.tags = const [],
    this.checklist = const [],
    this.deletedChecklistItemKeys = const [],
    this.bodyClearedAt,
    this.attachments = const [],
    this.reminder = const NoteReminder(dueAt: null),
    this.bounds,
    this.opacity = 1.0,
    this.popOnDesktop = true,
    this.showOnMobileWidget = true,
    this.isPinned = false,
    this.isAlwaysOnTop = false,
    this.isArchived = false,
    this.isDeleted = false,
    this.deletedAt,
  }) : id = id ?? _uuid.v4();

  factory Note.blank(String deviceId, {NoteType type = NoteType.note}) {
    final now = DateTime.now().toUtc();
    return Note(
      type: type,
      title: 'New note',
      body: '',
      colorHex: 'FFF4B8',
      createdAt: now,
      updatedAt: now,
      deviceId: deviceId,
      boardName: 'Personal',
      bounds: StickyBounds.defaults(),
      opacity: 1,
      popOnDesktop: true,
    );
  }

  factory Note.fromJson(Map<String, dynamic> json) {
    return Note(
      id: json['id'] as String?,
      type: NoteType.fromJson(json['type'] as String?),
      title: json['title'] as String? ?? '',
      body: json['body'] as String? ?? '',
      colorHex: json['colorHex'] as String? ?? 'FFF4B8',
      createdAt: DateTime.parse(json['createdAt'] as String).toUtc(),
      updatedAt: DateTime.parse(json['updatedAt'] as String).toUtc(),
      deletedAt: json['deletedAt'] == null
          ? null
          : DateTime.tryParse(json['deletedAt'] as String)?.toUtc(),
      deviceId: json['deviceId'] as String? ?? '',
      noteDate: parseNoteDate(json['noteDate'] as String?),
      revision: json['revision'] as int? ?? 1,
      boardName: json['boardName'] as String? ?? 'Personal',
      tags: ((json['tags'] as List?) ?? const [])
          .whereType<String>()
          .map((tag) => tag.trim())
          .where((tag) => tag.isNotEmpty)
          .toList(),
      checklist: ((json['checklist'] as List?) ?? const [])
          .whereType<Map>()
          .map(
            (item) => ChecklistItem.fromJson(Map<String, dynamic>.from(item)),
          )
          .toList(),
      deletedChecklistItemKeys:
          ((json['deletedChecklistItemKeys'] as List?) ?? const [])
              .whereType<String>()
              .map((key) => key.trim())
              .where((key) => key.isNotEmpty)
              .toList(),
      bodyClearedAt: json['bodyClearedAt'] == null
          ? null
          : DateTime.tryParse(json['bodyClearedAt'] as String)?.toUtc(),
      attachments: ((json['attachments'] as List?) ?? const [])
          .whereType<Map>()
          .map(
            (item) => NoteAttachment.fromJson(Map<String, dynamic>.from(item)),
          )
          .toList(),
      reminder: NoteReminder.fromJson(
        json['reminder'] == null
            ? null
            : Map<String, dynamic>.from(json['reminder'] as Map),
      ),
      bounds: StickyBounds.fromJson(
        json['bounds'] == null
            ? null
            : Map<String, dynamic>.from(json['bounds'] as Map),
      ),
      opacity: ((json['opacity'] as num?)?.toDouble() ?? 1).clamp(0.45, 1),
      isPinned: json['isPinned'] as bool? ?? false,
      popOnDesktop: json['popOnDesktop'] as bool? ?? true,
      showOnMobileWidget: json['showOnMobileWidget'] as bool? ?? true,
      isAlwaysOnTop: json['isAlwaysOnTop'] as bool? ?? false,
      isArchived: json['isArchived'] as bool? ?? false,
      isDeleted: json['isDeleted'] as bool? ?? false,
    );
  }

  final String id;
  final NoteType type;
  final String title;
  final String body;
  final String colorHex;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? deletedAt;
  final String deviceId;

  /// Calendar day a daily board stands for, as local midnight.
  ///
  /// A board planned ahead (tomorrow's to-dos written at 21:00) is created a
  /// day early, so [createdAt] alone would file it under the wrong day. Null
  /// on notes saved before this field existed; [dayKey] then falls back to
  /// the local date of [createdAt], which was the old rule.
  final DateTime? noteDate;

  final int revision;
  final String boardName;
  final List<String> tags;
  final List<ChecklistItem> checklist;
  final List<String> deletedChecklistItemKeys;
  final DateTime? bodyClearedAt;
  final List<NoteAttachment> attachments;
  final NoteReminder reminder;
  final StickyBounds? bounds;
  final double opacity;
  final bool popOnDesktop;
  final bool showOnMobileWidget;
  final bool isPinned;
  final bool isAlwaysOnTop;
  final bool isArchived;
  final bool isDeleted;

  String get preview {
    final text = body.trim();
    if (text.isNotEmpty) return text;
    final firstOpenItem = checklist.firstWhereOrNull((item) => !item.done);
    return firstOpenItem?.text ?? '';
  }

  /// The local calendar day this note belongs to. Use this, not [createdAt],
  /// to decide which day a daily board is for.
  DateTime get dayKey {
    final d = noteDate ?? createdAt.toLocal();
    return DateTime(d.year, d.month, d.day);
  }

  bool get hasReminder => reminder.isSet;
  bool get hasChecklist => checklist.isNotEmpty;
  bool get hasAttachments => attachments.isNotEmpty;
  bool get supportsBody => type == NoteType.note || type == NoteType.full;
  bool get supportsChecklist =>
      type == NoteType.checklist || type == NoteType.full;

  bool matchesQuery(String query) {
    final normalized = query.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    return title.toLowerCase().contains(normalized) ||
        body.toLowerCase().contains(normalized) ||
        type.label.toLowerCase().contains(normalized) ||
        boardName.toLowerCase().contains(normalized) ||
        tags.any((tag) => tag.toLowerCase().contains(normalized)) ||
        checklist.any((item) => item.text.toLowerCase().contains(normalized));
  }

  Note copyWith({
    NoteType? type,
    String? title,
    String? body,
    String? colorHex,
    DateTime? createdAt,
    DateTime? updatedAt,
    DateTime? deletedAt,
    String? deviceId,
    DateTime? noteDate,
    int? revision,
    String? boardName,
    List<String>? tags,
    List<ChecklistItem>? checklist,
    List<String>? deletedChecklistItemKeys,
    DateTime? bodyClearedAt,
    bool clearBodyClearedAt = false,
    List<NoteAttachment>? attachments,
    NoteReminder? reminder,
    StickyBounds? bounds,
    double? opacity,
    bool? popOnDesktop,
    bool? showOnMobileWidget,
    bool? isPinned,
    bool? isAlwaysOnTop,
    bool? isArchived,
    bool? isDeleted,
  }) {
    return Note(
      id: id,
      type: type ?? this.type,
      title: title ?? this.title,
      body: body ?? this.body,
      colorHex: colorHex ?? this.colorHex,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      deletedAt: deletedAt ?? this.deletedAt,
      deviceId: deviceId ?? this.deviceId,
      noteDate: noteDate ?? this.noteDate,
      revision: revision ?? this.revision,
      boardName: boardName ?? this.boardName,
      tags: tags ?? this.tags,
      checklist: checklist ?? this.checklist,
      deletedChecklistItemKeys:
          deletedChecklistItemKeys ?? this.deletedChecklistItemKeys,
      bodyClearedAt:
          clearBodyClearedAt ? null : bodyClearedAt ?? this.bodyClearedAt,
      attachments: attachments ?? this.attachments,
      reminder: reminder ?? this.reminder,
      bounds: bounds ?? this.bounds,
      opacity: opacity ?? this.opacity,
      popOnDesktop: popOnDesktop ?? this.popOnDesktop,
      showOnMobileWidget: showOnMobileWidget ?? this.showOnMobileWidget,
      isPinned: isPinned ?? this.isPinned,
      isAlwaysOnTop: isAlwaysOnTop ?? this.isAlwaysOnTop,
      isArchived: isArchived ?? this.isArchived,
      isDeleted: isDeleted ?? this.isDeleted,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type.name,
        'title': title,
        'body': body,
        'colorHex': colorHex,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
        'deletedAt': deletedAt?.toIso8601String(),
        'deviceId': deviceId,
        'noteDate': formatNoteDate(noteDate),
        'revision': revision,
        'boardName': boardName,
        'tags': tags,
        'checklist': checklist.map((item) => item.toJson()).toList(),
        'deletedChecklistItemKeys': deletedChecklistItemKeys,
        'bodyClearedAt': bodyClearedAt?.toIso8601String(),
        'attachments': attachments.map((item) => item.toJson()).toList(),
        'reminder': reminder.toJson(),
        'bounds': bounds?.toJson(),
        'opacity': opacity,
        'popOnDesktop': popOnDesktop,
        'showOnMobileWidget': showOnMobileWidget,
        'isPinned': isPinned,
        'isAlwaysOnTop': isAlwaysOnTop,
        'isArchived': isArchived,
        'isDeleted': isDeleted,
      };
}

/// Serialises a [Note.noteDate] as `yyyy-MM-dd`. A calendar day has no time
/// zone, so storing an instant would shift it for devices in other zones.
String? formatNoteDate(DateTime? date) {
  if (date == null) return null;
  String two(int v) => v.toString().padLeft(2, '0');
  return '${date.year.toString().padLeft(4, '0')}-${two(date.month)}-${two(date.day)}';
}

DateTime? parseNoteDate(String? raw) {
  if (raw == null) return null;
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(raw.trim());
  if (m == null) return null;
  return DateTime(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
}
