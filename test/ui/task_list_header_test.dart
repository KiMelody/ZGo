import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/ui/task_list_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

import '../helpers/fake_device_session.dart';
import 'bundled_fonts.dart';

/// 360dp header row: both locales must keep the section title on one line and
/// the stats line unclipped with the bundled font (R2, variant A).
///
/// The session stays in a non-online state on purpose: the online subtitle
/// is truncated with an ellipsis at 360dp in English (registered as a standing
/// issue on the parent task), and this test measures the header row, not the
/// AppBar subtitle.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(loadBundledFonts);

  Future<(DeviceStore, Device)> setupDevice() async {
    SharedPreferences.setMockInitialValues({});
    final store = DeviceStore();
    await store.load();
    await store.addUrl(
        'https://zcode.z.ai/remote/v4?sid=abc&hash=xyz&t=123&mid=m1&name=songsong&app_version=3.8.1');
    return (store, store.devices.single);
  }

  /// Pumps the home page at the 360dp phone width ([locale] picks the table).
  Future<void> pumpHeader(WidgetTester tester, String locale) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);

    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '任务甲',
          'phase': 'completedSuccess',
          'lastActivityAt': now - 1000,
          'createdAt': now - 500000,
        },
        {
          'sessionId': 's2',
          'title': '任务乙',
          'phase': 'completedSuccess',
          'lastActivityAt': now,
          'createdAt': now - 1000,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
      ],
    );
    // Non-online on purpose: the AppBar subtitle shows the device name,
    // avoiding the known online-subtitle truncation.
    session.status = DeviceStatus.connecting;

    await tester.pumpWidget(MaterialApp(
      theme: buildDarkTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => UiSettingsProvider(
        settings: UiSettings()..locale = locale,
        child: child!,
      ),
      home: TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  void expectTitleSingleLine(WidgetTester tester, String title) {
    final titleFinder = find.text(title);
    expect(titleFinder, findsOneWidget);
    final paragraph = tester.renderObject<RenderParagraph>(titleFinder);
    final style = tester.widget<Text>(titleFinder).style!;
    final oneLineHeight = style.fontSize! * style.height!;
    expect(paragraph.didExceedMaxLines, isFalse);
    expect(
      paragraph.size.height,
      lessThanOrEqualTo(oneLineHeight + 1),
      reason: 'title box ${paragraph.size.width}x${paragraph.size.height}, '
          'one line $oneLineHeight',
    );
  }

  void expectStatsUnclipped(WidgetTester tester, String fragment) {
    final statsFinder = find.textContaining(fragment);
    expect(statsFinder, findsOneWidget);
    final paragraph = tester.renderObject<RenderParagraph>(statsFinder);
    expect(
      paragraph.didExceedMaxLines,
      isFalse,
      reason: 'stats box ${paragraph.size.width}x${paragraph.size.height}',
    );
  }

  testWidgets('zh: section header holds one title line at 360dp',
      (tester) async {
    await pumpHeader(tester, 'zh-CN');

    expectTitleSingleLine(tester, '当前设备上的工作区和任务');
    expectStatsUnclipped(tester, '个工作区');
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: section header holds one title line at 360dp',
      (tester) async {
    await pumpHeader(tester, 'en-US');

    expectTitleSingleLine(tester, 'Workspaces & tasks');
    expectStatsUnclipped(tester, 'workspaces');
    expect(tester.takeException(), isNull);
  });
}
