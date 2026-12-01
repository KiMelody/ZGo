import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/widgets/search_field.dart';

void main() {
  Widget host(Widget child) => MaterialApp(
        theme: buildLightTheme(),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: child,
          ),
        ),
      );

  testWidgets('shows the leading icon and hides clear until text exists',
      (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      host(
        SearchField(
          controller: controller,
          hintText: 'Search skills...',
          clearLabel: 'Clear search',
        ),
      ),
    );

    expect(find.byIcon(ZSymbols.search), findsOneWidget);
    expect(find.byIcon(ZSymbols.close), findsNothing);
    expect(find.text('Search skills...'), findsOneWidget);
    expect(tester.getSize(find.byType(TextField)).height, 36);

    await tester.enterText(find.byType(TextField), 'code');
    await tester.pump();

    expect(find.byIcon(ZSymbols.close), findsOneWidget);
    expect(find.byTooltip('Clear search'), findsOneWidget);
  });

  testWidgets('clear empties the controller and reports through onClear',
      (tester) async {
    final controller = TextEditingController(text: 'code');
    addTearDown(controller.dispose);
    var cleared = 0;

    await tester.pumpWidget(
      host(
        SearchField(
          controller: controller,
          hintText: 'Search skills...',
          clearLabel: 'Clear search',
          onClear: () => cleared++,
        ),
      ),
    );

    await tester.tap(find.byIcon(ZSymbols.close));
    await tester.pump();

    expect(controller.text, isEmpty);
    expect(cleared, 1);
    expect(find.byIcon(ZSymbols.close), findsNothing);
  });

  testWidgets('falls back to onChanged when onClear is absent',
      (tester) async {
    final controller = TextEditingController(text: 'code');
    addTearDown(controller.dispose);
    final values = <String>[];

    await tester.pumpWidget(
      host(
        SearchField(
          controller: controller,
          hintText: 'Search skills...',
          clearLabel: 'Clear search',
          onChanged: values.add,
        ),
      ),
    );

    await tester.tap(find.byIcon(ZSymbols.close));
    await tester.pump();

    expect(controller.text, isEmpty);
    expect(values, ['']);
  });
}
