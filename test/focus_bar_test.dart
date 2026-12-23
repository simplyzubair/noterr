import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noterr/controllers/noterr_controller.dart';
import 'package:noterr/models/note.dart';
import 'package:noterr/services/local_vault.dart';
import 'package:noterr/services/remote_sync_service.dart';
import 'package:noterr/services/widget_publisher.dart';
import 'package:noterr/ui/focus_session.dart';

void main() {
  testWidgets('the timer fits a small phone in every state', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = NoterrController(
        localVault: LocalVault(profile: 'focus-bar'),
        remote: const NoopRemoteSyncService(),
        widgetPublisher: WidgetPublisher());
    for (final (left, rest, label, button) in [
      (1093, false, 'Paused', null),
      (200, true, 'Paused', null),
      (0, false, 'Well done', 'Take a break'),
      (0, true, 'Rest is over', 'Start focus'),
    ]) {
      final session = FocusSession()
        ..task = ChecklistItem(
            id: 'a', text: 'Write the report for the big client meeting')
        ..rest = rest
        ..remaining = Duration(seconds: left);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: FocusBar(session,
                  controller: controller, onBlocked: (_) {}))));
      expect(tester.takeException(), isNull);
      expect(find.text(label), findsOneWidget);
      if (button == null) {
        expect(find.byTooltip('Resume'), findsOneWidget);
      } else {
        expect(find.text(button), findsOneWidget);
      }
      expect(find.text('Mark done'),
          left == 0 && !rest ? findsOneWidget : findsNothing);
    }
  });
}
