import 'package:flutter/material.dart';

import '../theme.dart';
import 'pressable.dart';
import 'section_status.dart';
import 'settings_group.dart';
import 'sheet_scaffold.dart';

/// One device row shown by [ZDeviceBar] (bar and picker sheet).
class ZDeviceChoice {
  const ZDeviceChoice({
    required this.id,
    required this.label,
    this.statusLabel,
    this.statusTone,
  });

  final String id;

  /// Already resolved through `deviceDisplayName` by the caller.
  final String label;

  final String? statusLabel;
  final Color? statusTone;
}

/// Device context bar: a card row with the desktop icon, device name, status
/// dot and — when switchable — a chevron that opens the bottom picker.
///
/// The widget owns no outer horizontal margin: page-level bars sit inside
/// [ZPageFrame]'s content padding, section-level bars use the scroll
/// content's page padding; both line up with the group cards below.
/// The caller resolves the device label and handles the selected id change.
class ZDeviceBar extends StatelessWidget {
  const ZDeviceBar({
    super.key,
    required this.devices,
    this.selectedId,
    this.onChanged,
    required this.emptyLabel,
  });

  final List<ZDeviceChoice> devices;
  final String? selectedId;

  /// null = read-only (no chevron, no tap).
  final ValueChanged<String>? onChanged;

  /// Shown when [devices] is empty.
  final String emptyLabel;

  /// Gap between the elements inside a device row (prototype: 8).
  static const double itemGap = 8;

  @override
  Widget build(BuildContext context) {
    if (devices.isEmpty) return _emptyBar(context);
    final current = _currentChoice();
    final switchable = onChanged != null;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: ZPressRow(
        onTap: switchable ? () => _openPicker(context) : null,
        child: ConstrainedBox(
          constraints:
              const BoxConstraints(minHeight: ZListRow.twoLineHeight),
          child: Padding(
            padding: ZListRow.padding,
            child: Row(
              children: [
                ..._leadingAndText(context, current),
                if (switchable) ...[
                  const SizedBox(width: itemGap),
                  ZSettingsRow.tailIcon(context, ZSymbols.chevron_right),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  ZDeviceChoice _currentChoice() {
    for (final choice in devices) {
      if (choice.id == selectedId) return choice;
    }
    return devices.first;
  }

  Widget _emptyBar(BuildContext context) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: ZListRow.singleLineHeight),
        child: Padding(
          padding: ZListRow.padding,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              emptyLabel,
              style: ZType.sub.copyWith(color: ZInk.muted(context)),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openPicker(BuildContext context) async {
    final onChanged = this.onChanged;
    if (onChanged == null) return;
    final currentId = _currentChoice().id;
    await showZSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheetContext) => zSheetScaffold(
        sheetContext,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final choice in devices)
              ZPressRow(
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  onChanged(choice.id);
                },
                child: ConstrainedBox(
                  constraints:
                      const BoxConstraints(minHeight: ZListRow.twoLineHeight),
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: ZSpacing.screen,
                      vertical: ZListRow.padding.top,
                    ),
                    child: Row(
                      children: [
                        ..._leadingAndText(sheetContext, choice),
                        if (choice.id == currentId) ...[
                          const SizedBox(width: itemGap),
                          ExcludeSemantics(
                            child: Icon(
                              ZSymbols.check,
                              size: ZSettingsRow.trailingIconSize,
                              color: ZInk.accent(sheetContext),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Icon slot + name/status column + status dot. Shared by the bar and the
  /// picker rows so both stay on one geometry.
  List<Widget> _leadingAndText(BuildContext context, ZDeviceChoice choice) {
    return [
      SizedBox(
        width: ZSettingsRow.iconSlot,
        height: ZSettingsRow.iconSlot,
        child: Icon(
          ZSymbols.desktop_windows,
          size: ZListRow.leadingIcon,
          color: ZInk.iconNeutral(context),
        ),
      ),
      const SizedBox(width: itemGap),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              choice.label,
              style: ZType.bodyStrong,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            if (choice.statusLabel != null)
              Text(
                choice.statusLabel!,
                style: ZType.caption.copyWith(color: ZInk.muted(context)),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
          ],
        ),
      ),
      const SizedBox(width: itemGap),
      ZStatusDot(color: choice.statusTone ?? ZInk.ghost(context)),
    ];
  }
}
