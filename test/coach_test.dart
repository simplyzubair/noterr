import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:noterr/controllers/noterr_controller.dart';
import 'package:noterr/models/coach.dart';
import 'package:noterr/models/note.dart';
import 'package:noterr/models/plan.dart';
import 'package:noterr/services/calendar_service.dart';
import 'package:noterr/services/day_coach.dart';
import 'package:noterr/services/local_vault.dart';
import 'package:noterr/services/obsidian_sync_service.dart';
import 'package:noterr/services/remote_sync_service.dart';
import 'package:noterr/services/routine_assistant.dart';
import 'package:noterr/services/widget_publisher.dart';
import 'package:noterr/ui/assistant_screen.dart';
import 'package:noterr/ui/check_in_card.dart';
import 'package:noterr/ui/focus_session.dart';
import 'package:noterr/ui/progress_screen.dart';

String _ics(String events) =>
    'BEGIN:VCALENDAR\r\n$events\r\nEND:VCALENDAR\r\n';

String _event(List<String> lines) =>
    ['BEGIN:VEVENT', ...lines, 'END:VEVENT'].join('\r\n');

Plan _routine(DateTime day, List<PlanItem> items) => Plan(
      id: routineId,
      title: 'My routine',
      sourceText: '',
      startDate: day,
      endDate: DateTime(2099),
      items: items,
    );

PlanItem _block(String id, String text, DateTime day, {String? goalId}) =>
    PlanItem(id: id, text: text, scheduledDate: day, goalId: goalId);

ChecklistItem _task(PlanItem item, DateTime day, {bool done = false}) =>
    ChecklistItem(
      id: 'task-${item.id}',
      text: item.textOn(day),
      done: done,
      planId: routineId,
      planItemId: item.id,
      scheduledFor: day,
    );

http.Response _calls(List<(String, Map<String, dynamic>)> calls) =>
    http.Response.bytes(
        utf8.encode(jsonEncode({
          'choices': [
            {
              'message': {
                'tool_calls': [
                  for (final (name, args) in calls)
                    {
                      'function': {'name': name, 'arguments': jsonEncode(args)}
                    }
                ],
              }
            }
          ],
        })),
        200);

const _connection = AiConnection(AiProvider.deepSeek, 'model', 'test');
const _ask = [
  {'role': 'user', 'content': 'Plan today'}
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('calendar', () {
    final from = DateTime(2026, 12, 21);
    final to = DateTime(2027, 1, 4);

    test('reads zones, folded lines, all-day and free events', () {
      final events = parseIcs(
          _ics([
            _event([
              'DTSTART;TZID=America/New_York:20261223T090000',
              'DTEND;TZID=America/New_York:20261223T100000',
              'SUMMARY:Call with\\, Sam a\r\n nd Lee',
              'BEGIN:VALARM\r\nSUMMARY:Alarm\r\nEND:VALARM',
            ]),
            _event([
              'DTSTART;VALUE=DATE:20261225',
              'DTEND;VALUE=DATE:20261226',
              'SUMMARY:Holiday',
            ]),
            _event([
              'DTSTART:20261224T100000Z',
              'DURATION:PT1H30M',
              'TRANSP:TRANSPARENT',
              'SUMMARY:Maybe',
            ]),
            _event([
              'DTSTART:20261224T100000Z',
              'STATUS:CANCELLED',
              'SUMMARY:Gone',
            ]),
          ].join('\r\n')),
          from,
          to);
      expect(events.map((e) => e.title),
          ['Call with, Sam and Lee', 'Maybe', 'Holiday']);
      expect(events[0].start.toUtc(), DateTime.utc(2026, 12, 23, 14));
      expect(events[0].blocksTime, isTrue);
      expect(events[1].end.toUtc(), DateTime.utc(2026, 12, 24, 11, 30));
      expect(events[1].blocksTime, isFalse);
      expect(events[2].allDay, isTrue);
      expect(events[2].isOn(DateTime(2026, 12, 25)), isTrue);
      expect(events[2].isOn(DateTime(2026, 12, 26)), isFalse);
    });

    test('repeats weekly around removed and moved days', () {
      final events = parseIcs(
          _ics([
            _event([
              'UID:a',
              'DTSTART:20260105T090000',
              'DTEND:20260105T093000',
              'RRULE:FREQ=WEEKLY;BYDAY=MO,WE',
              'EXDATE:20261223T090000',
              'SUMMARY:Standup',
            ]),
            _event([
              'UID:a',
              'RECURRENCE-ID:20261228T090000',
              'DTSTART:20261228T150000',
              'DTEND:20261228T153000',
              'SUMMARY:Standup late',
            ]),
          ].join('\r\n')),
          from,
          to);
      expect(events.map((e) => e.start), [
        DateTime(2026, 12, 21, 9),
        DateTime(2026, 12, 28, 15),
        DateTime(2026, 12, 30, 9),
      ]);
    });

    test('honours count, until, intervals and nth weekdays', () {
      List<DateTime> starts(String start, String rule) => parseIcs(
              _ics(_event(['DTSTART:$start', 'RRULE:$rule', 'SUMMARY:x'])),
              from,
              to)
          .map((e) => e.start)
          .toList();
      expect(starts('20261220T080000', 'FREQ=DAILY;COUNT=3'),
          [DateTime(2026, 12, 21, 8), DateTime(2026, 12, 22, 8)]);
      expect(starts('20261220T080000', 'FREQ=DAILY;INTERVAL=2;UNTIL=20261224'),
          [DateTime(2026, 12, 22, 8), DateTime(2026, 12, 24, 8)]);
      expect(starts('20260130T080000', 'FREQ=MONTHLY;BYDAY=-1FR'),
          [DateTime(2026, 12, 25, 8)]);
      expect(starts('20200229T080000', 'FREQ=YEARLY'), isEmpty);
      expect(starts('20001231T080000', 'FREQ=YEARLY'),
          [DateTime(2026, 12, 31, 8)]);
    });

    test('keeps the wall clock across daylight saving', () {
      final events = parseIcs(
          _ics(_event([
            'DTSTART;TZID=Europe/London:20260601T090000',
            'DTEND;TZID=Europe/London:20260601T100000',
            'RRULE:FREQ=WEEKLY',
            'SUMMARY:x',
          ])),
          from,
          to);
      expect(events.first.start.toUtc(), DateTime.utc(2026, 12, 21, 9));
    });

    test('only https links load, and a failure keeps the last events',
        () async {
      expect(CalendarService.parseUrl('http://a.example/x.ics'), isNull);
      expect(CalendarService.parseUrl('webcal://a.example/x.ics')!.scheme,
          'https');
      var ok = true;
      final now = DateTime.now().toUtc().add(const Duration(hours: 1));
      String two(int n) => n.toString().padLeft(2, '0');
      final stamp =
          '${now.year}${two(now.month)}${two(now.day)}T${two(now.hour)}0000Z';
      final service = CalendarService(
          client: MockClient((_) async => ok
              ? http.Response(
                  _ics(_event(['DTSTART:$stamp', 'SUMMARY:Soon'])), 200)
              : http.Response('no', 500)));
      const url = 'https://a.example/x.ics';
      expect(await service.load(url), hasLength(1));
      ok = false;
      await expectLater(service.load(url, force: true), throwsStateError);
      expect(service.events, hasLength(1));
      await service.load('');
      expect(service.events, isEmpty);
    });
  });

  group('missed blocks', () {
    final day = DateTime(2026, 12, 23);
    final now = DateTime(2026, 12, 23, 11, 2);

    test('move past other blocks and calendar events', () {
      final missed = _block('a', '09:00–10:00  Write draft', day);
      final later = _block('b', '11:30–12:00  Email', day);
      final routine = _routine(day, [missed, later]);
      final board = [_task(missed, day), _task(later, day)];
      final tasks = missedBlocks(routine, board, now);
      expect(tasks.single.id, 'task-a');
      final result = moveBlocks(routine, tasks, now, events: [
        CalendarEvent(
            title: 'Call',
            start: DateTime(2026, 12, 23, 12),
            end: DateTime(2026, 12, 23, 13, 15)),
      ]);
      expect(result.moved, ['13:15–14:15  Write draft']);
      expect(result.plan.items.first.textOn(day), '13:15–14:15  Write draft');
      expect(result.plan.items.first.text, missed.text);
    });

    test('two missed blocks never land on each other', () {
      final a = _block('a', '08:00–09:00  A', day);
      final b = _block('b', '09:00–10:00  B', day);
      final routine = _routine(day, [a, b]);
      final result =
          moveBlocks(routine, [_task(a, day), _task(b, day)], now);
      expect(result.moved, ['11:10–12:10  A', '12:10–13:10  B']);
    });

    test('nothing is squeezed past the end of the day', () {
      final a = _block('a', '09:00–12:00  Long', day);
      final result = moveBlocks(_routine(day, [a]), [_task(a, day)],
          DateTime(2026, 12, 23, 19, 30));
      expect(result.moved, isEmpty);
      expect(result.noRoom, hasLength(1));
    });

    test('done, retyped and just-ended blocks are not missed', () {
      final a = _block('a', '09:00–10:00  A', day);
      final b = _block('b', '10:00–10:55  B', day);
      final routine = _routine(day, [a, b]);
      expect(missedBlocks(routine, [_task(a, day, done: true)], now), isEmpty);
      expect(
          missedBlocks(routine,
              [_task(a, day).copyWith(text: '09:00–10:00  Mine')], now),
          isEmpty);
      expect(missedBlocks(routine, [_task(b, day)], now), isEmpty);
    });

    test('repeats, pauses and blocks moved before wait for the user', () {
      final work = _block('a', '09:00–10:00  Write', day);
      final lunch = _block('b', '09:00–10:00  Lunch', day);
      final moved =
          work.copyWith(dayOverrides: {'2026-12-23': '09:30–10:30  Write'});
      final gym = PlanItem(
          id: 'c',
          text: '07:00–08:00  Gym',
          cadence: PlanCadence.weekly,
          weekdays: const [3]);
      bool can(PlanItem item) =>
          canMoveByItself(_routine(day, [item]), _task(item, day), now);
      expect(can(work), isTrue);
      expect(can(lunch), isFalse);
      expect(can(moved), isFalse);
      expect(can(gym), isFalse);
    });
  });

  group('check-ins', () {
    Note board(DateTime day, List<ChecklistItem> items) =>
        Note.blank('d', type: NoteType.full).copyWith(
            boardName: 'History', noteDate: day, checklist: items);
    List<CheckIn> run(DateTime now,
            {List<Note> notes = const [],
            List<ChecklistItem> tasks = const [],
            List<Goal> goals = const [],
            List<TimeEntry> time = const []}) =>
        checkIns(
            now: now,
            notes: notes,
            routine: null,
            board: tasks,
            goals: goals,
            time: time,
            reviewWritten: false);

    test('asks about a task that stays open for days', () {
      final notes = [
        for (var d = 19; d <= 22; d++)
          board(DateTime(2026, 12, d), [ChecklistItem(text: 'Taxes')]),
      ];
      final tasks = [ChecklistItem(text: 'Taxes')];
      final now = DateTime(2026, 12, 23, 16);
      expect(run(now, notes: notes, tasks: tasks).single.kind,
          CheckInKind.stuck);
      expect(run(now, notes: notes.take(2).toList(), tasks: tasks), isEmpty);
    });

    test('asks about goals that are due or idle, not healthy ones', () {
      final now = DateTime(2026, 12, 23, 16);
      final old = DateTime(2026, 11, 1);
      final due = Goal(
          title: 'Launch', targetDate: DateTime(2026, 12, 24), createdAt: old);
      final idle = Goal(title: 'Read', createdAt: old);
      final fresh = Goal(title: 'New', createdAt: now);
      final active = Goal(title: 'Gym', createdAt: old);
      final done = Goal(title: 'Old', progress: 100, createdAt: old);
      final found = run(now, goals: [
        due,
        idle,
        fresh,
        active,
        done
      ], time: [
        TimeEntry(
            taskId: 't',
            task: 'Run',
            start: now.subtract(const Duration(days: 1)),
            seconds: 600,
            goalId: active.id)
      ]);
      expect(found.map((c) => c.title), [
        '“Launch” is due tomorrow (0% done).',
        'No time spent on “Read” this week.',
      ]);
    });

    test('offers to plan the morning and to review the week', () {
      final tasks = [ChecklistItem(text: 'A'), ChecklistItem(text: 'B')];
      expect(run(DateTime(2026, 12, 23, 9), tasks: tasks).single.kind,
          CheckInKind.planDay);
      expect(run(DateTime(2026, 12, 23, 18), tasks: tasks), isEmpty);
      final notes = [
        board(DateTime(2026, 12, 23), [ChecklistItem(text: 'x', done: true)])
      ];
      expect(run(DateTime(2026, 12, 27, 18), notes: notes).single.kind,
          CheckInKind.review);
      expect(run(DateTime(2026, 12, 28, 9), notes: notes).single.kind,
          CheckInKind.review);
      expect(run(DateTime(2026, 12, 26, 18), notes: notes), isEmpty);
    });
  });

  group('assistant', () {
    final today = dateOnly(DateTime.now());
    final meeting = CalendarEvent(
        title: 'Dentist',
        start: DateTime(today.year, today.month, today.day, 9),
        end: DateTime(today.year, today.month, today.day, 10));

    test('plans around the calendar and links tasks and goals', () async {
      final goal = Goal(title: 'Launch');
      var attempts = 0;
      final assistant = RoutineAssistant(MockClient((request) async {
        attempts++;
        expect(request.body, contains('Dentist'));
        expect(request.body, contains('Works best early'));
        if (attempts == 2) expect(request.body, contains('clashes with'));
        final start = attempts == 1 ? '09:30' : '10:00';
        return _calls([
          (
            'draft_blocks',
            {
              'advice': 'Start small.',
              'blocks': [
                {
                  'scope': 'today',
                  'start': start,
                  'end': '11:00',
                  'activity': 'Write draft',
                  'task': 'T1',
                  'goal': 'G1',
                }
              ]
            }
          )
        ]);
      }));
      final (_, draft) = await assistant.reply(_connection, null, _ask,
          tasks: [
            {'day': 'today', 'task': 'Write draft', 'done': false}
          ],
          extras: PlanningContext(
              facts: const ['Works best early'],
              goals: [goal],
              events: [meeting],
              taskIds: const {0: 'task-1'}));
      expect(attempts, 2);
      final item = draft!.plan.items.single;
      expect(item.text, startsWith('10:00'));
      expect(item.goalId, goal.id);
      expect(Plan.fromJson(draft.plan.toJson()).items.single.goalId, goal.id);
      expect(draft.links, {item.id: 'task-1'});
    });

    test('sends no calendar, notes or facts unless given', () async {
      final assistant = RoutineAssistant(MockClient((request) async {
        final system = jsonDecode(request.body)['messages'][0]['content'];
        expect(system, isNot(contains('Calendar, fixed')));
        expect(system, isNot(contains('own notes')));
        expect(system, isNot(contains('Remembered about')));
        return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': 'ok'}
                }
              ]
            }),
            200);
      }));
      await assistant.reply(_connection, null, _ask);
    });

    test('remembers facts without touching the schedule', () async {
      final kept = <String>[];
      final assistant = RoutineAssistant(MockClient((_) async => _calls([
            (
              'remember',
              {
                'facts': ['No work on Fridays', '  '],
                'advice': 'Got it.'
              }
            )
          ])));
      final (answer, draft) = await assistant.reply(_connection, null, _ask,
          onRemember: kept.addAll);
      expect(answer, 'Got it.');
      expect(draft, isNull);
      expect(kept, ['No work on Fridays']);
    });

    test('the weekly review is written without any tools', () async {
      final text = await RoutineAssistant(MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        expect(body.containsKey('tools'), isFalse);
        expect(request.body, contains('2026-W52'));
        return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': 'Good week.'}
                }
              ]
            }),
            200);
      })).review(_connection, {'week': '2026-W52'});
      expect(text, 'Good week.');
    });
  });

  group('focus time', () {
    test('is saved on pause and stop, without breaks', () async {
      final saved = <(String, int)>[];
      final session = FocusSession()
        ..onWorked = (task, _, seconds) async {
          saved.add((task.text, seconds));
        };
      addTearDown(session.dispose);
      session.begin(ChecklistItem(text: 'A'), 25);
      session.stop();
      expect(saved, isEmpty, reason: 'a few seconds are not worth keeping');
      session.begin(ChecklistItem(text: 'B'), 25);
      session.workingSinceForTest =
          DateTime.now().subtract(const Duration(minutes: 5));
      session.pause();
      expect(saved.single.$1, 'B');
      expect(saved.single.$2, closeTo(300, 2));
      session.stop();
      expect(saved, hasLength(1), reason: 'the same time is not saved twice');
      session.begin(ChecklistItem(text: 'C'), 25);
      session.next();
      expect(session.rest, isTrue);
      await session.flush();
      expect(saved, hasLength(1));
    });

    test('adds up per task, timed or not', () {
      final day = DateTime(2026, 12, 23);
      TimeEntry entry(String task, DateTime at, int seconds) =>
          TimeEntry(taskId: '', task: task, start: at, seconds: seconds);
      final total = timeByTask([
        entry('Write', DateTime(2026, 12, 23, 9), 600),
        entry('09:00–10:00  write', DateTime(2026, 12, 23, 10), 900),
        entry('Email', DateTime(2026, 12, 23, 11), 60),
        entry('Write', DateTime(2026, 12, 22, 9), 9999),
      ], day, DateTime(2026, 12, 24));
      expect(total.map((e) => (e.key, e.value)), [('Write', 1500), ('Email', 60)]);
      expect(formatDuration(5400), '1 h 30 min');
    });
  });

  group('with an unlocked vault', () {
    late Directory dir;
    late ObsidianSyncService obsidian;
    late NoterrController controller;

    Future<NoterrController> open() async {
      final next = NoterrController(
          localVault: LocalVault(profile: 'coach'),
          remote: const NoopRemoteSyncService(),
          widgetPublisher: WidgetPublisher(),
          obsidianSync: obsidian);
      await next.unlock('1234');
      return next;
    }

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('noterr-coach');
      FlutterSecureStorage.setMockInitialValues({});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => '${dir.path}/app');
      obsidian = ObsidianSyncService();
      await obsidian.saveConfig(ObsidianSyncConfig(
          vaultPath: '${dir.path}/vault', dailyNotesFolder: 'Noterr'));
      controller = await open();
    });

    tearDown(() async {
      await controller.lock();
      controller.dispose();
      // Let file writes that are still running finish.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await dir.delete(recursive: true);
    });

    test('goals, time and memory survive a restart and stay out of Obsidian',
        () async {
      final goal = Goal(title: 'Launch', progress: 20);
      await controller.saveGoal(goal);
      await controller.saveGoal(goal.copyWith(progress: 40));
      await Future.wait([
        for (var i = 1; i <= 5; i++)
          controller.logTime(
              ChecklistItem(text: 'Task $i'), DateTime.now(), 60 * i),
      ]);
      await controller.rememberPlanning({
        'facts': ['No Fridays'],
        'connection': _connection.toJson()
      });
      await controller.lock();
      controller.dispose();
      controller = await open();
      expect(controller.goals.single.progress, 40);
      expect(controller.timeEntries, hasLength(5));
      expect(controller.assistantMemory['facts'], ['No Fridays']);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final files = Directory('${dir.path}/vault')
          .listSync(recursive: true)
          .map((f) => f.path)
          .join('\n');
      expect(files, isNot(contains('Goals')));
      expect(files, isNot(contains('Time 20')));
      expect(files, isNot(contains('memory')));
      await controller.deleteGoal(goal);
      expect(controller.goals, isEmpty);
    });

    test('a planned task becomes its timed block, not a second task',
        () async {
      await controller.addTodayTask('Write draft');
      await controller.addTodayTask('Email');
      final task = controller.openTasksToday.first;
      final today = dateOnly(DateTime.now());
      final item = _block('x', '09:00–10:00  Write draft', today, goalId: 'g');
      await controller.savePlan(_routine(today, [item]));
      expect(controller.openTasksToday, hasLength(3));
      await controller.linkBlocks({'x': task.id});
      expect(controller.openTasksToday.map((t) => t.text),
          ['09:00–10:00  Write draft', 'Email']);
      await controller.ensureTodayTodoNote();
      expect(controller.openTasksToday, hasLength(2));
      await controller.logTime(
          controller.openTasksToday.first, DateTime.now(), 120);
      expect(controller.timeEntries.single.goalId, 'g');
      expect(controller.timeEntries.single.task, 'Write draft');
    });

    test('the review shares the weekly page with the summary and user text',
        () async {
      await obsidian.writeWeeklySummary('2026-W52', '# Week');
      final page = File('${dir.path}/vault/Weekly Summary/2026-W52.md');
      page.writeAsStringSync('${page.readAsStringSync()}\nMy own line\n');
      await controller.saveWeeklyReview('2026-W52', 'First');
      await controller.saveWeeklyReview('2026-W52', 'Second');
      await obsidian.writeWeeklySummary('2026-W52', '# Week again');
      final text = page.readAsStringSync();
      expect(text, contains('# Week again'));
      expect(text, contains('My own line'));
      expect(text, contains('Second'));
      expect(text, isNot(contains('First')));
      expect(controller.weeklyReview('2026-W52')!.body, 'Second');
    });

    test('finds matching Obsidian notes but not Noterr copies', () async {
      void write(String path, String text) =>
          File('${dir.path}/vault/$path')
            ..createSync(recursive: true)
            ..writeAsStringSync(text);
      write('Clients/Fiverr.md', 'Rates for the outreach campaign');
      write('Garden.md', 'Tomatoes');
      write('.trash/Old.md', 'outreach secret');
      write('Noterr/Notes/Copy (12345678).md',
          '---\nnoterr_id: 1\n---\noutreach copy');
      write('Noterr/2026-12-22.md', 'Slept badly\n\n## 📌 Noterr\nx\n<!-- /noterr -->');
      final text = await obsidian.notesFor(
          'Plan my outreach work today', DateTime(2026, 12, 23));
      expect(text, contains('Rates for the outreach'));
      expect(text, contains('Slept badly'));
      expect(text, isNot(contains('Tomatoes')));
      expect(text, isNot(contains('secret')));
      expect(text, isNot(contains('copy')));
    });

    test('many saves at once leave a readable vault with the last one',
        () async {
      final vault = LocalVault(profile: 'burst');
      final key = SecretKey(List.filled(32, 7));
      final notes = [
        for (var i = 0; i < 30; i++) Note.blank('d').copyWith(body: 'x' * i * 40)
      ];
      await Future.wait([
        for (var i = 30; i >= 1; i--) vault.save(notes.sublist(0, i), key),
      ]);
      expect((await vault.load(key)).notes, hasLength(1));
      final live = [...notes];
      final saving = vault.save(live, key);
      live.clear();
      await saving;
      expect((await vault.load(key)).notes, hasLength(30));
    });
  });

  group('screens on a small phone', () {
    late NoterrController controller;
    setUp(() {
      controller = NoterrController(
          localVault: LocalVault(profile: 'coach-ui'),
          remote: const NoopRemoteSyncService(),
          widgetPublisher: WidgetPublisher());
    });
    tearDown(() => controller.dispose());

    void phone(WidgetTester tester) {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }

    testWidgets('goals and time opens and a goal can be typed', (tester) async {
      phone(tester);
      await tester
          .pumpWidget(MaterialApp(home: ProgressScreen(controller: controller)));
      await tester.tap(find.text('Add goal'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Launch');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await tester.tap(find.text('Write review'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Connect an AI first'), findsOneWidget);
    });

    testWidgets('a missed block offers done, move and ask', (tester) async {
      phone(tester);
      final taps = <String>[];
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: CheckInCard(
        checkIn: CheckIn(CheckInKind.missed, 'k',
            '“${'Long name ' * 12}” was planned until 10:00.', 'p',
            task: ChecklistItem(text: 'x')),
        onDone: () => taps.add('done'),
        onMove: () => taps.add('move'),
        onAsk: () => taps.add('ask'),
        onReview: () => taps.add('review'),
        onClose: () => taps.add('close'),
      ))));
      await tester.tap(find.text('Done'));
      await tester.tap(find.text('Move to later'));
      await tester.tap(find.text('Ask assistant'));
      await tester.tap(find.byTooltip('Close'));
      expect(taps, ['done', 'move', 'ask', 'close']);
    });

    testWidgets('calendar and Obsidian access start switched off',
        (tester) async {
      phone(tester);
      await tester.pumpWidget(MaterialApp(
          home: AssistantScreen(
              controller: controller, session: AssistantSession())));
      expect(find.text('Plan my day'), findsNWidgets(2));
      await tester.tap(find.byTooltip('Planning memory'));
      await tester.pumpAndSettle();
      SwitchListTile tile(String title) => tester.widget<SwitchListTile>(
          find.widgetWithText(SwitchListTile, title));
      expect(tile('AI can see my calendar').value, isFalse);
      expect(tile('AI can see my calendar').onChanged, isNull);
      expect(tile('AI can use my Obsidian notes').value, isFalse);
      expect(tile('Move missed blocks').value, isTrue);
    });
  });
}
