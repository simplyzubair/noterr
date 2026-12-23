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
import 'package:noterr/services/local_vault.dart';
import 'package:noterr/services/remote_sync_service.dart';
import 'package:noterr/services/routine_assistant.dart';
import 'package:noterr/services/todo_draft.dart';
import 'package:noterr/services/widget_publisher.dart';
import 'package:noterr/ui/assistant_screen.dart';

const _connection = AiConnection(AiProvider.deepSeek, 'model', 'test');
const _ask = [
  {'role': 'user', 'content': 'Change my list'}
];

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
  final now = DateTime(2026, 12, 23, 11);
  final today = DateTime(2026, 12, 23);
  final tomorrow = DateTime(2026, 12, 24);
  final refs = {
    'T1': TodoRef(id: 'a', text: 'Email Sam', day: today),
    'T2': TodoRef(id: 'b', text: 'Taxes', day: today),
    'T3': TodoRef(id: 'c', text: 'Buy milk', day: tomorrow),
    'T4': TodoRef(
        id: 'd', text: '15:00–16:00  Gym', day: today, blockId: 'gym'),
  };
  TodoDraft parse(List<Map<String, dynamic>> changes) =>
      TodoDraft.parse(changes, refs, const ['Work'], now);

  group('to-do changes', () {
    test('describe every change in plain words', () {
      final draft = parse([
        {'action': 'add', 'text': ' Call  bank ', 'reminder': '15:00'},
        {
          'action': 'edit',
          'reference': 't1',
          'text': 'Email Sam and Lee',
          'section': 'work',
          'priority': true
        },
        {'action': 'complete', 'reference': 'T2'},
        {'action': 'move', 'reference': 'T3', 'day': 'today'},
      ]);
      expect(draft.labels, [
        'Add today: Call bank (reminder 15:00)',
        'Change: Email Sam → Email Sam and Lee (Work, priority)',
        'Done: Taxes',
        'Move to today: Buy milk',
      ]);
      expect(draft.hasRemovals, isFalse);
      expect(
          parse([
            {'action': 'delete', 'reference': 'T2'}
          ]).hasRemovals,
          isTrue);
    });

    test('anything doubtful refuses the whole set', () {
      for (final bad in <Map<String, dynamic>>[
        {'action': 'remove', 'reference': 'T9'},
        {'action': 'remove'},
        {'action': 'wipe', 'reference': 'T1'},
        {'action': 'add', 'text': ' '},
        {'action': 'add', 'text': 'taxes'},
        {'action': 'add', 'text': 'X', 'day': '2026-12-30'},
        {'action': 'add', 'text': 'X', 'reminder': '09:00'},
        {'action': 'add', 'text': 'X', 'section': 'Home'},
        {'action': 'edit', 'reference': 'T1'},
        {'action': 'edit', 'reference': 'T4', 'text': 'Swim'},
        {'action': 'move', 'reference': 'T1', 'day': 'today'},
      ]) {
        expect(
            () => parse([
                  {'action': 'done', 'reference': 'T2'},
                  bad
                ].where((c) => bad['text'] != 'taxes' || c == bad).toList()),
            throwsFormatException,
            reason: '$bad');
      }
      expect(
          () => parse([
                {'action': 'done', 'reference': 'T1'},
                {'action': 'remove', 'reference': 'T1'},
              ]),
          throwsFormatException);
    });
  });

  group('removing blocks', () {
    final day = dateOnly(DateTime.now());
    final next = DateTime(day.year, day.month, day.day + 1);
    Plan routine() => RoutineDraft.parse(
            null,
            'new|1234567|09:00-10:00|Walk\nnew|${dayKey(day)}|11:00-12:00|Email',
            day)
        .plan;
    RoutineDraft remove(String index, String scope,
            {List<dynamic> blocks = const []}) =>
        RoutineDraft.fromBlocks(routine(), blocks, day, removals: [
          {'index': index, 'scope': scope}
        ]);

    test('one day, some weekdays or every time', () {
      final once = remove('0', 'today');
      expect(once.removesBlocks, isTrue);
      expect(once.droppedToday, hasLength(1));
      final saved = Plan.fromJson(once.plan.toJson());
      expect(saved.itemsFor(day).single.text, contains('Email'));
      expect(saved.itemsFor(next).single.text, contains('Walk'));

      final other = next.weekday;
      final fewer = remove('0', '$other').plan;
      expect(fewer.itemsFor(next), isEmpty);
      expect(fewer.itemsFor(day), hasLength(2));

      expect(remove('0', 'all').plan.items.single.text, contains('Email'));
      expect(remove('1', 'today').plan.items.single.text, contains('Walk'));
      expect(() => remove('1', dayKey(next)), throwsFormatException);
      expect(() => remove('7', 'all'), throwsFormatException);
    });

    test('frees the time for a new block in the same answer', () {
      final draft = remove('0', 'today', blocks: [
        {
          'scope': 'today',
          'start': '09:00',
          'end': '10:00',
          'activity': 'Call bank'
        }
      ]);
      expect(draft.plan.itemsFor(day).map((i) => i.textOn(day)),
          contains('09:00–10:00  Call bank'));
    });
  });

  group('assistant tools', () {
    PlanningContext context() => PlanningContext(
        todos: {
          for (final (i, r) in refs.values.indexed) i: r,
        }..remove(3));
    final tasks = [
      for (final r in refs.values.take(3))
        {'day': 'today', 'task': r.text, 'done': false}
    ];

    test('editing is offered only when the app allows it', () async {
      List<String> names(http.Request request) => [
            for (final t in jsonDecode(request.body)['tools'])
              t['function']['name'] as String
          ];
      late List<String> offered;
      final assistant = RoutineAssistant(MockClient((request) async {
        offered = names(request);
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
      await assistant.reply(_connection, null, _ask, tasks: tasks);
      expect(offered, ['draft_blocks', 'suggest_next']);
      await assistant.reply(_connection, null, _ask,
          tasks: tasks, extras: context(), onTodos: (_) {});
      expect(offered,
          containsAll(['draft_blocks', 'edit_todos', 'ask_user']));
    });

    test('asks a question with answers and changes nothing', () async {
      TodoDraft? todos;
      List<String>? options;
      final (answer, draft) = await RoutineAssistant(MockClient((_) async =>
          _calls([
            (
              'ask_user',
              {
                'question': 'Which email?',
                'options': ['Sam', 'Lee', 'Sam']
              }
            )
          ]))).reply(_connection, null, _ask,
          tasks: tasks,
          extras: context(),
          onTodos: (d) => todos = d,
          onQuestion: (o) => options = o);
      expect(answer, 'Which email?');
      expect(options, ['Sam', 'Lee']);
      expect(todos, isNull);
      expect(draft, isNull);
    });

    test('repairs a wrong reference once, never applying half', () async {
      final got = <TodoDraft>[];
      var attempts = 0;
      final (answer, _) = await RoutineAssistant(MockClient((request) async {
        attempts++;
        if (attempts == 2) expect(request.body, contains('exact reference'));
        return _calls([
          (
            'edit_todos',
            {
              'advice': 'Done.',
              'changes': [
                {'action': 'add', 'text': 'Call bank', 'priority': true},
                {'action': 'done', 'reference': attempts == 1 ? 'T8' : 'T2'},
              ]
            }
          )
        ]);
      })).reply(_connection, null, _ask,
          tasks: tasks, extras: context(), onTodos: got.add);
      expect(attempts, 2);
      expect(answer, 'Done.');
      expect(got.single.changes, hasLength(2));
    });

    test('two bad answers leave everything alone', () async {
      final got = <TodoDraft>[];
      final (answer, draft) = await RoutineAssistant(MockClient((_) async =>
          _calls([
            (
              'edit_todos',
              {
                'changes': [
                  {'action': 'remove', 'reference': 'T8'}
                ]
              }
            )
          ]))).reply(_connection, null, _ask,
          tasks: tasks, extras: context(), onTodos: got.add);
      expect(got, isEmpty);
      expect(draft, isNull);
      expect(answer, contains('unchanged'));
    });

    test('removing a timed to-do also takes its block out of the routine',
        () async {
      final day = dateOnly(DateTime.now());
      final plan =
          RoutineDraft.parse(null, 'new|1234567|09:00-10:00|Walk', day).plan;
      final (_, draft) = await RoutineAssistant(MockClient((_) async => _calls([
            (
              'edit_todos',
              {
                'advice': 'ok',
                'changes': [
                  {'action': 'remove', 'reference': 'T1'}
                ]
              }
            )
          ]))).reply(_connection, plan, _ask,
          tasks: [
            {'day': 'today', 'task': plan.items.single.text, 'done': false}
          ],
          extras: PlanningContext(todos: {
            0: TodoRef(
                id: 'x',
                text: plan.items.single.text,
                day: day,
                blockId: plan.items.single.id)
          }),
          onTodos: (_) {});
      expect(draft!.removesBlocks, isTrue);
      expect(draft.plan.itemsFor(day), isEmpty);
      expect(
          draft.plan.itemsFor(DateTime(day.year, day.month, day.day + 1)),
          hasLength(1));
    });
  });

  group('on a real list', () {
    late Directory dir;
    late NoterrController controller;

    Future<void> open() async {
      dir = await Directory.systemTemp.createTemp('noterr-todos');
      FlutterSecureStorage.setMockInitialValues({});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => dir.path);
      controller = NoterrController(
          localVault: LocalVault(profile: 'todos'),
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

    test('adds, edits, ticks, moves and removes in one go', () async {
      await open();
      addTearDown(close);
      final day = dateOnly(DateTime.now());
      final next = DateTime(day.year, day.month, day.day + 1);
      for (final text in ['A', 'B', 'C', 'D']) {
        await controller.addTodayTask(text);
      }
      final [a, b, c, d] = controller.openTasksToday;
      final applied = await controller.applyTodos([
        TodoChange(TodoAction.edit,
            target: ref(a, day), text: 'A2', priority: true),
        TodoChange(TodoAction.done, target: ref(b, day)),
        TodoChange(TodoAction.move, target: ref(c, day), day: next),
        TodoChange(TodoAction.remove, target: ref(d, day)),
        TodoChange(TodoAction.add, text: 'E', day: day),
        TodoChange(TodoAction.add, text: 'F', day: next),
        TodoChange(TodoAction.done,
            target: TodoRef(id: 'gone', text: 'x', day: day)),
      ]);
      expect(applied, 6);
      final board = controller.todayTodoNote!;
      expect(board.checklist.map((i) => (i.text, i.done, i.isFocus)), [
        ('A2', false, true),
        ('B', true, false),
        ('E', false, false),
      ]);
      expect(board.checklist.first.id, a.id);
      expect(board.checklist[1].doneChangedAt, isNotNull);
      expect(board.deletedChecklistItemKeys, contains('id:${d.id}'));
      expect(controller.boardFor(next)!.checklist.map((i) => i.text),
          ['C', 'F']);

      // Moving it back works, although its text was deleted here before.
      final moved = controller.boardFor(next)!.checklist.first;
      await controller.applyTodos(
          [TodoChange(TodoAction.move, target: ref(moved, next), day: day)]);
      expect(controller.openTasksToday.map((i) => i.text), contains('C'));
      expect(controller.todayTodoNote!.deletedChecklistItemKeys,
          isNot(contains('text:c')));
    });

    testWidgets('chat: question, tapped answer, then a confirmed removal',
        (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('flutter_tts'), (_) async => 1);
      await tester.runAsync(open);
      await tester.runAsync(() async {
        await controller.addTodayTask('Old report');
        await controller.addTodayTask('New report');
      });
      final bodies = <Map>[];
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        bodies.add(body);
        return bodies.length == 1
            ? _calls([
                (
                  'ask_user',
                  {
                    'question': 'Which report?',
                    'options': ['The old one', 'The new one']
                  }
                )
              ])
            : _calls([
                (
                  'edit_todos',
                  {
                    'advice': 'Clearing it.',
                    'changes': [
                      {'action': 'remove', 'reference': 'T1'},
                      {'action': 'add', 'text': 'Call bank'},
                    ]
                  }
                )
              ]);
      });
      final session = AssistantSession()..connection = _connection;
      await tester.pumpWidget(MaterialApp(
          home: AssistantScreen(
              controller: controller, session: session, client: client)));
      Future<void> settle() async {
        // Until the chat has finished saving; fails if it never does.
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 60)));
          await tester.pump(const Duration(milliseconds: 300));
          if (i > 3 && find.byType(LinearProgressIndicator).evaluate().isEmpty) {
            return;
          }
        }
        fail('The chat never finished.');
      }

      await tester.enterText(find.byType(TextField), 'Remove the report');
      await tester.tap(find.byTooltip('Send'));
      await settle();
      expect(find.text('Which report?'), findsOneWidget);
      await tester.tap(find.widgetWithText(ActionChip, 'The old one'));
      await settle();
      expect(bodies.last['messages'].last['content'], 'The old one');
      // Saving is automatic, but a removal waits.
      expect(controller.openTasksToday, hasLength(2));
      await tester.tap(find.text('Remove and save'));
      await settle();
      expect(controller.openTasksToday.map((i) => i.text),
          ['New report', 'Call bank']);
      expect(find.textContaining('To-do list updated.'), findsOneWidget);
      expect(find.text('Remove and save'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      session.focus.dispose();
      await tester.runAsync(close);
    });

    testWidgets('Enter sends, Shift+Enter adds a line, and rules are learned',
        (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('flutter_tts'), (_) async => 1);
      await tester.runAsync(open);
      await tester.runAsync(() => controller.rememberPlanning({
            'facts': ['Works on Fridays', 'Has a dog'],
            'rules': ['Use long answers'],
          }));
      final bodies = <Map>[];
      final client = MockClient((request) async {
        bodies.add(jsonDecode(request.body) as Map);
        return _calls([
          (
            'remember',
            {
              'advice': 'Okay.',
              'facts': ['No work on Fridays'],
              'rules': ['Keep answers short', 'keep answers SHORT'],
              'forget': ['M1', 'R1', 'R9'],
            }
          )
        ]);
      });
      final session = AssistantSession()..connection = _connection;
      await tester.pumpWidget(MaterialApp(
          home: AssistantScreen(
              controller: controller, session: session, client: client)));
      await tester.enterText(find.byType(TextField), 'one');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller!.text, 'one\n');
      expect(bodies, isEmpty);

      // A half-composed word is confirmed by Enter, not sent.
      field.controller!.value = const TextEditingValue(
          text: 'ni',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 0, end: 2));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(session.messages, isEmpty);

      field.controller!.value = const TextEditingValue(
          text: 'one\ntwo', selection: TextSelection.collapsed(offset: 7));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 300));
        if (i > 3 && find.byType(LinearProgressIndicator).evaluate().isEmpty) {
          break;
        }
      }
      expect(bodies.single['messages'].last['content'], 'one\ntwo');
      expect(bodies.single['messages'].first['content'],
          contains('"R1":"Use long answers"'));
      expect(controller.assistantMemory['facts'],
          ['Has a dog', 'No work on Fridays']);
      expect(controller.assistantMemory['rules'], ['Keep answers short']);
      expect(find.textContaining('Learned: Keep answers short'), findsOneWidget);
      expect(field.focusNode!.hasFocus, isTrue);

      await tester.pumpWidget(const SizedBox());
      session.focus.dispose();
      await tester.runAsync(close);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('on a phone Enter does not send', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('flutter_tts'), (_) async => 1);
      await tester.runAsync(open);
      final session = AssistantSession()..connection = _connection;
      await tester.pumpWidget(MaterialApp(
          home: AssistantScreen(controller: controller, session: session)));
      await tester.enterText(find.byType(TextField), 'one');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(session.messages, isEmpty);
      await tester.pumpWidget(const SizedBox());
      session.focus.dispose();
      await tester.runAsync(close);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });
}
