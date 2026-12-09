import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/widgets/page_frame.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

/// Page frame contract (design 3.1 / implement 1.1): 848 content cap,
/// symmetric page margins, bottom gesture-bar inset, top safe area only when
/// there is no AppBar, a header slot outside the page padding and a
/// page-level device bar aligned with the group cards below.
void main() {
  const contentKey = Key('page-frame-content');
  const headerKey = Key('page-frame-header');
  const deviceBarKey = Key('page-frame-device-bar');
  const descriptionKey = Key('page-frame-description');

  Widget wrap(Widget child) => MaterialApp(
        theme: buildDarkTheme(),
        builder: (context, child) => CardTheme(
          data: zCardTheme(Theme.of(context).brightness),
          child: child!,
        ),
        home: child,
      );

  void useSurface(WidgetTester tester, Size size) {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
  }

  testWidgets('1000px: content column is 848 wide and horizontally centered',
      (tester) async {
    useSurface(tester, const Size(1000, 800));
    await tester.pumpWidget(wrap(const ZPageFrame(
      child: SizedBox.expand(key: contentKey),
    )));

    final rect = tester.getRect(find.byKey(contentKey));
    // 848 cap minus the frame's 16+16 page padding.
    expect(rect.width, lessThanOrEqualTo(zContentMaxWidth));
    expect(rect.width, 848 - 2 * ZSpacing.screen);
    expect(rect.left, closeTo(1000 - rect.right, 0.01),
        reason: 'left and right outer margins stay symmetric');
    expect(rect.left, closeTo(92, 0.01));
  });

  testWidgets('left safe-area inset is added exactly once', (tester) async {
    useSurface(tester, const Size(800, 800));
    tester.view.padding = const FakeViewPadding(left: 40);
    await tester.pumpWidget(wrap(const ZPageFrame(
      child: SizedBox.expand(key: contentKey),
    )));

    final rect = tester.getRect(find.byKey(contentKey));
    expect(rect.left, 40 + ZSpacing.screen);
    expect(rect.right, 800 - ZSpacing.screen);
  });

  testWidgets('with both horizontal insets each side is added exactly once',
      (tester) async {
    useSurface(tester, const Size(800, 800));
    tester.view.padding = const FakeViewPadding(left: 40, right: 30);
    await tester.pumpWidget(wrap(const ZPageFrame(
      child: SizedBox.expand(key: contentKey),
    )));

    final rect = tester.getRect(find.byKey(contentKey));
    expect(rect.left, 40 + ZSpacing.screen);
    expect(rect.right, 800 - 30 - ZSpacing.screen);
  });

  testWidgets('the deviceBar slot also counts each horizontal inset once',
      (tester) async {
    useSurface(tester, const Size(800, 800));
    tester.view.padding = const FakeViewPadding(left: 40, right: 30);
    await tester.pumpWidget(wrap(const ZPageFrame(
      deviceBar: SizedBox(key: deviceBarKey, height: 60),
      child: SizedBox.expand(key: contentKey),
    )));

    final bar = tester.getRect(find.byKey(deviceBarKey));
    expect(bar.left, 40 + ZSpacing.screen);
    expect(bar.right, 800 - 30 - ZSpacing.screen);
  });

  testWidgets('bottom padding adds MediaQuery.padding.bottom', (tester) async {
    useSurface(tester, const Size(800, 800));
    tester.view.padding = const FakeViewPadding(bottom: 34);
    await tester.pumpWidget(wrap(const ZPageFrame(
      child: SizedBox.expand(key: contentKey),
    )));

    final rect = tester.getRect(find.byKey(contentKey));
    expect(rect.bottom, 800 - 24 - 34,
        reason: '24 fixed bottom + 34 gesture-bar inset');
    expect(rect.top, 8, reason: 'content top padding');
  });

  testWidgets('with a FAB the fixed bottom padding is 96 + inset',
      (tester) async {
    useSurface(tester, const Size(800, 800));
    tester.view.padding = const FakeViewPadding(bottom: 34);
    await tester.pumpWidget(wrap(ZPageFrame(
      floatingActionButton: FloatingActionButton(
        onPressed: () {},
        child: const Icon(ZSymbols.add),
      ),
      child: const SizedBox.expand(key: contentKey),
    )));

    final rect = tester.getRect(find.byKey(contentKey));
    expect(rect.bottom, 800 - 96 - 34);
  });

  testWidgets('no AppBar: the top safe area is applied', (tester) async {
    useSurface(tester, const Size(800, 800));
    tester.view.padding = const FakeViewPadding(top: 24);
    await tester.pumpWidget(wrap(const ZPageFrame(
      child: SizedBox.expand(key: contentKey),
    )));

    final rect = tester.getRect(find.byKey(contentKey));
    expect(rect.top, 24 + 8, reason: 'status-bar inset + content top padding');
    expect(tester.widget<SafeArea>(find.byType(SafeArea)).top, isTrue);
  });

  testWidgets('with an AppBar the frame leaves the top safe area to it',
      (tester) async {
    useSurface(tester, const Size(800, 800));
    tester.view.padding = const FakeViewPadding(top: 24);
    await tester.pumpWidget(wrap(ZPageFrame(
      appBar: AppBar(title: const Text('Title')),
      child: const SizedBox.expand(key: contentKey),
    )));

    final appBar = tester.getRect(find.byType(AppBar));
    final content = tester.getRect(find.byKey(contentKey));
    expect(content.top, appBar.bottom + 8,
        reason: 'the frame must not add the top inset a second time');
  });

  testWidgets('header slot sits outside the page horizontal padding',
      (tester) async {
    useSurface(tester, const Size(1000, 800));
    await tester.pumpWidget(wrap(const ZPageFrame(
      header: SizedBox(key: headerKey, height: 40),
      child: SizedBox.expand(key: contentKey),
    )));

    final header = tester.getRect(find.byKey(headerKey));
    final content = tester.getRect(find.byKey(contentKey));
    expect(header.width, zContentMaxWidth,
        reason: 'header keeps the full constrained width');
    expect(header.width, greaterThan(content.width),
        reason: 'content adds the 16+16 page padding, the header does not');
    expect(header.left, closeTo(content.left - ZSpacing.screen, 0.01));
  });

  testWidgets('device bar edges align with the group card below',
      (tester) async {
    useSurface(tester, const Size(1000, 800));
    await tester.pumpWidget(wrap(const ZPageFrame(
      deviceBar: SizedBox(key: deviceBarKey, height: 60),
      child: ZSettingsGroup(children: [ZSettingsRow(title: 'Row')]),
    )));

    final bar = tester.getRect(find.byKey(deviceBarKey));
    final card = tester.getRect(find.byType(Card));
    expect(bar.left, closeTo(card.left, 0.01));
    expect(bar.right, closeTo(card.right, 0.01));
    expect(bar.width, lessThan(1000),
        reason: 'the bar must not stretch to the screen edge');
  });

  testWidgets('slots keep the fixed order description → deviceBar → header → child',
      (tester) async {
    useSurface(tester, const Size(800, 800));
    await tester.pumpWidget(wrap(const ZPageFrame(
      description: SizedBox(key: descriptionKey, height: 20),
      deviceBar: SizedBox(key: deviceBarKey, height: 60),
      header: SizedBox(key: headerKey, height: 40),
      child: SizedBox.expand(key: contentKey),
    )));

    final description = tester.getRect(find.byKey(descriptionKey));
    final bar = tester.getRect(find.byKey(deviceBarKey));
    final header = tester.getRect(find.byKey(headerKey));
    final content = tester.getRect(find.byKey(contentKey));
    expect(description.top, ZPageFrame.slotTopPadding);
    expect(bar.top, greaterThan(description.bottom));
    expect(header.top, bar.bottom);
    expect(content.top, header.bottom + ZPageFrame.contentTopPadding);
  });
}
