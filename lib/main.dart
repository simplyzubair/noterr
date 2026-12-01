import 'dart:convert';
import 'dart:io' show Platform, exit;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import 'app/app_config.dart';
import 'app/noterr_app.dart';
import 'models/note.dart';
import 'services/local_vault.dart';
import 'services/vault_doctor.dart';
import 'ui/sticky_note_window.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  // Support path for a vault that rejects every passphrase. Prints which
  // stored salt opens it and exits; no secret or note content is written out.
  if (args.contains('--vault-doctor')) {
    await VaultDoctor.run(LocalVault(profile: AppConfig.dataProfile));
    exit(0);
  }

  final showEditor = args.contains('--show-editor');
  // Windows starts in the tray with the daily sticky unless asked for the
  // editor. On macOS a double-click passes no arguments, so start visible.
  final startHidden =
      args.contains('--start-hidden') || (!showEditor && !Platform.isMacOS);

  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    final multiWindowController = await WindowController.fromCurrentEngine();
    final rawArguments = multiWindowController.arguments;
    final payload = rawArguments.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(rawArguments) as Map<String, dynamic>;
    if (payload['type'] == 'sticky') {
      final note = Note.fromJson(
        Map<String, dynamic>.from(payload['note'] as Map),
      );
      final bounds = note.bounds ?? StickyBounds.defaults();
      await windowManager.ensureInitialized();
      final options = WindowOptions(
        size: Size(bounds.width, bounds.height),
        minimumSize: const Size(220, 160),
        title: note.title.isEmpty ? 'Noterr sticky' : note.title,
        alwaysOnTop: note.isAlwaysOnTop,
        backgroundColor: Colors.transparent,
        titleBarStyle: TitleBarStyle.hidden,
        windowButtonVisibility: false,
        skipTaskbar: true,
      );
      await windowManager.waitUntilReadyToShow(options, () async {
        await windowManager.setSkipTaskbar(true);
        await windowManager.setPosition(Offset(bounds.x, bounds.y));
        await windowManager.setOpacity(note.opacity);
        await windowManager.show();
        await windowManager.focus();
      });
      runApp(
        StickyNoteWindowApp(note: note, sections: _sectionsFrom(payload)),
      );
      return;
    }
  }

  if (args.isNotEmpty && args.first == 'multi_window') {
    final payload = args.length > 2 && args[2].isNotEmpty
        ? jsonDecode(args[2]) as Map<String, dynamic>
        : <String, dynamic>{};
    if (payload['type'] == 'sticky') {
      final note = Note.fromJson(
        Map<String, dynamic>.from(payload['note'] as Map),
      );
      if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
        await windowManager.ensureInitialized();
        final bounds = note.bounds ?? StickyBounds.defaults();
        final options = WindowOptions(
          size: Size(bounds.width, bounds.height),
          minimumSize: const Size(220, 160),
          title: note.title.isEmpty ? 'Noterr sticky' : note.title,
          alwaysOnTop: note.isAlwaysOnTop,
          backgroundColor: Colors.transparent,
          titleBarStyle: TitleBarStyle.hidden,
          windowButtonVisibility: false,
          skipTaskbar: true,
        );
        await windowManager.waitUntilReadyToShow(options, () async {
          await windowManager.setSkipTaskbar(true);
          await windowManager.setPosition(Offset(bounds.x, bounds.y));
          await windowManager.setOpacity(note.opacity);
          await windowManager.show();
          await windowManager.focus();
        });
      }
      runApp(
        StickyNoteWindowApp(
          note: note,
          sections: _sectionsFrom(payload),
        ),
      );
      return;
    }
  }

  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    await windowManager.ensureInitialized();
    await windowManager.setPreventClose(true);
    final options = WindowOptions(
      size: AppConfig.mobilePreview
          ? const Size(430, 860)
          : const Size(1180, 760),
      minimumSize:
          AppConfig.mobilePreview ? const Size(390, 720) : const Size(860, 560),
      center: true,
      title: AppConfig.mobilePreview ? 'Noterr Mobile Preview' : 'Noterr',
    );
    await windowManager.waitUntilReadyToShow(options, () async {
      if (startHidden) {
        await windowManager.setSkipTaskbar(true);
        await windowManager.hide();
      } else {
        await windowManager.show();
        await windowManager.focus();
      }
    });
  }

  runApp(
    NoterrApp(
      hasCloud: AppConfig.hasCloudSync,
      dataProfile: AppConfig.dataProfile,
      startHidden: startHidden,
    ),
  );
}

List<String> _sectionsFrom(Map<String, dynamic> payload) =>
    (payload['sections'] as List?)?.cast<String>() ?? const [];
