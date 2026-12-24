import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noterr/controllers/noterr_controller.dart';
import 'package:noterr/services/local_vault.dart';
import 'package:noterr/services/remote_sync_service.dart';
import 'package:noterr/services/widget_publisher.dart';
import 'package:noterr/ui/unlock_screen.dart';

void main() {
  testWidgets('the six PIN boxes fit on a small phone', (tester) async {
    addTearDown(tester.view.reset);
    for (final width in [320.0, 360.0, 390.0]) {
      tester.view.physicalSize = Size(width, 740);
      tester.view.devicePixelRatio = 1;
      FlutterSecureStorage.setMockInitialValues({});
      final controller = NoterrController(
          localVault: LocalVault(profile: 'unlock-test'),
          remote: const NoopRemoteSyncService(),
          widgetPublisher: WidgetPublisher());
      await tester
          .pumpWidget(MaterialApp(home: UnlockScreen(controller: controller)));
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 150));
      }
      // A box past the edge would also fail the test as an overflow.
      final boxes = find.byType(TextField);
      expect(boxes, findsNWidgets(6), reason: 'at $width wide');
      expect(tester.getRect(boxes.first).left, greaterThanOrEqualTo(0));
      expect(tester.getRect(boxes.last).right, lessThanOrEqualTo(width));
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    }
  });
}
