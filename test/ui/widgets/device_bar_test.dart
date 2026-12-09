import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/device_bar.dart';
import 'package:zgo/ui/widgets/pressable.dart';
import 'package:zgo/ui/widgets/section_status.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

/// Device bar contract (design 3.4 / implement 1.4): switchable opens the
/// shared bottom picker and reports the chosen id, read-only has no chevron
/// and no tap, empty shows one muted line.
void main() {
  const choices = [
    ZDeviceChoice(
      id: 'a',
      label: 'Device A',
      statusLabel: 'Connected · ZCode 3.18.2',
      statusTone: Colors.green,
    ),
    ZDeviceChoice(
      id: 'b',
      label: 'Device B',
      statusLabel: 'Offline',
      statusTone: Colors.grey,
    ),
  ];

  Widget wrap(Widget child) => MaterialApp(
        theme: buildDarkTheme(),
        builder: (context, appChild) => CardTheme(
          data: zCardTheme(Theme.of(context).brightness),
          child: UiSettingsProvider(
            settings: UiSettings(),
            child: appChild!,
          ),
        ),
        home: Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: ZSpacing.screen),
              child: child,
            ),
          ),
        ),
      );

  testWidgets('switchable bar opens the picker and reports the chosen id',
      (tester) async {
    final selected = <String>[];
    await tester.pumpWidget(wrap(ZDeviceBar(
      devices: choices,
      selectedId: 'a',
      emptyLabel: 'No devices',
      onChanged: selected.add,
    )));

    await tester.tap(find.text('Device A'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byIcon(ZSymbols.check),
      ),
      findsOneWidget,
      reason: 'the current device carries the check',
    );

    await tester.tap(find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text('Device B'),
    ));
    await tester.pumpAndSettle();
    expect(selected, ['b']);
    expect(find.byType(BottomSheet), findsNothing);
  });

  testWidgets('read-only bar has no chevron and does not open the picker',
      (tester) async {
    await tester.pumpWidget(wrap(const ZDeviceBar(
      devices: choices,
      selectedId: 'a',
      emptyLabel: 'No devices',
    )));

    expect(find.byIcon(ZSymbols.chevron_right), findsNothing);
    final row = tester.widget<ZPressRow>(find.descendant(
      of: find.byType(ZDeviceBar),
      matching: find.byType(ZPressRow),
    ));
    expect(row.onTap, isNull);

    await tester.tap(find.text('Device A'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
  });

  testWidgets('empty device list renders the muted empty label',
      (tester) async {
    await tester.pumpWidget(wrap(const ZDeviceBar(
      devices: [],
      emptyLabel: 'No devices',
    )));

    expect(find.text('No devices'), findsOneWidget);
    expect(find.byType(Card), findsOneWidget);
  });

  testWidgets('bar uses the 60 row, bodyStrong name, 8 dot and 18 chevron',
      (tester) async {
    await tester.pumpWidget(wrap(ZDeviceBar(
      devices: choices,
      selectedId: 'a',
      emptyLabel: 'No devices',
      onChanged: (_) {},
    )));

    expect(tester.getSize(find.byType(ZDeviceBar)).height,
        ZListRow.twoLineHeight);
    expect(tester.widget<Text>(find.text('Device A')).style, ZType.bodyStrong);
    expect(tester.getSize(find.byType(ZStatusDot)), const Size(8, 8));
    expect(tester.widget<Icon>(find.byIcon(ZSymbols.chevron_right)).size, 18);
  });

  testWidgets('picker rows keep the 60 geometry and an 18 check',
      (tester) async {
    await tester.pumpWidget(wrap(ZDeviceBar(
      devices: choices,
      selectedId: 'a',
      emptyLabel: 'No devices',
      onChanged: (_) {},
    )));
    await tester.tap(find.text('Device A'));
    await tester.pumpAndSettle();

    final rows = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(ZPressRow),
    );
    expect(tester.getSize(rows.at(0)).height, ZListRow.twoLineHeight);
    expect(tester.getSize(rows.at(1)).height, ZListRow.twoLineHeight);
    expect(tester.widget<Icon>(find.byIcon(ZSymbols.check)).size,
        ZSettingsRow.trailingIconSize);
  });

  testWidgets('status tone reaches ZStatusDot', (tester) async {
    await tester.pumpWidget(wrap(const ZDeviceBar(
      devices: choices,
      selectedId: 'a',
      emptyLabel: 'No devices',
    )));

    expect(tester.widget<ZStatusDot>(find.byType(ZStatusDot)).color,
        Colors.green);
  });
}
