import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/state/scheduled_store.dart';
import 'package:zgo/ui/scheduled_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/device_bar.dart';
import 'package:zgo/ui/widgets/section_status.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import '../helpers/fake_device_session.dart';

/// Scheduled page migration contract (design 4.4 / implement 2.4): the
/// section-level device bar switches the pane, the no-device branch is one
/// empty status, local messages render as rows, and the FAB survives the
/// page frame's 96 bottom padding.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget page, {double textScale = 1.0}) => MaterialApp(
        theme: buildLightTheme(),
        darkTheme: buildDarkTheme(),
        builder: (context, child) => CardTheme(
          data: zCardTheme(Theme.of(context).brightness),
          child: MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: UiSettingsProvider(settings: UiSettings(), child: child!),
          ),
        ),
        home: page,
      );

  /// Two paired devices; `name` rides the URL so `params` is non-null.
  Future<(DeviceStore, Device, Device)> twoDevices() async {
    SharedPreferences.setMockInitialValues({});
    final store = DeviceStore();
    await store.load();
    final a = await store.addUrl(
        'https://zcode.z.ai/remote/v4?sid=a&hash=b&t=1&mid=m1&name=work-pc');
    final b = await store.addUrl(
        'https://zcode.z.ai/remote/v4?sid=c&hash=d&t=2&mid=m2&name=laptop');
    await store.load();
    return (store, a, b);
  }

  testWidgets('the device bar switches the pane to the chosen device',
      (tester) async {
    final (store, a, b) = await twoDevices();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    await tester.pumpWidget(host(ScheduledPage(
      devices: store,
      hub: hub,
      store: ScheduledStore(),
    )));
    await tester.pumpAndSettle();

    expect(find.byType(ZDeviceBar), findsOneWidget);
    expect(find.byKey(ValueKey('auto-pane-${a.id}')), findsOneWidget);

    await tester.tap(find.text('work-pc'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text('laptop'),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(ValueKey('auto-pane-${b.id}')), findsOneWidget);
    expect(find.byKey(ValueKey('auto-pane-${a.id}')), findsNothing);
  });

  testWidgets('no device: one empty status, no bar, no pane, no retry',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = DeviceStore();
    await store.load();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    await tester.pumpWidget(host(ScheduledPage(
      devices: store,
      hub: hub,
      store: ScheduledStore(),
    )));
    await tester.pumpAndSettle();

    expect(find.byType(ZDeviceBar), findsNothing);
    expect(find.text('请先添加可用设备'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('请先添加可用设备'),
        matching: find.byType(ZSectionStatus),
      ),
      findsOneWidget,
    );
    // The section must not render the automations pane nor any retry entry.
    expect(find.text('设备定时任务不可用'), findsNothing);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('no local messages: one empty status in the local group',
      (tester) async {
    final (store, _, _) = await twoDevices();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    await tester.pumpWidget(host(ScheduledPage(
      devices: store,
      hub: hub,
      store: ScheduledStore(),
    )));
    await tester.pumpAndSettle();

    expect(find.text('暂无定时消息'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('暂无定时消息'),
        matching: find.byType(ZSectionStatus),
      ),
      findsOneWidget,
    );
  });

  testWidgets('one message renders a row and the delete button removes it',
      (tester) async {
    // Tall viewport: the FAB floats over the bottom-right corner of the
    // default 600px surface and would swallow the row's delete tap.
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final (store, _, _) = await twoDevices();
    final scheduled = ScheduledStore();
    await scheduled.load();
    await scheduled.add(
      deviceId: 'dev-x',
      deviceLabel: 'work-pc',
      text: '提醒我提交周报',
      fireAt: DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch,
    );
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    await tester.pumpWidget(host(ScheduledPage(
      devices: store,
      hub: hub,
      store: scheduled,
    )));
    await tester.pumpAndSettle();

    expect(find.text('work-pc'), findsWidgets);
    expect(find.text('提醒我提交周报'), findsOneWidget);
    expect(find.textContaining('待发送'), findsOneWidget);

    final delete = find.widgetWithIcon(IconButton, ZSymbols.delete);
    expect(delete, findsOneWidget);
    expect(tester.widget<IconButton>(delete).tooltip, '删除');

    await tester.tap(delete);
    await tester.pumpAndSettle();
    expect(find.text('提醒我提交周报'), findsNothing);
    expect(find.text('暂无定时消息'), findsOneWidget);
  });

  testWidgets('pending status stays complete at 360dp, 1.0 and 1.3 scale',
      (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final (store, _, _) = await twoDevices();
    final scheduled = ScheduledStore();
    await scheduled.load();
    await scheduled.add(
      deviceId: 'dev-x',
      deviceLabel: 'work-pc',
      text: '提醒我提交周报',
      fireAt: DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch,
    );
    final hub = DeviceSessionHub(nativeListEnabled: () => false);

    Future<void> expectStatusComplete(double textScale) async {
      await tester.pumpWidget(host(
        ScheduledPage(devices: store, hub: hub, store: scheduled),
        textScale: textScale,
      ));
      await tester.pumpAndSettle();

      final status = find.text('待发送');
      expect(status, findsOneWidget);
      final paragraph = tester.renderObject<RenderParagraph>(status);
      expect(paragraph.didExceedMaxLines, isFalse,
          reason: 'the status word must stay complete at $textScale');
      final row = tester.getRect(find.ancestor(
        of: status,
        matching: find.byType(ZSettingsRow),
      ));
      expect(tester.getRect(status).right, lessThanOrEqualTo(row.right),
          reason: 'the status word stays inside its row at $textScale');
    }

    await expectStatusComplete(1.0);
    await expectStatusComplete(1.3);
  });

  testWidgets('the FAB survives and 360dp lays out without overflow',
      (tester) async {
    final (store, _, _) = await twoDevices();
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    final scheduled = ScheduledStore();
    await scheduled.load();
    await scheduled.add(
      deviceId: 'dev-x',
      deviceLabel: 'work-pc',
      text: 'a fairly long message body that wraps at 360dp narrow screens',
      fireAt: DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch,
    );
    await tester.pumpWidget(host(ScheduledPage(
      devices: store,
      hub: hub,
      store: scheduled,
    )));
    await tester.pumpAndSettle();

    expect(find.text('新建定时消息'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('the device bar status comes from deviceStatusMeta',
      (tester) async {
    final (store, a, _) = await twoDevices();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    final session = FakeDeviceSession(
      deviceId: a.id,
      params: a.params!,
    )..status = DeviceStatus.connecting;
    addTearDown(session.dispose);
    hub.installForTesting(session);

    await tester.pumpWidget(host(ScheduledPage(
      devices: store,
      hub: hub,
      store: ScheduledStore(),
    )));
    await tester.pumpAndSettle();

    expect(find.text('连接中…'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('连接中…'),
        matching: find.byType(ZDeviceBar),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
      'compact automation pane shows the unavailable empty state with retry',
      (tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final (store, a, _) = await twoDevices();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    final session = FakeDeviceSession(
      deviceId: a.id,
      params: a.params!,
    )..status = DeviceStatus.error;
    addTearDown(session.dispose);
    hub.installForTesting(session);

    await tester.pumpWidget(host(ScheduledPage(
      devices: store,
      hub: hub,
      store: ScheduledStore(),
    )));
    await tester.pumpAndSettle();

    expect(find.text('设备定时任务不可用'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('设备定时任务不可用'),
        matching: find.byType(ZEmptyState),
      ),
      findsOneWidget,
    );
    expect(find.text('重试'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Narrowest supported width: the compact pane's empty state must shrink
    // instead of overflowing the host list.
    tester.view.physicalSize = const Size(360, 800);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('设备定时任务不可用'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
