import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/ui/provider_settings_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/section_status.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import 'bundled_fonts.dart';
import '../helpers/fake_device_session.dart';

/// Counts [HttpClient] construction. The format-hidden fetch entries must
/// not issue any request; the tests install this over flutter_test's own
/// global override, then assert the count is zero. The AC8 control test
/// taps a present entry to prove the counter observes the fetch path.
class _CountingHttpOverrides extends HttpOverrides {
  _CountingHttpOverrides(this.inner);

  final HttpOverrides? inner;
  int clients = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clients++;
    final wrapped = inner;
    return wrapped == null
        ? super.createHttpClient(context)
        : wrapped.createHttpClient(context);
  }
}

/// Family disambiguation on the provider-settings page (PRD requirement 5):
/// the desktop names both 智谱 families' start-plan entries bare
/// "Start Plan" (`account:zai-start-plan` and `account:bigmodel-start-plan`),
/// so both rows gain their family prefix (Z.AI / BigModel) while wire names
/// that already carry one and personal rows keep their names verbatim.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Real glyph metrics (same helper the overflow smoke matrix uses): the
  // 1em-box test font is roughly twice as wide as the device font and turns
  // this page's form copy into phantom overflows.
  setUpAll(loadBundledFonts);

  Widget wrap(Widget child, {Key? key}) => MaterialApp(
        key: key,
        theme: buildLightTheme(),
        darkTheme: buildDarkTheme(),
        builder: (context, child) => UiSettingsProvider(
          settings: UiSettings(),
          // Production shape (main.dart): card visuals ride a CardTheme in
          // the builder, not ThemeData.cardTheme — the page geometry depends
          // on the theme's zero card margin.
          child: CardTheme(
            data: zCardTheme(Theme.of(context).brightness),
            child: child!,
          ),
        ),
        home: child,
      );

  RemoteConnectionParams paramsOf({String? version}) => RemoteConnectionParams.parse(
        'https://zcode.zai/remote/v4?sid=s&hash=h&t=123&mid=m&name=test'
        '${version == null ? '' : '&app_version=$version'}',
      )!;

  Map<String, Object?> accountProvider(String id, String name) => {
        'providerId': id,
        'providerName': name,
        'enabled': true,
        'executable': true,
        'accountState': {
          'access': {'type': 'zhipu-account'},
        },
        'effectiveConfig': {
          'access': {
            'type': 'zhipu-account',
            'mode': 'start-plan',
            'entitled': true,
          },
        },
        'issues': <Object>[],
        'models': <Object>[],
      };

  Map<String, Object?> personalProvider(
    String id,
    String name, {
    Map<String, Object?>? personalApi,
    Map<String, Object?>? effectiveApi,
    String? templateId,
  }) =>
      {
        'providerId': id,
        'providerName': name,
        'enabled': true,
        'executable': true,
        if (templateId != null) 'templateId': templateId,
        'personalConfig': {
          'access': {'type': 'api-key'},
          if (personalApi != null) 'api': personalApi,
        },
        'effectiveConfig': {
          'access': {'type': 'api-key'},
          if (effectiveApi != null) 'api': effectiveApi,
        },
        'issues': <Object>[],
        'models': <Object>[],
      };

  Map<String, Object?> viewOf(List<Map<String, Object?>> providers) => {
        'revision': '[1,1]',
        'providerTemplates': <Object>[],
        'providerOrder': [
          for (final p in providers)
            if (p['personalConfig'] != null) p['providerId'],
        ],
        'providers': providers,
      };

  FakeDeviceSession sessionOf(Object? view) => FakeDeviceSession(
        deviceId: 'd1',
        params: paramsOf(),
        channelHandler: (channel, method, args) async {
          if (channel == Channels.providerSettings && method == 'getView') {
            return view;
          }
          throw StateError('unexpected $channel.$method');
        },
      );

  /// Detail-page fixture with a recording provider-settings channel:
  /// every `savePersonalProviderOverlay` overlay lands in `saves`, every
  /// `addPersonalModel` id in `modelAdds`, and `getView` keeps answering
  /// the same view.
  ({FakeDeviceSession session, List<Map<String, Object?>> saves,
      List<String> modelAdds})
      recordingSessionOf(
    Object? view, {
    String? version,
    String? liveVersion,
  }) {
    final saves = <Map<String, Object?>>[];
    final modelAdds = <String>[];
    final session = FakeDeviceSession(
      deviceId: 'd1',
      params: paramsOf(version: version),
      desktopVersionOverride: liveVersion,
      channelHandler: (channel, method, args) async {
        if (channel == Channels.providerSettings && method == 'getView') {
          return view;
        }
        if (channel == Channels.providerSettings &&
            method == 'savePersonalProviderOverlay') {
          saves.add((args[1] as Map).cast<String, Object?>());
          return view;
        }
        if (channel == Channels.providerSettings &&
            method == 'addPersonalModel') {
          modelAdds.add('${args[1]}');
          return view;
        }
        throw StateError('unexpected $channel.$method');
      },
    );
    return (session: session, saves: saves, modelAdds: modelAdds);
  }

  Future<void> openDetail(
    WidgetTester tester,
    FakeDeviceSession session,
    String name, {
    Size size = const Size(420, 1200),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(
      ProviderSettingsPage(key: ObjectKey(session), session: session),
      key: ObjectKey(session),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text(name));
    await tester.pumpAndSettle();
  }

  Finder sheetList() => find.byType(ListView).last;

  Finder sheetText(String label) =>
      find.descendant(of: sheetList(), matching: find.text(label));

  Finder sheetTiles() =>
      find.descendant(of: sheetList(), matching: find.byType(ListTile));

  Future<void> openFormatPicker(
      WidgetTester tester, String currentLabel) async {
    await tester.tap(find.text(currentLabel));
    await tester.pumpAndSettle();
  }

  Future<void> closePicker(WidgetTester tester) async {
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(sheetTiles(), findsNothing, reason: 'picker did not close');
  }

  void expectFormatOrder(WidgetTester tester, List<String> labels) {
    var previous = double.negativeInfinity;
    for (final label in labels) {
      final dy = tester.getTopLeft(sheetText(label)).dy;
      expect(dy, greaterThan(previous), reason: label);
      previous = dy;
    }
  }

  Future<void> tapSave(WidgetTester tester) async {
    await tester.ensureVisible(find.text('保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
  }

  Future<void> openModelDialog(WidgetTester tester) async {
    await tester.ensureVisible(find.text('添加模型'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加模型'));
    await tester.pumpAndSettle();
  }

  Future<void> closeModelDialog(WidgetTester tester) async {
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  }

  testWidgets('bigmodel plan rows gain the brand prefix, others stay verbatim',
      (WidgetTester tester) async {
    final view = viewOf([
      accountProvider('account:zai-start-plan', 'Start Plan'),
      accountProvider('account:zai-individual-coding-plan',
          'Z.AI Individual Coding Plan'),
      accountProvider('account:bigmodel-start-plan', 'Start Plan'),
      accountProvider('account:bigmodel-individual-coding-plan',
          'BigModel Individual Coding Plan'),
      personalProvider('custom-x', '幻城'),
    ]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    // Both bare start-plan rows gain their family prefix.
    expect(find.text('BigModel Start Plan'), findsOneWidget);
    expect(find.text('Z.AI Start Plan'), findsOneWidget);
    expect(find.text('Start Plan'), findsNothing);
    // Already-prefixed wire names are not double-prefixed.
    expect(find.text('BigModel Individual Coding Plan'), findsOneWidget);
    expect(find.textContaining('BigModel BigModel'), findsNothing);
    expect(find.text('Z.AI Individual Coding Plan'), findsOneWidget);
    expect(find.textContaining('Z.AI Z.AI'), findsNothing);
    // Personal provider names are untouched.
    expect(find.text('幻城'), findsOneWidget);
  });

  testWidgets('detail account card shows the same disambiguated name',
      (WidgetTester tester) async {
    final view =
        viewOf([accountProvider('account:bigmodel-start-plan', 'Start Plan')]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('BigModel Start Plan'));
    await tester.pumpAndSettle();

    // The account card title (not just the list row) carries the prefix.
    expect(
      find.descendant(
        of: find.byType(Card),
        matching: find.text('BigModel Start Plan'),
      ),
      findsOneWidget,
    );
  });

  // ------------------------------------------------------- shared groups

  testWidgets('custom group empty state shows ZSectionStatus with empty copy',
      (WidgetTester tester) async {
    final view =
        viewOf([accountProvider('account:bigmodel-start-plan', 'Start Plan')]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    expect(find.byType(ZSectionStatus), findsOneWidget);
    expect(find.text('暂无自定义供应商'), findsOneWidget);
  });

  testWidgets('refresh action carries the common.refresh tooltip',
      (WidgetTester tester) async {
    final view =
        viewOf([accountProvider('account:bigmodel-start-plan', 'Start Plan')]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    expect(find.byTooltip('刷新'), findsOneWidget);
  });

  testWidgets('account and custom providers render two ZSettingsGroups',
      (WidgetTester tester) async {
    final view = viewOf([
      accountProvider('account:bigmodel-start-plan', 'Start Plan'),
      personalProvider('custom-x', '幻城'),
    ]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    expect(find.byType(ZSettingsGroup), findsNWidgets(2));
  });

  testWidgets('group labels align with their cards at 360dp',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final view = viewOf([
      accountProvider('account:zai-start-plan', 'Start Plan'),
      personalProvider('custom-x', '幻城'),
    ]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    // Both labels sit at the page frame's 16 inset, and each group card
    // starts on the same x — the label left edge and the card left edge
    // are the same column (design 4.6: label edge tightened 20 -> 16).
    void expectAligned(String label, int groupIndex) {
      final group = find.byType(ZSettingsGroup).at(groupIndex);
      final labelDx = tester.getTopLeft(find.text(label)).dx;
      final cardDx = tester
          .getTopLeft(find.descendant(of: group, matching: find.byType(Card)))
          .dx;
      expect(labelDx, equals(cardDx));
      expect(labelDx, closeTo(16.0, 0.01));
    }

    expectAligned('智谱', 0);
    expectAligned('自定义供应商', 1);
    expect(tester.takeException(), isNull);
  });

  // ------------------------------------------------------ keyboard / focus

  /// Keyboard regression net beyond the chat page (task 11-06 IM-D-03): the
  /// personal-provider form's Base URL field must keep focus while the IME
  /// shrinks the viewport and typing runs the page's own setState — the
  /// remount-drops-focus shape chat-conventions §8 契约一 pins for the chat
  /// composer.
  ///
  /// Recipe = the repo's settled one (`composer_overflow_test.raiseKeyboard`
  /// shape): explicit `physicalSize` + `devicePixelRatio` so the layout has
  /// a real height, then `viewInsets` on the real view (a tree-injected
  /// MediaQuery does not resize the Scaffold). The SIZE PROBE comes first —
  /// an inset that never reached the tree would leave every focus assertion
  /// vacuously green.
  testWidgets(
      'keyboard shrink keeps the form field focused while typing',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final view = viewOf([
      accountProvider('account:zai-start-plan', 'Start Plan'),
      personalProvider('custom-x', '幻城'),
    ]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    // List → detail: the personal row opens the inline-edit form.
    await tester.tap(find.text('幻城'));
    await tester.pumpAndSettle();

    final field = find.widgetWithText(TextField, 'Base URL');
    expect(field, findsOneWidget);
    // The page owns no FocusNode; the live node is the inner EditableText's.
    FocusNode nodeOf() => tester
        .widget<EditableText>(
          find.descendant(of: field, matching: find.byType(EditableText)),
        )
        .focusNode;

    await tester.tap(field);
    await tester.pump();
    final focusedBefore = FocusManager.instance.primaryFocus;
    expect(nodeOf().hasFocus, isTrue);
    expect(focusedBefore, isNotNull);

    // Resting height of the form's scroll viewport (the Scaffold resizes
    // it; the field sits at the top so it never moves).
    Size formProbe() => tester.getSize(find.byType(ListView).last);
    final restingForm = formProbe();

    // Raise the IME (finite pumps — this page has no endless animation, but
    // the two-pump shape matches the chat precedent and settles the resize).
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // SIZE PROBE first: the keyboard branch provably ran.
    expect(restingForm.height - formProbe().height, greaterThan(100));

    // Typing drives the page's own setState cycles; the focus must survive.
    await tester.enterText(field, 'https://api.example.com/v2');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.widget<TextField>(field).controller!.text,
        'https://api.example.com/v2');

    expect(FocusManager.instance.primaryFocus, same(focusedBefore));
    expect(nodeOf().hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('API key visibility toggle carries show/hide tooltips',
      (WidgetTester tester) async {
    final view = viewOf([personalProvider('custom-x', '幻城')]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('幻城'));
    await tester.pumpAndSettle();

    expect(find.byTooltip('显示 API Key'), findsOneWidget);
    await tester.tap(find.byTooltip('显示 API Key'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('隐藏 API Key'), findsOneWidget);
  });

  testWidgets('fetch-models sheet refresh carries the refresh tooltip',
      (WidgetTester tester) async {
    final view = viewOf([personalProvider('custom-x', '幻城')]);
    final session = sessionOf(view);
    addTearDown(() => session.dispose());
    await tester.pumpWidget(wrap(ProviderSettingsPage(session: session)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('幻城'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('从端点拉取模型'));
    await tester.pumpAndSettle();

    expect(find.byTooltip('刷新'), findsOneWidget);
  });

  // ------------------------------------------- provider API format form

  String formatLabel(String type) => switch (type) {
        'anthropic-messages' => 'Anthropic Messages (/v1/messages)',
        'openai-chat-completions' =>
          'Chat Completions (/chat/completions)',
        'openai-responses' => 'Responses (/responses)',
        'google-interactions' =>
          'Google Interactions (/interactions)',
        'google-generative-ai' =>
          'Google generateContent (/models/{model}:streamGenerateContent)',
        _ => type,
      };

  const officialFormatLabels = [
    'Anthropic Messages (/v1/messages)',
    'Chat Completions (/chat/completions)',
    'Responses (/responses)',
    'Google Interactions (/interactions)',
    'Google generateContent (/models/{model}:streamGenerateContent)',
  ];

  // AC5 / R4: the three certified formats prefill, display their copy and
  // survive an untouched save verbatim.
  for (final format in const [
    'anthropic-messages',
    'openai-chat-completions',
    'openai-responses',
  ]) {
    testWidgets('untouched save keeps the prefilled $format (AC5)',
        (WidgetTester tester) async {
      final view = viewOf([
        personalProvider('custom-x', '幻城', personalApi: {
          'type': format,
          'baseUrl': 'https://example.test/v1',
        }),
      ]);
      final fixture = recordingSessionOf(view, version: '4.2.0');
      addTearDown(() => fixture.session.dispose());
      await openDetail(tester, fixture.session, '幻城');

      expect(find.text(formatLabel(format)), findsOneWidget);

      await tapSave(tester);
      final api = fixture.saves.single['api'] as Map;
      expect(api['type'], format);
      expect(api['baseUrl'], 'https://example.test/v1');
    });
  }

  // AC1 / R1: an unknown api.type displays verbatim, has no selected option
  // and is submitted unchanged when the user touches nothing.
  testWidgets('unknown api.type stays verbatim and unselected (AC1)',
      (WidgetTester tester) async {
    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'type': 'future-format',
        'baseUrl': 'https://future.test/v1',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    expect(find.text('future-format'), findsOneWidget);

    await openFormatPicker(tester, 'future-format');
    expect(sheetTiles(), findsNWidgets(5));
    expect(find.byIcon(ZSymbols.radio_button_checked), findsNothing);
    await closePicker(tester);

    await tapSave(tester);
    final api = fixture.saves.single['api'] as Map;
    expect(api['type'], 'future-format');
    expect(api['baseUrl'], 'https://future.test/v1');
  });

  // AC2 / R1: editing only the API key leaves api.type (and access.type)
  // untouched.
  testWidgets('API-Key-only edit keeps the unknown api.type (AC2)',
      (WidgetTester tester) async {
    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'type': 'future-format',
        'baseUrl': 'https://future.test/v1',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    await tester.enterText(
        find.widgetWithText(TextField, 'API Key'), 'sk-next');
    await tapSave(tester);

    final saved = fixture.saves.single;
    expect((saved['api'] as Map)['type'], 'future-format');
    final access = saved['access'] as Map;
    expect(access['apiKey'], 'sk-next');
    expect(access['type'], 'api-key');
  });

  // AC3 / R1: only an explicit pick writes a new format.
  testWidgets('explicit pick upserts the chosen api.type (AC3)',
      (WidgetTester tester) async {
    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'type': 'future-format',
        'baseUrl': 'https://future.test/v1',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    await openFormatPicker(tester, 'future-format');
    await tester.tap(sheetText('Anthropic Messages (/v1/messages)'));
    await tester.pumpAndSettle();
    await tapSave(tester);

    final api = fixture.saves.single['api'] as Map;
    expect(api['type'], 'anthropic-messages');
  });

  // AC4 / R1: missing type, empty-string type and a missing api block keep
  // today's defaults (Anthropic copy, default type, no api on save when the
  // Base URL is empty).
  testWidgets('missing api.type falls back to anthropic-messages (AC4)',
      (WidgetTester tester) async {
    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'baseUrl': 'https://example.test/v1',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    expect(find.text('Anthropic Messages (/v1/messages)'), findsOneWidget);

    await tapSave(tester);
    final api = fixture.saves.single['api'] as Map;
    expect(api['type'], 'anthropic-messages');
    expect(api['baseUrl'], 'https://example.test/v1');
  });

  testWidgets('empty-string api.type falls back to anthropic-messages (AC4)',
      (WidgetTester tester) async {
    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'type': '',
        'baseUrl': 'https://example.test/v1',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    expect(find.text('Anthropic Messages (/v1/messages)'), findsOneWidget);

    await tapSave(tester);
    final api = fixture.saves.single['api'] as Map;
    expect(api['type'], 'anthropic-messages');
    expect(api['baseUrl'], 'https://example.test/v1');
  });

  testWidgets('empty Base URL saves no api block (AC4)',
      (WidgetTester tester) async {
    final view = viewOf([personalProvider('custom-x', '幻城')]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    expect(find.text('Anthropic Messages (/v1/messages)'), findsOneWidget);

    await tapSave(tester);
    expect(fixture.saves.single.containsKey('api'), isFalse);
  });

  // AC6 / R2: both 4.2.0 formats display their official copy, sit in the
  // five-item picker in official order and survive an untouched save. The
  // first case is template-derived (no personal api) and runs at 360dp.
  testWidgets('google-interactions template provider renders at 360dp (AC6)',
      (WidgetTester tester) async {
    const templateBase =
        'https://generativelanguage.googleapis.com/v1beta';
    final view = viewOf([
      personalProvider(
        'custom-g',
        'Google Gemini',
        templateId: 'google',
        effectiveApi: {
          'type': 'google-interactions',
          'baseUrl': templateBase,
        },
      ),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, 'Google Gemini',
        size: const Size(360, 800));

    expect(find.text('Google Interactions (/interactions)'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await openFormatPicker(tester, 'Google Interactions (/interactions)');
    expect(sheetTiles(), findsNWidgets(5));
    expectFormatOrder(tester, officialFormatLabels);
    expect(find.byIcon(ZSymbols.radio_button_checked), findsOneWidget);
    expect(find.byIcon(ZSymbols.radio_button_unchecked), findsNWidgets(4));
    expect(tester.takeException(), isNull);
    await closePicker(tester);
    expect(tester.takeException(), isNull);

    await tapSave(tester);
    final api = fixture.saves.single['api'] as Map;
    expect(api['type'], 'google-interactions');
    expect(api['baseUrl'], templateBase);
  });

  testWidgets('google-generative-ai renders and saves untouched (AC6)',
      (WidgetTester tester) async {
    final view = viewOf([
      personalProvider('custom-g', '幻城', personalApi: {
        'type': 'google-generative-ai',
        'baseUrl': 'https://generativelanguage.googleapis.com/v1beta',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城',
        size: const Size(360, 800));

    expect(
        find.text(
            'Google generateContent (/models/{model}:streamGenerateContent)'),
        findsOneWidget);
    expect(tester.takeException(), isNull);

    await openFormatPicker(tester,
        'Google generateContent (/models/{model}:streamGenerateContent)');
    expect(sheetTiles(), findsNWidgets(5));
    expectFormatOrder(tester, officialFormatLabels);
    expect(find.byIcon(ZSymbols.radio_button_checked), findsOneWidget);
    expect(tester.takeException(), isNull);
    await closePicker(tester);

    await tapSave(tester);
    expect((fixture.saves.single['api'] as Map)['type'],
        'google-generative-ai');
  });

  // AC13 / R2: a 4.1.9 link and an unknown-version link both keep the
  // picker at the original three; the Google values still display and save
  // verbatim without a selected option.
  for (final version in <String?>['4.1.9', null]) {
    testWidgets('version gate stays closed on ${version ?? 'unknown'} (AC13)',
        (WidgetTester tester) async {
      final responsesView = viewOf([
        personalProvider('custom-x', '幻城', personalApi: {
          'type': 'openai-responses',
          'baseUrl': 'https://example.test/v1',
        }),
      ]);
      final responsesFixture = recordingSessionOf(responsesView,
          version: version);
      addTearDown(() => responsesFixture.session.dispose());
      await openDetail(tester, responsesFixture.session, '幻城');

      expect(find.text('Responses (/responses)'), findsOneWidget);
      await openFormatPicker(tester, 'Responses (/responses)');
      expect(sheetTiles(), findsNWidgets(3));
      expectFormatOrder(tester,
          officialFormatLabels.sublist(0, 3));
      expect(find.text('Google Interactions (/interactions)'), findsNothing);
      expect(
          find.text(
              'Google generateContent (/models/{model}:streamGenerateContent)'),
          findsNothing);
      expect(find.byIcon(ZSymbols.radio_button_checked), findsOneWidget);
      await closePicker(tester);

      final googleView = viewOf([
        personalProvider('custom-x', '幻城', personalApi: {
          'type': 'google-interactions',
          'baseUrl': 'https://example.test/v1',
        }),
      ]);
      final googleFixture = recordingSessionOf(googleView, version: version);
      addTearDown(() => googleFixture.session.dispose());
      await openDetail(tester, googleFixture.session, '幻城');

      expect(find.text('Google Interactions (/interactions)'), findsOneWidget);
      await openFormatPicker(tester, 'Google Interactions (/interactions)');
      expect(sheetTiles(), findsNWidgets(3));
      expect(find.byIcon(ZSymbols.radio_button_checked), findsNothing);
      await closePicker(tester);

      await tapSave(tester);
      final api = googleFixture.saves.single['api'] as Map;
      expect(api['type'], 'google-interactions');
      expect(api['baseUrl'], 'https://example.test/v1');
    });
  }

  // AC14 / R2: the live bootstrap version wins over the link snapshot in
  // both directions.
  testWidgets('live desktop version wins over the link snapshot (AC14)',
      (WidgetTester tester) async {
    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'type': 'anthropic-messages',
        'baseUrl': 'https://example.test/v1',
      }),
    ]);
    final liveNew = recordingSessionOf(view,
        version: '4.0.0', liveVersion: '4.2.0');
    addTearDown(() => liveNew.session.dispose());
    await openDetail(tester, liveNew.session, '幻城');
    await openFormatPicker(tester, 'Anthropic Messages (/v1/messages)');
    expect(sheetTiles(), findsNWidgets(5));
    await closePicker(tester);

    final liveOld = recordingSessionOf(view,
        version: '4.2.0', liveVersion: '4.1.0');
    addTearDown(() => liveOld.session.dispose());
    await openDetail(tester, liveOld.session, '幻城');
    await openFormatPicker(tester, 'Anthropic Messages (/v1/messages)');
    expect(sheetTiles(), findsNWidgets(3));
    await closePicker(tester);
  });

  // AC14 / R2: the gate is read when the picker opens, so a live version
  // arriving after the page opened moves the next picker without a rebuild.
  testWidgets('a live version arriving after open moves the next picker (AC14)',
      (WidgetTester tester) async {
    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'type': 'anthropic-messages',
        'baseUrl': 'https://example.test/v1',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.0.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    await openFormatPicker(tester, 'Anthropic Messages (/v1/messages)');
    expect(sheetTiles(), findsNWidgets(3));
    await closePicker(tester);

    // No rebuild: only the session's live version changes.
    fixture.session.desktopVersionOverride = '4.2.0';
    await tester.pumpAndSettle();

    await openFormatPicker(tester, 'Anthropic Messages (/v1/messages)');
    expect(sheetTiles(), findsNWidgets(5));
  });

  // AC8 / R3: the Google formats and any unknown value hide both fetch
  // entries (the account-provider shape) while manual add still saves;
  // nothing issues a network request.
  testWidgets('google and unknown formats hide both fetch entries (AC8)',
      (WidgetTester tester) async {
    final counter = _CountingHttpOverrides(HttpOverrides.current);
    HttpOverrides.global = counter;
    addTearDown(() => HttpOverrides.global = counter.inner);

    for (final format in const [
      'google-interactions',
      'google-generative-ai',
      'future-format',
    ]) {
      final view = viewOf([
        personalProvider('custom-x', '幻城', personalApi: {
          'type': format,
          'baseUrl': 'https://example.test/v1',
        }),
      ]);
      final fixture = recordingSessionOf(view, version: '4.2.0');
      addTearDown(() => fixture.session.dispose());
      await openDetail(tester, fixture.session, '幻城');

      expect(find.text('从端点拉取模型'), findsNothing, reason: format);
      expect(find.text('添加模型'), findsOneWidget, reason: format);

      await openModelDialog(tester);
      expect(find.widgetWithText(TextField, '模型 ID'), findsOneWidget,
          reason: format);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('从端点拉取模型'),
        ),
        findsNothing,
        reason: format,
      );
      // Manual fill: typing an id and saving reaches the add-model write.
      await tester.enterText(
          find.widgetWithText(TextField, '模型 ID'), 'manual-model');
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, '保存'),
      ));
      await tester.pumpAndSettle();
      expect(fixture.modelAdds, ['manual-model'], reason: format);
      expect(find.text('从端点拉取模型'), findsNothing, reason: format);
    }

    expect(counter.clients, 0);
  });

  // AC8 / R4: the three certified formats keep both fetch entries.
  for (final format in const [
    'anthropic-messages',
    'openai-chat-completions',
    'openai-responses',
  ]) {
    testWidgets('fetch entries stay available for $format (AC8)',
        (WidgetTester tester) async {
      final view = viewOf([
        personalProvider('custom-x', '幻城', personalApi: {
          'type': format,
          'baseUrl': 'https://example.test/v1',
        }),
      ]);
      final fixture = recordingSessionOf(view, version: '4.2.0');
      addTearDown(() => fixture.session.dispose());
      await openDetail(tester, fixture.session, '幻城');

      expect(find.text('从端点拉取模型'), findsOneWidget, reason: format);

      await openModelDialog(tester);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('从端点拉取模型'),
        ),
        findsOneWidget,
        reason: format,
      );
      await closeModelDialog(tester);
    });
  }

  // AC8 / R3: the entries follow the form's CURRENT (unsaved) value.
  testWidgets('fetch entries follow the unsaved format pick (AC8)',
      (WidgetTester tester) async {
    final counter = _CountingHttpOverrides(HttpOverrides.current);
    HttpOverrides.global = counter;
    addTearDown(() => HttpOverrides.global = counter.inner);

    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'type': 'anthropic-messages',
        'baseUrl': 'https://example.test/v1',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    expect(find.text('从端点拉取模型'), findsOneWidget);
    await openModelDialog(tester);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('从端点拉取模型'),
      ),
      findsOneWidget,
    );
    await closeModelDialog(tester);

    await openFormatPicker(tester, 'Anthropic Messages (/v1/messages)');
    await tester.tap(sheetText('Google Interactions (/interactions)'));
    await tester.pumpAndSettle();

    expect(find.text('从端点拉取模型'), findsNothing);
    await openModelDialog(tester);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('从端点拉取模型'),
      ),
      findsNothing,
    );
    await closeModelDialog(tester);

    await openFormatPicker(tester, 'Google Interactions (/interactions)');
    await tester.tap(sheetText('Anthropic Messages (/v1/messages)'));
    await tester.pumpAndSettle();

    expect(find.text('从端点拉取模型'), findsOneWidget);
    await openModelDialog(tester);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('从端点拉取模型'),
      ),
      findsOneWidget,
    );
    expect(counter.clients, 0);
  });

  // AC8 control: the zero-count assertions only mean something if the
  // counter observes the fetch path at all. With a certified format both
  // entries are present, and tapping either one constructs an HttpClient.
  testWidgets('tapping a present fetch entry is counted (AC8 control)',
      (WidgetTester tester) async {
    final counter = _CountingHttpOverrides(HttpOverrides.current);
    HttpOverrides.global = counter;
    addTearDown(() => HttpOverrides.global = counter.inner);

    final view = viewOf([
      personalProvider('custom-x', '幻城', personalApi: {
        'type': 'anthropic-messages',
        'baseUrl': 'https://example.test/v1',
      }),
    ]);
    final fixture = recordingSessionOf(view, version: '4.2.0');
    addTearDown(() => fixture.session.dispose());
    await openDetail(tester, fixture.session, '幻城');

    // Card header: the sheet fetches as soon as it opens.
    await tester.tap(find.text('从端点拉取模型'));
    await tester.pumpAndSettle();
    expect(counter.clients, greaterThan(0));
    final afterSheet = counter.clients;

    // Dialog entry. Its failure toast leaves a four-second timer running,
    // which outlives pumpAndSettle; let it run out before the test ends.
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    await openModelDialog(tester);
    await tester.tap(find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text('从端点拉取模型'),
    ));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(counter.clients, greaterThan(afterSheet));
  });
}
