import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';

import '../app/app_config.dart';
import '../app/noterr_app.dart' show noterrNavigatorKey;
import '../controllers/noterr_controller.dart';
import '../models/coach.dart';
import '../models/note.dart';
import '../models/plan.dart';
import '../services/daily_quote.dart';
import '../services/day_fit.dart';
import '../services/evening_reminder_service.dart';
import '../services/obsidian_sync_service.dart';
import '../services/routine_assistant.dart' show AiConnection;
import '../services/startup_service.dart';
import '../services/sticky_window_service.dart';
import '../services/update_service.dart';
import '../services/vault_fs.dart';
import 'note_colors.dart';
import 'plans_screen.dart';
import 'assistant_screen.dart';
import 'celebration.dart';
import 'check_in_card.dart';
import 'day_fit_bar.dart';
import 'focus_session.dart';
import 'progress_screen.dart';
import '../services/day_coach.dart';
import '../services/weekly_summary.dart';

class WorkspaceScreen extends StatefulWidget {
  const WorkspaceScreen({
    super.key,
    required this.controller,
    this.startHidden = false,
  });

  final NoterrController controller;
  final bool startHidden;

  @override
  State<WorkspaceScreen> createState() => _WorkspaceScreenState();
}

class _WorkspaceScreenState extends State<WorkspaceScreen>
    with WindowListener, TrayListener {
  final _startupService = const StartupService();
  bool _allowClose = false;
  bool _startOnLogin = true;
  bool _privacyHidden = false;
  Timer? _reminderTimer;
  final Set<String> _shownReminderKeys = {};
  UpdateInfo? _updateInfo;
  bool _updateDismissed = false;
  // Every push to master is a release, so look again regularly and when the
  // app comes back to the front, not only at startup.
  Timer? _updateTimer;
  AppLifecycleListener? _updateLifecycle;
  DateTime? _lastUpdateCheck;
  StreamSubscription<int>? _allDone;

  @override
  void initState() {
    super.initState();
    // A small celebration when the last task of today is ticked here.
    _allDone = widget.controller.allDoneToday.listen((count) {
      if (mounted) showAllDone(context, count);
    });
    if (_isDesktop) {
      windowManager.addListener(this);
      trayManager.addListener(this);
      unawaited(_initDesktopShell());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_openStartupSticky());
      _checkTaskReminders();
    });
    _reminderTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) {
        _checkTaskReminders();
        unawaited(_coachTick());
      },
    );
    _assistantSession.focus.onWorked = widget.controller.logTime;
    Future.delayed(const Duration(seconds: 5), _coachTick);
    // Check for updates in the background after a short delay.
    Future.delayed(const Duration(seconds: 8), _checkForUpdate);
    _updateTimer = Timer.periodic(
      const Duration(hours: 3),
      (_) => _checkForUpdate(),
    );
    _updateLifecycle = AppLifecycleListener(
      onResume: () {
        final last = _lastUpdateCheck;
        if (last == null ||
            DateTime.now().difference(last) > const Duration(minutes: 30)) {
          unawaited(_checkForUpdate());
        }
      },
    );
    unawaited(
      EveningReminderService.instance.start(
        widget.controller,
        noterrNavigatorKey,
      ),
    );
  }

  @override
  void dispose() {
    if (_isDesktop) {
      windowManager.removeListener(this);
      trayManager.removeListener(this);
    }
    unawaited(_allDone?.cancel());
    _assistantSession.focus.dispose();
    _reminderTimer?.cancel();
    _updateTimer?.cancel();
    _updateLifecycle?.dispose();
    super.dispose();
  }

  Future<void> _checkForUpdate() async {
    _lastUpdateCheck = DateTime.now();
    final info = await UpdateService.checkForUpdate();
    if (!mounted || info == null) return;
    // A newer release than the one already offered shows the bar again,
    // even if the user closed it.
    final isNewOffer = info.latestVersion != _updateInfo?.latestVersion;
    setState(() {
      _updateInfo = info;
      if (isNewOffer) _updateDismissed = false;
    });
  }

  bool get _isDesktop =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  Future<void> _initDesktopShell() async {
    try {
      await windowManager.setPreventClose(true);
      final startOnLogin = await _startupService.ensureDefaultEnabled();
      if (mounted) setState(() => _startOnLogin = startOnLogin);
      await trayManager.setIcon(
        Platform.isMacOS
            ? 'assets/tray_icon_mac.png'
            : 'windows/runner/resources/app_icon.ico',
      );
      await trayManager.setToolTip('Noterr');
      await trayManager.setContextMenu(
        Menu(
          items: [
            MenuItem(key: 'quick_task', label: 'Quick add task'),
            MenuItem(key: 'quick_note', label: 'Quick add note'),
            MenuItem(key: 'plans', label: 'Plans'),
            MenuItem.separator(),
            MenuItem(key: 'template_work', label: 'Template: Work day'),
            MenuItem(key: 'template_calls', label: 'Template: Calls'),
            MenuItem(key: 'template_shopping', label: 'Template: Shopping'),
            MenuItem(
              key: 'template_prayer',
              label: 'Template: Prayer / habits',
            ),
            MenuItem(key: 'template_project', label: 'Template: Project tasks'),
            MenuItem.separator(),
            MenuItem(key: 'toggle_privacy', label: 'Hide/show sticky'),
            MenuItem(key: 'show_window', label: 'Open Noterr'),
            MenuItem.separator(),
            MenuItem(key: 'exit_app', label: 'Exit Noterr'),
          ],
        ),
      );
      if (widget.startHidden) {
        await _hideToTray();
      }
    } catch (_) {
      // Desktop shell plugins are unavailable in widget tests.
    }
  }

  Future<void> _openStartupSticky() async {
    await widget.controller.ensureTodayTodoNote();
    if (_isDesktop) {
      await StickyWindowService.instance.showDailySticky();
      if (widget.startHidden) await _hideToTray();
    }
  }

  @override
  void onWindowClose() {
    if (_allowClose) {
      windowManager.destroy();
      return;
    }
    unawaited(_hideToTray());
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(_showFromTray());
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'quick_task':
        unawaited(_openQuickAdd(isTask: true));
      case 'quick_note':
        unawaited(_openQuickAdd(isTask: false));
      case 'plans':
        unawaited(_openPlans());
      case 'template_work':
        unawaited(widget.controller.applyTemplate('work'));
      case 'template_calls':
        unawaited(widget.controller.applyTemplate('calls'));
      case 'template_shopping':
        unawaited(widget.controller.applyTemplate('shopping'));
      case 'template_prayer':
        unawaited(widget.controller.applyTemplate('prayer'));
      case 'template_project':
        unawaited(widget.controller.applyTemplate('project'));
      case 'toggle_privacy':
        unawaited(_togglePrivacy());
      case 'show_window':
        unawaited(_showFromTray());
      case 'exit_app':
        unawaited(_exitApp());
    }
  }

  Future<void> _hideToTray() async {
    try {
      await windowManager.setSkipTaskbar(true);
      await windowManager.hide();
    } catch (_) {}
  }

  Future<void> _showFromTray() async {
    try {
      await windowManager.setSkipTaskbar(false);
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {}
  }

  Future<void> _openQuickAdd({required bool isTask}) async {
    await _showFromTray();
    if (!mounted) return;
    final controller = TextEditingController();
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(isTask ? 'Quick add task' : 'Quick add note'),
        content: TextField(
          controller: controller,
          autofocus: true,
          minLines: isTask ? 1 : 3,
          maxLines: isTask ? 1 : 6,
          textInputAction:
              isTask ? TextInputAction.done : TextInputAction.newline,
          decoration: InputDecoration(hintText: isTask ? 'Task' : 'Note'),
          onSubmitted:
              isTask ? (_) => Navigator.of(context).pop(controller.text) : null,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('Add'),
          ),
        ],
      ),
    );
    controller.dispose();
    final text = value?.trim();
    if (text == null || text.isEmpty) return;
    if (isTask) {
      await widget.controller.addTodayTask(text);
    } else {
      await widget.controller.addTodayNote(text);
    }
    await StickyWindowService.instance.showDailySticky();
  }

  Future<void> _togglePrivacy() async {
    _privacyHidden = !_privacyHidden;
    if (_privacyHidden) {
      await StickyWindowService.instance.hideAll();
    } else {
      await StickyWindowService.instance.showDailySticky();
    }
  }

  Future<void> _exitApp() async {
    _allowClose = true;
    try {
      await _assistantSession.focus.flush();
    } catch (_) {}
    try {
      await windowManager.setPreventClose(false);
      await trayManager.destroy();
      await StickyWindowService.instance.closeAll();
      await windowManager.destroy();
    } catch (_) {}
  }

  Future<void> _setStartOnLogin(bool value) async {
    setState(() => _startOnLogin = value);
    await _startupService.setEnabled(value);
  }

  Future<void> _openAndroidUpdate() async {
    final uri = Uri.parse(AppConfig.androidUpdateUrl);
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  void _openSettings() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return SafeArea(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
                children: [
                  Text(
                    'Settings',
                    style: Theme.of(context)
                        .textTheme
                        .titleLarge
                        ?.copyWith(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 12),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.segment),
                    title: const Text('To-do sections'),
                    subtitle: Text(
                      widget.controller.taskSections.isEmpty
                          ? 'No sections yet'
                          : widget.controller.taskSections.join(' · '),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      Navigator.of(context).pop();
                      await _editTaskSections();
                    },
                  ),
                  _SyncStatusTile(controller: widget.controller),
                  // ── Obsidian Sync ──────────────────────────────────────────
                  // Android picks its vault from the menu ("Obsidian folder").
                  if (_isDesktop)
                    _ObsidianStatusTile(
                      controller: widget.controller,
                      onConfigure: () async {
                        Navigator.of(context).pop();
                        await _openObsidianSettings();
                      },
                    ),
                  if (_isDesktop) const Divider(height: 24),
                  if (_isDesktop)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      secondary: const Icon(Icons.power_settings_new),
                      // Windows, Mac and Linux all have this.
                      title: const Text('Start Noterr when you sign in'),
                      subtitle: const Text(
                        'Show the daily sticky after sign in.',
                      ),
                      value: _startOnLogin,
                      onChanged: (value) {
                        setSheetState(() => _startOnLogin = value);
                        unawaited(_setStartOnLogin(value));
                      },
                    ),
                  if (Platform.isAndroid)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.system_update_alt),
                      title: const Text('Check Android update'),
                      subtitle:
                          const Text('Opens the private APK release page.'),
                      onTap: _openAndroidUpdate,
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _editTaskSections() async {
    final controller = widget.controller;
    final names = List<String>.from(controller.taskSections);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) => AlertDialog(
          title: const Text('To-do sections'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < names.length; i++)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(names[i]),
                    trailing: IconButton(
                      tooltip: 'Delete section',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () async {
                        names.removeAt(i);
                        await controller.setTaskSections(names);
                        refresh(() {});
                      },
                    ),
                    onTap: () async {
                      final field = TextEditingController(text: names[i]);
                      final value = await showDialog<String>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('Rename section'),
                          content: TextField(
                            controller: field,
                            autofocus: true,
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx),
                              child: const Text('Cancel'),
                            ),
                            TextButton(
                              onPressed: () =>
                                  Navigator.pop(ctx, field.text.trim()),
                              child: const Text('Save'),
                            ),
                          ],
                        ),
                      );
                      field.dispose();
                      if (value != null &&
                          value.isNotEmpty &&
                          !names.asMap().entries.any(
                                (e) =>
                                    e.key != i &&
                                    e.value.toLowerCase() ==
                                        value.toLowerCase(),
                              )) {
                        await controller.renameTaskSection(names[i], value);
                        names[i] = value;
                        await controller.setTaskSections(names);
                        refresh(() {});
                      }
                    },
                  ),
                TextButton.icon(
                  onPressed: () async {
                    final field = TextEditingController();
                    final value = await showDialog<String>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('Add section'),
                        content: TextField(
                          controller: field,
                          autofocus: true,
                          decoration: const InputDecoration(
                            hintText: 'Fitness',
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: const Text('Cancel'),
                          ),
                          TextButton(
                            onPressed: () =>
                                Navigator.pop(ctx, field.text.trim()),
                            child: const Text('Add'),
                          ),
                        ],
                      ),
                    );
                    field.dispose();
                    if (value != null &&
                        value.isNotEmpty &&
                        !names.any(
                          (n) => n.toLowerCase() == value.toLowerCase(),
                        )) {
                      names.add(value);
                      await controller.setTaskSections(names);
                      refresh(() {});
                    }
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('Add section'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }

  /// Android: pick the Obsidian vault folder once with the system picker.
  /// Noterr then writes the day files and notes there, like the PC does, and
  /// LiveSync carries them to the other devices.
  Future<void> _pickAndroidObsidianFolder() async {
    final messenger = ScaffoldMessenger.of(context);
    final current = widget.controller.obsidian.config;
    final folder = (current?.dailyNotesFolder.trim().isNotEmpty ?? false)
        ? current!.dailyNotesFolder.trim()
        : 'Noterr';
    String? tree;
    try {
      tree = await SafVaultFs.pickFolder();
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not open the folder picker: $e')),
      );
      return;
    }
    if (tree == null) return;
    // Check the folder is writable before saving it.
    try {
      final fs = VaultFs.forRoot(tree);
      await fs.list('');
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Noterr cannot use that folder: $e')),
      );
      return;
    }
    await widget.controller.saveObsidianConfig(
      ObsidianSyncConfig(vaultPath: tree, dailyNotesFolder: folder),
    );
    messenger.showSnackBar(
      SnackBar(content: Text('Obsidian folder set. Notes go to "$folder".')),
    );
  }

  Future<void> _openObsidianSettings() async {
    final cfg = widget.controller.obsidian.config;
    final vaultController = TextEditingController(text: cfg?.vaultPath ?? '');
    final folderController = TextEditingController(
      text: cfg?.dailyNotesFolder ?? '',
    );
    String? warningMsg;

    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: Row(
            children: [
              const Text('⬡ ', style: TextStyle(fontSize: 20)),
              const Text('Obsidian Sync'),
            ],
          ),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Noterr will read and write your Obsidian Daily Note '
                  'every time you save or every 2 minutes in the background.',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: vaultController,
                  decoration: const InputDecoration(
                    labelText: 'Vault folder path',
                    hintText: r'C:\Users\you\Documents\MyVault',
                    prefixIcon: Icon(Icons.folder_outlined),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: folderController,
                  decoration: const InputDecoration(
                    labelText: 'Daily notes sub-folder (optional)',
                    hintText: 'Daily Notes',
                    prefixIcon: Icon(Icons.calendar_today_outlined),
                  ),
                ),
                if (warningMsg != null) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      const Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: Colors.amber,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          warningMsg!,
                          style: Theme.of(ctx)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: Colors.amber),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          actions: [
            if (widget.controller.hasObsidianSync)
              TextButton(
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  await widget.controller.clearObsidianConfig();
                  if (ctx.mounted) Navigator.of(ctx).pop();
                  messenger.showSnackBar(
                    const SnackBar(content: Text('Obsidian sync disconnected')),
                  );
                },
                style: TextButton.styleFrom(foregroundColor: Colors.red),
                child: const Text('Disconnect'),
              ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                final path = vaultController.text.trim();
                final folder = folderController.text.trim();
                final messenger = ScaffoldMessenger.of(context);
                final warning = await ObsidianSyncService.validateVaultPath(
                  path,
                );
                // Warning about .obsidian not found — still allow to save
                if (warning != null && !warning.contains('Proceed anyway')) {
                  setDlgState(() => warningMsg = warning);
                  return;
                }
                final newCfg = ObsidianSyncConfig(
                  vaultPath: path,
                  dailyNotesFolder: folder,
                );
                await widget.controller.saveObsidianConfig(newCfg);
                if (ctx.mounted) Navigator.of(ctx).pop();
                messenger.showSnackBar(
                  SnackBar(
                    content: Text(
                      warning != null
                          ? 'Obsidian sync configured (warning: $warning)'
                          : 'Obsidian sync configured!',
                    ),
                  ),
                );
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    vaultController.dispose();
    folderController.dispose();
  }

  void _openHistory() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _HistoryScreen(controller: widget.controller),
      ),
    );
  }

  Future<void> _openPlans() async {
    if (_isDesktop) await _showFromTray();
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => PlansScreen(controller: widget.controller),
      ),
    );
  }

  final _assistantSession = AssistantSession();
  List<CheckIn> _checkIns = const [];
  final Set<String> _notifiedCheckIns = {};
  bool _coaching = false;

  /// Once a minute: refresh the calendar, move missed blocks if the user wants
  /// that, and work out what to ask about.
  Future<void> _coachTick() async {
    final controller = widget.controller;
    if (_coaching || !mounted || !controller.isUnlocked) return;
    _coaching = true;
    try {
      final memory = controller.assistantMemory;
      final url = memory['calendarUrl'] as String? ?? '';
      final calendar = _assistantSession.calendar;
      try {
        await calendar.load(url);
      } catch (_) {
        // Offline or a bad link: try again in a few minutes.
      }
      if (!mounted || !controller.isUnlocked) return;
      final routine = controller.planById(routineId);
      final now = DateTime.now();
      // Never move on old information: the block may be ticked on the phone,
      // or the calendar may be unknown.
      if (routine != null &&
          memory['autoMove'] != false &&
          controller.isFresh &&
          (url.isEmpty || calendar.isLoaded)) {
        final tasks = missedBlocks(
                routine, controller.todayTodoNote?.checklist ?? const [], now)
            .where((task) =>
                task.id != _assistantSession.focus.task?.id &&
                canMoveByItself(routine, task, now))
            .toList();
        if (tasks.isNotEmpty) await _moveBlocks(tasks, now, quiet: true);
        if (!mounted || !controller.isUnlocked) return;
      }
      _refreshCheckIns();
      for (final checkIn in _checkIns) {
        if (checkIn.kind == CheckInKind.missed &&
            _notifiedCheckIns.add(checkIn.key)) {
          _assistantSession.focus.notify('Noterr check-in', checkIn.title);
          break;
        }
      }
    } catch (error) {
      debugPrint('[Coach] ${error.runtimeType}');
    } finally {
      _coaching = false;
    }
  }

  void _refreshCheckIns() {
    final controller = widget.controller;
    if (!mounted || !controller.isUnlocked) return;
    final now = DateTime.now();
    final closed =
        (controller.assistantMemory['closedCheckIns'] as List? ?? const [])
            .toSet();
    final focused = _assistantSession.focus.task?.id;
    final isoWeek = WeeklySummary.compute(const [], reviewWeek(now)).isoWeek;
    final next = checkIns(
      now: now,
      notes: controller.notes,
      routine: controller.planById(routineId),
      board: controller.todayTodoNote?.checklist ?? const [],
      goals: controller.goals,
      time: controller.timeEntries,
      reviewWritten: controller.weeklyReview(isoWeek) != null,
      tomorrowPlanned: controller
          .isDayPlanned(DateTime(now.year, now.month, now.day + 1)),
    )
        .where((c) =>
            !closed.contains(c.key) && (c.task == null || c.task!.id != focused))
        .toList();
    setState(() => _checkIns = next);
  }

  Future<void> _moveBlocks(List<ChecklistItem> tasks, DateTime now,
      {bool quiet = false}) async {
    final controller = widget.controller;
    final routine = controller.planById(routineId);
    if (routine == null) return;
    final result = moveBlocks(routine, tasks, now,
        events: _assistantSession.calendar.events);
    if (result.moved.isNotEmpty) await controller.savePlan(result.plan);
    if (!mounted) return;
    final text = result.moved.isNotEmpty
        ? 'Moved: ${result.moved.join(', ')}'
        : 'No free time left today. The task carries over to tomorrow.';
    if (quiet && result.moved.isEmpty) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    if (quiet) _assistantSession.focus.notify('Noterr moved your plan', text);
  }

  Future<void> _closeCheckIn(CheckIn checkIn) async {
    setState(() => _checkIns = _checkIns.where((c) => c != checkIn).toList());
    final closed = [
      ...(widget.controller.assistantMemory['closedCheckIns'] as List? ??
          const []),
      checkIn.key,
    ];
    await widget.controller.rememberPlanning({
      'closedCheckIns':
          closed.sublist(closed.length > 60 ? closed.length - 60 : 0),
    });
  }

  void _openProgress() {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(
            builder: (_) => ProgressScreen(controller: widget.controller)))
        .then((_) => _refreshCheckIns());
  }

  Widget _checkInCard() {
    final open = {for (final t in widget.controller.openTasksToday) t.id: t};
    final checkIn = _checkIns
        .where((c) => c.task == null || open[c.task!.id]?.text == c.task!.text)
        .firstOrNull;
    if (checkIn == null) return const SizedBox.shrink();
    return CheckInCard(
      checkIn: checkIn,
      onDone: () async {
        await widget.controller.toggleTodayTask(checkIn.task!);
        _refreshCheckIns();
      },
      onMove: () async {
        await _moveBlocks([checkIn.task!], DateTime.now());
        _refreshCheckIns();
      },
      onAsk: () async {
        unawaited(_closeCheckIn(checkIn));
        final planning = checkIn.kind == CheckInKind.planDay ||
            checkIn.kind == CheckInKind.wrapUp;
        // Without an AI, the evening planner still plans tomorrow.
        if (checkIn.kind == CheckInKind.wrapUp && !_hasAi) {
          unawaited(EveningReminderService.instance.openPlanner());
          return;
        }
        if (checkIn.kind == CheckInKind.planDay) await _askEnergyIfNeeded();
        if (!mounted) return;
        _assistantSession
          ..checkIn = checkIn.prompt
          ..sendNow = planning;
        _openAssistant(topic: checkIn.task?.id);
      },
      onReview: _openProgress,
      onClose: () => unawaited(_closeCheckIn(checkIn)),
    );
  }

  bool get _hasAi =>
      (_assistantSession.connection ??
          AiConnection.fromJson(
              widget.controller.assistantMemory['connection'])) !=
      null;

  /// Asks how the user feels before the day is planned, once a day.
  Future<void> _askEnergyIfNeeded() async {
    if (widget.controller.energyToday != null) return;
    final energy = await askEnergy(context);
    if (energy != null && mounted) {
      await widget.controller.setEnergyToday(energy);
    }
  }

  /// Asks the assistant to make a day that is too full fit.
  void _fixDay(DayFit fit) {
    _assistantSession
      ..checkIn = tooFullPrompt(formatDuration(fit.over * 60))
      ..sendNow = true;
    _openAssistant();
  }

  /// Whether today's to-dos fit, shown on the Today list.
  Widget? _dayFitBar(Note board) {
    final controller = widget.controller;
    final energy = controller.energyToday;
    final fit = dayFit(
      board: board.checklist,
      now: DateTime.now(),
      energy: energy,
      time: controller.timeEntries,
      events: _assistantSession.calendar.events,
    );
    if (fit == null) return null;
    return DayFitBar(
      fit: fit,
      energy: energy,
      onEnergy: (value) => unawaited(controller.setEnergyToday(value)),
      onFix: () => _fixDay(fit),
    );
  }

  Future<void> _lock() async {
    try {
      await _assistantSession.focus.flush();
    } catch (_) {}
    await widget.controller.lock();
  }

  /// Opens the Assistant, about the to-do [topic] or about the whole day.
  void _openAssistant({String? topic}) {
    _assistantSession.topic = topic;
    Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => AssistantScreen(
              controller: widget.controller, session: _assistantSession),
        ));
  }

  /// Explain, break down or chat about one of today's to-dos. With no
  /// [prompt] the user types the question.
  void _askAbout(ChecklistItem item, String? prompt) {
    _assistantSession
      ..checkIn = prompt
      ..sendNow = prompt != null;
    _openAssistant(topic: item.id);
  }

  Rect? _normalBounds;

  Future<void> _toggleCompact() async {
    final previous = _normalBounds;
    if (previous == null) {
      final bounds = await windowManager.getBounds();
      if (!mounted) return;
      setState(() => _normalBounds = bounds);
      await windowManager.setMinimumSize(const Size(360, 380));
      await windowManager.setSize(const Size(420, 540));
      await windowManager.setAlwaysOnTop(true);
    } else {
      await windowManager.setAlwaysOnTop(false);
      await windowManager.setMinimumSize(const Size(860, 560));
      await windowManager.setBounds(previous);
      if (mounted) setState(() => _normalBounds = null);
    }
  }

  void _openMore(String value) {
    switch (value) {
      case 'progress':
        _openProgress();
      case 'sections':
        unawaited(_editTaskSections());
      case 'save':
        unawaited(_saveNow());
      case 'plans':
        unawaited(_openPlans());
      case 'history':
        _openHistory();
      case 'plan':
        unawaited(EveningReminderService.instance.openPlanner());
      case 'review':
        _openDailyReview();
      case 'templates':
        _openTemplates();
      case 'obsidian':
        unawaited(_pickAndroidObsidianFolder());
      case 'settings':
        _openSettings();
    }
  }

  void _openDailyReview() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _DailyReviewScreen(controller: widget.controller),
      ),
    );
  }

  void _openTemplates() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        return AnimatedBuilder(
          animation: widget.controller,
          builder: (context, _) {
            final templates = widget.controller.templates;
            return SafeArea(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Templates',
                          style: Theme.of(context)
                              .textTheme
                              .titleLarge
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Add template',
                        onPressed: () => _editTemplate(),
                        icon: const Icon(Icons.add),
                      ),
                      IconButton(
                        tooltip: 'Reset templates',
                        onPressed: () =>
                            unawaited(widget.controller.resetTemplates()),
                        icon: const Icon(Icons.restart_alt),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  for (final entry in templates.entries)
                    _TemplateTile(
                      icon: _templateIcon(entry.key),
                      title: _templateTitle(entry.key),
                      count: entry.value.length,
                      onTap: () => _applyTemplateAndClose(entry.key),
                      onEdit: () =>
                          _editTemplate(name: entry.key, tasks: entry.value),
                      onDelete: templates.length <= 1
                          ? null
                          : () => unawaited(
                                widget.controller.deleteTemplate(entry.key),
                              ),
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  void _applyTemplateAndClose(String name) {
    Navigator.of(context).pop();
    unawaited(widget.controller.applyTemplate(name));
  }

  IconData _templateIcon(String key) {
    return switch (key) {
      'work' => Icons.work_outline,
      'calls' => Icons.call_outlined,
      'shopping' => Icons.shopping_basket_outlined,
      'prayer' => Icons.self_improvement,
      'project' => Icons.account_tree_outlined,
      _ => Icons.checklist,
    };
  }

  String _templateTitle(String key) {
    return key
        .split('_')
        .where((part) => part.isNotEmpty)
        .map((part) => '${part[0].toUpperCase()}${part.substring(1)}')
        .join(' ');
  }

  Future<void> _editTemplate({
    String? name,
    List<String> tasks = const [],
  }) async {
    final nameController = TextEditingController(text: name ?? '');
    final tasksController = TextEditingController(text: tasks.join('\n'));
    final result = await showDialog<({String name, List<String> tasks})>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(name == null ? 'Add template' : 'Edit template'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(labelText: 'Template name'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: tasksController,
                minLines: 6,
                maxLines: 10,
                decoration: const InputDecoration(
                  labelText: 'Tasks',
                  hintText: 'One task per line',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final templateName = nameController.text.trim();
              final templateTasks = tasksController.text
                  .split('\n')
                  .map((line) => line.trim())
                  .where((line) => line.isNotEmpty)
                  .toList();
              if (templateName.isEmpty || templateTasks.isEmpty) return;
              Navigator.of(context)
                  .pop((name: templateName, tasks: templateTasks));
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    nameController.dispose();
    tasksController.dispose();
    if (result == null) return;
    await widget.controller.saveTemplate(result.name, result.tasks);
    final newKey = result.name.trim().toLowerCase().replaceAll(
          RegExp(r'\s+'),
          '_',
        );
    if (name != null && name != newKey) {
      await widget.controller.deleteTemplate(name);
    }
  }

  void _checkTaskReminders() {
    if (!mounted || !widget.controller.isUnlocked) return;
    for (final reminder in widget.controller.dueChecklistReminders) {
      if (_shownReminderKeys.contains(reminder.key)) continue;
      _shownReminderKeys.add(reminder.key);
      _showTaskReminder(reminder);
      break;
    }
  }

  Future<void> _showTaskReminder(DueChecklistReminder reminder) async {
    if (_isDesktop) {
      unawaited(StickyWindowService.instance.show(reminder.note));
    }
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Task reminder'),
        content: Text(reminder.item.text),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop('dismiss'),
            child: const Text('Dismiss'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop('later'),
            child: const Text('15 min'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop('tomorrow'),
            child: const Text('Tomorrow'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop('done'),
            child: const Text('Done'),
          ),
        ],
      ),
    );
    switch (result) {
      case 'later':
        await widget.controller.setChecklistReminder(
          reminder.note,
          reminder.item,
          DateTime.now().add(const Duration(minutes: 15)),
        );
      case 'tomorrow':
        await widget.controller.setChecklistReminder(
          reminder.note,
          reminder.item,
          DateTime.now().add(const Duration(days: 1)),
        );
      case 'done':
        await widget.controller.toggleChecklistItem(
          reminder.note,
          reminder.item,
        );
      case 'dismiss':
        await widget.controller.dismissChecklistReminder(
          reminder.note,
          reminder.item,
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final dailyBoard = widget.controller.todayTodoNote;
        final narrow = MediaQuery.sizeOf(context).width < 540;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Noterr', overflow: TextOverflow.ellipsis),
            actions: [
              if (Platform.isMacOS)
                IconButton(
                  tooltip: _normalBounds == null
                      ? 'Float Today on desktop'
                      : 'Restore window',
                  onPressed: _toggleCompact,
                  icon: Icon(_normalBounds == null
                      ? Icons.picture_in_picture_alt
                      : Icons.open_in_full),
                ),
              if (MediaQuery.sizeOf(context).width >= 640)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: FilledButton.tonalIcon(
                    onPressed: _openAssistant,
                    style: FilledButton.styleFrom(
                        backgroundColor:
                            Theme.of(context).colorScheme.primaryContainer,
                        foregroundColor:
                            Theme.of(context).colorScheme.onPrimaryContainer,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10))),
                    icon: const Icon(Icons.auto_awesome_rounded, size: 17),
                    label: const Text('Assistant'),
                  ),
                )
              else
                IconButton(
                    tooltip: 'Planning assistant',
                    onPressed: _openAssistant,
                    icon: const Icon(Icons.auto_awesome_rounded)),
              if (!narrow && _normalBounds == null) ...[
                IconButton(
                  tooltip: 'Plan tomorrow',
                  onPressed: () =>
                      unawaited(EveningReminderService.instance.openPlanner()),
                  icon: const Icon(Icons.edit_calendar_outlined),
                ),
                IconButton(
                  tooltip: 'To-do sections',
                  onPressed: () => unawaited(_editTaskSections()),
                  icon: const Icon(Icons.segment),
                ),
                IconButton(
                  tooltip: 'Save and sync',
                  onPressed: _saveNow,
                  icon: const Icon(Icons.save_outlined),
                ),
              ],
              PopupMenuButton<String>(
                tooltip: 'More',
                onSelected: _openMore,
                itemBuilder: (_) => [
                  if (narrow || _normalBounds != null) ...[
                    const PopupMenuItem(
                        value: 'sections',
                        child: ListTile(
                            leading: Icon(Icons.segment),
                            title: Text('To-do sections'))),
                    const PopupMenuItem(
                        value: 'save',
                        child: ListTile(
                            leading: Icon(Icons.save_outlined),
                            title: Text('Save and sync'))),
                  ],
                  const PopupMenuItem(
                    value: 'progress',
                    child: ListTile(
                      leading: Icon(Icons.flag_outlined),
                      title: Text('Goals and time'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'plans',
                    child: ListTile(
                      leading: Icon(Icons.event_note_outlined),
                      title: Text('Plans'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'history',
                    child: ListTile(
                      leading: Icon(Icons.history),
                      title: Text('History'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'plan',
                    child: ListTile(
                      leading: Icon(Icons.edit_calendar_outlined),
                      title: Text('Plan tomorrow'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'review',
                    child: ListTile(
                      leading: Icon(Icons.fact_check_outlined),
                      title: Text('Daily review'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'templates',
                    child: ListTile(
                      leading: Icon(Icons.dashboard_customize_outlined),
                      title: Text('Templates'),
                    ),
                  ),
                  if (Platform.isAndroid)
                    const PopupMenuItem(
                      value: 'obsidian',
                      child: ListTile(
                        leading: Icon(Icons.folder_outlined),
                        title: Text('Obsidian folder'),
                      ),
                    ),
                  const PopupMenuItem(
                    value: 'settings',
                    child: ListTile(
                      leading: Icon(Icons.settings_outlined),
                      title: Text('Settings'),
                    ),
                  ),
                ],
              ),
              IconButton(
                tooltip: 'Lock notes',
                onPressed: _lock,
                icon: const Icon(Icons.lock_outline),
              ),
              if (_isDesktop && _normalBounds == null)
                IconButton(
                  tooltip: 'Exit Noterr',
                  onPressed: _exitApp,
                  icon: const Icon(Icons.power_settings_new),
                ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 880),
                  child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: FocusBar(_assistantSession.focus,
                          controller: widget.controller, onBlocked: (prompt) {
                        _assistantSession.checkIn = prompt;
                        _openAssistant(topic: _assistantSession.focus.task?.id);
                      })),
                ),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 880),
                  child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: _checkInCard()),
                ),
                if (_updateInfo != null && !_updateDismissed)
                  _UpdateBanner(
                    controller: widget.controller,
                    onInstalled: _exitApp,
                    info: _updateInfo!,
                    onDismiss: () => setState(() => _updateDismissed = true),
                  ),
                Expanded(
                  child: dailyBoard == null
                      ? const Center(child: CircularProgressIndicator())
                      : _ItemEditor(
                          controller: widget.controller,
                          note: dailyBoard,
                          showTitle: false,
                          focus: _assistantSession.focus,
                          onAsk: _askAbout,
                          summary: _dayFitBar(dailyBoard),
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _saveNow() async {
    await widget.controller.saveNow();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Saved and synced')));
  }
}

class _ItemDetailScreen extends StatelessWidget {
  const _ItemDetailScreen({required this.controller, required this.noteId});

  final NoterrController controller;
  final String noteId;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final note =
            controller.notes.where((item) => item.id == noteId).firstOrNull;
        if (note == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('Noterr')),
            body: const Center(child: Text('This item is no longer here.')),
          );
        }
        return Scaffold(
          appBar: AppBar(
            title: Text(note.isArchived ? note.title : 'Today'),
            actions: [
              if (StickyWindowService.instance.isSupported)
                IconButton(
                  tooltip: 'Show as desktop sticky',
                  onPressed: () => StickyWindowService.instance.show(note),
                  icon: const Icon(Icons.open_in_new),
                ),
              IconButton(
                tooltip: note.isArchived ? 'Unarchive' : 'Archive',
                onPressed: () => controller.archiveNote(note, !note.isArchived),
                icon: Icon(
                  note.isArchived ? Icons.unarchive : Icons.archive_outlined,
                ),
              ),
            ],
          ),
          body: _ItemEditor(controller: controller, note: note),
        );
      },
    );
  }
}

class _ItemEditor extends StatefulWidget {
  const _ItemEditor({
    required this.controller,
    required this.note,
    this.showTitle = true,
    this.focus,
    this.onAsk,
    this.summary,
  });

  final NoterrController controller;
  final Note note;
  final bool showTitle;

  /// Set on the Today list: then tasks have a timer and a time guess.
  final FocusSession? focus;

  /// Shown under the progress, such as whether the day fits.
  final Widget? summary;

  /// Asks the Assistant about a to-do; null where it can't change the list.
  final void Function(ChecklistItem item, String? prompt)? onAsk;

  @override
  State<_ItemEditor> createState() => _ItemEditorState();
}

class _ItemEditorState extends State<_ItemEditor> {
  late final TextEditingController _title;
  late final TextEditingController _body;
  final Map<String, FocusNode> _focusNodes = {};
  String? _pendingFocusId;
  bool _showStyleControls = false;

  @override
  void initState() {
    super.initState();
    _title = TextEditingController(text: widget.note.title);
    _body = TextEditingController(text: widget.note.body);
  }

  @override
  void didUpdateWidget(covariant _ItemEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.note.id != widget.note.id) {
      _title.text = widget.note.title;
      _body.text = widget.note.body;
      return;
    }
    // Text changed elsewhere (sticky, another device): show it, but keep
    // the cursor where it was instead of jumping to the end.
    _setText(_title, widget.note.title);
    _setText(_body, widget.note.body);
  }

  static void _setText(TextEditingController field, String text) {
    if (field.text == text) return;
    final selection = field.selection;
    field.value = TextEditingValue(
      text: text,
      selection: selection.isValid
          ? TextSelection(
              baseOffset: selection.baseOffset.clamp(0, text.length),
              extentOffset: selection.extentOffset.clamp(0, text.length),
            )
          : TextSelection.collapsed(offset: text.length),
    );
  }

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    for (final node in _focusNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  Future<void> _addChecklistItem(
      {ChecklistItem? after, String? sectionId}) async {
    final next = after == null
        ? await widget.controller.addChecklistItem(widget.note)
        : await widget.controller.addChecklistItemAfter(widget.note, after);
    if (sectionId != null) {
      await widget.controller.updateChecklistItem(
        widget.note,
        next,
        next.text,
        sectionId: sectionId,
      );
    }
    setState(() => _pendingFocusId = next.id);
  }

  FocusNode _focusNodeFor(ChecklistItem item) {
    final node = _focusNodes.putIfAbsent(item.id, FocusNode.new);
    if (_pendingFocusId == item.id) {
      _pendingFocusId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) node.requestFocus();
      });
    }
    return node;
  }

  // Read once per build for the time guesses on the Today list.
  List<TimeEntry> _entries = const [];
  Map<String, int> _usual = const {};

  /// What the time button of [item] says, and whether the user or the AI set
  /// that guess. Null when it has none: a step, a timed block, a note.
  (String, bool)? _timeChip(ChecklistItem item, bool isStep) {
    if (widget.focus == null || isStep || item.text.trim().isEmpty) {
      return null;
    }
    final now = DateTime.now();
    if (blockMinutes(item.text) != null &&
        NoterrController.hasTimeOn(item, now)) {
      return null;
    }
    final spent = secondsToday(_entries, item, now) ~/ 60;
    final guess = item.minutes ?? _usual[taskKey(item.text)];
    String time(int minutes) => formatDuration(minutes * 60);
    if (item.done) return spent > 0 ? ('Took ${time(spent)}', true) : null;
    if (guess == null) {
      return (spent > 0 ? '${time(spent)} so far' : 'Add time', false);
    }
    // Short enough to keep a task's buttons on one line on a phone.
    final spentOf = spent < 60 && guess < 60
        ? '$spent of $guess min'
        : '${time(spent)} of ${time(guess)}';
    return (spent > 0 ? spentOf : time(guess), item.minutes != null);
  }

  Future<void> _pickTime(ChecklistItem item) async {
    final minutes = await pickMinutes(
      context,
      task: item.text.trim(),
      current: item.minutes,
      usual: _usual[taskKey(item.text)],
      spent: secondsToday(_entries, item, DateTime.now()) ~/ 60,
    );
    if (minutes == null || !mounted) return;
    await widget.controller
        .setTaskMinutes(widget.note, item, minutes == 0 ? null : minutes);
  }

  List<Widget> _sectionedTaskRows(Note note) => [
        for (final (i, row) in taskListRows(
                note.checklist, widget.controller.taskSections)
            .indexed)
          if (row.item case final item?)
            _taskRow(item, steps: row.steps, isStep: row.isStep)
          else
            _sectionHeader(row.section!, first: i == 0),
      ];

  Widget _sectionHeader(String name, {required bool first}) {
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.labelSmall?.copyWith(
          letterSpacing: 1.2,
          color: scheme.onSurfaceVariant,
          fontWeight: FontWeight.w700,
        );
    return Padding(
      padding: EdgeInsets.fromLTRB(4, first ? 4 : 20, 4, 8),
      child: Row(
        children: [
          Text(name.toUpperCase(), style: style),
          const SizedBox(width: 10),
          Expanded(child: Divider(height: 1, color: scheme.outlineVariant)),
        ],
      ),
    );
  }

  Widget _taskRow(
    ChecklistItem item, {
    List<ChecklistItem> steps = const [],
    bool isStep = false,
  }) {
    final time = _timeChip(item, isStep);
    return _ChecklistRow(
        key: ValueKey(item.id),
        item: item,
        isStep: isStep,
        timeLabel: time?.$1,
        timeSet: time?.$2 ?? false,
        onTime: time == null || item.done ? null : () => _pickTime(item),
        stepCount: steps.where((s) => s.text.trim().isNotEmpty).length,
        stepsDone:
            steps.where((s) => s.done && s.text.trim().isNotEmpty).length,
        onAsk: widget.onAsk == null || item.text.trim().isEmpty
            ? null
            : (prompt) => widget.onAsk!(item, prompt),
        taskSections: widget.controller.taskSections,
        planTitle: widget.controller.planById(item.planId)?.title,
        focusNode: _focusNodeFor(item),
        onToggle: () {
          if (widget.focus?.task?.id == item.id) widget.focus?.stop();
          widget.controller.toggleChecklistItem(widget.note, item);
        },
        onText: (text) =>
            widget.controller.updateChecklistItem(widget.note, item, text),
        onSection: (section) => widget.controller.updateChecklistItem(
          widget.note,
          item,
          item.text,
          sectionId: section,
          changeSection: true,
        ),
        onEnter: () => _addChecklistItem(after: item),
        onFocus: () => widget.controller.toggleFocusTask(widget.note, item),
        onStart: widget.focus == null || item.done || item.text.trim().isEmpty
            ? null
            : () => widget.focus!.start(context, item),
        onReminder: () => _pickReminder(item),
        onRemove: () =>
            widget.controller.removeChecklistItem(widget.note, item),
      );
  }

  @override
  Widget build(BuildContext context) {
    final note = widget.note;
    if (widget.focus != null) {
      _entries = widget.controller.timeEntries;
      _usual = usualMinutes(_entries, DateTime.now());
    }
    final scheme = Theme.of(context).colorScheme;
    // Steps show under their to-do, so each to-do counts once.
    final steps = stepIdsIn(note.checklist);
    final tasks = note.checklist.where(
        (item) => item.text.trim().isNotEmpty && !steps.contains(item.id));
    final finished = tasks.where((item) => item.done).length;
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 540;
    final gutter =
        ((width - 860) / 2).clamp(compact ? 10.0 : 28.0, double.infinity);
    final paper = noteColor(note.colorHex);
    // In dark mode the words are light, so a light note colour would hide
    // them: the card keeps only a hint of it.
    final darkMode = Theme.of(context).brightness == Brightness.dark;
    return ListView(
      padding:
          EdgeInsets.symmetric(horizontal: gutter, vertical: compact ? 12 : 28),
      children: [
        Material(
          color: note.colorHex == 'FFF4B8' && !widget.showTitle
              ? scheme.surfaceContainerLowest
              : darkMode && paper.computeLuminance() > 0.5
                  ? Color.alphaBlend(paper.withValues(alpha: 0.06),
                      scheme.surfaceContainerLow)
                  : paper.withValues(alpha: note.opacity),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.7))),
          child: Padding(
            padding: EdgeInsets.all(compact ? 16 : 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.showTitle)
                  TextField(
                    controller: _title,
                    onChanged: (value) => widget.controller.updateNote(
                      note.copyWith(title: value),
                    ),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      hintText: 'Title',
                    ),
                    style: Theme.of(context)
                        .textTheme
                        .titleLarge
                        ?.copyWith(fontWeight: FontWeight.w800),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(
                      children: [
                        Icon(Icons.today_rounded,
                            color: scheme.primary, size: 23),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            note.title,
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                        ),
                        if (StickyWindowService.instance.isSupported)
                          IconButton(
                            tooltip: 'Show as desktop sticky',
                            onPressed: () =>
                                StickyWindowService.instance.show(note),
                            icon: const Icon(Icons.open_in_new),
                          ),
                      ],
                    ),
                  ),
                if (tasks.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: _DailyQuoteStrip(quote: DailyQuote.forDate()),
                  )
                else
                  Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: Row(children: [
                        Expanded(
                            child: LinearProgressIndicator(
                                value: finished / tasks.length,
                                borderRadius: BorderRadius.circular(4),
                                minHeight: 6)),
                        const SizedBox(width: 14),
                        Text('$finished of ${tasks.length} done',
                            style: Theme.of(context).textTheme.labelMedium),
                      ])),
                if (widget.summary case final summary?)
                  Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: summary),
                if (note.supportsBody)
                  TextField(
                    controller: _body,
                    onChanged: (value) => widget.controller.updateNote(
                      note.copyWith(body: value),
                    ),
                    minLines: note.supportsChecklist ? (compact ? 2 : 3) : 8,
                    maxLines: null,
                    decoration: InputDecoration(
                      fillColor: scheme.surfaceContainerLow,
                      contentPadding: const EdgeInsets.all(16),
                      hintText: 'Write a note…',
                    ),
                  ),
                if (note.supportsChecklist) ...[
                  SizedBox(height: compact ? 20 : 28),
                  Row(children: [
                    Expanded(
                        child: Text('Tasks',
                            style: Theme.of(context).textTheme.titleMedium)),
                    TextButton.icon(
                        onPressed: () => _addChecklistItem(),
                        icon: const Icon(Icons.add),
                        label: const Text('Add task')),
                  ]),
                  if (widget.controller.taskSections.isNotEmpty)
                    Align(
                      alignment: Alignment.centerRight,
                      child: PopupMenuButton<String?>(
                        tooltip: 'Add task to section',
                        onSelected: (section) => _addChecklistItem(
                          sectionId:
                              section == '__unsectioned__' ? null : section,
                        ),
                        itemBuilder: (context) => [
                          const PopupMenuItem<String?>(
                            value: '__unsectioned__',
                            child: Text('Unsectioned'),
                          ),
                          ...widget.controller.taskSections.map(
                            (section) => PopupMenuItem<String?>(
                              value: section,
                              child: Text(section),
                            ),
                          ),
                        ],
                        child: const Padding(
                          padding: EdgeInsets.all(8),
                          child: Text('+ Add task to section'),
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                  ..._sectionedTaskRows(note),
                ],
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerRight,
                  child: IconButton.filledTonal(
                    tooltip: 'Style and display',
                    onPressed: () => setState(
                      () => _showStyleControls = !_showStyleControls,
                    ),
                    icon: const Icon(Icons.tune),
                  ),
                ),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 160),
                  child: !_showStyleControls
                      ? const SizedBox.shrink()
                      : _StyleAndDisplayControls(
                          key: const ValueKey('style-controls'),
                          note: note,
                          onColor: (colorHex) => widget.controller.updateNote(
                            note.copyWith(colorHex: colorHex),
                          ),
                          onOpacity: (opacity) => widget.controller.updateNote(
                            note.copyWith(opacity: opacity),
                          ),
                          onPopOnDesktop: (value) => widget.controller
                              .updateNote(note.copyWith(popOnDesktop: value)),
                          onMobileWidget: (value) =>
                              widget.controller.updateNote(
                            note.copyWith(showOnMobileWidget: value),
                          ),
                          onAlwaysOnTop: (value) => widget.controller
                              .updateNote(note.copyWith(isAlwaysOnTop: value)),
                        ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _pickReminder(ChecklistItem item) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            if (!item.done) ...[
              ListTile(
                leading: const Icon(Icons.timer_outlined),
                title: const Text('Focus until the alert'),
                subtitle: Text(item.reminderAt == null
                    ? 'Keep Noterr open for the alert.'
                    : 'Replaces this task’s reminder. Keep Noterr open.'),
              ),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                children: [
                  for (final minutes in [15, 25, 45, 60])
                    ActionChip(
                      label: Text('$minutes min'),
                      onPressed: () => Navigator.pop(context, '$minutes'),
                    ),
                ],
              ),
              const Divider(),
            ],
            ListTile(
              leading: const Icon(Icons.today_outlined),
              title: const Text('Later today'),
              onTap: () => Navigator.of(context).pop('today'),
            ),
            ListTile(
              leading: const Icon(Icons.wb_sunny_outlined),
              title: const Text('Tomorrow morning'),
              onTap: () => Navigator.of(context).pop('tomorrow'),
            ),
            ListTile(
              leading: const Icon(Icons.schedule),
              title: const Text('Pick time'),
              onTap: () => Navigator.of(context).pop('pick'),
            ),
            if (item.reminderAt != null)
              ListTile(
                leading: const Icon(Icons.notifications_off_outlined),
                title: const Text('Remove reminder'),
                onTap: () => Navigator.of(context).pop('remove'),
              ),
          ],
        ),
      ),
    );
    final now = DateTime.now();
    final dueAt = switch (action) {
      'today' => DateTime(now.year, now.month, now.day, 17),
      'tomorrow' => DateTime(now.year, now.month, now.day + 1, 9),
      'pick' => await _pickDateTime(now),
      'remove' || null => null,
      _ => now.add(Duration(minutes: int.parse(action))),
    };
    if (!mounted || (dueAt == null && action != 'remove')) return;
    await widget.controller.setChecklistReminder(widget.note, item, dueAt);
  }

  Future<DateTime?> _pickDateTime(DateTime now) async {
    final date = await showDatePicker(
      context: context,
      firstDate: now,
      lastDate: now.add(const Duration(days: 365)),
      initialDate: now,
    );
    if (date == null || !mounted) return null;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))),
    );
    if (time == null) return null;
    return DateTime(date.year, date.month, date.day, time.hour, time.minute);
  }
}

class _DailyQuoteStrip extends StatelessWidget {
  const _DailyQuoteStrip({required this.quote});

  final String quote;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          Icons.auto_awesome,
          size: 14,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            quote,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
          ),
        ),
      ],
    );
  }
}

class _TemplateTile extends StatelessWidget {
  const _TemplateTile({
    required this.icon,
    required this.title,
    required this.count,
    required this.onTap,
    required this.onEdit,
    required this.onDelete,
  });

  final IconData icon;
  final String title;
  final int count;
  final VoidCallback onTap;
  final VoidCallback onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text('$count tasks'),
      trailing: Wrap(
        spacing: 2,
        children: [
          IconButton(
            tooltip: 'Edit template',
            onPressed: onEdit,
            icon: const Icon(Icons.edit_outlined),
          ),
          IconButton(
            tooltip: 'Delete template',
            onPressed: onDelete,
            icon: const Icon(Icons.delete_outline),
          ),
          IconButton(
            tooltip: 'Use template',
            onPressed: onTap,
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      onTap: onTap,
    );
  }
}

/// Today's list as the main screen shows it, for tests.
@visibleForTesting
Widget todayList(NoterrController controller, Note note, FocusSession focus,
        {Widget? summary}) =>
    _ItemEditor(
      controller: controller,
      note: note,
      showTitle: false,
      focus: focus,
      onAsk: (_, __) {},
      summary: summary,
    );

/// The daily review screen, for tests.
@visibleForTesting
Widget dailyReview(NoterrController controller) =>
    _DailyReviewScreen(controller: controller);

/// The Obsidian row of the settings, for tests.
@visibleForTesting
Widget obsidianStatusTile(
        NoterrController controller, VoidCallback onConfigure) =>
    _ObsidianStatusTile(controller: controller, onConfigure: onConfigure);

/// When a reminder goes off, in words: "Today, 21:30", "Tomorrow, 09:00",
/// or the date for later days.
@visibleForTesting
String reminderLabel(DateTime at, DateTime now) {
  final time = DateFormat('HH:mm').format(at);
  if (DateUtils.isSameDay(at, now)) return 'Today, $time';
  if (DateUtils.isSameDay(at, DateTime(now.year, now.month, now.day + 1))) {
    return 'Tomorrow, $time';
  }
  return '${DateFormat('d MMM').format(at)}, $time';
}

/// One row of a to-do list: a section name, or a to-do.
@visibleForTesting
class TaskListRow {
  const TaskListRow.section(String this.section)
      : item = null,
        steps = const [],
        isStep = false;
  const TaskListRow.item(ChecklistItem this.item,
      {this.steps = const [], this.isStep = false})
      : section = null;

  final String? section;
  final ChecklistItem? item;

  /// A to-do's steps, which follow it as rows of their own.
  final List<ChecklistItem> steps;
  final bool isStep;
}

/// The rows of a list: each section with its to-dos, then the ones in no
/// section. Steps come right after their to-do, whatever their own section.
@visibleForTesting
List<TaskListRow> taskListRows(
    List<ChecklistItem> items, List<String> sections) {
  final steps = stepsByParent(items);
  final stepIds = {
    for (final list in steps.values)
      for (final step in list) step.id,
  };
  final top = items.where((item) => !stepIds.contains(item.id)).toList();
  Iterable<TaskListRow> rowsFor(ChecklistItem item) => [
        TaskListRow.item(item, steps: steps[item.id] ?? const []),
        for (final step in steps[item.id] ?? const <ChecklistItem>[])
          TaskListRow.item(step, isStep: true),
      ];
  final rows = <TaskListRow>[];
  final assigned = <String>{};
  for (final section in sections) {
    final inSection = top
        .where(
          (item) =>
              !assigned.contains(item.id) &&
              item.sectionId?.toLowerCase() == section.toLowerCase(),
        )
        .toList();
    if (inSection.isEmpty) continue;
    assigned.addAll(inSection.map((item) => item.id));
    rows.add(TaskListRow.section(section));
    rows.addAll(inSection.expand(rowsFor));
  }
  final remaining = top.where((item) => !assigned.contains(item.id)).toList();
  if (remaining.isNotEmpty) {
    if (sections.isNotEmpty) rows.add(const TaskListRow.section('Unsectioned'));
    rows.addAll(remaining.expand(rowsFor));
  }
  return rows;
}

class _ChecklistRow extends StatefulWidget {
  const _ChecklistRow({
    super.key,
    required this.item,
    required this.taskSections,
    required this.planTitle,
    required this.focusNode,
    required this.onToggle,
    required this.onText,
    required this.onSection,
    required this.onEnter,
    required this.onFocus,
    required this.onStart,
    required this.onReminder,
    required this.onRemove,
    this.isStep = false,
    this.stepCount = 0,
    this.stepsDone = 0,
    this.onAsk,
    this.timeLabel,
    this.timeSet = false,
    this.onTime,
  });

  final ChecklistItem item;

  /// The time guess, such as "30 min"; null hides it.
  final String? timeLabel;

  /// Whether the user or the AI set the guess, not the timer.
  final bool timeSet;

  /// Changes the guess; null when it can't change (a finished task).
  final VoidCallback? onTime;

  /// Shown under its to-do, a little to the right.
  final bool isStep;

  /// For a to-do with steps: how many, and how many are done.
  final int stepCount;
  final int stepsDone;

  /// Opens the Assistant about this to-do, with a question or none.
  final ValueChanged<String?>? onAsk;
  final List<String> taskSections;
  final String? planTitle;
  final FocusNode focusNode;
  final VoidCallback onToggle;
  final ValueChanged<String> onText;
  final ValueChanged<String?> onSection;
  final VoidCallback onEnter;
  final VoidCallback onFocus;
  final VoidCallback? onStart;
  final VoidCallback onReminder;
  final VoidCallback onRemove;

  @override
  State<_ChecklistRow> createState() => _ChecklistRowState();
}

class _ChecklistRowState extends State<_ChecklistRow> {
  late final TextEditingController _text;

  @override
  void initState() {
    super.initState();
    _text = TextEditingController(text: widget.item.text);
  }

  @override
  void didUpdateWidget(covariant _ChecklistRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id) {
      _text.text = widget.item.text;
    } else if (!widget.focusNode.hasFocus && _text.text != widget.item.text) {
      _text.text = widget.item.text;
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final phone = MediaQuery.sizeOf(context).width < 540;
    return Padding(
      padding: EdgeInsets.only(bottom: 10, left: widget.isStep ? 32 : 0),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: widget.item.isFocus
              ? scheme.primaryContainer
              : widget.isStep
                  ? scheme.surfaceContainerLowest
                  : scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 8, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 36,
                    child: Checkbox(
                      value: widget.item.done,
                      visualDensity: VisualDensity.compact,
                      onChanged: (_) => widget.onToggle(),
                    ),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _text,
                      focusNode: widget.focusNode,
                      textInputAction: TextInputAction.next,
                      onSubmitted: (_) => widget.onEnter(),
                      onChanged: widget.onText,
                      decoration: InputDecoration(
                        filled: false,
                        isDense: true,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 10,
                        ),
                        hintText: widget.isStep ? 'Step' : 'Task',
                      ),
                      style: TextStyle(
                        decoration: widget.item.done
                            ? TextDecoration.lineThrough
                            : null,
                        fontWeight:
                            widget.item.isFocus ? FontWeight.w700 : null,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Delete task',
                    visualDensity: VisualDensity.compact,
                    onPressed: widget.onRemove,
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
              Padding(
                // Lines the buttons' text up with the task text above. A
                // phone needs that room to keep the buttons on one line.
                padding: phone
                    ? const EdgeInsets.fromLTRB(0, 4, 0, 2)
                    : const EdgeInsets.fromLTRB(34, 4, 8, 2),
                child: Wrap(
                  spacing: phone ? 4 : 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: _actions(context),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The buttons under a task. A phone shows the main ones and puts the rest
  /// under More, so they fit on one line.
  List<Widget> _actions(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 540;
    final item = widget.item;
    final hasSections = widget.taskSections.isNotEmpty && !widget.isStep;
    final start = widget.onStart == null
        ? null
        : _TinyTaskAction(
            icon: Icons.play_arrow,
            label: 'Start',
            selected: true,
            onPressed: widget.onStart);
    final time = widget.timeLabel == null
        ? null
        : widget.onTime == null
            ? _TaskMetaText(widget.timeLabel!)
            : _TinyTaskAction(
                icon: Icons.hourglass_bottom_rounded,
                label: widget.timeLabel!,
                selected: widget.timeSet,
                tooltip: 'How long it takes',
                onPressed: widget.onTime);
    final ask = widget.onAsk == null
        ? null
        : PopupMenuButton<String>(
            tooltip: 'Ask the AI about this task',
            onSelected: (choice) => widget.onAsk!(switch (choice) {
              'explain' => explainPrompt,
              'steps' => stepsPrompt,
              _ => null,
            }),
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'explain',
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.lightbulb_outline_rounded),
                  title: Text('Explain it'),
                ),
              ),
              if (!widget.isStep && !item.done)
                const PopupMenuItem(
                  value: 'steps',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.format_list_numbered_rounded),
                    title: Text('Break into steps'),
                  ),
                ),
              const PopupMenuItem(
                value: 'chat',
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.chat_bubble_outline_rounded),
                  title: Text('Chat about it'),
                ),
              ),
            ],
            child: const _TinyTaskAction(
              icon: Icons.auto_awesome_outlined,
              label: 'Ask AI',
              selected: false,
            ),
          );
    final meta = [
      if (widget.stepCount > 0)
        _TaskMetaText('${widget.stepsDone} of ${widget.stepCount} steps done'),
      if (widget.planTitle != null) _PlanTaskMeta(widget.planTitle!),
    ];
    final reminder = item.reminderAt == null
        ? null
        : reminderLabel(item.reminderAt!.toLocal(), DateTime.now());
    if (narrow) {
      return [
        if (start != null) start,
        if (time != null) time,
        if (ask != null) ask,
        PopupMenuButton<String>(
          tooltip: 'More for this task',
          onSelected: (choice) => switch (choice) {
            'now' => widget.onFocus(),
            'remind' => widget.onReminder(),
            _ => unawaited(_pickSection(context)),
          },
          itemBuilder: (context) => [
            PopupMenuItem(
              value: 'now',
              child: ListTile(
                dense: true,
                leading: Icon(item.isFocus ? Icons.flag : Icons.outlined_flag),
                title: Text(item.isFocus ? 'Not now' : 'Do it now'),
              ),
            ),
            PopupMenuItem(
              value: 'remind',
              child: ListTile(
                dense: true,
                leading: Icon(item.reminderAt == null
                    ? Icons.notifications_none
                    : Icons.notifications_active),
                title: Text(
                    item.reminderAt == null ? 'Remind me' : 'Change reminder'),
              ),
            ),
            if (hasSections)
              const PopupMenuItem(
                value: 'section',
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.segment),
                  title: Text('Move to section'),
                ),
              ),
          ],
          child: const _TinyTaskAction(
            icon: Icons.more_horiz,
            label: 'More',
            showLabel: false,
            selected: false,
          ),
        ),
        ...meta,
        if (reminder != null)
          _TinyTaskAction(
            icon: Icons.notifications_active,
            label: reminder,
            selected: true,
            tooltip: 'Change reminder',
            onPressed: widget.onReminder,
          ),
      ];
    }
    return [
      // A step stays with its to-do, so it has no section.
      if (hasSections)
        PopupMenuButton<String?>(
          tooltip: 'Move task to section',
          onSelected: (section) => widget.onSection(
            section == '__unsectioned__' ? null : section,
          ),
          itemBuilder: (context) => [
            const PopupMenuItem<String?>(
              value: '__unsectioned__',
              child: Text('Unsectioned'),
            ),
            ...widget.taskSections.map(
              (s) => PopupMenuItem<String?>(
                value: s,
                child: Text(s),
              ),
            ),
          ],
          child: _TinyTaskAction(
            icon: Icons.segment,
            label: 'Section',
            selected: false,
          ),
        ),
      if (start != null) start,
      if (time != null) time,
      if (ask != null) ask,
      ...meta,
      _TinyTaskAction(
        icon: item.isFocus ? Icons.flag : Icons.outlined_flag,
        label: 'Now',
        selected: item.isFocus,
        onPressed: widget.onFocus,
      ),
      _TinyTaskAction(
        icon: item.reminderAt == null
            ? Icons.notifications_none
            : Icons.notifications_active,
        label: 'Remind',
        selected: item.reminderAt != null,
        onPressed: widget.onReminder,
      ),
      if (reminder != null) _TaskMetaText(reminder),
    ];
  }

  /// On a phone: pick the task's section from a list at the bottom.
  Future<void> _pickSection(BuildContext context) async {
    final current = widget.item.sectionId?.toLowerCase();
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text('Move to section',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            ),
            for (final (value, label) in [
              ('__unsectioned__', 'Unsectioned'),
              for (final s in widget.taskSections) (s, s),
            ])
              ListTile(
                leading: Icon((value == '__unsectioned__'
                        ? current == null
                        : value.toLowerCase() == current)
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked),
                title: Text(label),
                onTap: () => Navigator.pop(context, value),
              ),
          ],
        ),
      ),
    );
    if (choice == null) return;
    widget.onSection(choice == '__unsectioned__' ? null : choice);
  }
}

class _PlanTaskMeta extends StatelessWidget {
  const _PlanTaskMeta(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'From $title',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.event_note_outlined,
            size: 13,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 3),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 120),
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context)
                  .textTheme
                  .labelSmall
                  ?.copyWith(color: Theme.of(context).colorScheme.primary),
            ),
          ),
        ],
      ),
    );
  }
}

class _TinyTaskAction extends StatelessWidget {
  const _TinyTaskAction({
    required this.icon,
    required this.label,
    required this.selected,
    this.onPressed,
    this.tooltip,
    this.showLabel = true,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final String? tooltip;

  /// False for a well-known icon, such as More, that needs no words.
  final bool showLabel;

  /// Null inside a menu button, which handles the tap itself.
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final color = selected
        ? Theme.of(context).colorScheme.primary
        : Theme.of(context).colorScheme.onSurfaceVariant;
    // Fingers need bigger buttons than a mouse, packed a little closer so a
    // task's buttons fit on one line.
    final phone = MediaQuery.sizeOf(context).width < 540;
    final padding = EdgeInsets.symmetric(
        horizontal: showLabel ? (phone ? 6 : 8) : 11, vertical: phone ? 8 : 4);
    final size = phone ? 13.0 : 12.0;
    Widget content(Color? color) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: color),
            if (showLabel) ...[
              SizedBox(width: phone ? 4 : 8),
              Text(label, style: TextStyle(fontSize: size, color: color)),
            ],
          ],
        );
    if (onPressed == null) {
      // Same look as the buttons, without a button of its own.
      return Padding(
        padding: padding + const EdgeInsets.symmetric(vertical: 2),
        child: content(color),
      );
    }
    final button = TextButton(
      style: TextButton.styleFrom(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: padding,
        minimumSize: Size.zero,
        foregroundColor: color,
      ),
      onPressed: onPressed,
      child: content(null),
    );
    return tooltip == null ? button : Tooltip(message: tooltip, child: button);
  }
}

class _TaskMetaText extends StatelessWidget {
  const _TaskMetaText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: Theme.of(context)
          .textTheme
          .labelSmall
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    );
  }
}

class _StyleAndDisplayControls extends StatelessWidget {
  const _StyleAndDisplayControls({
    super.key,
    required this.note,
    required this.onColor,
    required this.onOpacity,
    required this.onPopOnDesktop,
    required this.onMobileWidget,
    required this.onAlwaysOnTop,
  });

  final Note note;
  final ValueChanged<String> onColor;
  final ValueChanged<double> onOpacity;
  final ValueChanged<bool> onPopOnDesktop;
  final ValueChanged<bool> onMobileWidget;
  final ValueChanged<bool> onAlwaysOnTop;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          children: notePalette.take(8).map((hex) {
            return InkWell(
              borderRadius: BorderRadius.circular(99),
              onTap: () => onColor(hex),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: noteColor(hex),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color:
                        note.colorHex == hex ? Colors.black87 : Colors.black26,
                    width: note.colorHex == hex ? 2 : 1,
                  ),
                ),
                child: const SizedBox.square(dimension: 24),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Icon(Icons.opacity, size: 18),
            Expanded(
              child: Slider(
                value: note.opacity.clamp(0.45, 1),
                min: 0.45,
                max: 1,
                divisions: 11,
                onChanged: onOpacity,
              ),
            ),
            Text('${(note.opacity * 100).round()}%'),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            FilterChip(
              label: const Text('Desktop sticky'),
              avatar: const Icon(Icons.desktop_windows, size: 16),
              selected: note.popOnDesktop,
              onSelected: onPopOnDesktop,
            ),
            FilterChip(
              label: const Text('Mobile widget'),
              avatar: const Icon(Icons.phone_android, size: 16),
              selected: note.showOnMobileWidget,
              onSelected: onMobileWidget,
            ),
            FilterChip(
              label: const Text('Always on top'),
              avatar: const Icon(Icons.vertical_align_top, size: 16),
              selected: note.isAlwaysOnTop,
              onSelected: onAlwaysOnTop,
            ),
          ],
        ),
      ],
    );
  }
}

class _DailyReviewScreen extends StatelessWidget {
  const _DailyReviewScreen({required this.controller});

  final NoterrController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final today = controller.todayTodoNote;
        final list = today?.checklist ?? const <ChecklistItem>[];
        final done = list
            .where((item) => item.done && item.text.trim().isNotEmpty)
            .toList();
        // A step alone can be unclear, so it names its to-do.
        final parents = parentIdsIn(list);
        final byId = {for (final item in list) item.id: item};
        return Scaffold(
          appBar: AppBar(title: const Text('Daily review')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                'What did I finish today?',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 12),
              if (done.isEmpty)
                const Text('No completed tasks yet.')
              else
                ...done.map(
                  (item) => ListTile(
                    leading: const Icon(Icons.check_circle_outline),
                    title: Text(item.text),
                    subtitle: switch (byId[parents[item.id]]) {
                      final parent? => Text('Step of ${parent.text.trim()}'),
                      null => null,
                    },
                  ),
                ),
              const Divider(height: 28),
              Text(
                'Today notes',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 8),
              Text(
                today?.body.trim().isEmpty == false
                    ? today!.body.trim()
                    : 'No notes written today.',
              ),
            ],
          ),
        );
      },
    );
  }
}

class _HistoryScreen extends StatefulWidget {
  const _HistoryScreen({required this.controller});

  final NoterrController controller;

  @override
  State<_HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<_HistoryScreen> {
  bool clearing = false;

  Future<void> _clearPast() async {
    final controller = widget.controller;
    final now = DateTime.now();
    final cutoff = DateTime(now.year, now.month, now.day);
    final count = controller.previousTaskCount(cutoff);
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
                title: const Text('Clear previous tasks?'),
                content: Text(
                    'Delete $count task entries from before ${DateFormat.yMMMd().format(cutoff)}, including carryovers in Today and synced copies. Keep daily notes and plans.'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Cancel')),
                  if (count > 0)
                    FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: const Text('Delete previous tasks')),
                ]));
    if (!mounted || confirmed != true) return;
    setState(() => clearing = true);
    try {
      await controller.clearPreviousTasks(cutoff);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(controller.syncState == SyncState.error
              ? 'Cleared locally. Sync pending.'
              : 'Cleared $count previous task entries.')));
    } finally {
      if (mounted) setState(() => clearing = false);
    }
  }

  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final query = _search.text.trim();
        final notes = widget.controller.historyNotes
            .where((note) => note.matchesQuery(query))
            .toList();
        final grouped = <String, Map<String, List<Note>>>{};
        for (final note in notes) {
          final date = note.dayKey;
          final month = DateFormat('MMMM yyyy').format(date);
          final day = DateFormat('d MMM yyyy').format(date);
          grouped.putIfAbsent(month, () => <String, List<Note>>{});
          grouped[month]!.putIfAbsent(day, () => <Note>[]);
          grouped[month]![day]!.add(note);
        }
        return Scaffold(
          appBar: AppBar(title: const Text('History'), actions: [
            if (clearing)
              const CircularProgressIndicator()
            else
              IconButton(
                  tooltip: 'Clear previous tasks',
                  onPressed: _clearPast,
                  icon: const Icon(Icons.delete_sweep_outlined)),
          ]),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
                child: TextField(
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    labelText: 'Search history',
                  ),
                ),
              ),
              Expanded(
                child: notes.isEmpty
                    ? const Center(
                        child: Text('Nothing found in the last year.'),
                      )
                    : ListView(
                        padding: const EdgeInsets.all(14),
                        children: [
                          for (final month in grouped.entries)
                            ExpansionTile(
                              initiallyExpanded: true,
                              title: Text(month.key),
                              children: [
                                for (final day in month.value.entries) ...[
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      10,
                                      16,
                                      6,
                                    ),
                                    child: Align(
                                      alignment: Alignment.centerLeft,
                                      child: Text(
                                        day.key,
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleSmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.w800,
                                            ),
                                      ),
                                    ),
                                  ),
                                  for (final note in day.value)
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        8,
                                        0,
                                        8,
                                        8,
                                      ),
                                      child: Material(
                                        color: note.isDeleted
                                            ? Theme.of(context)
                                                .colorScheme
                                                .errorContainer
                                            : noteColor(
                                                note.colorHex,
                                              ).withValues(alpha: note.opacity),
                                        borderRadius: BorderRadius.circular(8),
                                        child: ListTile(
                                          onTap: note.isDeleted
                                              ? null
                                              : () =>
                                                  Navigator.of(context).push(
                                                    MaterialPageRoute<void>(
                                                      builder: (_) =>
                                                          _ItemDetailScreen(
                                                        controller:
                                                            widget.controller,
                                                        noteId: note.id,
                                                      ),
                                                    ),
                                                  ),
                                          leading: const Icon(
                                            Icons.article_outlined,
                                          ),
                                          title: Text(
                                            note.title.isEmpty
                                                ? 'Untitled'
                                                : note.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          subtitle: Text(
                                            note.preview,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ],
                            ),
                        ],
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SyncStatusTile extends StatelessWidget {
  const _SyncStatusTile({required this.controller});

  final NoterrController controller;

  @override
  Widget build(BuildContext context) {
    final text = _syncText(controller);
    final icon = switch (controller.syncState) {
      SyncState.offline => Icons.cloud_off,
      SyncState.idle => Icons.cloud_done,
      SyncState.syncing => Icons.cloud_sync,
      SyncState.error => Icons.error_outline,
    };
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: const Text('Sync status'),
      subtitle: Text(controller.error ?? text),
      trailing: IconButton(
        tooltip: 'Sync now',
        onPressed: controller.syncNow,
        icon: const Icon(Icons.sync),
      ),
      onTap: () => _showSyncDetails(context, controller),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Obsidian Status Tile
// ─────────────────────────────────────────────────────────────────────────────

class _ObsidianStatusTile extends StatelessWidget {
  const _ObsidianStatusTile({
    required this.controller,
    required this.onConfigure,
  });

  final NoterrController controller;
  final VoidCallback onConfigure;

  @override
  Widget build(BuildContext context) {
    final obsidian = controller.obsidian;
    final connected = controller.hasObsidianSync;
    final cfg = obsidian.config;
    final cs = Theme.of(context).colorScheme;

    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        // Its own Material, so a tap shows the ripple on the coloured card.
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Material(
            color: connected
                ? cs.primary.withValues(alpha: 0.1)
                : cs.surfaceContainerHigh,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
              side: BorderSide(
                color: connected
                    ? cs.primary.withValues(alpha: 0.4)
                    : cs.outlineVariant,
              ),
            ),
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 4,
              ),
              leading: Text(
                '⬡',
                style: TextStyle(
                  fontSize: 22,
                  color: connected ? cs.primary : cs.onSurfaceVariant,
                ),
              ),
              title: const Text('Obsidian Daily Note Sync'),
              subtitle: Text(
                connected
                    ? 'Vault: ${cfg?.vaultPath ?? ''}'
                        '${cfg?.dailyNotesFolder.isNotEmpty == true ? ' / ${cfg!.dailyNotesFolder}' : ''}'
                    : 'Not connected — tap to configure',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Icon(
                connected ? Icons.check_circle_outline : Icons.arrow_forward_ios,
                size: connected ? 20 : 16,
                color: connected ? cs.primary : cs.onSurfaceVariant,
              ),
              onTap: onConfigure,
            ),
          ),
        );
      },
    );
  }
}

String _syncText(NoterrController controller) {
  if (!controller.hasCloud) return 'Saved locally';
  final time = controller.lastSyncAt ??
      controller.lastPushAt ??
      controller.lastRemoteEventAt;
  if (time == null) return 'Sync ready';
  return 'Synced ${_ago(time)}';
}

String _ago(DateTime value) {
  final diff = DateTime.now().difference(value.toLocal());
  if (diff.inSeconds < 10) return 'now';
  if (diff.inMinutes < 1) return '${diff.inSeconds}s ago';
  if (diff.inHours < 1) return '${diff.inMinutes}m ago';
  return '${diff.inHours}h ago';
}

void _showSyncDetails(BuildContext context, NoterrController controller) {
  final account = controller.syncAccountId;
  final error = controller.error;
  showDialog<void>(
    context: context,
    builder: (context) {
      return AlertDialog(
        title: const Text('Sync status'),
        content: SelectableText(
          [
            'Mode: ${controller.hasCloud ? 'Cloud' : 'Local only'}',
            'State: ${controller.syncState.name}',
            'Account: ${account == null ? 'not signed in' : _shortValue(account)}',
            'Device: ${_shortValue(controller.deviceId)}',
            'Items here: ${controller.notes.length}',
            'Last pull count: ${controller.lastPulledCount}',
            'Last push count: ${controller.lastPushedCount}',
            'Last sync: ${_timeValue(controller.lastSyncAt)}',
            'Last push: ${_timeValue(controller.lastPushAt)}',
            'Last live event: ${_timeValue(controller.lastRemoteEventAt)}',
            if (controller.hasObsidianSync)
              'Obsidian vault: ${controller.obsidian.config?.vaultPath}',
            if (error != null) 'Error: $error',
          ].join('\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
          FilledButton.icon(
            onPressed: () {
              Navigator.of(context).pop();
              controller.syncNow();
            },
            icon: const Icon(Icons.sync),
            label: const Text('Sync now'),
          ),
        ],
      );
    },
  );
}

String _shortValue(String value) {
  if (value.length <= 8) return value;
  return '${value.substring(0, 8)}...';
}

String _timeValue(DateTime? value) {
  if (value == null) return 'never';
  final local = value.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}:${local.second.toString().padLeft(2, '0')}';
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}

// ── Update banner ────────────────────────────────────────────────────────────

class _UpdateBanner extends StatefulWidget {
  const _UpdateBanner(
      {required this.info,
      required this.onDismiss,
      required this.controller,
      required this.onInstalled});
  final NoterrController controller;
  final Future<void> Function() onInstalled;

  final UpdateInfo info;
  final VoidCallback onDismiss;

  @override
  State<_UpdateBanner> createState() => _UpdateBannerState();
}

class _UpdateBannerState extends State<_UpdateBanner> {
  bool _isDownloading = false;
  bool _needsPermission = false;
  bool _installing = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(
              Icons.system_update_outlined,
              color: scheme.onPrimaryContainer,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                _installing
                    ? 'Installing Noterr ${widget.info.latestVersion}. '
                        'Noterr closes and opens again by itself.'
                    : _isDownloading
                        ? 'Downloading Noterr ${widget.info.latestVersion}...'
                        : _needsPermission
                            ? 'Allow "Install unknown apps" for Noterr, come back, '
                                'then tap Update again.'
                            : 'Noterr ${widget.info.latestVersion} is available.',
                style: TextStyle(
                  color: scheme.onPrimaryContainer,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (_isDownloading || _installing)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: scheme.onPrimaryContainer,
                  backgroundColor: scheme.primary.withValues(alpha: 0.15),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                ),
                onPressed: () async {
                  setState(() => _isDownloading = true);
                  if (Platform.isMacOS) {
                    try {
                      await widget.controller.saveNow();
                    } catch (_) {
                      if (mounted) setState(() => _isDownloading = false);
                      return;
                    }
                    if (!mounted) return;
                  }
                  final outcome = await UpdateService.downloadAndInstallUpdate(
                    widget.info,
                  );
                  if (!mounted) return;
                  setState(() {
                    _isDownloading = false;
                    _installing = outcome == UpdateOutcome.installing;
                    _needsPermission = outcome == UpdateOutcome.needsPermission;
                  });
                  if (_installing && Platform.isMacOS) {
                    await widget.onInstalled();
                    return;
                  }
                  if (_installing) {
                    // Still running after 2 minutes: the "allow changes"
                    // prompt was refused. Offer the button again.
                    await Future<void>.delayed(const Duration(minutes: 2));
                    if (mounted) setState(() => _installing = false);
                  }
                },
                child: const Text('Update Now', style: TextStyle(fontSize: 13)),
              ),
            const SizedBox(width: 4),
            IconButton(
              icon: Icon(
                Icons.close,
                size: 18,
                color: scheme.onPrimaryContainer,
              ),
              onPressed:
                  _isDownloading || _installing ? null : widget.onDismiss,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            ),
          ],
        ),
      ),
    );
  }
}
