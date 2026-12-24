import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:noterr/controllers/noterr_controller.dart';
import 'package:noterr/models/note.dart';
import 'package:noterr/models/plan.dart';
import 'package:noterr/services/day_coach.dart';
import 'package:noterr/services/local_vault.dart';
import 'package:noterr/services/remote_sync_service.dart';
import 'package:noterr/services/routine_assistant.dart';
import 'package:noterr/services/todo_draft.dart';
import 'package:noterr/services/widget_publisher.dart';
import 'package:noterr/ui/assistant_screen.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('steps on a list', () {
    test('only a step saves its link, and the link survives a copy', () {
      final plain = ChecklistItem(text: 'Taxes');
      expect(plain.toJson().containsKey('parentId'), isFalse);
      final step = ChecklistItem(text: 'Find forms', parentId: plain.id);
      final back =
          ChecklistItem.fromJson(jsonDecode(jsonEncode(step.toJson())));
      expect(back.parentId, plain.id);
      expect(back.copyWith(text: 'Find the forms').parentId, plain.id);
      expect(back.copyWith(clearParentId: true).parentId, isNull);
    });

    test('only a step of a to-do counts, and no to-do is ever hidden', () {
      final items = [
        ChecklistItem(id: 'a', text: 'A'),
        ChecklistItem(id: 'b', text: 'B', parentId: 'a'),
        // A step of a step, a lost to-do, itself, and a loop.
        ChecklistItem(id: 'c', text: 'C', parentId: 'b'),
        ChecklistItem(id: 'd', text: 'D', parentId: 'gone'),
        ChecklistItem(id: 'e', text: 'E', parentId: 'e'),
        ChecklistItem(id: 'f', text: 'F', parentId: 'g'),
        ChecklistItem(id: 'g', text: 'G', parentId: 'f'),
      ];
      final steps = stepsByParent(items);
      expect(steps.keys, ['a']);
      expect(steps['a']!.map((s) => s.id), ['b']);
      final rows = taskListRows(items, const []);
      expect(rows.map((r) => r.item!.id), ['a', 'b', 'c', 'd', 'e', 'f', 'g']);
      expect(rows.where((r) => r.isStep).map((r) => r.item!.id), ['b']);
    });

    test('steps stay right under their to-do, whatever their section', () {
      String show(TaskListRow row) => row.section != null
          ? '# ${row.section}'
          : '${row.isStep ? '  ' : ''}${row.item!.text}';
      final report = ChecklistItem(id: 'r', text: 'Report', sectionId: 'Work');
      final draft = ChecklistItem(id: 's1', text: 'Write draft', parentId: 'r');
      final milk = ChecklistItem(id: 'm', text: 'Milk', sectionId: 'Home');
      final send = ChecklistItem(
          id: 's2', text: 'Send it', parentId: 'r', sectionId: 'Home');
      final call = ChecklistItem(id: 'c', text: 'Call');
      final rows =
          taskListRows([draft, milk, call, report, send], ['Home', 'Work']);
      expect(rows.map(show), [
        '# Home',
        'Milk',
        '# Work',
        'Report',
        '  Write draft',
        '  Send it',
        '# Unsectioned',
        'Call',
      ]);
      expect(rows[3].steps.map((s) => s.id), ['s1', 's2']);
      // A list without steps keeps the order it always had.
      expect(taskListRows([milk, call, report], ['Home', 'Work']).map(show),
          ['# Home', 'Milk', '# Work', 'Report', '# Unsectioned', 'Call']);
      expect(taskListRows([call, milk], const []).map(show), ['Call', 'Milk']);
    });

    test('ticking keeps a to-do and its steps in line', () {
      Map<String, bool> done(List<ChecklistItem> list) =>
          {for (final item in list) item.id: item.done};
      final list = [
        ChecklistItem(id: 'p', text: 'Taxes'),
        ChecklistItem(id: 'a', text: 'Find forms', parentId: 'p'),
        ChecklistItem(id: 'b', text: 'Fill forms', parentId: 'p'),
        ChecklistItem(id: 'x', text: 'Other'),
      ];
      var next = withToggled(list, 'a');
      expect(done(next), {'p': false, 'a': true, 'b': false, 'x': false});
      expect(next[1].doneChangedAt, isNotNull);
      // The last open step finishes the to-do.
      next = withToggled(next, 'b');
      expect(done(next), {'p': true, 'a': true, 'b': true, 'x': false});
      // Opening a step opens its to-do again.
      next = withToggled(next, 'a');
      expect(done(next), {'p': false, 'a': false, 'b': true, 'x': false});
      // Ticking the to-do ticks its steps; opening it leaves them.
      next = withToggled(next, 'p');
      expect(done(next), {'p': true, 'a': true, 'b': true, 'x': false});
      next = withToggled(next, 'p');
      expect(done(next), {'p': false, 'a': true, 'b': true, 'x': false});
      // A to-do without steps ticks alone, as before.
      expect(done(withToggled(next, 'x'))['x'], isTrue);
      expect(withToggled(next, 'nope'), hasLength(4));
    });

    test('carry-over keeps steps under their to-do', () {
      final now = DateTime(2026, 12, 24, 8);
      final yesterday = DateTime(2026, 12, 23).toUtc();
      final copies = NoterrController.carriedCopies(
        [ChecklistItem(id: 'mail', text: 'Mail')],
        [
          ChecklistItem(id: 'p', text: 'Taxes', carriedFrom: yesterday),
          ChecklistItem(
              id: 'a',
              text: 'Find forms',
              parentId: 'p',
              carriedFrom: yesterday),
          // Its to-do was done yesterday, so it stayed behind.
          ChecklistItem(
              id: 'b',
              text: 'Call Sam',
              parentId: 'gone',
              carriedFrom: yesterday),
          // Already on today's list, with a step that wasn't.
          ChecklistItem(id: 'm2', text: 'mail', carriedFrom: yesterday),
          ChecklistItem(
              id: 'c', text: 'Stamp', parentId: 'm2', carriedFrom: yesterday),
        ],
        now,
      );
      expect(copies.map((i) => i.text),
          ['Taxes', 'Find forms', 'Call Sam', 'Stamp']);
      final taxes = copies.first;
      expect(taxes.id, isNot('p'));
      expect(taxes.parentId, isNull);
      expect(copies[1].parentId, taxes.id);
      expect(copies[2].parentId, isNull);
      expect(copies[3].parentId, 'mail');
      expect(copies.every((i) => i.carriedFrom == yesterday), isTrue);
    });

    test('the morning card offers to plan tasks left from before', () {
      final now = DateTime(2026, 12, 24, 9);
      final yesterday = DateTime(2026, 12, 23).toUtc();
      List<CheckIn> run(List<ChecklistItem> board, {DateTime? at}) => checkIns(
          now: at ?? now,
          notes: const [],
          routine: null,
          board: board,
          goals: const [],
          time: const [],
          reviewWritten: true);
      final left = run([ChecklistItem(text: 'Taxes', carriedFrom: yesterday)]);
      expect(left.single.kind, CheckInKind.planDay);
      expect(
          left.single.title, '1 task left from yesterday. Plan it into today?');
      expect(left.single.prompt, leftoverPrompt);
      expect(
          run([
            ChecklistItem(text: 'A', carriedFrom: yesterday),
            ChecklistItem(
                text: 'B', carriedFrom: DateTime(2026, 12, 20).toUtc()),
            ChecklistItem(text: 'C', done: true, carriedFrom: yesterday),
          ]).single.title,
          '2 tasks left from earlier days. Plan them into today?');
      // Not once it has a time today, and not in the evening.
      expect(
          run([
            ChecklistItem(
                text: '09:00–10:00  Taxes',
                carriedFrom: yesterday,
                planId: routineId,
                planItemId: 'x',
                scheduledFor: DateTime(2026, 12, 24)),
          ]),
          isEmpty);
      expect(
          run([ChecklistItem(text: 'Taxes', carriedFrom: yesterday)],
              at: DateTime(2026, 12, 24, 18)),
          isEmpty);
    });
  });

  group('the assistant breaks a to-do into steps', () {
    final now = DateTime(2026, 12, 24, 10);
    final today = DateTime(2026, 12, 24);
    final tomorrow = DateTime(2026, 12, 25);
    final refs = {
      'T1': TodoRef(id: 'p', text: 'Do taxes', day: today),
      'T2': TodoRef(id: 's', text: 'Find forms', day: today, parentId: 'p'),
      'T3': TodoRef(id: 'd', text: 'Old thing', day: today, done: true),
      'T4': TodoRef(id: 'm', text: 'Buy milk', day: today),
    };
    TodoDraft parse(List<Map<String, dynamic>> changes) =>
        TodoDraft.parse(changes, refs, const [], now);

    test('steps are tidied and listed in plain words', () {
      final draft = parse([
        {
          'action': 'steps',
          'reference': 'T1',
          'steps': [
            '1. Get the  bank PDFs',
            '- Fill the form',
            'fill the form',
            ' '
          ]
        },
      ]);
      expect(
          draft.changes.single.steps, ['Get the bank PDFs', 'Fill the form']);
      expect(draft.labels.single,
          'Steps for Do taxes:\n  • Get the bank PDFs\n  • Fill the form');
      expect(draft.hasRemovals, isFalse);
      expect(
          parse([
            {
              'action': 'break',
              'reference': 'T1',
              'steps': 'Open the site\nPay'
            }
          ]).changes.single.steps,
          ['Open the site', 'Pay']);
    });

    test('doubtful steps refuse the whole set', () {
      for (final bad in <Map<String, dynamic>>[
        {
          'action': 'steps',
          'reference': 'T2',
          'steps': ['A']
        },
        {
          'action': 'steps',
          'reference': 'T3',
          'steps': ['A']
        },
        {'action': 'steps', 'reference': 'T1'},
        {
          'action': 'steps',
          'reference': 'T1',
          'steps': ['  ']
        },
        {
          'action': 'steps',
          'reference': 'T1',
          'steps': [for (var i = 0; i < 9; i++) 'Step $i']
        },
        {
          'action': 'steps',
          'reference': 'T1',
          'steps': ['do TAXES']
        },
        {
          'action': 'steps',
          'reference': 'T1',
          'steps': ['x' * 121]
        },
      ]) {
        expect(
            () => parse([
                  {'action': 'done', 'reference': 'T4'},
                  bad
                ]),
            throwsFormatException,
            reason: '$bad');
      }
      // A step with the words of another open to-do would merge with it.
      expect(
          () => parse([
                {
                  'action': 'steps',
                  'reference': 'T1',
                  'steps': ['Buy milk']
                }
              ]),
          throwsFormatException);
    });

    test('steps move with their to-do', () {
      expect(
          () => parse([
                {'action': 'move', 'reference': 'T1', 'day': 'tomorrow'},
                {'action': 'done', 'reference': 'T2'},
              ]),
          throwsFormatException);
      expect(
          () => TodoDraft.parse([
                {'action': 'move', 'reference': 'T1', 'day': 'tomorrow'}
              ], {
                ...refs,
                'T5': TodoRef(id: 't', text: 'find forms', day: tomorrow),
              }, const [], now),
          throwsFormatException);
      // A step can move alone; there it is a normal to-do.
      expect(
          parse([
            {'action': 'move', 'reference': 'T2', 'day': 'tomorrow'}
          ]).labels.single,
          'Move to tomorrow: Find forms');
    });

    test('the model sends steps through the in-app tools', () async {
      TodoDraft? got;
      final (answer, draft) =
          await RoutineAssistant(MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        final system = body['messages'].first['content'] as String;
        expect(system, contains('Super short'));
        expect(system, contains('Add about a third more time'));
        expect(system, contains('asking about to-do T1: "Do taxes"'));
        expect(system, contains('"stepOf":"T1"'));
        expect(system, contains('"leftOver":true'));
        final edit = (body['tools'] as List)
            .firstWhere((t) => t['function']['name'] == 'edit_todos');
        expect(jsonEncode(edit), contains('For steps: 2 to 6 small actions'));
        return _calls([
          (
            'edit_todos',
            {
              'advice': 'Here are small steps.',
              'changes': [
                {
                  'action': 'steps',
                  'reference': 'T1',
                  'steps': ["Find last year's form", 'Fill it in']
                }
              ]
            }
          )
        ]);
      })).reply(
              _connection,
              null,
              [
                {'role': 'user', 'content': 'Break it down'}
              ],
              tasks: [
                {
                  'day': 'today',
                  'task': 'Do taxes',
                  'done': false,
                  'leftOver': true,
                  'daysOpen': 2
                },
                {
                  'day': 'today',
                  'task': 'Find forms',
                  'done': false,
                  'stepOf': 'T1'
                },
              ],
              extras: PlanningContext(
                  todos: {0: refs['T1']!, 1: refs['T2']!}, topic: 0),
              onTodos: (todos) => got = todos);
      expect(answer, 'Here are small steps.');
      expect(draft, isNull);
      expect(
          got!.changes.single.steps, ["Find last year's form", 'Fill it in']);
    });
  });

  group('on a real list', () {
    late Directory dir;
    late NoterrController controller;

    Future<void> open() async {
      dir = await Directory.systemTemp.createTemp('noterr-steps');
      FlutterSecureStorage.setMockInitialValues({});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => dir.path);
      controller = NoterrController(
          localVault: LocalVault(profile: 'steps'),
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

    TodoRef ref(ChecklistItem item, DateTime day) => TodoRef(
        id: item.id, text: item.text, day: day, parentId: item.parentId);

    test('steps go under their to-do, tick with it and move with it', () async {
      await open();
      addTearDown(close);
      final day = dateOnly(DateTime.now());
      final next = DateTime(day.year, day.month, day.day + 1);
      await controller.addTodayTask('Taxes');
      await controller.addTodayTask('Milk');
      await controller.updateChecklistItem(
          controller.todayTodoNote!, controller.openTasksToday.first, 'Taxes',
          sectionId: 'Work');
      final taxes = controller.todayTodoNote!.checklist.first;

      expect(
          await controller.applyTodos([
            TodoChange(TodoAction.steps,
                target: ref(taxes, day), steps: ['Find forms', 'Fill forms'])
          ]),
          1);
      await controller.applyTodos([
        TodoChange(TodoAction.steps, target: ref(taxes, day), steps: ['Send'])
      ]);
      var list = controller.todayTodoNote!.checklist;
      expect(list.map((i) => i.text),
          ['Taxes', 'Find forms', 'Fill forms', 'Send', 'Milk']);
      expect(list.skip(1).take(3).map((i) => (i.parentId, i.sectionId)),
          everyElement((taxes.id, 'Work')));
      expect(list.last.parentId, isNull);

      // Enter on a step adds another step of the same to-do.
      final added = await controller.addChecklistItemAfter(
          controller.todayTodoNote!, list[3]);
      expect(added.parentId, taxes.id);
      await controller.removeChecklistItem(controller.todayTodoNote!, added);

      // Ticking: in the list, and by the assistant.
      await controller.toggleChecklistItem(controller.todayTodoNote!, list[1]);
      await controller.applyTodos([
        TodoChange(TodoAction.done, target: ref(list[2], day)),
        TodoChange(TodoAction.done, target: ref(list[3], day)),
      ]);
      expect(controller.todayTodoNote!.checklist.first.done, isTrue);
      await controller.toggleTodayTask(list[3]);
      list = controller.todayTodoNote!.checklist;
      expect(list.map((i) => i.done), [false, true, true, false, false]);

      // Moving the to-do takes all its steps along, ticked or not.
      await controller.applyTodos(
          [TodoChange(TodoAction.move, target: ref(taxes, day), day: next)]);
      expect(controller.todayTodoNote!.checklist.map((i) => i.text), ['Milk']);
      final moved = controller.boardFor(next)!.checklist;
      expect(moved.map((i) => (i.text, i.done)), [
        ('Taxes', false),
        ('Find forms', true),
        ('Fill forms', true),
        ('Send', false),
      ]);
      expect(moved.skip(1).every((s) => s.parentId == moved.first.id), isTrue);
    });

    test('a to-do that becomes its timed block keeps its steps', () async {
      await open();
      addTearDown(close);
      final today = dateOnly(DateTime.now());
      await controller.addTodayTask('Write draft');
      final task = controller.openTasksToday.first;
      await controller.applyTodos([
        TodoChange(TodoAction.steps,
            target: ref(task, today), steps: ['Outline', 'First page'])
      ]);
      await controller.savePlan(Plan(
          id: routineId,
          title: 'My routine',
          sourceText: '',
          startDate: today,
          endDate: DateTime(2099),
          items: [
            PlanItem(
                id: 'x', text: '09:00–10:00  Write draft', scheduledDate: today)
          ]));
      await controller.linkBlocks({'x': task.id});
      final list = controller.todayTodoNote!.checklist;
      expect(list.map((i) => i.text),
          ['09:00–10:00  Write draft', 'Outline', 'First page']);
      expect(list.skip(1).every((s) => s.parentId == list.first.id), isTrue);
    });

    testWidgets('chat about one to-do: break it into steps', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('flutter_tts'), (_) async => 1);
      await tester.runAsync(open);
      await tester.runAsync(() async {
        await controller.addTodayTask('Do taxes');
        await controller.addTodayTask('Buy milk');
      });
      final taxes = controller.openTasksToday.first;
      final bodies = <Map>[];
      final client = MockClient((request) async {
        bodies.add(jsonDecode(request.body) as Map);
        return _calls([
          (
            'edit_todos',
            {
              'advice': 'Three small steps.',
              'changes': [
                {
                  'action': 'steps',
                  'reference': 'T1',
                  'steps': ['Find the form', 'Fill it in', 'Send it']
                }
              ]
            }
          )
        ]);
      });
      final session = AssistantSession()
        ..connection = _connection
        ..topic = taxes.id;
      await tester.pumpWidget(MaterialApp(
          home: AssistantScreen(
              controller: controller, session: session, client: client)));
      await tester.pump();
      expect(find.text('About: Do taxes'), findsOneWidget);
      expect(find.text('Ask about this to-do'), findsOneWidget);

      await tester.tap(find.text('Break into steps'));
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 300));
        if (i > 3 && find.byType(LinearProgressIndicator).evaluate().isEmpty) {
          break;
        }
      }
      expect(bodies.single['messages'].last['content'], stepsPrompt);
      expect(bodies.single['messages'].first['content'],
          contains('asking about to-do T1: "Do taxes"'));
      final list = controller.todayTodoNote!.checklist;
      expect(list.map((i) => i.text),
          ['Do taxes', 'Find the form', 'Fill it in', 'Send it', 'Buy milk']);
      expect(list[1].parentId, taxes.id);
      expect(find.textContaining('To-do list updated.'), findsOneWidget);

      // Closing the chip ends the chat about it.
      await tester.tap(find.byTooltip('Stop asking about this to-do'));
      await tester.pump();
      expect(find.text('About: Do taxes'), findsNothing);
      expect(session.topic, isNull);

      await tester.pumpWidget(const SizedBox());
      session.focus.dispose();
      await tester.runAsync(close);
    });
  });
}
