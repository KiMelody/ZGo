// Widget tests for ModelOptionField's `directOptions` entry (design 11-24
// §3.4.3): pre-split model/provider pairs with their collapsed labels. The
// callers that pass plain prepareWorkspace options are covered by the form
// selector tests; this file locks the direct path only.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/model_option_field.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

Widget wrap(Widget child) => MaterialApp(
  theme: buildDarkTheme(),
  builder: (context, child) => UiSettingsProvider(
    settings: UiSettings()..locale = 'zh-CN',
    child: child!,
  ),
  home: Scaffold(body: Center(child: child)),
);

/// One collapsed-field harness: [value] is the current draft, [onChanged]
/// captures the pick.
Widget field({
  required List<({String value, String name, String? subtitle, String? label})>
  options,
  required String? value,
  ValueChanged<String?>? onChanged,
}) {
  return ModelOptionField(
    loadOptions: null,
    optionId: 'model',
    labelText: '子代理模型',
    noneLabel: '会话模型',
    value: value,
    directOptions: options,
    onChanged: onChanged ?? (_) {},
  );
}

void main() {
  // The display rule of the settings sheet (design §3.4.3): official
  // providers collapse to the bare model name, third-party ones read
  // `provider/model`, and the session-model row keeps the noneLabel.
  final options = <({String value, String name, String? subtitle, String? label})>[
    (value: 'GLM-5.4', name: 'GLM-5.4', subtitle: null, label: 'GLM-5.4'),
    (
      value: 'auto/deepseek-v4.1-flash',
      name: 'auto/deepseek-v4.1-flash',
      subtitle: 'magpie',
      label: 'magpie/auto/deepseek-v4.1-flash',
    ),
  ];

  testWidgets('the collapsed field shows the label, not the composite value',
      (tester) async {
    await tester.pumpWidget(wrap(field(options: options, value: null)));
    // No draft pick: the noneLabel row reads as the field value.
    expect(find.text('会话模型'), findsOneWidget);

    await tester.pumpWidget(wrap(field(options: options, value: 'GLM-5.4')));
    expect(find.text('GLM-5.4'), findsOneWidget);
    expect(find.text('会话模型'), findsNothing);

    // A third-party value shows its full provider/model label.
    await tester.pumpWidget(
      wrap(field(options: options, value: 'auto/deepseek-v4.1-flash')),
    );
    expect(find.text('magpie/auto/deepseek-v4.1-flash'), findsOneWidget);
  });

  testWidgets('a value outside the option list still displays as-is', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(field(options: options, value: 'unknown/offline-model')),
    );
    expect(find.text('unknown/offline-model'), findsOneWidget);
  });

  testWidgets('the sheet lists the main row and the third-party subtitle', (
    tester,
  ) async {
    await tester.pumpWidget(wrap(field(options: options, value: null)));
    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();

    // The collapsed field behind the sheet keeps the same copy, so scope the
    // row assertions to the sheet's list.
    Finder inList(String text) => find.descendant(
      of: find.byType(ListView),
      matching: find.text(text),
    );

    // First row is the session model, no subtitle.
    expect(inList('会话模型'), findsOneWidget);
    // Official provider: the bare model name, no provider line.
    expect(inList('GLM-5.4'), findsOneWidget);
    // Third-party: the model name on top, the provider below.
    expect(inList('auto/deepseek-v4.1-flash'), findsOneWidget);
    expect(inList('magpie'), findsOneWidget);
  });

  testWidgets('a pick returns the composite value', (tester) async {
    String? picked = 'unset';
    await tester.pumpWidget(
      wrap(field(
        options: options,
        value: null,
        onChanged: (value) => picked = value,
      )),
    );
    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    await tester.tap(find.text('auto/deepseek-v4.1-flash'));
    await tester.pumpAndSettle();
    expect(picked, 'auto/deepseek-v4.1-flash');

    // The session-model row returns null (the wire's explicit null).
    await tester.pumpWidget(
      wrap(field(
        options: options,
        value: 'auto/deepseek-v4.1-flash',
        onChanged: (value) => picked = value,
      )),
    );
    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    await tester.tap(find.text('会话模型'));
    await tester.pumpAndSettle();
    expect(picked, isNull);
  });

  testWidgets('a non-empty directOptions list skips the loadOptions prefetch',
      (tester) async {
    var loads = 0;
    await tester.pumpWidget(
      wrap(
        ModelOptionField(
          loadOptions: () async {
            loads++;
            throw StateError('must not prefetch with directOptions set');
          },
          optionId: 'model',
          labelText: '子代理模型',
          noneLabel: '会话模型',
          value: null,
          directOptions: options,
          onChanged: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loads, 0);
    // The direct list still fills the sheet.
    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.text('auto/deepseek-v4.1-flash'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('an empty directOptions list falls back to directValues', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        ModelOptionField(
          loadOptions: null,
          optionId: 'model',
          labelText: '子代理模型',
          noneLabel: '会话模型',
          value: 'b-model',
          directValues: const ['a-model', 'b-model'],
          directOptions: const [],
          onChanged: (_) {},
        ),
      ),
    );
    // The collapsed field resolves the draft through directValues.
    expect(find.text('b-model'), findsOneWidget);

    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    Finder inList(String text) => find.descendant(
      of: find.byType(ListView),
      matching: find.text(text),
    );
    expect(inList('a-model'), findsOneWidget);
    expect(inList('b-model'), findsOneWidget);
  });

  testWidgets('an empty directOptions list still prefetches loadOptions', (
    tester,
  ) async {
    var loads = 0;
    await tester.pumpWidget(
      wrap(
        ModelOptionField(
          loadOptions: () async {
            loads++;
            throw StateError('empty directOptions must not skip the prefetch');
          },
          optionId: 'model',
          labelText: '子代理模型',
          noneLabel: '会话模型',
          value: null,
          directOptions: const [],
          onChanged: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loads, 1);
  });
}
