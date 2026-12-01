import 'package:flutter_test/flutter_test.dart';
import 'package:noterr/controllers/noterr_controller.dart';
import 'package:noterr/models/note.dart';

Note _day(
  DateTime day,
  String body, {
  DateTime? clearedAt,
  DateTime? updatedAt,
  String board = 'History',
}) {
  return Note(
    type: NoteType.full,
    title: 'board',
    body: body,
    colorHex: 'F2F2F2',
    createdAt: day.toUtc(),
    updatedAt: (updatedAt ?? day.add(const Duration(hours: 9))).toUtc(),
    deviceId: 'test',
    noteDate: day,
    boardName: board,
    isArchived: board == 'History',
    bodyClearedAt: clearedAt?.toUtc(),
  );
}

void main() {
  final now = DateTime(2026, 12, 5, 9);
  final d1 = DateTime(2026, 12, 1);
  final d3 = DateTime(2026, 12, 3);
  final d4 = DateTime(2026, 12, 4);

  test('yesterday\'s text carries into today', () {
    expect(
      NoterrController.bodyToCarry([_day(d4, 'call mum')], null, now),
      'call mum',
    );
  });

  test('text deleted yesterday does not bring back an older day\'s text', () {
    final notes = [
      _day(d1, 'old text'),
      _day(d3, 'old text'),
      _day(d4, '', clearedAt: d4.add(const Duration(hours: 10))),
    ];
    expect(NoterrController.bodyToCarry(notes, null, now), isNull);
  });

  test('an old copy saved before the text was deleted is ignored', () {
    final notes = [
      _day(d4, 'old text', updatedAt: d4.add(const Duration(hours: 8))),
      _day(
        d4,
        '',
        clearedAt: d4.add(const Duration(hours: 10)),
        updatedAt: d4.add(const Duration(hours: 10)),
      ),
    ];
    expect(NoterrController.bodyToCarry(notes, null, now), isNull);
  });

  test('text typed again after deleting it still carries', () {
    final notes = [
      _day(
        d4,
        'new text',
        clearedAt: d4.add(const Duration(hours: 10)),
        updatedAt: d4.add(const Duration(hours: 11)),
      ),
    ];
    expect(NoterrController.bodyToCarry(notes, null, now), 'new text');
  });

  test('text deleted from today is not copied in again', () {
    final today = _day(
      DateTime(2026, 12, 5),
      '',
      board: 'Today',
      clearedAt: now.subtract(const Duration(minutes: 5)),
    );
    expect(
      NoterrController.bodyToCarry([_day(d4, 'call mum')], today, now),
      isNull,
    );
  });
}
