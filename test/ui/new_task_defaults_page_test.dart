import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/ui/model_option_field.dart';
import 'package:zgo/ui/new_task_defaults_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import '../helpers/fake_device_session.dart';
import 'bundled_fonts.dart';

/// 新建任务默认值页（task 11-23-ui-subpage-composition 4.7 / implement 3.2）。
///
/// 锁三件事：模式组渲染成 ZSettingsGroup + 5 行 ZSettingsRadioRow（跟随桌面
/// 加回退四档），模型/思考两个 ModelOptionField 在同一张 ZSettingsCard；点行
/// 切换模式并持久化到 zgo_new_task_mode；360×800 无溢出。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(loadBundledFonts);

  Widget host(Widget page, UiSettings ui, {double textScale = 1.0}) =>
      MaterialApp(
        theme: buildLightTheme(),
        darkTheme: buildDarkTheme(),
        builder: (context, child) => CardTheme(
          // The app's builder does the same (main.dart): cards carry no
          // default margin, so the page geometry matches production.
          data: zCardTheme(Theme.of(context).brightness),
          child: MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: UiSettingsProvider(settings: ui, child: child!),
          ),
        ),
        home: page,
      );

  RemoteConnectionParams params() => RemoteConnectionParams.parse(
        'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=123&mid=m&name=test',
      )!;

  Future<(UiSettings, FakeDeviceSession)> pumpPage(
    WidgetTester tester, {
    Size size = const Size(800, 1200),
    String locale = 'zh-CN',
    double textScale = 1.0,
  }) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final ui = UiSettings()..locale = locale;
    final session = FakeDeviceSession(deviceId: 'd1', params: params());
    addTearDown(session.dispose);
    await tester.pumpWidget(
      host(NewTaskDefaultsPage(session: session), ui, textScale: textScale),
    );
    await tester.pumpAndSettle();
    return (ui, session);
  }

  testWidgets('mode group renders five radio rows and the two option fields',
      (tester) async {
    await pumpPage(tester);

    expect(find.widgetWithText(ZSettingsGroup, '默认协作模式'), findsOneWidget);
    expect(find.byType(ZSettingsRadioRow<String>), findsNWidgets(5));
    for (final label in const [
      '跟随桌面',
      '变更前确认',
      '自动编辑',
      '计划模式',
      '完全访问',
    ]) {
      expect(
        find.widgetWithText(ZSettingsRadioRow<String>, label),
        findsOneWidget,
        reason: 'missing mode row: $label',
      );
    }
    expect(find.byType(ModelOptionField), findsNWidgets(2));

    final group = tester.widget<RadioGroup<String>>(
      find.byType(RadioGroup<String>),
    );
    expect(group.groupValue, '');
  });

  testWidgets('picking a mode persists it to UiSettings and prefs',
      (tester) async {
    final (ui, _) = await pumpPage(tester);

    await tester.tap(find.text('自动编辑'));
    await tester.pumpAndSettle();

    expect(ui.newTaskMode, 'edit');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('zgo_new_task_mode'), 'edit');
    expect(
      tester
          .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
          .groupValue,
      'edit',
      reason: '选择后组值随 UiSettings 重建',
    );
  });

  testWidgets('renders without overflow at 360x800', (tester) async {
    await pumpPage(tester, size: const Size(360, 800));

    expect(tester.takeException(), isNull);
  });

  // Design 6.2: text scale 1.3 / 1.5 must not overflow (rows ellipsize,
  // subtitles cap at two lines). The English fallback vocabulary stays five
  // rows at every scale.
  for (final locale in const ['zh-CN', 'en-US']) {
    for (final scale in const [1.3, 1.5]) {
      testWidgets('$locale at 360x800 x$scale renders without overflow',
          (tester) async {
        await pumpPage(
          tester,
          size: const Size(360, 800),
          locale: locale,
          textScale: scale,
        );

        expect(tester.takeException(), isNull,
            reason: '$locale at text scale $scale overflows');
        expect(find.byType(ZSettingsRadioRow<String>), findsNWidgets(5));
        if (locale == 'en-US') {
          for (final label in const [
            'Confirm changes',
            'Auto edit',
            'Plan mode',
            'Full access',
          ]) {
            expect(
              find.widgetWithText(ZSettingsRadioRow<String>, label),
              findsOneWidget,
              reason: 'missing mode row: $label',
            );
          }
        }
      });
    }
  }
}
