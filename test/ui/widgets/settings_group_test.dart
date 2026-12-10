import 'dart:ui' show CheckedState, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/pressable.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

/// Settings group / row contract (design 3.2 / implement 1.2): one title
/// axis, one trailing right edge, divider count, switch hit semantics and the
/// control-row wrap rule.
void main() {
  const trailingA = Key('trailing-a');
  const trailingB = Key('trailing-b');
  const controlKey = Key('control');
  const cardChildKey = Key('card-child');

  Widget wrap(Widget child, {String locale = 'zh-CN', double textScale = 1.0}) {
    return MaterialApp(
      theme: buildDarkTheme(),
      builder: (context, appChild) => CardTheme(
        data: zCardTheme(Theme.of(context).brightness),
        child: MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: UiSettingsProvider(
            settings: UiSettings()..locale = locale,
            child: appChild!,
          ),
        ),
      ),
      home: Scaffold(body: child),
    );
  }

  void useWidth(WidgetTester tester, double width) {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = Size(width, 800);
    addTearDown(tester.view.reset);
  }

  Widget page(Widget child) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: ZSpacing.screen),
        child: child,
      );

  testWidgets('section label left edge equals the card left edge',
      (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(
      title: 'Appearance',
      children: [ZSettingsRow(title: 'Theme')],
    ))));

    final label = tester.getTopLeft(find.text('Appearance'));
    final card = tester.getTopLeft(find.byType(Card));
    expect(label.dx, card.dx);
  });

  testWidgets('row titles share one dx with and without icons',
      (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsRow(icon: ZSymbols.brightness_2, title: 'With icon'),
      ZSettingsRow(title: 'Without icon'),
      ZSettingsRow(icon: ZSymbols.notifications, title: 'Third'),
    ]))));

    final first = tester.getTopLeft(find.text('With icon')).dx;
    expect(tester.getTopLeft(find.text('Without icon')).dx, first);
    expect(tester.getTopLeft(find.text('Third')).dx, first);
    // Page padding is outside this fixture; the row inset (12) + fixed icon
    // slot (24) + icon gap (12) put every title on the same axis.
    expect(first, tester.getTopLeft(find.byType(Card)).dx + 12 + 24 + 12);
  });

  testWidgets('trailing controls share one right edge at card right - 12',
      (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsRow(
        title: 'One',
        trailing: SizedBox(key: trailingA, width: 40, height: 20),
      ),
      ZSettingsRow(
        title: 'Two',
        trailing: SizedBox(key: trailingB, width: 80, height: 20),
      ),
    ]))));

    final a = tester.getTopRight(find.byKey(trailingA)).dx;
    final b = tester.getTopRight(find.byKey(trailingB)).dx;
    final card = tester.getRect(find.byType(Card));
    expect(a, b);
    expect(a, card.right - ZListRow.padding.left);
  });

  testWidgets('one divider between neighbouring rows', (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsRow(title: 'One'),
      ZSettingsRow(title: 'Two'),
      ZSettingsRow(title: 'Three'),
    ]))));

    expect(find.byType(Divider), findsNWidgets(2));
  });

  testWidgets('a single composite child gets no auto divider', (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      Column(children: [Text('composite')]),]))));

    expect(find.byType(Divider), findsNothing);
  });

  testWidgets('ZSettingsCard uses the fixed 16dp inner padding',
      (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsCard(
      child: SizedBox(key: cardChildKey, width: 10, height: 10),
    ))));

    final card = tester.getRect(find.byType(Card));
    final child = tester.getRect(find.byKey(cardChildKey));
    expect(child.left - card.left, ZSpacing.card);
    expect(child.top - card.top, ZSpacing.card);
  });

  testWidgets('dense rows shrink to the 44 floor; two-line rows keep 60',
      (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsRow(title: 'Dense', dense: true),
    ]))));
    expect(tester.getSize(find.byType(ZSettingsRow)).height,
        ZListRow.singleLineHeight);

    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsRow(title: 'Two', subtitle: 'Line'),
    ]))));
    expect(tester.getSize(find.byType(ZSettingsRow)).height,
        greaterThanOrEqualTo(ZListRow.twoLineHeight));
  });

  testWidgets('rows route their press through ZPressRow', (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsRow(title: 'Row', onTap: _noop),
    ]))));

    expect(
      find.descendant(
        of: find.byType(ZSettingsRow),
        matching: find.byType(ZPressRow),
      ),
      findsOneWidget,
    );
  });

  testWidgets('switch row: tapping the row calls onChanged once',
      (tester) async {
    useWidth(tester, 360);
    final changes = <bool>[];
    await tester.pumpWidget(wrap(page(ZSettingsGroup(children: [
      ZSettingsSwitchRow(
        title: 'Notifications',
        value: false,
        onChanged: changes.add,
      ),
    ]))));

    await tester.tap(find.text('Notifications'));
    await tester.pump();
    expect(changes, [true]);
  });

  testWidgets('switch row: tapping the switch calls onChanged once',
      (tester) async {
    useWidth(tester, 360);
    final changes = <bool>[];
    await tester.pumpWidget(wrap(page(ZSettingsGroup(children: [
      ZSettingsSwitchRow(
        title: 'Notifications',
        value: false,
        onChanged: changes.add,
      ),
    ]))));

    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(changes, [true]);
  });

  testWidgets('switch row exposes one merged, toggled semantics node',
      (tester) async {
    useWidth(tester, 360);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(wrap(page(ZSettingsGroup(children: [
      ZSettingsSwitchRow(
        title: 'Notifications',
        value: true,
        onChanged: (_) {},
      ),
    ]))));

    final node = tester.getSemantics(find.text('Notifications'));
    final data = node.getSemanticsData();
    expect(data.label, 'Notifications');
    expect(data.flagsCollection.isToggled, Tristate.isTrue);
    expect(data.hasAction(SemanticsAction.tap), isTrue);

    // The label appears on exactly one exposed node: row and switch are
    // merged. Merged descendants stay in the debug tree but are not
    // reachable by a screen reader, so they are skipped here.
    var labelled = 0;
    final root =
        tester.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!;
    void walk(SemanticsNode current) {
      if (!current.isMergedIntoParent &&
          current.getSemanticsData().label.contains('Notifications')) {
        labelled++;
      }
      current.visitChildren((child) {
        walk(child);
        return true;
      });
    }

    walk(root);
    expect(labelled, 1);
    semantics.dispose();
  });

  testWidgets('switch row without onChanged is not tappable and disables '
      'the switch', (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsSwitchRow(title: 'Notifications', value: true),
    ]))));

    final row = tester.widget<ZPressRow>(find.descendant(
      of: find.byType(ZSettingsSwitchRow),
      matching: find.byType(ZPressRow),
    ));
    expect(row.onTap, isNull);
    final toggle = tester.widget<Switch>(find.byType(Switch));
    expect(toggle.onChanged, isNull);
    expect(toggle.value, isTrue);

    await tester.tap(find.text('Notifications'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('radio row: tapping the row calls its onChanged once',
      (tester) async {
    useWidth(tester, 360);
    final rowChanges = <String>[];
    final groupChanges = <String?>[];
    await tester.pumpWidget(wrap(page(RadioGroup<String>(
      groupValue: 'a',
      onChanged: groupChanges.add,
      child: ZSettingsGroup(children: [
        ZSettingsRadioRow<String>(
          value: 'a',
          title: 'Option A',
          onChanged: rowChanges.add,
        ),
        ZSettingsRadioRow<String>(
          value: 'b',
          title: 'Option B',
          onChanged: rowChanges.add,
        ),
      ]),
    ))));

    await tester.tap(find.text('Option B'));
    await tester.pump();
    expect(rowChanges, ['b']);
    expect(groupChanges, isEmpty);
  });

  testWidgets('radio row: tapping an already selected row is a no-op',
      (tester) async {
    useWidth(tester, 360);
    final rowChanges = <String>[];
    final groupChanges = <String?>[];
    await tester.pumpWidget(wrap(page(RadioGroup<String>(
      groupValue: 'a',
      onChanged: groupChanges.add,
      child: ZSettingsGroup(children: [
        ZSettingsRadioRow<String>(
          value: 'a',
          title: 'Option A',
          onChanged: rowChanges.add,
        ),
        ZSettingsRadioRow<String>(
          value: 'b',
          title: 'Option B',
          onChanged: rowChanges.add,
        ),
      ]),
    ))));

    await tester.tap(find.text('Option A'));
    await tester.pump();
    expect(rowChanges, isEmpty);
    expect(groupChanges, isEmpty);
  });

  testWidgets('radio row: semantics tap fires the row callback once',
      (tester) async {
    useWidth(tester, 360);
    final semantics = tester.ensureSemantics();
    final rowChanges = <String>[];
    final groupChanges = <String?>[];
    await tester.pumpWidget(wrap(page(RadioGroup<String>(
      groupValue: 'a',
      onChanged: groupChanges.add,
      child: ZSettingsGroup(children: [
        ZSettingsRadioRow<String>(
          value: 'a',
          title: 'Option A',
          onChanged: rowChanges.add,
        ),
        ZSettingsRadioRow<String>(
          value: 'b',
          title: 'Option B',
          onChanged: rowChanges.add,
        ),
      ]),
    ))));

    tester.semantics.tap(find.semantics.byLabel('Option B'));
    await tester.pump();
    expect(rowChanges, ['b']);
    expect(groupChanges, isEmpty);
    semantics.dispose();
  });

  testWidgets('radio row asserts without a RadioGroup ancestor',
      (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(Center(
      child: ZSettingsRadioRow<String>(
        value: 'a',
        title: 'Option A',
        onChanged: (_) {},
      ),
    ))));

    final error = tester.takeException();
    // Debug-mode asserts surface as AssertionError in widget tests.
    expect(error, isA<AssertionError>());
    expect(
      '$error',
      contains('ZSettingsRadioRow must sit under a RadioGroup<T>'),
    );
  });

  testWidgets('radio row: tapping the radio calls the group onChanged once',
      (tester) async {
    useWidth(tester, 360);
    final rowChanges = <String>[];
    final groupChanges = <String?>[];
    await tester.pumpWidget(wrap(page(RadioGroup<String>(
      groupValue: 'a',
      onChanged: groupChanges.add,
      child: ZSettingsGroup(children: [
        ZSettingsRadioRow<String>(
          value: 'a',
          title: 'Option A',
          onChanged: rowChanges.add,
        ),
        ZSettingsRadioRow<String>(
          value: 'b',
          title: 'Option B',
          onChanged: rowChanges.add,
        ),
      ]),
    ))));

    await tester.tap(find.byType(Radio<String>).last);
    await tester.pump();
    expect(groupChanges, ['b']);
    expect(rowChanges, isEmpty);
  });

  testWidgets('radio row exposes one merged, checked semantics node',
      (tester) async {
    useWidth(tester, 360);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(wrap(page(RadioGroup<String>(
      groupValue: 'a',
      onChanged: (_) {},
      child: ZSettingsGroup(children: [
        ZSettingsRadioRow<String>(
          value: 'a',
          title: 'Option A',
          onChanged: (_) {},
        ),
        ZSettingsRadioRow<String>(
          value: 'b',
          title: 'Option B',
          onChanged: (_) {},
        ),
      ]),
    ))));

    final node = tester.getSemantics(find.text('Option A'));
    final data = node.getSemanticsData();
    expect(data.label, 'Option A');
    expect(data.flagsCollection.isChecked, CheckedState.isTrue);
    expect(data.flagsCollection.isInMutuallyExclusiveGroup, isTrue);
    expect(data.hasAction(SemanticsAction.tap), isTrue);

    // Row label + radio merge into one exposed node; the unselected sibling
    // is its own node with checked=false.
    var labelled = 0;
    final root =
        tester.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!;
    void walk(SemanticsNode current) {
      if (!current.isMergedIntoParent &&
          current.getSemanticsData().label.contains('Option A')) {
        labelled++;
      }
      current.visitChildren((child) {
        walk(child);
        return true;
      });
    }

    walk(root);
    expect(labelled, 1);
    expect(
      tester.getSemantics(find.text('Option B')).getSemanticsData()
          .flagsCollection
          .isChecked,
      CheckedState.isFalse,
    );
    semantics.dispose();
  });

  testWidgets('footer renders below the subtitle in caption / faint',
      (tester) async {
    useWidth(tester, 360);
    late Color faint;
    await tester.pumpWidget(wrap(page(ZSettingsGroup(children: [
      Builder(builder: (context) {
        faint = ZInk.faint(context);
        return const ZSettingsRow(
          title: 'Keep alive',
          subtitle: 'Keeps the link up',
          footer: Text('Service running'),
        );
      }),
    ]))));

    final subtitle = tester.getRect(find.text('Keeps the link up'));
    final footer = tester.getRect(find.text('Service running'));
    expect(footer.top, greaterThanOrEqualTo(subtitle.bottom));
    final style = tester
        .widget<DefaultTextStyle>(find
            .ancestor(
              of: find.text('Service running'),
              matching: find.byType(DefaultTextStyle),
            )
            .first)
        .style;
    expect(style.fontSize, ZType.caption.fontSize);
    expect(style.color, faint);
  });

  testWidgets('radio row passes its footer through below the subtitle',
      (tester) async {
    useWidth(tester, 360);
    late Color faint;
    const footerCopy = 'First explanation line\nSecond explanation line';
    await tester.pumpWidget(wrap(page(RadioGroup<String>(
      groupValue: 'a',
      onChanged: (_) {},
      child: ZSettingsGroup(children: [
        Builder(builder: (context) {
          faint = ZInk.faint(context);
          return ZSettingsRadioRow<String>(
            value: 'a',
            title: 'Option A',
            subtitle: 'Short hint',
            footer: const Text(footerCopy),
            onChanged: (_) {},
          );
        }),
      ]),
    ))));

    final subtitle = tester.getRect(find.text('Short hint'));
    final footer = tester.getRect(find.text(footerCopy));
    expect(footer.top, greaterThanOrEqualTo(subtitle.bottom));
    expect(footer.height, greaterThan(subtitle.height),
        reason: 'two footer lines render in full');
    final paragraph =
        tester.renderObject<RenderParagraph>(find.text(footerCopy));
    expect(paragraph.text.style?.fontSize, ZType.caption.fontSize);
    expect(paragraph.text.style?.color, faint);
  });

  testWidgets('radio row without a footer keeps the subtitle-only layout',
      (tester) async {
    useWidth(tester, 360);
    Widget group({Widget? footer}) => RadioGroup<String>(
          groupValue: 'a',
          onChanged: (_) {},
          child: ZSettingsGroup(children: [
            ZSettingsRadioRow<String>(
              value: 'a',
              title: 'Option A',
              subtitle: 'Short hint',
              footer: footer,
              onChanged: (_) {},
            ),
          ]),
        );

    await tester.pumpWidget(wrap(page(group())));
    final without = tester.getSize(find.byType(ZSettingsRadioRow<String>)).height;

    await tester.pumpWidget(wrap(page(group(footer: const Text('Extra')))));
    final withFooter =
        tester.getSize(find.byType(ZSettingsRadioRow<String>)).height;
    expect(withFooter, greaterThan(without),
        reason: 'the footer adds height only when supplied');
    expect(find.text('Extra'), findsOneWidget);
  });

  testWidgets('tailIcon is 18, faint and excluded from semantics',
      (tester) async {
    useWidth(tester, 360);
    late Color faint;
    await tester.pumpWidget(wrap(page(ZSettingsGroup(children: [
      Builder(builder: (context) {
        faint = ZInk.faint(context);
        return ZSettingsRow(
          title: 'About',
          trailing: ZSettingsRow.tailIcon(context, ZSymbols.chevron_right),
        );
      }),
    ]))));

    final icon = tester.widget<Icon>(find.byIcon(ZSymbols.chevron_right));
    expect(icon.size, 18);
    expect(icon.color, faint);
    expect(
      find.ancestor(
        of: find.byIcon(ZSymbols.chevron_right),
        matching: find.byType(ExcludeSemantics),
      ),
      findsOneWidget,
    );
  });

  testWidgets('control row wraps below a 300-wide row', (tester) async {
    useWidth(tester, 300);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsControlRow(
        title: 'Low quota threshold',
        control: SizedBox(key: controlKey, height: 20),
      ),
    ]))));

    expect(tester.takeException(), isNull);
    final title = tester.getRect(find.text('Low quota threshold'));
    final control = tester.getRect(find.byKey(controlKey));
    expect(control.top, greaterThan(title.bottom),
        reason: 'the control moved to its own line');
    expect(control.width, greaterThan(200),
        reason: 'wrapped control occupies the row width');
  });

  testWidgets('control row wraps at 1.3 text scale even when wide',
      (tester) async {
    useWidth(tester, 400);
    await tester.pumpWidget(wrap(
      page(const ZSettingsGroup(children: [
        ZSettingsControlRow(
          title: 'Low quota threshold',
          control: SizedBox(key: controlKey, height: 20),
        ),
      ])),
      textScale: 1.3,
    ));

    expect(tester.takeException(), isNull);
    final title = tester.getRect(find.text('Low quota threshold'));
    final control = tester.getRect(find.byKey(controlKey));
    expect(control.top, greaterThan(title.bottom));
  });

  testWidgets('control row keeps one line above the thresholds',
      (tester) async {
    useWidth(tester, 400);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsControlRow(
        title: 'Theme',
        control: SizedBox(key: controlKey, width: 120, height: 20),
      ),
    ]))));

    expect(tester.takeException(), isNull);
    final title = tester.getRect(find.text('Theme'));
    final control = tester.getRect(find.byKey(controlKey));
    expect(control.top, lessThan(title.bottom),
        reason: 'control stays on the title line');
    expect(control.left, greaterThan(title.right));
  });

  testWidgets('wrapWidth 360 row wraps at 304 inner and stays inline at 361',
      (tester) async {
    // 360dp phone: card 328 - row padding 24 = 304 inner.
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsControlRow(
        icon: ZSymbols.brightness_2,
        title: 'Theme',
        wrapWidth: 360,
        control: SizedBox(key: controlKey, width: 241, height: 20),
      ),
    ]))));

    expect(tester.takeException(), isNull);
    final title = tester.getRect(find.text('Theme'));
    final control = tester.getRect(find.byKey(controlKey));
    expect(control.top, greaterThan(title.bottom),
        reason: 'a 360 wrapWidth row wraps at 304 inner width');
    expect(control.width, 304, reason: 'the wrapped control spans the row');

    // 393dp phone: card 361, row inner 337 (still wrapping); 417dp leaves
    // 361 inner and stays inline at 1.0 and 1.1 text scale.
    useWidth(tester, 417);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsControlRow(
        icon: ZSymbols.brightness_2,
        title: 'Theme',
        wrapWidth: 360,
        control: SizedBox(key: controlKey, width: 241, height: 20),
      ),
    ]))));

    expect(tester.takeException(), isNull);
    final inlineTitle = tester.getRect(find.text('Theme'));
    final inlineControl = tester.getRect(find.byKey(controlKey));
    expect(inlineControl.top, lessThan(inlineTitle.bottom),
        reason: '361 inner width clears the 360 threshold');
    expect(inlineControl.width, 241,
        reason: 'the inline control keeps its natural width — no cap');
  });

  testWidgets('default wrap threshold is 300', (tester) async {
    expect(ZSettingsControlRow.defaultWrapWidth, 300);
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsControlRow(
        title: 'Theme',
        control: SizedBox(key: controlKey, width: 120, height: 20),
      ),
    ]))));

    final title = tester.getRect(find.text('Theme'));
    final control = tester.getRect(find.byKey(controlKey));
    expect(control.top, lessThan(title.bottom),
        reason: '304 inner width clears the default 300 threshold');
  });

  testWidgets('wrapped three-segment button spans the row, equal segments, '
      'single-line labels', (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(ZSettingsGroup(children: [
      ZSettingsControlRow(
        title: 'Theme',
        wrapWidth: 360,
        control: SegmentedButton<int>(
          segments: const [
            ButtonSegment(value: 0, label: Text('深色')),
            ButtonSegment(value: 1, label: Text('浅色')),
            ButtonSegment(value: 2, label: Text('跟随系统')),
          ],
          selected: const {0},
          onSelectionChanged: (_) {},
          showSelectedIcon: false,
        ),
      ),
    ]))));

    expect(tester.takeException(), isNull);
    final segmented = find.byType(SegmentedButton<int>);
    expect(tester.getSize(segmented).width, 304,
        reason: 'the wrapped control takes the whole row width');

    final buttons = find.descendant(
      of: segmented,
      matching: find.byType(TextButton),
    );
    expect(buttons, findsNWidgets(3));
    final widths = [for (var i = 0; i < 3; i++) tester.getSize(buttons.at(i)).width];
    expect(widths.first, closeTo(304 / 3, 0.5));
    expect(widths[1], closeTo(widths.first, 0.5));
    expect(widths[2], closeTo(widths.first, 0.5));

    for (final label in ['深色', '浅色', '跟随系统']) {
      final paragraph =
          tester.renderObject<RenderParagraph>(find.text(label));
      expect(paragraph.size.height,
          lessThanOrEqualTo(paragraph.getMinIntrinsicHeight(double.infinity) + 0.5),
          reason: '"$label" must not fold onto a second line');
    }
  });

  testWidgets('a non-tappable row keeps its own semantics node',
      (tester) async {
    useWidth(tester, 360);
    final semantics = tester.ensureSemantics();
    var taps = 0;
    await tester.pumpWidget(wrap(page(ZSettingsGroup(children: [
      ZSettingsRow(title: 'Guide', onTap: () => taps++),
      const ZSettingsRow(title: 'Threshold'),
    ]))));

    final guide = tester.getSemantics(find.text('Guide'));
    final threshold = tester.getSemantics(find.text('Threshold'));
    expect(guide.id, isNot(threshold.id),
        reason: 'each row owns a separate semantics node');
    expect(guide.getSemanticsData().label, 'Guide');
    expect(threshold.getSemanticsData().label, 'Threshold');
    expect(guide.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    expect(threshold.getSemanticsData().hasAction(SemanticsAction.tap),
        isFalse);

    tester.semantics.tap(find.semantics.byLabel('Guide'));
    await tester.pump();
    expect(taps, 1,
        reason: 'the semantics tap only reaches the tappable row');
    semantics.dispose();
  });

  testWidgets('a control row keeps its own node without a tap action',
      (tester) async {
    useWidth(tester, 360);
    final semantics = tester.ensureSemantics();
    var taps = 0;
    await tester.pumpWidget(wrap(page(ZSettingsGroup(children: [
      ZSettingsRow(title: 'Guide', onTap: () => taps++),
      ZSettingsControlRow(
        title: 'Threshold',
        control: SizedBox(key: controlKey, width: 120, height: 20),
      ),
    ]))));

    final guide = tester.getSemantics(find.text('Guide'));
    final thresholdNodes = find.semantics.byLabel('Threshold').evaluate();
    expect(thresholdNodes, hasLength(1),
        reason: 'the control row label owns an exact node of its own');
    final threshold = thresholdNodes.single;
    expect(threshold.id, isNot(guide.id),
        reason: 'the control row owns a separate semantics node');
    expect(threshold.rect.height,
        closeTo(tester.getSize(find.byType(ZSettingsControlRow)).height, 0.5),
        reason: 'the node is the row, not the surrounding card');
    expect(threshold.getSemanticsData().hasAction(SemanticsAction.tap),
        isFalse);

    tester.semantics.tap(find.semantics.byLabel('Guide'));
    await tester.pump();
    expect(taps, 1);
    semantics.dispose();
  });

  testWidgets('section label trailing note is capped at 46% of the row',
      (tester) async {
    useWidth(tester, 360);
    const trailingKey = Key('label-trailing');
    await tester.pumpWidget(wrap(page(const ZSectionLabel(
      text: 'Local schedules',
      trailing: SizedBox(key: trailingKey, width: 500, height: 10),
    ))));

    final rowWidth = 360 - 2 * ZSpacing.screen;
    final trailing = tester.getSize(find.byKey(trailingKey));
    expect(trailing.width, lessThanOrEqualTo(rowWidth * 0.46 + 0.01));
  });

  testWidgets('section label keeps the label intact and caps the note at 46%',
      (tester) async {
    useWidth(tester, 360);
    const label = '本地定时发送';
    const note = '消息会在本机离线时仍按时发送到已连接的桌面端';
    await tester.pumpWidget(wrap(page(const ZSectionLabel(
      text: label,
      trailing: Text(note),
    ))));

    final labelParagraph =
        tester.renderObject<RenderParagraph>(find.text(label));
    expect(labelParagraph.didExceedMaxLines, isFalse,
        reason: 'the label keeps its single line intact');
    final noteParagraph = tester.renderObject<RenderParagraph>(find.text(note));
    expect(noteParagraph.maxLines, 1);
    final rowWidth = 360 - 2 * ZSpacing.screen;
    expect(tester.getSize(find.text(note)).width,
        lessThanOrEqualTo(rowWidth * 0.46 + 0.01));
  });

  testWidgets('a group without a title renders only its card',
      (tester) async {
    useWidth(tester, 360);
    await tester.pumpWidget(wrap(page(const ZSettingsGroup(children: [
      ZSettingsRow(title: 'Standalone'),
    ]))));

    expect(find.byType(ZSectionLabel), findsNothing);
    expect(find.byType(Card), findsOneWidget);
  });
}

void _noop() {}
