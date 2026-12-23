import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:noterr/ui/assistant_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:noterr/models/plan.dart';
import 'package:noterr/models/note.dart';
import 'package:noterr/ui/focus_session.dart';
import 'package:noterr/services/routine_assistant.dart';

import 'package:noterr/controllers/noterr_controller.dart';
import 'package:noterr/services/local_vault.dart';
import 'package:noterr/services/remote_sync_service.dart';
import 'package:noterr/services/widget_publisher.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('cleanup selects only past boards and carried tasks', () {
    final today = DateTime(2026, 12, 23);
    final past = DateTime(2026, 12, 22);
    final carry = ChecklistItem(text: 'carried', carriedFrom: past.toUtc());
    final fresh = ChecklistItem(text: 'new');
    final board = Note.blank('device', type: NoteType.full).copyWith(
        boardName: 'Today', noteDate: today, checklist: [carry, fresh]);
    expect(NoterrController.previousTasks(board, today), [carry]);
    expect(
        NoterrController.previousTasks(
            board.copyWith(boardName: 'History', noteDate: past), today),
        [carry, fresh]);
    expect(
        NoterrController.previousTasks(
            board.copyWith(noteDate: DateTime(2026, 12, 24)), today),
        isEmpty);
    expect(
        NoterrController.previousTasks(
            board.copyWith(boardName: 'Notes', noteDate: past), today),
        isEmpty);
  });

  test('Pomodoro alternates focus and breaks with a longer fourth break', () {
    final session = FocusSession();
    expect(session.minutes, 25);
    session.rest = true;
    expect(session.minutes, 5);
    session.round = 4;
    expect(session.minutes, 15);
    session.dispose();
  });
  testWidgets('small phone can draft a prompt and review connection details',
      (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = NoterrController(
        localVault: LocalVault(profile: 'assistant-ui-test'),
        remote: const NoopRemoteSyncService(),
        widgetPublisher: WidgetPublisher());
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AssistantScreen(
            controller: controller, session: AssistantSession())));
    for (final width in [800.0, 360.0]) {
      tester.view.physicalSize = Size(width, 640);
      await tester.pumpAndSettle();
      final field = tester.getRect(find.byType(TextField));
      final mic = tester.getRect(find.byTooltip('Dictate'));
      final send = tester.getRect(find.byTooltip('Send'));
      final minimum = width < 500 ? 10.0 : 16.0;
      expect(field.left - mic.right, greaterThanOrEqualTo(minimum));
      expect(send.left - field.right, greaterThanOrEqualTo(minimum));
      expect(mic.center.dy, closeTo(field.center.dy, 1));
      expect(send.center.dy, closeTo(field.center.dy, 1));
    }
    await tester.ensureVisible(find.textContaining('Move my walk'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Move my walk'));
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        contains('just for today'));
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(find.text('Connect AI'), findsOneWidget);
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(2));
    expect(tester.getTopLeft(find.text('API key')).dy,
        greaterThan(tester.getBottomLeft(fields.first).dy + 10));
    await tester.enterText(fields.last, 'sample');
    await tester.pumpAndSettle();
    expect(find.text('Use key').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(controller.plans, isEmpty);
  });
  testWidgets(
      'recommendation opens the focus picker and completes the linked task',
      (tester) async {
    final controller = NoterrController(
        localVault: LocalVault(profile: 'recommendation-test'),
        remote: const NoopRemoteSyncService(),
        widgetPublisher: WidgetPublisher());
    addTearDown(controller.dispose);
    await tester.runAsync(() => controller.addTodayTask('Test email delivery'));
    final session = AssistantSession()
      ..recommendedId = controller.openTasksToday.single.id;
    session.messages.add(
        {'role': 'assistant', 'content': 'Send one test before launching.'});
    await tester.pumpWidget(MaterialApp(
        home: AssistantScreen(controller: controller, session: session)));
    await tester.tap(find.text('Start focus'));
    await tester.pumpAndSettle();
    expect(find.text('Start Pomodoro'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Mark done'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();
    expect(controller.openTasksToday, isEmpty);
    expect(find.text('Start focus'), findsNothing);
  });
  test('applying a shift updates Today once and respects manual edits',
      () async {
    final controller = NoterrController(
        localVault: LocalVault(profile: 'routine-test'),
        remote: const NoopRemoteSyncService(),
        widgetPublisher: WidgetPublisher());
    addTearDown(controller.dispose);
    final now = DateTime.now();
    Future<void> apply(String lines) => controller.savePlan(
        RoutineDraft.parse(controller.planById(routineId), lines, now).plan);
    await apply('new|1234567|09:00-10:00|Walk');
    await apply('0|${dayKey(now)}|10:00-11:00|Walk');
    final item = controller.todayTodoNote!.checklist.single;
    expect(item.text, startsWith('10:00'));
    await controller.updateTodayTask(item, 'My edit');
    await apply('0|${dayKey(now)}|11:00-12:00|Walk');
    expect(controller.todayTodoNote!.checklist.single.text, 'My edit');
  });
  test('MCP draft shifts only one day and survives plan sync', () async {
    final today = dateOnly(DateTime.now());
    final base =
        RoutineDraft.parse(null, 'new|1234567|09:00-10:00|Walk', today).plan;
    final client = MockClient((req) async {
      final body = jsonDecode(req.body);
      expect(body['system'], contains('Walk'));
      expect(body['tools'].single['name'], 'draft_blocks');
      return http.Response(
          jsonEncode({
            'content': [
              {
                'type': 'tool_use',
                'name': 'draft_blocks',
                'input': {'lines': '0|${dayKey(today)}|11:00-12:00|Walk'}
              }
            ]
          }),
          200);
    });
    final (_, draft) = await RoutineAssistant(client).reply(
        AiConnection(AiProvider.claude, AiProvider.claude.model, 'test'),
        base, [
      {'role': 'user', 'content': 'Move walk today'}
    ]);
    final item = Plan.fromJson(draft!.plan.toJson()).items.single;
    expect(item.textOn(today), startsWith('11:00'));
    expect(item.textOn(DateTime(today.year, today.month, today.day + 1)),
        startsWith('09:00'));
    expect(base.items.single.textOn(today), startsWith('09:00'));
  });
  test('compatible endpoint receives a function and returns an MCP draft',
      () async {
    final client = MockClient((request) async {
      expect(request.url.host, 'provider.example');
      expect(request.headers['authorization'], 'Bearer test');
      expect(request.headers.containsKey('x-api-key'), isFalse);
      final body = jsonDecode(request.body);
      expect(body['tools'].single['function']['name'], 'draft_blocks');
      return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'tool_calls': [
                    {
                      'function': {
                        'name': 'draft_blocks',
                        'arguments':
                            jsonEncode({'lines': 'new|12345|09:00-10:00|Walk'})
                      }
                    }
                  ]
                }
              }
            ]
          }),
          200);
    });
    final (_, draft) = await RoutineAssistant(client).reply(
        const AiConnection(AiProvider.custom, 'model', 'test',
            customUrl: 'https://provider.example/v1/chat/completions'),
        null,
        [
          {'role': 'user', 'content': 'Add a walk'}
        ]);
    expect(draft!.plan.items.single.text, contains('Walk'));
    expect(
        () => const AiConnection(AiProvider.custom, 'model', 'test',
                customUrl: 'http://provider.example')
            .endpoint,
        throwsFormatException);
  });
  group('rough planning requests', () {
    const connection =
        AiConnection(AiProvider.deepSeek, 'deepseek-flash', 'test');
    const messages = [
      {
        'role': 'user',
        'content':
            'Email outreach needs setting up this week... today 4 hours... Waqar PeoplePerHour and Fiverr plus Linked Helper'
      }
    ];
    Map<String, dynamic> block(String start, String end, String activity) => {
          'scope': 'today',
          'start': start,
          'end': end,
          'activity': activity,
        };
    http.Response response(List<dynamic> calls, {String? content}) =>
        http.Response.bytes(
            utf8.encode(jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': content,
                    'tool_calls': [
                      for (final args in calls)
                        {
                          'function': {
                            'name': 'draft_blocks',
                            'arguments':
                                args is String ? args : jsonEncode(args)
                          }
                        }
                    ],
                  }
                }
              ],
            })),
            200);

    test('combines multiple tool calls and keeps advice with the full schedule',
        () async {
      final assistant = RoutineAssistant(MockClient((request) async {
        final body = jsonDecode(request.body);
        expect(body['messages'].first['content'], contains('weekly deadline'));
        expect(body['messages'].last['content'], messages.single['content']);
        return response([
          {
            'advice':
                'Prioritize the outreach deadline. Defer polishing the profiles.',
            'blocks': [
              block('9:00 AM', '10:30 am', 'Test one outreach email'),
              block('10:30', '10:45', 'Break'),
            ]
          },
          {
            'blocks': [
              block('10:45', '12:00', 'Update both profile headlines'),
              block('12:00', '13:00', 'Draft Linked Helper sequence'),
            ]
          },
        ]);
      }));
      final (answer, draft) = await assistant.reply(connection, null, messages);
      expect(answer, contains('Defer polishing'));
      expect(draft!.changes, hasLength(4));
      expect(draft.plan.items.first.text, startsWith('09:00–10:30'));
    });
    test('retries an overlap once and only returns the corrected blocks',
        () async {
      var attempts = 0;
      final assistant = RoutineAssistant(MockClient((request) async {
        attempts++;
        if (attempts == 2) expect(request.body, contains('Overlapping blocks'));
        return response([
          {
            'blocks': [
              block('09:00', '10:00', 'Email'),
              block(attempts == 1 ? '09:45' : '10:00', '11:00', 'Profile'),
            ]
          }
        ]);
      }));
      final (_, draft) = await assistant.reply(connection, null, messages);
      expect(attempts, 2);
      expect(draft!.plan.items.last.text, startsWith('10:00'));
    });
    test(
        'malformed arguments keep useful advice and never apply a partial schedule',
        () async {
      var attempts = 0;
      final assistant = RoutineAssistant(MockClient((_) async {
        attempts++;
        return response([
          {
            'blocks': [block('09:00', '10:00', 'Email')]
          },
          'broken JSON'
        ], content: 'Test delivery first.');
      }));
      final (answer, draft) = await assistant.reply(connection, null, messages);
      expect(attempts, 2);
      expect(draft, isNull);
      expect(answer, contains('Test delivery first.'));
      expect(answer, contains('unchanged'));
    });
    test('only open Today tasks can become a focus recommendation', () async {
      int? selected;
      final assistant = RoutineAssistant(MockClient((request) async {
        final tools = jsonDecode(request.body)['tools'];
        final function = tools.last['function'];
        expect(function['name'], 'suggest_next');
        expect(
            function['parameters']['properties']['reference']['enum'], ['T2']);
        return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'tool_calls': [
                      {
                        'function': {
                          'name': 'suggest_next',
                          'arguments': jsonEncode({
                            'reference': 'T2',
                            'advice': 'Send a test email first.'
                          })
                        }
                      }
                    ]
                  }
                }
              ]
            }),
            200);
      }));
      final (answer, draft) = await assistant.reply(connection, null, messages,
          tasks: [
            {'day': 'today', 'task': 'Write draft', 'done': true},
            {'day': 'today', 'task': 'Test delivery', 'done': false},
            {'day': 'tomorrow', 'task': 'Launch', 'done': false},
          ],
          onSuggestion: (index) => selected = index);
      expect(selected, 1);
      expect(answer, 'Send a test email first.');
      expect(draft, isNull);
    });
    test('ordinary coaching stays conversational', () async {
      final assistant = RoutineAssistant(MockClient(
          (_) async => response([], content: 'What is the deadline?')));
      final (answer, draft) = await assistant.reply(connection, null, messages);
      expect(answer, 'What is the deadline?');
      expect(draft, isNull);
    });
  });
  test('AiConnection round-trips through JSON and ignores invalid entries', () {
    const saved = AiConnection(
      AiProvider.custom,
      'my-model',
      'secret-token',
      customUrl: 'https://provider.example/v1/chat/completions',
    );
    final restored = AiConnection.fromJson(saved.toJson());
    expect(restored, isNotNull);
    expect(restored!.provider, AiProvider.custom);
    expect(restored.model, 'my-model');
    expect(restored.key, 'secret-token');
    expect(restored.customUrl, 'https://provider.example/v1/chat/completions');
    expect(AiConnection.fromJson(null), isNull);
    expect(
        AiConnection.fromJson({'provider': 'deepSeek', 'model': 'm'}), isNull);
  });

  test('invalid time rejects the whole proposal', () {
    expect(
        () => RoutineDraft.parse(
            null,
            'new|12345|09:00-10:00|Work\nnew|6|16:00-14:00|Walk',
            DateTime.now()),
        throwsFormatException);
  });
}
