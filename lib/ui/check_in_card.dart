import 'package:flutter/material.dart';

import '../services/day_coach.dart';

/// One question from Noterr on the Today screen, with the answers as buttons.
class CheckInCard extends StatelessWidget {
  const CheckInCard({
    super.key,
    required this.checkIn,
    required this.onDone,
    required this.onMove,
    required this.onAsk,
    required this.onReview,
    required this.onClose,
  });

  final CheckIn checkIn;
  final VoidCallback onDone;
  final VoidCallback onMove;
  final VoidCallback onAsk;
  final VoidCallback onReview;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final askLabel = switch (checkIn.kind) {
      CheckInKind.planDay => 'Plan my day',
      CheckInKind.wrapUp => 'Plan tomorrow',
      CheckInKind.goal => 'Plan next step',
      CheckInKind.stuck => 'Break it down',
      _ => 'Ask assistant',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Material(
        color: colors.surfaceContainerLowest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: colors.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 6, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Expanded(
                  child: Text(checkIn.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(fontWeight: FontWeight.w600)),
                ),
                IconButton(
                  tooltip: 'Close',
                  onPressed: onClose,
                  icon: const Icon(Icons.close, size: 18),
                ),
              ]),
              Wrap(spacing: 8, children: [
                if (checkIn.task != null)
                  FilledButton.tonal(
                      onPressed: onDone, child: const Text('Done')),
                if (checkIn.kind == CheckInKind.missed)
                  TextButton(
                      onPressed: onMove, child: const Text('Move to later')),
                if (checkIn.kind == CheckInKind.review)
                  FilledButton.tonal(
                      onPressed: onReview, child: const Text('Open review'))
                else if (checkIn.task == null)
                  // The only answer, so it looks like the main button.
                  FilledButton.tonal(onPressed: onAsk, child: Text(askLabel))
                else
                  TextButton(onPressed: onAsk, child: Text(askLabel)),
              ]),
            ],
          ),
        ),
      ),
    );
  }
}
