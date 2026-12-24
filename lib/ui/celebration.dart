import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// A short burst of confetti and a "well done" card over the whole app, for
/// finishing everything on today's list. Tap to close; it goes by itself.
void showAllDone(BuildContext context, int count) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  late final OverlayEntry entry;
  var removed = false;
  entry = OverlayEntry(
    builder: (_) => AllDoneCelebration(
      count: count,
      onDone: () {
        if (removed) return;
        removed = true;
        entry.remove();
      },
    ),
  );
  overlay.insert(entry);
  HapticFeedback.mediumImpact().catchError((Object _) {});
}

class AllDoneCelebration extends StatefulWidget {
  const AllDoneCelebration(
      {super.key, required this.count, required this.onDone});

  final int count;
  final VoidCallback onDone;

  @override
  State<AllDoneCelebration> createState() => _AllDoneCelebrationState();
}

class _AllDoneCelebrationState extends State<AllDoneCelebration>
    with SingleTickerProviderStateMixin {
  late final _time = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 4200))
    ..addStatusListener((status) {
      if (status == AnimationStatus.completed) widget.onDone();
    })
    ..forward();
  final _pieces = _Confetti.burst(math.Random());

  @override
  void dispose() {
    _time.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final calm = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final green = theme.brightness == Brightness.dark
        ? const Color(0xFF5BD6A2)
        : const Color(0xFF14805A);
    return Positioned.fill(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onDone,
        child: AnimatedBuilder(
          animation: _time,
          builder: (context, _) {
            final t = _time.value;
            // In quickly, stay, then out over the last part.
            final shown = (t < .08 ? t / .08 : t > .85 ? (1 - t) / .15 : 1.0)
                .clamp(0.0, 1.0);
            return Stack(children: [
              if (!calm)
                Positioned.fill(
                  child: IgnorePointer(
                    child: CustomPaint(
                        painter: _ConfettiPainter(_pieces, t, colors)),
                  ),
                ),
              Align(
                alignment: const Alignment(0, -.2),
                child: Opacity(
                  opacity: shown,
                  child: Transform.scale(
                    scale: calm ? 1 : .9 + .1 * Curves.easeOutBack.transform(shown),
                    child: Semantics(
                      liveRegion: true,
                      label: 'All done for today',
                      child: Material(
                        elevation: 8,
                        color: colors.surfaceContainerLowest,
                        shadowColor: Colors.black26,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(22)),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(28, 24, 28, 14),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 64,
                                height: 64,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: green.withValues(alpha: .14),
                                ),
                                child: Icon(Icons.check_rounded,
                                    size: 40, color: green),
                              ),
                              const SizedBox(height: 14),
                              Text('All done for today!',
                                  style: theme.textTheme.titleLarge?.copyWith(
                                      fontWeight: FontWeight.w800)),
                              const SizedBox(height: 4),
                              Text(
                                widget.count == 1
                                    ? 'You finished your task. Well done!'
                                    : 'You finished all ${widget.count} tasks. Well done!',
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodyMedium,
                              ),
                              const SizedBox(height: 8),
                              TextButton(
                                  onPressed: widget.onDone,
                                  child: const Text('Thanks!')),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ]);
          },
        ),
      ),
    );
  }
}

class _Confetti {
  _Confetti(this.x, this.delay, this.speed, this.sway, this.spin, this.size,
      this.tone);

  /// Start across the width, 0 to 1.
  final double x;
  final double delay;
  final double speed;
  final double sway;
  final double spin;
  final double size;
  final int tone;

  static List<_Confetti> burst(math.Random random) => [
        for (var i = 0; i < 70; i++)
          _Confetti(
            random.nextDouble(),
            random.nextDouble() * .25,
            .8 + random.nextDouble() * .7,
            (random.nextDouble() - .5) * .12,
            (random.nextDouble() - .5) * 14,
            5 + random.nextDouble() * 6,
            random.nextInt(5),
          ),
      ];
}

class _ConfettiPainter extends CustomPainter {
  _ConfettiPainter(this.pieces, this.t, this.colors);

  final List<_Confetti> pieces;
  final double t;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    final tones = [
      colors.primary,
      const Color(0xFF14B87A),
      const Color(0xFFFFB300),
      const Color(0xFFFF5C8A),
      const Color(0xFF8E6CEF),
    ];
    final paint = Paint();
    for (final piece in pieces) {
      final life = ((t - piece.delay) / (1 - piece.delay)).clamp(0.0, 1.0);
      if (life == 0) continue;
      final y = -20 + life * piece.speed * (size.height + 40);
      final x = (piece.x + math.sin(life * 9 + piece.x * 6) * piece.sway) *
          size.width;
      paint.color = tones[piece.tone].withValues(alpha: (1 - life) * .9 + .1);
      canvas
        ..save()
        ..translate(x, y)
        ..rotate(life * piece.spin);
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              Rect.fromCenter(
                  center: Offset.zero,
                  width: piece.size,
                  height: piece.size * .55),
              const Radius.circular(1.5)),
          paint);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ConfettiPainter old) => old.t != t;
}
