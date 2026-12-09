import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/section_status.dart';

/// Section status / empty state contract (design 3.3 / implement 1.3):
/// loading is exactly 72 with an 18x18 spinner; failed has retry, empty does
/// not; both have a 72 floor. ZEmptyState mirrors the full-page state.
void main() {
  Widget wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
        theme: buildDarkTheme(),
        builder: (context, appChild) => UiSettingsProvider(
          settings: UiSettings()..locale = locale,
          child: appChild!,
        ),
        home: Scaffold(body: Center(child: SizedBox(width: 360, child: child))),
      );

  testWidgets('loading is exactly 72 high with an 18x18 / 2px spinner',
      (tester) async {
    await tester.pumpWidget(wrap(const ZSectionStatus.loading()));

    expect(tester.getSize(find.byType(ZSectionStatus)).height, 72);
    final spinner = tester.widget<CircularProgressIndicator>(
      find.byType(CircularProgressIndicator),
    );
    expect(spinner.strokeWidth, 2);
    expect(tester.getSize(find.byType(CircularProgressIndicator)),
        const Size(18, 18));
  });

  testWidgets('failed has a 72 floor, a distinct message and a retry button',
      (tester) async {
    await tester.pumpWidget(wrap(
      const ZSectionStatus.failed(message: 'Failed to load', onRetry: _noop),
      locale: 'en-US',
    ));

    expect(tester.getSize(find.byType(ZSectionStatus)).height,
        greaterThanOrEqualTo(72));
    expect(find.text('Failed to load'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Retry'), findsOneWidget);
  });

  testWidgets('empty has a 72 floor, its own message and no retry',
      (tester) async {
    await tester.pumpWidget(
      wrap(const ZSectionStatus.empty(message: 'Nothing here')),
    );

    expect(tester.getSize(find.byType(ZSectionStatus)).height,
        greaterThanOrEqualTo(72));
    expect(find.text('Nothing here'), findsOneWidget);
    expect(find.byType(TextButton), findsNothing);
  });

  testWidgets('state copy uses sub / faint', (tester) async {
    await tester.pumpWidget(
      wrap(const ZSectionStatus.empty(message: 'Nothing here')),
    );

    final text = tester.widget<Text>(find.text('Nothing here'));
    final context = tester.element(find.text('Nothing here'));
    expect(text.style!.fontSize, ZType.sub.fontSize);
    expect(text.style!.color, ZInk.faint(context));
  });

  testWidgets('ZEmptyState renders 44 icon, title, hint and one action',
      (tester) async {
    await tester.pumpWidget(wrap(ZEmptyState(
      icon: ZSymbols.cloud_off,
      title: 'No automations',
      hint: 'Create one to get started',
      actionLabel: 'Create',
      onAction: _noop,
    )));

    expect(tester.widget<Icon>(find.byIcon(ZSymbols.cloud_off)).size, 44);
    expect(find.text('No automations'), findsOneWidget);
    expect(find.text('Create one to get started'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Create'), findsOneWidget);
  });

  testWidgets('ZEmptyState omits the action when none is supplied',
      (tester) async {
    await tester.pumpWidget(wrap(const ZEmptyState(
      icon: ZSymbols.cloud_off,
      title: 'No automations',
    )));

    expect(find.byType(FilledButton), findsNothing);
    expect(find.text('No automations'), findsOneWidget);
  });

  testWidgets('ZStatusDot uses the shared 8dp diameter', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildDarkTheme(),
      home: const Scaffold(body: Center(child: ZStatusDot(color: Colors.green))),
    ));

    expect(tester.getSize(find.byType(ZStatusDot)), const Size(8, 8));
  });
}

void _noop() {}
