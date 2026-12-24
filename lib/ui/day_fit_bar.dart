import 'package:flutter/material.dart';

import '../models/coach.dart';
import '../services/day_coach.dart';
import '../services/day_fit.dart';

/// Green for fits, amber for tight, red for too full, in light and dark.
Color fitColor(FitLevel level, ThemeData theme) {
  final dark = theme.brightness == Brightness.dark;
  return switch (level) {
    FitLevel.fits => dark ? const Color(0xFF5BD6A2) : const Color(0xFF14805A),
    FitLevel.tight => dark ? const Color(0xFFFFB74D) : const Color(0xFFA35A00),
    FitLevel.tooFull => theme.colorScheme.error,
  };
}

IconData energyIcon(Energy? energy) => switch (energy) {
      Energy.low => Icons.battery_2_bar_rounded,
      Energy.ok => Icons.battery_5_bar_rounded,
      Energy.high => Icons.bolt_rounded,
      null => Icons.battery_unknown_rounded,
    };

String _hint(Energy energy) => switch (energy) {
      Energy.low => 'An easy day',
      Energy.ok => 'A normal day',
      Energy.high => 'Ready for more',
    };

/// On Today: whether the to-dos without a time fit in what is left of the
/// day, and how the user feels.
class DayFitBar extends StatelessWidget {
  const DayFitBar({
    super.key,
    required this.fit,
    required this.energy,
    required this.onEnergy,
    this.onFix,
  });

  final DayFit fit;

  /// Null until the user says how they feel today.
  final Energy? energy;
  final ValueChanged<Energy> onEnergy;

  /// Asks the assistant to make a full day fit.
  final VoidCallback? onFix;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final color = fitColor(fit.level, theme);
    final work = formatDuration(fit.work * 60);
    final room = formatDuration(fit.room * 60);
    return Semantics(
      container: true,
      label: 'Does today fit',
      child: Material(
        color: Color.alphaBlend(
            color.withValues(alpha: .07), colors.surfaceContainerLowest),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: color.withValues(alpha: .25)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => showDayFitDetails(context,
              fit: fit, energy: energy, onEnergy: onEnergy, onFix: onFix),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Icon(
                    fit.level == FitLevel.tooFull
                        ? Icons.warning_amber_rounded
                        : Icons.hourglass_bottom_rounded,
                    size: 20,
                    color: color,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          switch (fit.level) {
                            FitLevel.fits => 'Today fits',
                            FitLevel.tight => 'Today is tight',
                            FitLevel.tooFull => 'Today is too full',
                          },
                          style: theme.textTheme.titleSmall?.copyWith(
                              color: color, fontWeight: FontWeight.w700),
                        ),
                        Text(
                          'About $work of to-dos. Room for $room.',
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  EnergyButton(energy: energy, onChanged: onEnergy),
                ]),
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: fit.room == 0
                        ? 1
                        : (fit.work / fit.room).clamp(0.0, 1.0),
                    minHeight: 6,
                    color: color,
                    backgroundColor: color.withValues(alpha: .16),
                  ),
                ),
                if (fit.level == FitLevel.tooFull && onFix != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Row(children: [
                      Expanded(
                        child: Text(
                          'Too much by about ${formatDuration(fit.over * 60)}. Move some to tomorrow?',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: colors.onSurface),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: onFix,
                        icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                        label: const Text('Fix it'),
                      ),
                    ]),
                  )
                else if (fit.unknown > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      fit.unknown == 1
                          ? '1 to-do has no time yet, so it counts as $defaultTaskMinutes min.'
                          : '${fit.unknown} to-dos have no time yet, so each counts as $defaultTaskMinutes min.',
                      style: theme.textTheme.labelMedium,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A small button that shows today's energy and changes it.
class EnergyButton extends StatelessWidget {
  const EnergyButton({super.key, required this.energy, required this.onChanged});

  final Energy? energy;
  final ValueChanged<Energy> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return PopupMenuButton<Energy>(
      tooltip: 'How is your energy today?',
      initialValue: energy,
      onSelected: onChanged,
      itemBuilder: (context) => [
        for (final level in Energy.values)
          PopupMenuItem(
            value: level,
            child: ListTile(
              leading: Icon(energyIcon(level)),
              title: Text('${level.label} energy'),
              subtitle: Text(_hint(level)),
            ),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(energyIcon(energy), size: 18, color: colors.primary),
          const SizedBox(width: 4),
          Text(
            energy == null ? 'Energy?' : energy!.label,
            style: TextStyle(
                fontSize: 13,
                color: colors.primary,
                fontWeight: FontWeight.w600),
          ),
        ]),
      ),
    );
  }
}

/// Explains how Noterr counts the day, and lets the user change their
/// energy or ask for help.
Future<void> showDayFitDetails(
  BuildContext context, {
  required DayFit fit,
  required Energy? energy,
  required ValueChanged<Energy> onEnergy,
  VoidCallback? onFix,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) {
      var chosen = energy;
      return StatefulBuilder(builder: (context, refresh) {
        final theme = Theme.of(context);
        Widget line(IconData icon, String label, String value) => ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(icon, size: 20),
              title: Text(label),
              trailing: Text(value,
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(fontWeight: FontWeight.w600)),
            );
        final level = chosen ?? Energy.ok;
        final shown = fit.withEnergy(level);
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Does today fit?',
                    style: theme.textTheme.titleLarge
                        ?.copyWith(fontWeight: FontWeight.w800)),
                const SizedBox(height: 6),
                Text(
                  'Noterr adds up your to-dos without a time and checks them against the time you really have left today.',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                line(Icons.checklist_rounded, 'To-dos without a time',
                    formatDuration(shown.work * 60)),
                if (fit.unknown > 0)
                  Padding(
                    padding: const EdgeInsets.only(left: 40, bottom: 6),
                    child: Text(
                        '${fit.unknown} with no time guess count as $defaultTaskMinutes min each.',
                        style: theme.textTheme.labelMedium),
                  ),
                line(Icons.schedule_rounded,
                    'Free until ${clock(dayEndMinutes)}',
                    formatDuration(fit.free * 60)),
                Padding(
                  padding: const EdgeInsets.only(left: 40, bottom: 6),
                  child: Text(
                      'Calendar events and timed blocks are left out. About a quarter is kept for meals and rest.',
                      style: theme.textTheme.labelMedium),
                ),
                line(energyIcon(level), 'Focus for ${level.label} energy',
                    formatDuration(level.focusMinutes * 60)),
                if (fit.focused > 0)
                  line(Icons.timer_outlined, 'Timer today',
                      formatDuration(fit.focused * 60)),
                const Divider(),
                line(Icons.hourglass_bottom_rounded, 'Room left today',
                    formatDuration(shown.room * 60)),
                const SizedBox(height: 16),
                Text('How is your energy today?',
                    style: theme.textTheme.titleMedium),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<Energy>(
                    showSelectedIcon: false,
                    emptySelectionAllowed: true,
                    segments: [
                      for (final option in Energy.values)
                        ButtonSegment(
                          value: option,
                          icon: Icon(energyIcon(option)),
                          label: Text(option.label),
                        ),
                    ],
                    selected: {if (chosen != null) chosen!},
                    onSelectionChanged: (values) {
                      if (values.isEmpty) return;
                      refresh(() => chosen = values.first);
                      onEnergy(values.first);
                    },
                  ),
                ),
                if (shown.level == FitLevel.tooFull && onFix != null) ...[
                  const SizedBox(height: 18),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: () {
                        Navigator.pop(context);
                        onFix();
                      },
                      icon: const Icon(Icons.auto_awesome_rounded),
                      label: const Text('Fix it with AI'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      });
    },
  );
}

/// Asks how the user feels before a day is planned. Null when they skip.
Future<Energy?> askEnergy(BuildContext context) {
  return showModalBottomSheet<Energy>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) {
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      // Scrolls on a short screen, such as a phone turned sideways.
      return SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('How is your energy today?',
                  style: theme.textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              Text('The AI plans an easier or a fuller day.',
                  style: theme.textTheme.bodySmall),
              const SizedBox(height: 16),
              Row(children: [
                for (final (i, level) in Energy.values.indexed) ...[
                  if (i > 0) const SizedBox(width: 10),
                  Expanded(
                    child: Material(
                      color: colors.surfaceContainerLowest,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(color: colors.outlineVariant),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () => Navigator.pop(context, level),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              vertical: 16, horizontal: 6),
                          child: Column(children: [
                            Icon(energyIcon(level),
                                size: 28, color: colors.primary),
                            const SizedBox(height: 6),
                            Text(level.label,
                                style: theme.textTheme.titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w700)),
                            const SizedBox(height: 2),
                            Text(_hint(level),
                                textAlign: TextAlign.center,
                                style: theme.textTheme.labelMedium),
                          ]),
                        ),
                      ),
                    ),
                  ),
                ],
              ]),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Skip')),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Lets the user pick how long a to-do takes. Returns the minutes, 0 to
/// clear the guess, or null when closed.
Future<int?> pickMinutes(
  BuildContext context, {
  required String task,
  int? current,
  int? usual,
  int spent = 0,
}) {
  const options = [5, 10, 15, 30, 45, 60, 90, 120, 180, 240];
  return showModalBottomSheet<int>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) {
      final theme = Theme.of(context);
      return SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('How long will it take?',
                  style: theme.textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              Text(task,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium),
              if (usual != null || spent > 0) ...[
                const SizedBox(height: 8),
                Row(children: [
                  Icon(Icons.timer_outlined,
                      size: 16, color: theme.colorScheme.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      [
                        if (usual != null)
                          'Your timer: usually about ${formatDuration(usual * 60)}.',
                        if (spent > 0)
                          'Today so far: ${formatDuration(spent * 60)}.',
                      ].join(' '),
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ]),
              ],
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (usual != null && !options.contains(usual))
                    ChoiceChip(
                      label: Text(formatDuration(usual * 60)),
                      selected: current == usual,
                      onSelected: (_) => Navigator.pop(context, usual),
                    ),
                  for (final minutes in options)
                    ChoiceChip(
                      label: Text(formatDuration(minutes * 60)),
                      selected: current == minutes,
                      onSelected: (_) => Navigator.pop(context, minutes),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Row(children: [
                if (current != null)
                  TextButton(
                      onPressed: () => Navigator.pop(context, 0),
                      child: const Text('Clear the guess')),
                const Spacer(),
                TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Cancel')),
              ]),
            ],
          ),
        ),
      );
    },
  );
}
