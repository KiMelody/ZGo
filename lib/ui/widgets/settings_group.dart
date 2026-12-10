import 'package:flutter/material.dart';

import '../theme.dart';
import 'pressable.dart';

/// Group label outside a card: 13 / w600 / muted, 20 above and 8 below.
///
/// The top gap is also the whole rhythm between groups: a preceding card
/// bottom + 20 reads as one step, so pages must not add another `SizedBox`.
class ZSectionLabel extends StatelessWidget {
  const ZSectionLabel({super.key, required this.text, this.trailing});

  final String text;

  /// Right-side note (hooks global state, schedule hint…).
  final Widget? trailing;

  /// Gap above the label; doubles as the inter-group rhythm.
  static const double topGap = 20;

  /// Gap between the label and its card.
  static const double bottomGap = 8;

  /// The trailing note may take at most 46% of the row so the label keeps
  /// priority. It renders as one-line caption/faint text unless the caller
  /// supplies an explicit style.
  static const double trailingMaxWidthFactor = 0.46;

  /// Gap between the label and the trailing note.
  static const double trailingGap = 8;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: topGap, bottom: bottomGap),
      child: LayoutBuilder(
        builder: (context, constraints) => Row(
          children: [
            Expanded(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ZType.sub.copyWith(
                  fontWeight: FontWeight.w600,
                  color: ZInk.muted(context),
                ),
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: trailingGap),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.maxWidth * trailingMaxWidthFactor,
                ),
                child: DefaultTextStyle(
                  style: ZType.caption.copyWith(color: ZInk.faint(context)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  child: trailing!,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// A labeled group: optional [ZSectionLabel] above one card whose children
/// are the rows, with the theme divider between them.
class ZSettingsGroup extends StatelessWidget {
  const ZSettingsGroup({super.key, this.title, required this.children});

  /// Group label; null renders only the card (independent group).
  final String? title;

  /// Rows. Composite content that owns its own dividers (sortable lists)
  /// should be the single child so the group inserts none.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null) ZSectionLabel(text: title!),
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i != 0) const Divider(height: 1),
                children[i],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// A card with fixed 16dp inner padding for form fields, charts or embedded
/// content (the row list uses [ZSettingsGroup] instead).
class ZSettingsCard extends StatelessWidget {
  const ZSettingsCard({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(ZSpacing.card),
        child: child,
      ),
    );
  }
}

/// One settings row: fixed leading icon slot, title/subtitle/footer column
/// and an optional trailing widget.
class ZSettingsRow extends StatelessWidget {
  const ZSettingsRow({
    super.key,
    this.icon,
    required this.title,
    this.subtitle,
    this.footer,
    this.trailing,
    this.onTap,
    this.dense = false,
    this.iconColor,
  });

  final IconData? icon;
  final String title;
  final String? subtitle;

  /// Multi-line status (keep-alive state, OEM hint); caption / faint unless
  /// the caller supplies its own style.
  final Widget? footer;

  final Widget? trailing;
  final VoidCallback? onTap;
  final bool dense;
  final Color? iconColor;

  /// Fixed leading icon slot; every row keeps it (even without an icon) so
  /// titles in one group stay on the same axis.
  static const double iconSlot = 24;

  /// Tail affordance size (chevron, open-in-new, status icon…).
  static const double trailingIconSize = 18;

  /// Gap between the icon slot and the title column.
  static const double iconGap = 12;

  /// Gap between the title column and the trailing widget.
  static const double trailingGap = 8;

  /// Dense rows only shrink the vertical padding to 8 (design 2.3); the
  /// title stays 14.
  static const double denseVerticalPadding = 8;

  /// Tail icon for navigation / external-link rows: [trailingIconSize],
  /// [ZInk.faint] and hidden from screen readers. Rows do not grow a
  /// construction parameter for it.
  static Widget tailIcon(BuildContext context, IconData icon) {
    return ExcludeSemantics(
      child: Icon(
        icon,
        size: trailingIconSize,
        color: ZInk.faint(context),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final twoLine = subtitle != null || footer != null;
    final minHeight = dense
        ? ZListRow.singleLineHeight
        : (twoLine ? ZListRow.twoLineHeight : ZListRow.singleLineHeight);
    // Semantics container: a non-tappable row in a card must keep its own
    // screen-reader node instead of being absorbed by a neighbouring
    // tappable row (design 3.2).
    return Semantics(
      container: true,
      child: ZPressRow(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: minHeight),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: ZListRow.padding.left,
              vertical: dense ? denseVerticalPadding : ZListRow.padding.top,
            ),
            child: Row(
              children: [
                _rowIconSlot(context, icon, color: iconColor),
                const SizedBox(width: iconGap),
                Expanded(
                  child: _rowTitleColumn(
                    context,
                    title: title,
                    subtitle: subtitle,
                    footer: footer,
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: trailingGap),
                  trailing!,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Fixed leading icon slot shared by the row widgets: every row keeps it
/// (even without an icon) so titles in one group stay on the same axis.
Widget _rowIconSlot(BuildContext context, IconData? icon, {Color? color}) {
  return SizedBox(
    width: ZSettingsRow.iconSlot,
    height: ZSettingsRow.iconSlot,
    child: icon == null
        ? null
        : Icon(
            icon,
            size: ZListRow.leadingIcon,
            color: color ?? ZInk.iconNeutral(context),
          ),
  );
}

/// Title / subtitle / footer column shared by the row widgets.
Widget _rowTitleColumn(
  BuildContext context, {
  required String title,
  String? subtitle,
  Widget? footer,
}) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        title,
        style: ZType.body,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      if (subtitle != null)
        Text(
          subtitle,
          style: ZType.sub.copyWith(color: ZInk.muted(context)),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      if (footer != null)
        Padding(
          padding: const EdgeInsets.only(top: ZListRow.gap),
          child: DefaultTextStyle(
            style: ZType.caption.copyWith(color: ZInk.faint(context)),
            child: footer,
          ),
        ),
    ],
  );
}

/// Switch row: the whole row and the switch share one callback and one
/// merged semantics node (toggled state), matching `SwitchListTile`'s
/// screen-reader shape.
class ZSettingsSwitchRow extends StatelessWidget {
  const ZSettingsSwitchRow({
    super.key,
    this.icon,
    required this.title,
    this.subtitle,
    this.footer,
    required this.value,
    this.onChanged,
    this.dense = false,
  });

  final IconData? icon;
  final String title;
  final String? subtitle;
  final Widget? footer;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    return MergeSemantics(
      child: ZSettingsRow(
        icon: icon,
        title: title,
        subtitle: subtitle,
        footer: footer,
        dense: dense,
        trailing: Switch(value: value, onChanged: onChanged),
        onTap: onChanged == null ? null : () => onChanged!(!value),
      ),
    );
  }
}

/// Radio row: the whole row and the trailing [Radio] merge into one
/// screen-reader node (checked + inMutuallyExclusiveGroup), matching the
/// switch row's shape.
///
/// Must sit under a `RadioGroup<T>`: the [Radio] gets only its [value], and
/// the group supplies the selection and the change callback. Tapping the row
/// calls [onChanged]; tapping the radio itself goes through the group, so
/// pages pass the same callback to both. The build asserts the ancestor
/// group exists; detached, the row is not tappable. Tapping an already
/// selected row is a no-op, matching the radio (only value changes fire).
class ZSettingsRadioRow<T> extends StatelessWidget {
  const ZSettingsRadioRow({
    super.key,
    this.icon,
    required this.value,
    required this.title,
    this.subtitle,
    this.footer,
    required this.onChanged,
    this.dense = false,
  });

  final IconData? icon;

  /// The value this row represents; selection state comes from the
  /// ancestor `RadioGroup<T>`.
  final T value;

  final String title;
  final String? subtitle;

  /// Multi-line copy below the subtitle (option explanations); same caption
  /// / faint treatment as [ZSettingsRow.footer].
  final Widget? footer;

  final ValueChanged<T> onChanged;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final group = RadioGroup.maybeOf<T>(context);
    assert(group != null, 'ZSettingsRadioRow must sit under a RadioGroup<T>');
    return MergeSemantics(
      child: ZSettingsRow(
        icon: icon,
        title: title,
        subtitle: subtitle,
        footer: footer,
        dense: dense,
        trailing: Radio<T>(value: value),
        onTap: group == null
            ? null
            : () {
                // Selected rows keep their press feedback and tap semantics
                // but do not re-fire: RadioGroup only reports value changes.
                if (group.groupValue != value) onChanged(value);
              },
      ),
    );
  }
}

/// Title/subtitle on the left, one control on the right. Wraps to an
/// icon+title line with the control on its own full-width line when the row
/// is narrower than [wrapWidth] or the scaled 14sp title exceeds
/// [wrapTextScaleThreshold].
///
/// The inline control gets no width cap: Material's segmented button sizes
/// every segment to the widest one, so capping only folds its labels onto a
/// second line instead of shrinking the control. Rows with a three-segment
/// control pass `wrapWidth: 360` (design 2.4).
class ZSettingsControlRow extends StatelessWidget {
  const ZSettingsControlRow({
    super.key,
    this.icon,
    required this.title,
    this.subtitle,
    required this.control,
    this.wrapWidth = defaultWrapWidth,
    this.dense = false,
  });

  final IconData? icon;
  final String title;
  final String? subtitle;
  final Widget control;

  /// Below this row width the control wraps to its own line; defaults to
  /// [defaultWrapWidth]. Three-segment rows pass 360.
  final double wrapWidth;

  final bool dense;

  /// Width callers give a slider control.
  static const double sliderWidth = 120;

  /// Default wrap threshold; three-segment rows pass 360.
  static const double defaultWrapWidth = 300;

  /// Wrap when the scaled 14sp title is taller than this.
  static const double wrapTextScaleThreshold = 16;

  /// Gap between the icon+title line and the wrapped control.
  static const double wrappedControlGap = 8;

  @override
  Widget build(BuildContext context) {
    final minHeight = dense
        ? ZListRow.singleLineHeight
        : (subtitle != null
            ? ZListRow.twoLineHeight
            : ZListRow.singleLineHeight);
    // Same container contract as ZSettingsRow: the row owns its node.
    return Semantics(
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: ZListRow.padding.left,
            vertical:
                dense ? ZSettingsRow.denseVerticalPadding : ZListRow.padding.top,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wrap = constraints.maxWidth < wrapWidth ||
                  MediaQuery.textScalerOf(context)
                          .scale(ZType.body.fontSize!) >
                      wrapTextScaleThreshold;
              final slot = _rowIconSlot(context, icon);
              final titleBlock =
                  _rowTitleColumn(context, title: title, subtitle: subtitle);
              if (wrap) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        slot,
                        const SizedBox(width: ZSettingsRow.iconGap),
                        Expanded(child: titleBlock),
                      ],
                    ),
                    const SizedBox(height: wrappedControlGap),
                    control,
                  ],
                );
              }
              return Row(
                children: [
                  slot,
                  const SizedBox(width: ZSettingsRow.iconGap),
                  Expanded(child: titleBlock),
                  const SizedBox(width: ZSettingsRow.trailingGap),
                  control,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
