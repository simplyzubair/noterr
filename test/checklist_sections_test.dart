import 'package:flutter_test/flutter_test.dart';
import 'package:noterr/controllers/noterr_controller.dart';
import 'package:noterr/models/note.dart';

void main() {
  test('task section survives serialization', () {
    final item = ChecklistItem(text: 'Run', sectionId: 'Fitness');
    final restored = ChecklistItem.fromJson(item.toJson());

    expect(restored.sectionId, 'Fitness');
  });

  test('task can be moved back to unsectioned', () {
    final item = ChecklistItem(text: 'Read', sectionId: 'Study');

    expect(item.copyWith(clearSectionId: true).sectionId, isNull);
  });

  test('section names differing only in case are kept once', () {
    expect(
      NoterrController.uniqueSectionNames([' Work', 'work', '', 'Home ']),
      ['Work', 'Home'],
    );
  });
}
