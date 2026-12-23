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
                          maxLines: 2, overflow: TextOverflow.ellipsis),
                      const SizedBox(height: 12),
                      const Text(
                          'Focus, then take a 5-minute break. Every fourth break lasts 15 minutes.'),
                      if (task != null)
                        const Text('Starting again ends your current session.'),
                    ]),
                actions: [
                  for (final n in [15, 25, 45])
                    ChoiceChip(
                        label: Text('$n min'),
                        selected: n == 25,
                        onSelected: (_) => Navigator.pop(context, n))
                ]));
    if (length == null || !context.mounted) return;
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
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      remaining = deadline!.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        remaining = Duration.zero;
        timer?.cancel();
        timer = null;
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
    _alert(null);
    notifyListeners();
  }

  void stop() {
    task = null;
    pause();
  }

  bool initialized = false;
  void _alert(DateTime? at) {
    final title = rest ? 'Break complete' : 'Focus session complete';
    final body = rest
        ? 'Ready for another round?'
        : 'Take a short break or mark your task done.';
    _pending = _pending.then((_) async {
      if (!initialized && at == null) return;
      if (!initialized) {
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
      await notifications.cancel(id: 6901);
      if (at == null || !at.isAfter(DateTime.now())) return;
      await notifications.zonedSchedule(
          id: 6901,
          title: title,
          body: body,
          scheduledDate: tz.TZDateTime.from(at, tz.UTC),
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          notificationDetails: const NotificationDetails(
              macOS: DarwinNotificationDetails(
                  presentAlert: true, presentSound: true),
              windows: WindowsNotificationDetails(),
              android: AndroidNotificationDetails('focus_timer', 'Focus timer',
                  importance: Importance.high, priority: Priority.high)));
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
        return Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Material(
                borderRadius: BorderRadius.circular(14),
                clipBehavior: Clip.antiAlias,
                color: Theme.of(context).colorScheme.primaryContainer,
                child: Column(children: [
                  Padding(
                      padding: const EdgeInsets.fromLTRB(18, 12, 10, 12),
                      child: Row(children: [
                        Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                              Text(
                                  '${session.rest ? "Break" : "Focus"} · ${session.round}   $time',
                                  style:
                                      Theme.of(context).textTheme.titleMedium),
                              const SizedBox(height: 4),
                              Text(task.text,
                                  maxLines: 1, overflow: TextOverflow.ellipsis)
                            ])),
                        if (finished)
                          TextButton(
                              onPressed: session.next,
                              child: Text(
                                  session.rest ? 'Start focus' : 'Start break'))
                        else
                          IconButton(
                              tooltip: session.running ? 'Pause' : 'Resume',
                              onPressed: session.running
                                  ? session.pause
                                  : session.resume,
                              icon: Icon(session.running
                                  ? Icons.pause
                                  : Icons.play_arrow)),
                        IconButton(
                            tooltip: 'End session',
                            onPressed: session.stop,
                            icon: const Icon(Icons.stop_outlined)),
                      ])),
                  if (finished && !session.rest)
                    Wrap(spacing: 12, children: [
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
                          icon: const Icon(Icons.auto_awesome_outlined),
                          label: const Text('I’m stuck'),
                          onPressed: () => onBlocked(
                              'I spent ${session.work} minutes on “${task.text}”. Help me get unstuck and adjust the rest of today. My blocker is ')),
                    ]),
                  LinearProgressIndicator(
                      value: 1 - seconds / (session.minutes * 60)),
                ])));
      });
}
