import 'package:flutter/material.dart';

import '../theme.dart';
import '../ui_settings.dart';

enum _ZSectionStatusKind { loading, failed, empty }

/// In-section async state: fixed-height loading, failed with retry and empty
/// without retry. The three states always carry distinct copy — pages must
/// not collapse `failed || empty` into one branch.
class ZSectionStatus extends StatelessWidget {
  const ZSectionStatus.loading({super.key})
      : _kind = _ZSectionStatusKind.loading,
        message = null,
        onRetry = null;

  const ZSectionStatus.failed({
    super.key,
    required this.message,
    required this.onRetry,
  }) : _kind = _ZSectionStatusKind.failed;

  const ZSectionStatus.empty({super.key, required this.message})
      : _kind = _ZSectionStatusKind.empty,
        onRetry = null;

  final _ZSectionStatusKind _kind;
  final String? message;
  final VoidCallback? onRetry;

  /// Fixed state height: loading is exactly this tall; failed / empty use it
  /// as a minimum so their card never jumps when data arrives.
  static const double height = 72;

  /// Loading indicator box.
  static const double indicatorSize = 18;

  /// Loading indicator stroke width.
  static const double indicatorStrokeWidth = 2;

  @override
  Widget build(BuildContext context) {
    switch (_kind) {
      case _ZSectionStatusKind.loading:
        return SizedBox(
          height: height,
          child: Center(
            child: SizedBox(
              width: indicatorSize,
              height: indicatorSize,
              child: const CircularProgressIndicator(
                strokeWidth: indicatorStrokeWidth,
              ),
            ),
          ),
        );
      case _ZSectionStatusKind.failed:
      case _ZSectionStatusKind.empty:
        return _message(context);
    }
  }

  Widget _message(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: height),
      child: Padding(
        padding: const EdgeInsets.all(ZSpacing.card),
        child: Row(
          children: [
            Expanded(
              child: Text(
                message!,
                style: ZType.sub.copyWith(color: ZInk.faint(context)),
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(width: ZSpacing.card),
              TextButton(
                onPressed: onRetry,
                child: Text(tr(context, 'common.retry')),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Centered full-page empty state: 44 icon, heading title, body hint and one
/// optional primary action.
class ZEmptyState extends StatelessWidget {
  const ZEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.hint,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String? hint;
  final String? actionLabel;
  final VoidCallback? onAction;

  /// Full-page state icon.
  static const double iconSize = 44;

  /// Gap between the icon and the title.
  static const double iconGap = 16;

  /// Gap between the title and the hint.
  static const double hintGap = 8;

  /// Gap between the hint and the action button.
  static const double actionGap = 20;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(ZSpacing.emptyState),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: iconSize, color: ZInk.ghost(context)),
            const SizedBox(height: iconGap),
            Text(
              title,
              textAlign: TextAlign.center,
              style: ZType.heading.copyWith(color: ZInk.solid(context)),
            ),
            if (hint != null) ...[
              const SizedBox(height: hintGap),
              Text(
                hint!,
                textAlign: TextAlign.center,
                style: ZType.body.copyWith(color: ZInk.faint(context)),
              ),
            ],
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: actionGap),
              FilledButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

/// Status dot with the shared diameter [ZListRow.dot]. Decorative only: it
/// never enters the semantics tree.
class ZStatusDot extends StatelessWidget {
  const ZStatusDot({super.key, required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Container(
        width: ZListRow.dot,
        height: ZListRow.dot,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
    );
  }
}
