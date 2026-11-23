import 'package:flutter/material.dart';

import 'theme.dart';

/// Status pill shared by the task list rows and the chat turn footers:
/// translucent background in the phase color + small icon + label.
/// Running phases get a spinner instead of a static icon.
///
/// [solid] matches the mobile list pills: an opaque container paired with a
/// contrasting foreground (2026-11-21: deep green / bright mint for done,
/// the running container pair for running, [ZInk.inset] + [ZInk.soft] for
/// idle and unknown phases; error keeps the danger 15% wash).
class PhasePill extends StatelessWidget {
  final String label;
  final String phase;

  /// Mobile-list style: opaque background, 10px label.
  final bool solid;

  const PhasePill({super.key, required this.label, required this.phase, this.solid = false});

  @override
  Widget build(BuildContext context) {
    final running = phase == 'running' || phase == 'prewarming';
    // Foreground tones go through the ZInk slots so 11px labels stay
    // readable in light mode (the dark-mode-bright constants are washed
    // out on light surfaces). The solid pill pairs are split from these
    // tones (success container / running container / inset idle).
    final (color, icon) = switch (phase) {
      'running' || 'prewarming' =>
          (ZInk.accentBrightText(context), ZSymbols.autorenew),
      'completedSuccess' => (ZInk.successTone(context), ZSymbols.check),
      'error' || 'failed' => (ZInk.dangerTone(context), ZSymbols.error),
      'completedInterrupted' => (
          ZColors.neutral400,
          ZSymbols.remove_circle
        ),
      _ => (ZColors.neutral400, ZSymbols.circle),
    };
    if (solid) {
      final done = phase == 'completedSuccess';
      final failed = phase == 'error' || phase == 'failed';
      final bg = done
          ? ZInk.pillSuccessContainerBg(context)
          : running
              ? ZInk.pillRunningBg(context)
              : failed
                  ? color.withValues(alpha: 0.15)
                  : ZInk.inset(context);
      final fg = done
          ? ZInk.pillSuccessFg(context)
          : running
              ? ZInk.pillRunningFg(context)
              : failed
                  ? color
                  : ZInk.soft(context);
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(ZRadius.pill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (running)
              SizedBox(
                width: 10,
                height: 10,
                child: CircularProgressIndicator(
                  strokeWidth: 1.5,
                  valueColor: AlwaysStoppedAnimation(fg),
                ),
              )
            else
              Icon(icon, size: 10, color: fg),
            const SizedBox(width: 4),
            Text(label,
                style: ZType.caption.copyWith(
                    fontWeight: FontWeight.w500,
                    color: fg,
                )),
          ],
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(ZRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (running)
            SizedBox(
              width: 10,
              height: 10,
              child: CircularProgressIndicator(
                strokeWidth: 1.5,
                valueColor: AlwaysStoppedAnimation(color),
              ),
            )
          else
            Icon(icon, size: 10, color: color),
          const SizedBox(width: 4),
          Text(label,
              style: ZType.caption.copyWith(
                  fontWeight: FontWeight.w500,
                  color: color,
              )),
        ],
      ),
    );
  }
}
