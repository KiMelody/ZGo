import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/notifications/keepalive_controller.dart';
import 'package:zgo/plan/plan_account.dart';
import 'package:zgo/plan/plan_models.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/ui/settings_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/usage_stats_page.dart';
import 'package:zgo/ui/widgets/section_status.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import 'ui/bundled_fonts.dart';

/// Minimal plan seam for the "more" group: the settings page only reads
/// these three getters (entry row + subtitle), never the network.
class _FakePlan extends PlanController {
  @override
  bool get signedIn => false;

  @override
  String? get accountLabel => null;

  @override
  PlanSnapshot get snapshot => PlanSnapshot.empty;
}

/// Keep-alive support probe forced on so the Android-only quota-watch group
/// is part of the 360dp layout matrix on the test host.
class _SupportedKeepAlive extends KeepAliveController {
  @override
  bool get supported => true;
}

/// Reports the service as running (settings status line, success tone).
class _RunningKeepAlive extends _SupportedKeepAlive {
  @override
  Future<bool> isRunning() async => true;
}

/// Reports the service as stopped (footer default grey, no explicit style).
class _StoppedKeepAlive extends _SupportedKeepAlive {
  @override
  Future<bool> isRunning() async => false;
}

/// Single-line check for a segment label: laid out at its natural width the
/// paragraph height must not exceed the one-line intrinsic height.
void expectLabelSingleLine(WidgetTester tester, String label) {
  final paragraph = tester.renderObject<RenderParagraph>(find.text(label));
  expect(
    paragraph.size.height,
    lessThanOrEqualTo(paragraph.getMinIntrinsicHeight(double.infinity) + 0.5),
    reason: '"$label" folded onto a second line',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Real glyph metrics: the 360dp wrap case asserts segment labels stay on
  // one line, which the 1em-box test font cannot measure (it is roughly
  // twice as wide as NotoSansSC).
  setUpAll(loadBundledFonts);

  Widget host(Widget page, UiSettings ui) => MaterialApp(
        theme: buildLightTheme(),
        darkTheme: buildDarkTheme(),
        builder: (context, child) => CardTheme(
          // The app's builder does the same (main.dart): cards carry no
          // default margin, so the page geometry matches production.
          data: zCardTheme(Theme.of(context).brightness),
          child: UiSettingsProvider(settings: ui, child: child!),
        ),
        home: page,
      );

  group('SettingsPage', () {
    testWidgets('theme segmented control switches mode',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings();
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: KeepAliveController()),
              ui));
      await tester.pumpAndSettle();

      expect(theme.mode, ThemeMode.dark); // default
      await tester.tap(find.text('浅色'));
      await tester.pumpAndSettle();
      expect(theme.mode, ThemeMode.light);
    });

    testWidgets('native list switch toggles the setting',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings();
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: KeepAliveController()),
              ui));
      await tester.pumpAndSettle();

      expect(ui.nativeListEnabled, isTrue);
      await tester
          .tap(find.widgetWithText(ZSettingsSwitchRow, '原生任务列表'));
      await tester.pumpAndSettle();
      expect(ui.nativeListEnabled, isFalse);
    });

    testWidgets('notification switches toggle master and channels',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      // Tall viewport: the channel rows sit below the fold at the default
      // 600px once the git-panel switch occupies the general section.
      tester.view.physicalSize = const Size(1000, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings();
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: KeepAliveController()),
              ui));
      await tester.pumpAndSettle();

      // Channel rows are visible while the master switch is on.
      expect(find.text('任务事件'), findsOneWidget);
      expect(find.text('闲时事件'), findsOneWidget);
      expect(find.text('自动化结果'), findsOneWidget);

      await tester
          .tap(find.widgetWithText(ZSettingsSwitchRow, '任务事件'));
      await tester.pumpAndSettle();
      expect(ui.notifyTasksEnabled, isFalse);
      expect(ui.notificationsEnabled, isTrue);

      // Master off hides the channel rows.
      await tester
          .tap(find.widgetWithText(ZSettingsSwitchRow, '通知'));
      await tester.pumpAndSettle();
      expect(ui.notificationsEnabled, isFalse);
      expect(find.text('任务事件'), findsNothing);
    });

    testWidgets('language switches texts live', (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings();
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: KeepAliveController()),
              ui));
      await tester.pumpAndSettle();

      expect(find.text('外观'), findsOneWidget);
      await tester.tap(find.text('English'));
      await tester.pumpAndSettle();
      expect(find.text('Appearance'), findsOneWidget);
      expect(ui.locale, 'en-US');
    });

    testWidgets('group labels are unique and the more entries appear once',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1000, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings();
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: KeepAliveController(),
                  plan: _FakePlan()),
              ui));
      await tester.pumpAndSettle();

      final labels = tester
          .widgetList<ZSectionLabel>(find.byType(ZSectionLabel))
          .map((w) => w.text)
          .toList();
      expect(labels, ['外观', '通用', '通知', '更多']);
      expect(labels.toSet().length, labels.length,
          reason: 'no group label may repeat another');
      for (final entry in ['套餐', '使用统计', '检查更新', '关于 ZGo']) {
        expect(find.text(entry), findsOneWidget,
            reason: '"$entry" must appear exactly once in the more group');
      }
    });

    testWidgets('360dp: zh / en at 1.0 / 1.3 / 1.5 text scale never overflow',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = DeviceStore();
      final theme = ThemeController();

      for (final locale in ['zh-CN', 'en-US']) {
        for (final scale in [1.0, 1.3, 1.5]) {
          final ui = UiSettings()
            ..locale = locale
            ..quotaWatchEnabled = true;
          await tester.pumpWidget(MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            builder: (context, child) => CardTheme(
              data: zCardTheme(Theme.of(context).brightness),
              child: MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: UiSettingsProvider(settings: ui, child: child!),
              ),
            ),
            home: SettingsPage(
                store: store,
                theme: theme,
                ui: ui,
                keepalive: _SupportedKeepAlive()),
          ));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull,
              reason: '$locale at text scale $scale overflows');

          // Walk the lazy list to the bottom so every row lays out.
          for (var i = 0; i < 3; i++) {
            await tester.drag(find.byType(ListView), const Offset(0, -600));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull,
                reason: '$locale at text scale $scale overflows on scroll');
          }
        }
      }
    });

    testWidgets('the AppBar title follows a live language switch',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings();
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: KeepAliveController()),
              ui));
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('设置'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('English'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Settings'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('设置'),
        ),
        findsNothing,
      );
    });

    testWidgets(
        'icons: theme brightness_2, language swap_horiz, OLED dark_mode',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1000, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings();
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: KeepAliveController()),
              ui));
      await tester.pumpAndSettle();

      ZSettingsControlRow rowOf(String title) => tester.widget(
            find.widgetWithText(ZSettingsControlRow, title),
          );
      expect(rowOf('主题').icon, ZSymbols.brightness_2);
      expect(rowOf('语言').icon, ZSymbols.swap_horiz);
      expect(
        tester
            .widget<ZSettingsSwitchRow>(
                find.widgetWithText(ZSettingsSwitchRow, '纯黑背景（OLED）'))
            .icon,
        ZSymbols.dark_mode,
      );
    });

    testWidgets(
        '360dp zh / en: theme and refresh-interval rows wrap, segment labels '
        'stay single-line', (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = DeviceStore();
      final theme = ThemeController();

      for (final locale in ['zh-CN', 'en-US']) {
        final ui = UiSettings()
          ..locale = locale
          ..quotaWatchEnabled = true;
        await tester.pumpWidget(host(
            SettingsPage(
                store: store,
                theme: theme,
                ui: ui,
                keepalive: _SupportedKeepAlive()),
            ui));
        await tester.pumpAndSettle();

        void expectWrapped(String rowTitle, String label) {
          final row = find.widgetWithText(ZSettingsControlRow, rowTitle);
          expect(row, findsOneWidget, reason: '$locale: "$rowTitle" row');
          final titleRect = tester.getRect(
              find.text(rowTitle));
          final segmented = find.descendant(
            of: row,
            matching: find.byWidgetPredicate((w) => w is SegmentedButton),
          );
          expect(segmented, findsOneWidget);
          final segmentedRect = tester.getRect(segmented);
          expect(segmentedRect.top, greaterThanOrEqualTo(titleRect.bottom),
              reason: '$locale: "$rowTitle" wraps at 304 inner width');
          expect(segmentedRect.width, 304,
              reason: '$locale: wrapped control spans the row');
          expectLabelSingleLine(tester, label);
        }

        expectWrapped(locale == 'zh-CN' ? '主题' : 'Theme',
            locale == 'zh-CN' ? '跟随系统' : 'System');
        // The interval row sits in the quota-watch group below the fold.
        await tester.drag(find.byType(ListView), const Offset(0, -600));
        await tester.pumpAndSettle();
        expectWrapped(locale == 'zh-CN' ? '刷新频率' : 'Refresh interval',
            locale == 'zh-CN' ? '15 分钟' : '15 min');
      }
    });

    testWidgets('keep-alive status line is success-toned while running',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1000, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings()..keepAliveEnabled = true;
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: _RunningKeepAlive()),
              ui));
      await tester.pumpAndSettle();

      final running = tester.widget<Text>(find.text('保活服务运行中'));
      expect(running.style, isNotNull);
      expect(running.style!.color, ZInk.successTone(
          tester.element(find.text('保活服务运行中'))));
    });

    testWidgets('keep-alive status line keeps the footer grey while stopped',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1000, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings()..keepAliveEnabled = true;
      await tester.pumpWidget(
          host(
              SettingsPage(
                  store: store,
                  theme: theme,
                  ui: ui,
                  keepalive: _StoppedKeepAlive()),
              ui));
      await tester.pumpAndSettle();

      final stopped = tester.widget<Text>(find.text('保活服务未运行'));
      expect(stopped.style, isNull,
          reason: 'stopped keeps the footer default caption/faint style');
    });
  });

  group('UsageStatsPage', () {
    testWidgets('shows summary and per-device stats',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      await store.load();
      final d = await store.addUrl(
          'https://zcode.z.ai/remote/v4?sid=a&hash=b&t=1&name=work-pc');
      await store.touch(d.id);
      await store.touch(d.id);

      final ui = UiSettings();
      await tester.pumpWidget(
          host(UsageStatsPage(store: store, ui: ui), ui));
      await tester.pumpAndSettle();

      expect(find.text('work-pc'), findsOneWidget);
      expect(find.text('2 次'), findsOneWidget);
      expect(find.text('设备数'), findsOneWidget);
      expect(find.byType(ZSettingsGroup), findsOneWidget);
      expect(find.byType(ZSettingsCard), findsOneWidget);
    });

    testWidgets('no devices: only the full-page empty state',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      await store.load();

      final ui = UiSettings();
      await tester.pumpWidget(
          host(UsageStatsPage(store: store, ui: ui), ui));
      await tester.pumpAndSettle();

      expect(find.byType(ZEmptyState), findsOneWidget);
      expect(find.text('请先添加可用设备'), findsOneWidget);
      expect(find.byType(ZSettingsCard), findsNothing,
          reason: 'no summary card without devices');
      expect(find.text('按设备'), findsNothing,
          reason: 'no per-device group label without devices');
      expect(find.byType(ZSettingsGroup), findsNothing);
    });

    testWidgets(
        '360dp zh / en at 1.0 / 1.3 / 1.5 text scale never overflow',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = DeviceStore();
      await store.load();
      final d = await store.addUrl(
          'https://zcode.z.ai/remote/v4?sid=a&hash=b&t=1&name=work-pc');
      await store.touch(d.id);
      await store.touch(d.id);

      for (final locale in ['zh-CN', 'en-US']) {
        for (final scale in [1.0, 1.3, 1.5]) {
          final ui = UiSettings()..locale = locale;
          await tester.pumpWidget(MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            builder: (context, child) => CardTheme(
              data: zCardTheme(Theme.of(context).brightness),
              child: MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: UiSettingsProvider(settings: ui, child: child!),
              ),
            ),
            home: UsageStatsPage(store: store, ui: ui),
          ));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull,
              reason: '$locale at text scale $scale overflows');
        }
      }
    });
  });
}
