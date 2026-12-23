import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest.dart' as data;
import 'package:timezone/timezone.dart' as tz;
import '../models/note.dart';
import '../controllers/noterr_controller.dart';

class FocusSession extends ChangeNotifier {
  final notifications = FlutterLocalNotificationsPlugin();
  Timer? timer;
  ChecklistItem? task;
  int round = 1;
  bool rest = false;
  bool get running => timer != null;
  DateTime? deadline;
  Duration remaining = Duration.zero;
  int work = 25;
  int get minutes => rest ? (round % 4 == 0 ? 15 : 5) : work;
  Future<void> _pending = Future.value();

  /// Saves a stretch of focused work. Breaks and pauses don't count.
  Future<void> Function(ChecklistItem task, DateTime start, int seconds)?
      onWorked;
  DateTime? _workingSince;

  @visibleForTesting
  set workingSinceForTest(DateTime at) => _workingSince = at;

  /// Saves the time worked since the timer last started. Called on every
  /// pause and stop, so little is lost if the app closes.
  Future<void> flush() async {
    final since = _workingSince;
    final item = task;
    if (since == null || item == null) return;
    final now = DateTime.now();
    final end = deadline != null && deadline!.isBefore(now) ? deadline! : now;
    _workingSince = timer?.isActive == true && end == now ? now : null;
    final seconds = end.difference(since).inSeconds;
    if (seconds >= 20) await onWorked?.call(item, since, seconds);
  }

  Future<void> start(BuildContext context, ChecklistItem item) async {
    final length = await showDialog<int>(
        context: context,
        builder: (context) => AlertDialog(
                title: const Text('Start Pomodoro'),
                content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(item.text,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 16),
                      Row(children: [
                        for (final (n, name) in const [
                          (15, 'Short'),
                          (25, 'Normal'),
                          (45, 'Long')
                        ]) ...[
                          if (n != 15) const SizedBox(width: 10),
                          Expanded(child: _LengthCard(n, name)),
                        ],
                      ]),
                      const SizedBox(height: 16),
                      Text('Focus, then rest 5 minutes. Every 4th rest is 15.',
                          style: Theme.of(context).textTheme.bodySmall),
                      if (task != null)
                        Text('This ends your current timer.',
                            style: Theme.of(context).textTheme.bodySmall),
                    ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Cancel')),
                ]));
    if (length == null || !context.mounted) return;
    begin(item, length);
  }

  void begin(ChecklistItem item, int length) {
    timer?.cancel();
    timer = null;
    unawaited(flush());
    task = item;
    work = length;
    rest = false;
    round = 1;
    _begin();
  }

  void _begin() {
    remaining = Duration(minutes: minutes);
    resume();
  }

  void next() {
    if (rest) round++;
    rest = !rest;
    _begin();
  }

  void resume() {
    timer?.cancel();
    deadline = DateTime.now().add(remaining);
    _workingSince = rest ? null : DateTime.now();
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      remaining = deadline!.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        remaining = Duration.zero;
        timer?.cancel();
        timer = null;
        unawaited(flush());
        unawaited(SystemSound.play(SystemSoundType.alert));
      }
      notifyListeners();
    });
    _alert(deadline);
    notifyListeners();
  }

  void pause() {
    timer?.cancel();
    timer = null;
    unawaited(flush());
    _alert(null);
    notifyListeners();
  }

  void stop() {
    pause();
    task = null;
    notifyListeners();
  }

  bool initialized = false;
  Future<void> _ready() async {
    if (initialized) return;
    data.initializeTimeZones();
    if (!Platform.isAndroid) {
      await notifications.initialize(
          settings: const InitializationSettings(
              macOS: DarwinInitializationSettings(),
              windows: WindowsInitializationSettings(
                  appName: 'Noterr',
                  appUserModelId: 'Noterr.Desktop',
                  guid: 'cd89e98e-6897-45ed-a074-2776407cafc7')));
    }
    initialized = true;
  }

  static const _details = NotificationDetails(
      macOS: DarwinNotificationDetails(presentAlert: true, presentSound: true),
      windows: WindowsNotificationDetails(),
      android: AndroidNotificationDetails('focus_timer', 'Focus timer',
          importance: Importance.high, priority: Priority.high));

  /// Shows a check-in now, even when the window is hidden.
  void notify(String title, String body) {
    _pending = _pending.then((_) async {
      await _ready();
      await notifications.show(
          id: 6902, title: title, body: body, notificationDetails: _details);
    }).catchError((Object error) {
      debugPrint('Check-in notification unavailable: ${error.runtimeType}');
    });
  }

  void _alert(DateTime? at) {
    final title = rest ? 'Break complete' : 'Focus session complete';
    final body = rest
        ? 'Ready for another round?'
        : 'Take a short break or mark your task done.';
    _pending = _pending.then((_) async {
      if (!initialized && at == null) return;
      await _ready();
      await notifications.cancel(id: 6901);
      if (at == null || !at.isAfter(DateTime.now())) return;
      await notifications.zonedSchedule(
          id: 6901,
          title: title,
          body: body,
          scheduledDate: tz.TZDateTime.from(at, tz.UTC),
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          notificationDetails: _details);
    }).catchError((Object error) {
      debugPrint('Focus notification unavailable: ${error.runtimeType}');
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    if (task != null) _alert(null);
    super.dispose();
  }
}

/// One session length to pick in the start dialog.
class _LengthCard extends StatelessWidget {
  const _LengthCard(this.minutes, this.name);
  final int minutes;
  final String name;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final usual = minutes == 25;
    return Material(
      color: usual ? colors.primaryContainer : colors.surfaceContainerLowest,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
              color: usual ? colors.primary : colors.outlineVariant,
              width: usual ? 1.5 : 1)),
      child: InkWell(
        onTap: () => Navigator.pop(context, minutes),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 4),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(children: [
              Text('$minutes min',
                  style: theme.textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 2),
              Text(name, style: theme.textTheme.bodySmall),
            ]),
          ),
        ),
      ),
    );
  }
}

class FocusBar extends StatelessWidget {
  const FocusBar(this.session,
      {super.key, required this.controller, required this.onBlocked});
  final NoterrController controller;
  final ValueChanged<String> onBlocked;
  final FocusSession session;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: session,
      builder: (context, _) {
        final task = session.task;
        if (task == null) return const SizedBox.shrink();
        final seconds = (session.remaining.inMilliseconds / 1000).ceil();
        final finished = seconds == 0;
        final time =
            '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
        final theme = Theme.of(context);
        final colors = theme.colorScheme;
        final accent = session.rest
            ? (theme.brightness == Brightness.dark
                ? const Color(0xFF5BD6A2)
                : const Color(0xFF14805A))
            : colors.primary;
        // Rounds come in sets of four, then a long break.
        final position = (session.round - 1) % 4;
        final filled = position + (session.rest || finished ? 1 : 0);
        final label = finished
            ? (session.rest ? 'Rest is over' : 'Well done')
            : !session.running
                ? 'Paused'
                : session.rest
                    ? 'Rest'
                    : 'Focus';
        return Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Material(
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                    side: BorderSide(color: accent.withValues(alpha: .28))),
                clipBehavior: Clip.antiAlias,
                color: Color.alphaBlend(accent.withValues(alpha: .08),
                    colors.surfaceContainerLowest),
                child: Column(children: [
                  Padding(
                      padding: const EdgeInsets.fromLTRB(14, 14, 10, 14),
                      child: Row(children: [
                        SizedBox.square(
                            dimension: 72,
                            child: Stack(fit: StackFit.expand, children: [
                              CircularProgressIndicator(
                                  value: (1 - seconds / (session.minutes * 60))
                                      .clamp(0.0, 1.0),
                                  strokeWidth: 6,
                                  strokeCap: StrokeCap.round,
                                  color: accent,
                                  backgroundColor:
                                      accent.withValues(alpha: .16)),
                              Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: finished
                                          ? Icon(Icons.check_rounded,
                                              size: 32, color: accent)
                                          : Text(time,
                                              style: theme.textTheme.titleMedium
                                                  ?.copyWith(
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      fontFeatures: const [
                                                    FontFeature.tabularFigures()
                                                  ])))),
                            ])),
                        const SizedBox(width: 14),
                        Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                              Text(label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelLarge?.copyWith(
                                      color: accent,
                                      fontWeight: FontWeight.w700)),
                              const SizedBox(height: 3),
                              Text(task.text,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall),
                              const SizedBox(height: 8),
                              Semantics(
                                  label: 'Round ${session.round}',
                                  child: Row(children: [
                                    for (var i = 0; i < 4; i++)
                                      Container(
                                          width: i == position ? 18 : 8,
                                          height: 8,
                                          margin:
                                              const EdgeInsets.only(right: 5),
                                          decoration: BoxDecoration(
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              color: i < filled
                                                  ? accent
                                                  : accent.withValues(
                                                      alpha: i == position
                                                          ? .45
                                                          : .18))),
                                  ])),
                            ])),
                        const SizedBox(width: 8),
                        if (!finished)
                          IconButton.filled(
                              style: IconButton.styleFrom(
                                  backgroundColor: accent,
                                  foregroundColor: session.rest
                                      ? colors.surface
                                      : colors.onPrimary),
                              tooltip: session.running ? 'Pause' : 'Resume',
                              onPressed: session.running
                                  ? session.pause
                                  : session.resume,
                              icon: Icon(session.running
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded)),
                        IconButton(
                            tooltip: 'End session',
                            onPressed: session.stop,
                            icon: const Icon(Icons.close_rounded)),
                      ])),
                  if (finished)
                    Padding(
                        padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                        child: Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              FilledButton(
                                  style: FilledButton.styleFrom(
                                      backgroundColor: accent,
                                      foregroundColor: session.rest
                                          ? colors.surface
                                          : colors.onPrimary),
                                  onPressed: session.next,
                                  child: Text(session.rest
                                      ? 'Start focus'
                                      : 'Take a break')),
                              if (!session.rest) ...[
                                TextButton.icon(
                                    icon: const Icon(Icons.check),
                                    label: const Text('Mark done'),
                                    onPressed: () async {
                                      final open = controller.openTasksToday
                                          .where((i) => i.id == task.id)
                                          .firstOrNull;
                                      session.stop();
                                      if (open != null)
                                        await controller.toggleTodayTask(open);
                                    }),
                                TextButton.icon(
                                    icon:
                                        const Icon(Icons.auto_awesome_outlined),
                                    label: const Text('I’m stuck'),
                                    onPressed: () => onBlocked(
                                        'I spent ${session.work} minutes on “${task.text}”. Help me get unstuck and adjust the rest of today. My blocker is ')),
                              ],
                            ])),
                ])));
      });
}
