import 'dart:convert';
import 'dart:io';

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
import 'package:noterr/services/day_fit.dart';
import 'package:noterr/services/local_vault.dart';
import 'package:noterr/services/remote_sync_service.dart';
import 'package:noterr/services/routine_assistant.dart';
import 'package:noterr/services/todo_draft.dart';
import 'package:noterr/services/widget_publisher.dart';
import 'package:noterr/ui/assistant_screen.dart';
import 'package:noterr/ui/celebration.dart';
import 'package:noterr/ui/day_fit_bar.dart';
import 'package:noterr/ui/focus_session.dart';
import 'package:noterr/ui/plan_tomorrow_screen.dart';
import 'package:noterr/ui/workspace_screen.dart';

const _connection = AiConnection(AiProvider.deepSeek, 'model', 'test');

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

TimeEntry _worked(String task, DateTime at, int minutes, {String? id}) =>
    TimeEntry(taskId: id ?? task, task: task, start: at, seconds: minutes * 60);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('time guesses', () {
    test('only a guess is saved, and a broken one is dropped', () {
      final plain = ChecklistItem(text: 'Email');
      expect(plain.toJson().containsKey('minutes'), isFalse);
      final guessed = ChecklistItem(text: 'Report', minutes: 45);
      final back =
          ChecklistItem.fromJson(jsonDecode(jsonEncode(guessed.toJson())));
      expect(back.minutes, 45);
      expect(back.copyWith(text: 'Long report').minutes, 45);
      expect(back.copyWith(clearMinutes: true).minutes, isNull);
      for (final bad in [0, -5, 1000, '30', null]) {
        expect(ChecklistItem.fromJson({'text': 'x', 'minutes': bad}).minutes,
            isNull);
      }
    });

    test('the timer learns how long a task usually takes', () {
      final now = DateTime(2026, 12, 24, 10);
      final entries = [
        _worked('Gym', DateTime(2026, 12, 20, 7), 50),
        _worked('Gym', DateTime(2026, 12, 21, 7), 38),
        _worked('gym', DateTime(2026, 12, 22, 7), 20),
        _worked('Gym', DateTime(2026, 12, 22, 18), 22),
        // Too short to count, and today is not "before".
        _worked('Gym', DateTime(2026, 12, 23, 7), 3),
        _worked('Gym', DateTime(2026, 12, 24, 7), 90),
        _worked('Read', DateTime(2026, 12, 23, 21), 12),
      ];
      final usual = usualMinutes(entries, now);
      // Days: 50, 38, 42; the middle one is 42, rounded to 40.
      expect(usual['gym'], 40);
      expect(usual['read'], 10);
      expect(usual.containsKey('write'), isFalse);
      final task = ChecklistItem(id: 't1', text: 'Gym');
      expect(secondsToday(entries, task, now), 90 * 60);
    });

    test('the timer shows how far off guesses usually are', () {
      final now = DateTime(2026, 12, 24, 10);
      Note day(int d, List<ChecklistItem> items) =>
          Note.blank('d', type: NoteType.checklist).copyWith(
              boardName: 'History',
              noteDate: DateTime(2026, 12, d),
              checklist: items);
      final items = [
        for (final (i, minutes) in [20, 40, 60].indexed)
          ChecklistItem(id: 'i$i', text: 'T$i', done: true, minutes: minutes),
      ];
      final time = [
        _worked('T0', DateTime(2026, 12, 21), 30, id: 'i0'),
        _worked('T1', DateTime(2026, 12, 22), 60, id: 'i1'),
        _worked('T2', DateTime(2026, 12, 23), 78, id: 'i2'),
      ];
      // Ratios 1.5, 1.5 and 1.3: the middle is 1.5.
      expect(guessPace([day(21, items.sublist(0, 1)), day(22, items.sublist(1, 2)), day(23, items.sublist(2))], time, now), 1.5);
      expect(guessPace([day(23, items.sublist(2))], time, now), isNull);
    });

    test('the AI gives a guess with a new to-do, an edit or steps', () {
      final now = DateTime(2026, 12, 24, 10);
      final today = DateTime(2026, 12, 24);
      final refs = {
        'T1': TodoRef(id: 'a', text: 'Write report', day: today),
        'T2': TodoRef(id: 'b', text: 'Email', day: today),
      };
      final draft = TodoDraft.parse([
        {'action': 'add', 'text': 'Call bank', 'minutes': '12'},
        {'action': 'edit', 'reference': 'T2', 'minutes': 20},
        {
          'action': 'steps',
          'reference': 'T1',
          'steps': ['Outline', 'Write'],
          'minutes': 60
        },
      ], refs, const [], now);
      expect([for (final c in draft.changes) c.minutes], [10, 20, 60]);
      expect(draft.labels, [
        'Add today: Call bank (about 10 min)',
        'Change: Email (about 20 min)',
        'Steps for Write report (about 1 h):\n  • Outline\n  • Write',
      ]);
      for (final bad in ['0', 'soon', '600']) {
        expect(
            () => TodoDraft.parse([
                  {'action': 'add', 'text': 'X', 'minutes': bad}
                ], refs, const [], now),
            throwsFormatException);
      }
    });
  });

  group('does today fit', () {
    final now = DateTime(2026, 12, 24, 10);
    final today = DateTime(2026, 12, 24);
    final yesterday = DateTime(2026, 12, 23);
    ChecklistItem block(String text, {DateTime? on}) => ChecklistItem(
        text: text,
        planId: routineId,
        planItemId: text,
        scheduledFor: on ?? today);

    test('adds up the to-dos and the time that is left', () {
      final taxes = ChecklistItem(id: 'tax', text: 'Taxes', minutes: 90);
      final board = [
        ChecklistItem(id: 'r', text: 'Write report', minutes: 60),
        ChecklistItem(text: 'Email'),
        ChecklistItem(text: 'Gym'),
        taxes,
        ChecklistItem(text: 'Find forms', done: true, parentId: 'tax'),
        ChecklistItem(text: 'Fill forms', parentId: 'tax'),
        ChecklistItem(text: 'Send forms', parentId: 'tax'),
        ChecklistItem(text: 'Done already', done: true, minutes: 300),
        // Carried from yesterday: its old time is its guess.
        block('08:00–09:30  Read', on: yesterday),
        // Timed today: they only take up the clock.
        block('13:00–14:00  Meeting prep'),
        block('12:00–12:30  Lunch'),
      ];
      final events = [
        CalendarEvent(
            title: 'Dentist',
            start: DateTime(2026, 12, 24, 15),
            end: DateTime(2026, 12, 24, 16)),
        CalendarEvent(
            title: 'Overlaps lunch',
            start: DateTime(2026, 12, 24, 12, 15),
            end: DateTime(2026, 12, 24, 12, 45)),
        CalendarEvent(
            title: 'Holiday',
            start: today,
            end: DateTime(2026, 12, 25),
            allDay: true),
      ];
      final fit = dayFit(
        board: board,
        now: now,
        events: events,
        usual: const {'gym': 40},
      )!;
      // 60 + 30 (no guess) + 40 (learned) + 60 (2 of 3 steps open) + 90.
      expect(fit.work, 280);
      expect(fit.unknown, 1);
      // 12 h left, less 60 + 45 (lunch and the overlap) + 60.
      expect(fit.free, 720 - 165);
      // A quarter is kept for breaks, then the OK focus limit of 5 h.
      expect(fit.room, 300);
      expect(fit.level, FitLevel.tight);
      final low = fit.withEnergy(Energy.low);
      expect(low.room, 180);
      expect(low.level, FitLevel.tooFull);
      expect(low.over, 100);
      expect(fit.withEnergy(Energy.high).room, 360);
      expect(
          dayFit(board: board, now: now, energy: Energy.low, events: events,
                  usual: const {'gym': 40})!
              .room,
          180);
    });

    test('the timer takes time off a task and off the day', () {
      final report = ChecklistItem(id: 'r', text: 'Write report', minutes: 60);
      final time = [
        _worked('Write report', DateTime(2026, 12, 24, 8), 20, id: 'r'),
        _worked('Other', DateTime(2026, 12, 24, 9), 40),
      ];
      final fit = dayFit(board: [report], now: now, time: time)!;
      expect(fit.work, 40);
      expect(fit.focused, 60);
      expect(fit.room, 240);
      expect(fit.level, FitLevel.fits);
      // Over its guess, an open task still needs a little time.
      final over = [
        _worked('Write report', DateTime(2026, 12, 24, 8), 75, id: 'r'),
      ];
      expect(dayFit(board: [report], now: now, time: over)!.work, 10);
    });

    test('nothing to show without open to-dos or after the day ends', () {
      expect(dayFit(board: const [], now: now), isNull);
      expect(
          dayFit(board: [ChecklistItem(text: 'A', done: true)], now: now),
          isNull);
      expect(dayFit(board: [block('13:00–14:00  Meeting')], now: now),
          isNull);
      expect(
          dayFit(
              board: [ChecklistItem(text: 'A')],
              now: DateTime(2026, 12, 24, 22, 5)),
          isNull);
      // Late in the evening there is little room left.
      final late = dayFit(
          board: [ChecklistItem(text: 'A', minutes: 120)],
          now: DateTime(2026, 12, 24, 21))!;
      expect(late.room, 45);
      expect(late.level, FitLevel.tooFull);
    });

    test('energy is kept for one day only', () {
      final memory = {...energyMemory(Energy.high, now)};
      expect(energyOn(memory, now), Energy.high);
      expect(energyOn(memory, DateTime(2026, 12, 25, 8)), isNull);
      expect(energyOn(energyMemory(null, now), now), isNull);
      expect(energyOn(const {}, now), isNull);
    });
  });

  group('evening wrap-up', () {
    List<CheckIn> run(List<ChecklistItem> board,
            {DateTime? at, bool? planned = false}) =>
        checkIns(
            now: at ?? DateTime(2026, 12, 24, 19),
            notes: const [],
            routine: null,
            board: board,
            goals: const [],
            time: const [],
            reviewWritten: true,
            tomorrowPlanned: planned);

    test('offers to plan what is left for tomorrow', () {
      final board = [
        ChecklistItem(text: 'A', done: true),
        ChecklistItem(id: 'b', text: 'B'),
        ChecklistItem(text: 'B1', parentId: 'b'),
        ChecklistItem(text: 'B2', parentId: 'b'),
        ChecklistItem(text: 'C'),
      ];
      final card = run(board).single;
      expect(card.kind, CheckInKind.wrapUp);
      expect(card.title, 'You did 1 of 3 today. Plan the 2 left for tomorrow?');
      expect(card.prompt, wrapUpPrompt);
      expect(run([ChecklistItem(text: 'B')]).single.title,
          '1 task left today. Plan it for tomorrow?');
      // Not when tomorrow is planned, unknown, before 18:00 or all done.
      expect(run(board, planned: true), isEmpty);
      expect(run(board, planned: null), isEmpty);
      expect(run(board, at: DateTime(2026, 12, 24, 17, 59)), isEmpty);
      expect(run([ChecklistItem(text: 'A', done: true)]), isEmpty);
    });

    test('the morning card counts a task with steps once', () {
      final yesterday = DateTime(2026, 12, 23).toUtc();
      final card = run([
        ChecklistItem(id: 'b', text: 'B', carriedFrom: yesterday),
        ChecklistItem(text: 'B1', parentId: 'b', carriedFrom: yesterday),
      ], at: DateTime(2026, 12, 24, 9), planned: null)
          .single;
      expect(card.title, '1 task left from yesterday. Plan it into today?');
    });
  });

  group('the AI', () {
    test('plans with energy, guesses and the room left', () async {
      TodoDraft? got;
      final fit = dayFit(
          board: [ChecklistItem(text: 'Write report', minutes: 240)],
          now: DateTime(2026, 12, 24, 10),
          energy: Energy.low)!;
      await RoutineAssistant(MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        final system = body['messages'].first['content'] as String;
        expect(system, contains('Energy today is low'));
        expect(system, contains('"minutes":240'));
        expect(system, contains('"usualMinutes":40'));
        expect(system, contains('too full by about 1 h'));
        expect(system, contains('about 1.5 times their time guess'));
        expect(system, contains('move to tomorrow by themselves'));
        final edit = (body['tools'] as List)
            .firstWhere((t) => t['function']['name'] == 'edit_todos');
        final item = edit['function']['parameters']['properties']['changes']
            ['items']['properties'];
        expect(item['minutes']['type'], 'integer');
        return _calls([
          (
            'edit_todos',
            {
              'advice': 'Added it.',
              'changes': [
                // Models mix up numbers and text.
                {'action': 'add', 'text': 'Call bank', 'minutes': '15'}
              ]
            }
          )
        ]);
      })).reply(
          _connection,
          null,
          [
            {'role': 'user', 'content': 'Add call bank'}
          ],
          tasks: [
            {
              'day': 'today',
              'task': 'Write report',
              'done': false,
              'minutes': 240
            },
            {'day': 'today', 'task': 'Gym', 'done': false, 'usualMinutes': 40},
          ],
          extras: PlanningContext(
              todos: {
                0: TodoRef(
                    id: 'a', text: 'Write report', day: dateOnly(DateTime.now())),
              },
              energy: Energy.low,
              fit: fit,
              pace: 1.5),
          onTodos: (todos) => got = todos);
      expect(got!.changes.single.minutes, 15);
    });

    test('a block tomorrow for a to-do takes its words', () {
      final now = DateTime.now();
      final tomorrow = DateTime(now.year, now.month, now.day + 1);
      final draft = RoutineDraft.fromBlocks(null, [
        {
          'index': 'new',
          'scope': 'tomorrow',
          'start': '09:00',
          'end': '10:00',
          'activity': 'Report work',
          'task': 'T1'
        },
        {
          'index': 'new',
          'scope': 'today',
          'start': '23:00',
          'end': '23:30',
          'activity': 'Stretch',
          'task': 'T2'
        },
      ], now, titles: {
        'T1': 'Write report',
        'T2': 'Yoga'
      });
      final texts = [for (final item in draft.plan.items) item.text];
      expect(texts, ['09:00–10:00  Write report', '23:00–23:30  Stretch']);
      expect(draft.plan.items.first.occursOn(tomorrow, draft.plan), isTrue);
    });
  });

  group('on a real list', () {
    late Directory dir;
    late NoterrController controller;

    Future<void> open() async {
      dir = await Directory.systemTemp.createTemp('noterr-fit');
      FlutterSecureStorage.setMockInitialValues({});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => dir.path);
      controller = NoterrController(
          localVault: LocalVault(profile: 'fit'),
          remote: const NoopRemoteSyncService(),
          widgetPublisher: WidgetPublisher());
      await controller.unlock('1234');
    }

    Future<void> close() async {
      await controller.lock();
      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await dir.delete(recursive: true);
    }

    TodoRef ref(ChecklistItem item, DateTime day) =>
        TodoRef(id: item.id, text: item.text, day: day);

    /// Taps [target], then gives its save real time and frames in turn
    /// until the screen hears about it. Fails if it never does.
    Future<void> tapAndSave(WidgetTester tester, Finder target) async {
      var saved = false;
      void done() => saved = true;
      controller.addListener(done);
      await tester.tap(target);
      for (var i = 0; i < 60 && !saved; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 300));
      }
      controller.removeListener(done);
      if (!saved) fail('The tap never saved.');
      await tester.pumpAndSettle();
    }

    test('guesses are set by hand and by the AI, and travel with a task',
        () async {
      await open();
      addTearDown(close);
      final today = dateOnly(DateTime.now());
      final tomorrow = DateTime(today.year, today.month, today.day + 1);
      await controller.addTodayTask('Write report');
      var task = controller.openTasksToday.single;
      await controller.setTaskMinutes(controller.todayTodoNote!, task, 50);
      expect(controller.openTasksToday.single.minutes, 50);
      task = controller.openTasksToday.single;
      await controller.setTaskMinutes(controller.todayTodoNote!, task, null);
      expect(controller.openTasksToday.single.minutes, isNull);

      await controller.applyTodos([
        TodoChange(TodoAction.add, text: 'Call bank', day: today, minutes: 15),
        TodoChange(TodoAction.steps,
            target: ref(task, today), steps: ['Outline', 'Write'], minutes: 90),
      ]);
      final list = controller.todayTodoNote!.checklist;
      expect({for (final i in list) i.text: i.minutes}, {
        'Write report': 90,
        'Outline': null,
        'Write': null,
        'Call bank': 15,
      });
      final bank = list.last;
      await controller.applyTodos([
        TodoChange(TodoAction.move, target: ref(bank, today), day: tomorrow),
      ]);
      expect(controller.boardFor(tomorrow)!.checklist.single.minutes, 15);

      final copies = NoterrController.carriedCopies(
          const [],
          [ChecklistItem(text: 'Old', minutes: 25, sectionId: 'Work')],
          DateTime.now());
      expect(copies.single.minutes, 25);
      expect(copies.single.sectionId, 'Work');
    });

    test('Enter after a task keeps the new one in its section', () async {
      await open();
      addTearDown(close);
      await controller.setTaskSections(['Work']);
      await controller.addTodayTask('Write report');
      final board = controller.todayTodoNote!;
      await controller.updateChecklistItem(
          board, board.checklist.single, 'Write report',
          sectionId: 'Work');
      final next = await controller.addChecklistItemAfter(
          controller.todayTodoNote!, controller.todayTodoNote!.checklist.single);
      expect(next.sectionId, 'Work');
      expect(next.parentId, isNull);
    });

    test('a to-do left from yesterday becomes the block planned for it',
        () async {
      await open();
      addTearDown(close);
      final today = dateOnly(DateTime.now());
      final tomorrow = DateTime(today.year, today.month, today.day + 1);
      final board = await controller.ensureTodayTodoNote();
      final task = ChecklistItem(
          text: 'Write report',
          carriedFrom:
              DateTime(today.year, today.month, today.day - 1).toUtc(),
          sectionId: 'Work',
          minutes: 50,
          isFocus: true);
      final step = ChecklistItem(text: 'Outline', parentId: task.id);
      await controller
          .updateNote(board.copyWith(checklist: [task, step]));
      expect(controller.isDayPlanned(tomorrow), isFalse);
      await controller.savePlan(Plan(
          id: routineId,
          title: 'My routine',
          sourceText: '',
          startDate: today,
          endDate: DateTime(2099),
          items: [
            PlanItem(
                id: 'b', text: '09:00–10:00  Write report', scheduledDate: today),
            PlanItem(id: 'c', text: '09:00–10:00  Gym', scheduledDate: tomorrow),
          ]));
      final list = controller.todayTodoNote!.checklist;
      expect(list.map((i) => i.text), ['09:00–10:00  Write report', 'Outline']);
      final block = list.first;
      expect(block.planItemId, 'b');
      expect(block.sectionId, 'Work');
      expect(block.minutes, 50);
      expect(block.isFocus, isTrue);
      expect(block.carriedFrom, isNotNull);
      expect(list.last.parentId, block.id);
      // A block made for tomorrow alone means tomorrow is planned.
      expect(controller.isDayPlanned(tomorrow), isTrue);
    });

    test('ticking the last open task, and only that, says all done',
        () async {
      await open();
      addTearDown(close);
      final events = <int>[];
      final sub = controller.allDoneToday.listen(events.add);
      addTearDown(sub.cancel);
      await controller.addTodayTask('A');
      await controller.addTodayTask('B');
      await controller.toggleTodayTask(controller.openTasksToday.first);
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty);
      // Deleting the last open task is not finishing it.
      await controller.removeTodayTask(controller.openTasksToday.single);
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty);
      await controller.addTodayTask('C');
      await controller.toggleTodayTask(controller.openTasksToday.single);
      await Future<void>.delayed(Duration.zero);
      expect(events, [2]);
      // A list for another day doesn't count.
      final now = DateTime.now();
      await controller.applyTodos([
        TodoChange(TodoAction.add,
            text: 'Later',
            day: DateTime(now.year, now.month, now.day + 1)),
      ]);
      final later = controller.boardFor(DateTime(now.year, now.month, now.day + 1))!;
      await controller.toggleChecklistItem(later, later.checklist.single);
      await Future<void>.delayed(Duration.zero);
      expect(events, [2]);
    });

    testWidgets('on a phone a task shows the main buttons and More',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(open);
      await tester.runAsync(() async {
        await controller.setTaskSections(['Work']);
        await controller.addTodayTask('Write report');
      });
      final focus = FocusSession();
      addTearDown(focus.dispose);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ListenableBuilder(
                  listenable: controller,
                  builder: (_, __) => todayList(
                      controller, controller.todayTodoNote!, focus)))));
      for (final label in ['Start', 'Add time', 'Ask AI']) {
        expect(find.text(label), findsOneWidget);
      }
      // More is the well-known three dots, which saves room on a phone.
      expect(find.byTooltip('More for this task'), findsOneWidget);
      expect(find.text('More'), findsNothing);
      expect(find.text('Now'), findsNothing);
      expect(find.text('Section'), findsNothing);

      await tester.tap(find.text('Add time'));
      await tester.pumpAndSettle();
      expect(find.text('How long will it take?'), findsOneWidget);
      await tapAndSave(tester, find.text('45 min'));
      expect(controller.todayTodoNote!.checklist.single.minutes, 45);
      expect(find.text('45 min'), findsOneWidget);
      // Time on the timer shows against the guess, in few words.
      await tester.runAsync(() {
        final now = DateTime.now();
        return controller.logTime(controller.todayTodoNote!.checklist.single,
            DateTime(now.year, now.month, now.day), 12 * 60);
      });
      await tester.pumpAndSettle();
      expect(find.text('12 of 45 min'), findsOneWidget);

      await tester.tap(find.byTooltip('More for this task'));
      await tester.pumpAndSettle();
      expect(find.text('Do it now'), findsOneWidget);
      expect(find.text('Remind me'), findsOneWidget);
      await tester.tap(find.text('Move to section'));
      await tester.pumpAndSettle();
      await tapAndSave(tester, find.widgetWithText(ListTile, 'Work'));
      expect(controller.todayTodoNote!.checklist.single.sectionId, 'Work');

      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(close);
    });

    testWidgets('on a wide screen every button stays in the row',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(open);
      await tester.runAsync(() async {
        await controller.setTaskSections(['Work']);
        await controller.addTodayTask('Write report');
      });
      final focus = FocusSession();
      addTearDown(focus.dispose);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ListenableBuilder(
                  listenable: controller,
                  builder: (_, __) => todayList(
                      controller, controller.todayTodoNote!, focus)))));
      for (final label in [
        'Section',
        'Start',
        'Add time',
        'Ask AI',
        'Now',
        'Remind'
      ]) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.byTooltip('More for this task'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(close);
    });

    test('a to-do with steps counts once when all is done', () async {
      await open();
      addTearDown(close);
      final events = <int>[];
      final sub = controller.allDoneToday.listen(events.add);
      addTearDown(sub.cancel);
      await controller.addTodayTask('Do taxes');
      final taxes = controller.openTasksToday.single;
      await controller.applyTodos([
        TodoChange(TodoAction.steps,
            target: ref(taxes, dateOnly(DateTime.now())),
            steps: ['Find the form', 'Send it']),
      ]);
      Future<void> tick(String text) async {
        final board = controller.todayTodoNote!;
        await controller.toggleChecklistItem(
            board, board.checklist.firstWhere((i) => i.text == text));
        await Future<void>.delayed(Duration.zero);
      }

      await tick('Find the form');
      expect(events, isEmpty);
      // The last step ticks its to-do: that is one task, not three.
      await tick('Send it');
      expect(events, [1]);
    });

    testWidgets('a to-do with steps counts once on the list', (tester) async {
      await tester.runAsync(open);
      await tester.runAsync(() async {
        await controller.addTodayTask('Do taxes');
        await controller.addTodayTask('Buy milk');
        final taxes = controller.openTasksToday.first;
        await controller.applyTodos([
          TodoChange(TodoAction.steps,
              target: ref(taxes, dateOnly(DateTime.now())),
              steps: ['Find the form', 'Send it']),
        ]);
        final board = controller.todayTodoNote!;
        await controller.toggleChecklistItem(board,
            board.checklist.firstWhere((i) => i.text == 'Find the form'));
      });
      final focus = FocusSession();
      addTearDown(focus.dispose);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: todayList(controller, controller.todayTodoNote!, focus))));
      expect(find.text('0 of 2 done'), findsOneWidget);
      expect(find.text('1 of 2 steps done'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(close);
    });

    testWidgets('the daily review says which to-do a finished step is of',
        (tester) async {
      await tester.runAsync(open);
      await tester.runAsync(() async {
        await controller.addTodayTask('Do taxes');
        await controller.addTodayTask('Buy milk');
        final taxes = controller.openTasksToday.first;
        await controller.applyTodos([
          TodoChange(TodoAction.steps,
              target: ref(taxes, dateOnly(DateTime.now())),
              steps: ['Find the form', 'Send it']),
        ]);
        var board = controller.todayTodoNote!;
        await controller.toggleChecklistItem(board,
            board.checklist.firstWhere((i) => i.text == 'Find the form'));
        board = controller.todayTodoNote!;
        await controller.toggleChecklistItem(
            board, board.checklist.firstWhere((i) => i.text == 'Buy milk'));
      });
      await tester.pumpWidget(MaterialApp(home: dailyReview(controller)));
      expect(find.text('Find the form'), findsOneWidget);
      expect(find.text('Step of Do taxes'), findsOneWidget);
      expect(find.text('Buy milk'), findsOneWidget);
      expect(find.textContaining('Step of'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(close);
    });

    testWidgets('the Obsidian setting shows a tap on its card', (tester) async {
      await tester.runAsync(open);
      var taps = 0;
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: obsidianStatusTile(controller, () => taps++))));
      // A coloured box under a list tile would hide its ripple, which
      // Flutter reports as an error.
      await tester.tap(find.text('Obsidian Daily Note Sync'));
      await tester.pump();
      expect(taps, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(close);
    });

    testWidgets('in dark mode the list card is dark, so its words show',
        (tester) async {
      await tester.runAsync(open);
      await tester.runAsync(() => controller.addTodayTask('Buy milk'));
      final focus = FocusSession();
      addTearDown(focus.dispose);
      final board = controller.todayTodoNote!;
      Color card() => tester
          .widget<Material>(find
              .ancestor(of: find.text(board.title), matching: find.byType(Material))
              .first)
          .color!;
      for (final brightness in Brightness.values) {
        await tester.pumpWidget(MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: Scaffold(body: todayList(controller, board, focus))));
        // The theme fades from one to the other.
        await tester.pumpAndSettle();
        final light = card().computeLuminance() > 0.5;
        expect(light, brightness == Brightness.light, reason: '$brightness');
      }
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(close);
    });

    testWidgets(
        'planning tomorrow ticks a to-do with its steps and counts it once',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(open);
      await tester.runAsync(() async {
        await controller.addTodayTask('Do taxes');
        await controller.addTodayTask('Buy milk');
        final taxes = controller.openTasksToday.first;
        await controller.applyTodos([
          TodoChange(TodoAction.steps,
              target: ref(taxes, dateOnly(DateTime.now())),
              steps: ['Find the form', 'Send it']),
        ]);
      });
      await tester.pumpWidget(
          MaterialApp(home: PlanTomorrowScreen(controller: controller)));
      await tester.pumpAndSettle();
      expect(find.textContaining('2 still open.'), findsOneWidget);
      // On a phone the keyboard waits until the user taps the box.
      expect(tester.widget<TextField>(find.byType(TextField)).autofocus,
          isFalse);
      await tapAndSave(
          tester, find.widgetWithText(CheckboxListTile, 'Do taxes'));
      expect(controller.todayTodoNote!.checklist.map((i) => (i.text, i.done)), [
        ('Do taxes', true),
        ('Find the form', true),
        ('Send it', true),
        ('Buy milk', false),
      ]);
      expect(find.textContaining('1 still open.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(close);
    }, skip: DateTime.now().hour < 4); // Before 4:00 it plans today.

    testWidgets('the assistant counts a to-do with steps once',
        (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('flutter_tts'), (_) async => 1);
      await tester.runAsync(open);
      await tester.runAsync(() async {
        await controller.addTodayTask('Do taxes');
        final taxes = controller.openTasksToday.first;
        await controller.applyTodos([
          TodoChange(TodoAction.steps,
              target: ref(taxes, dateOnly(DateTime.now())),
              steps: ['Find the form', 'Send it']),
        ]);
      });
      final session = AssistantSession();
      await tester.pumpWidget(MaterialApp(
          home: AssistantScreen(controller: controller, session: session)));
      await tester.pump();
      expect(find.text('1 task left today'), findsOneWidget);
      await tester.tap(find.text('1 task left today'));
      await tester.pumpAndSettle();
      double left(String text) =>
          tester.getTopLeft(find.widgetWithText(ListTile, text)).dx +
          tester.widget<ListTile>(find.widgetWithText(ListTile, text))
              .contentPadding!
              .horizontal;
      // Its steps sit further in, under it.
      expect(left('Find the form'), greaterThan(left('Do taxes')));
      await tester.pumpWidget(const SizedBox());
      session.focus.dispose();
      await tester.runAsync(close);
    });
  });

  test('a reminder says today or tomorrow in words', () {
    final now = DateTime(2026, 12, 24, 19, 30);
    expect(reminderLabel(DateTime(2026, 12, 24, 21, 30), now), 'Today, 21:30');
    expect(reminderLabel(DateTime(2026, 12, 25, 9), now), 'Tomorrow, 09:00');
    expect(reminderLabel(DateTime(2026, 12, 31, 9), now), '31 Dec, 09:00');
    expect(reminderLabel(DateTime(2026, 12, 23, 9), now), '23 Dec, 09:00');
  });

  group('screens', () {
    testWidgets('the fit bar says too full and offers a fix', (tester) async {
      final fixes = <String>[];
      Energy? chosen;
      final fit = dayFit(
          board: [ChecklistItem(text: 'Big job', minutes: 400)],
          now: DateTime(2026, 12, 24, 10))!;
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: DayFitBar(
                  fit: fit,
                  energy: null,
                  onEnergy: (e) => chosen = e,
                  onFix: () => fixes.add('fix')))));
      expect(find.text('Today is too full'), findsOneWidget);
      expect(find.text('About 6 h 40 min of to-dos. Room for 5 h.'),
          findsOneWidget);
      await tester.tap(find.text('Fix it'));
      expect(fixes, ['fix']);

      await tester.tap(find.text('Energy?'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Low energy'));
      await tester.pumpAndSettle();
      expect(chosen, Energy.low);

      await tester.tap(find.text('Today is too full'));
      await tester.pumpAndSettle();
      expect(find.text('Does today fit?'), findsOneWidget);
      expect(find.text('5 h'), findsWidgets);
      await tester.ensureVisible(find.text('High'));
      await tester.tap(find.text('High'));
      await tester.pumpAndSettle();
      expect(chosen, Energy.high);
      // The room follows the new energy.
      expect(find.text('Focus for High energy'), findsOneWidget);
      expect(find.text('6 h'), findsWidgets);
      await tester.ensureVisible(find.text('Fix it with AI'));
      await tester.tap(find.text('Fix it with AI'));
      await tester.pumpAndSettle();
      expect(fixes, ['fix', 'fix']);
      expect(find.text('Does today fit?'), findsNothing);
    });

    testWidgets('energy and time are picked with one tap', (tester) async {
      final results = <Object?>[];
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Builder(
                  builder: (context) => Column(children: [
                        TextButton(
                            onPressed: () async =>
                                results.add(await askEnergy(context)),
                            child: const Text('energy')),
                        TextButton(
                            onPressed: () async => results.add(
                                await pickMinutes(context,
                                    task: 'Gym', current: 30, usual: 40,
                                    spent: 12)),
                            child: const Text('time')),
                      ])))));
      await tester.tap(find.text('energy'));
      await tester.pumpAndSettle();
      expect(find.text('How is your energy today?'), findsOneWidget);
      await tester.tap(find.text('Low'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('energy'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('time'));
      await tester.pumpAndSettle();
      expect(find.text('Your timer: usually about 40 min. Today so far: 12 min.'),
          findsOneWidget);
      await tester.tap(find.text('40 min'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('time'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Clear the guess'));
      await tester.tap(find.text('Clear the guess'));
      await tester.pumpAndSettle();
      expect(results, [Energy.low, null, 40, 0]);
    });

    testWidgets('finishing everything shows a short celebration',
        (tester) async {
      final confetti = find.byWidgetPredicate((widget) =>
          widget is CustomPaint &&
          widget.painter.runtimeType.toString() == '_ConfettiPainter');
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Builder(
                  builder: (context) => TextButton(
                      onPressed: () => showAllDone(context, 3),
                      child: const Text('go'))))));
      await tester.tap(find.text('go'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('All done for today!'), findsOneWidget);
      expect(find.text('You finished all 3 tasks. Well done!'), findsOneWidget);
      expect(confetti, findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('All done for today!'), findsNothing);
      // It closes with a tap too.
      await tester.tap(find.text('go'));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(find.text('Thanks!'));
      await tester.pump();
      expect(find.text('All done for today!'), findsNothing);
      // Without motion there is no confetti, only the card.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pump();
      await tester.tap(find.text('go'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('You finished all 3 tasks. Well done!'), findsOneWidget);
      expect(confetti, findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('All done for today!'), findsNothing);
    });
  });
}
