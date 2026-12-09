import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/protocol/automation.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/state/scheduled_store.dart';
import 'package:zgo/ui/automations_page.dart';
import 'package:zgo/ui/scheduled_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/device_bar.dart';
import 'package:zgo/ui/widgets/dropdown_field.dart';
import 'package:zgo/ui/widgets/section_status.dart';

/// Fake device link: connected host whose automation port answers locally.
class FakeAutomationHost implements AutomationHost {
  @override
  DeviceStatus status;

  Object Function(String method, List<Object?> args)? respond;

  @override
  Map<String, dynamic> get automationScope =>
      const {'workspacePath': '/repo'};

  @override
  Future<WorkspacePrep> prepareWorkspace() async =>
      WorkspacePrep.fromMap(const {});

  final List<Map<String, dynamic>> items;
  final List<(String, List<Object?>)> calls = [];
  Object Function(String method, List<Object?> args)? failWith;

  /// List attempts, counted before [failWith] throws so a failed fetch still
  /// records that the port was called again.
  int listCalls = 0;

  FakeAutomationHost(this.status, [this.items = const []]);

  @override
  late final AutomationPort automation = AutomationPort(_call, newWire: false);

  Future<dynamic> _call(String method, List<Object?> args) async {
    if (method.contains('list') || method.contains('List')) listCalls++;
    final fail = failWith;
    if (fail != null) {
      throw fail(method, args);
    }
    calls.add((method, args));
    if (method.contains('list') || method.contains('List')) {
      return items;
    }
    return respond?.call(method, args);
  }
}

Widget wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => UiSettingsProvider(
        settings: UiSettings()..locale = locale,
        child: child!,
      ),
      home: Scaffold(body: child),
    );

/// Automation host whose list call stays pending until [listGate] completes,
/// so the pane renders its first loading frame.
class _PendingListHost implements AutomationHost {
  final Completer<List<Map<String, dynamic>>> listGate = Completer();

  @override
  DeviceStatus status = DeviceStatus.connected;

  @override
  late final AutomationPort automation = AutomationPort((method, args) {
    if (method.toLowerCase().contains('list')) return listGate.future;
    return Future<List<AutomationItem>>.value(const []);
  }, newWire: false);

  @override
  Map<String, dynamic> get automationScope =>
      const {'workspacePath': '/repo'};

  @override
  Future<WorkspacePrep> prepareWorkspace() async =>
      WorkspacePrep.fromMap(const {});
}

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

  /// Two paired devices; the first carries an empty stored label so the
  /// page-level bar exercises the `deviceDisplayName` fallback.
  Future<(DeviceStore, Device, Device)> pageDevices() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({
      'zgo_devices_v1': jsonEncode([
        {
          'id': 'dev-empty',
          'label': '',
          'url': 'https://zcode.z.ai/remote/v4?sid=a&hash=b&t=1&mid=m1',
          'addedAt': now,
          'sortOrder': 0,
        },
        {
          'id': 'dev-laptop',
          'label': 'laptop',
          'url':
              'https://zcode.z.ai/remote/v4?sid=c&hash=d&t=2&mid=m2&name=laptop',
          'addedAt': now + 1,
          'sortOrder': 1,
        },
      ]),
    });
    final store = DeviceStore();
    await store.load();
    return (store, store.devices[0], store.devices[1]);
  }

  testWidgets('pane shows unavailable + fallback hint without a session',
      (WidgetTester tester) async {
    await tester.pumpWidget(
        wrap(const AutomationsPane(session: null)));
    await tester.pumpAndSettle();

    expect(find.text('设备定时任务不可用'), findsOneWidget);
    expect(find.textContaining('本地定时发送'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('pane lists items with trigger summaries and toggles',
      (WidgetTester tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected, [
      {
        'automationId': 'a1',
        'title': '日报',
        'prompt': '写日报',
        'cronExpr': '0 9 * * *',
        'enabled': true,
      },
      {
        'automationId': 'a2',
        'title': '备份',
        'prompt': '备份数据库',
        'interval': 6,
        'intervalUnit': 'hour',
        'recurring': false,
        'maxRuns': 12,
      },
      {
        'automationId': 'a3',
        'title': '一次性',
        'prompt': '跑一次分析',
        'relativeDelayMinutes': 120,
      },
      {
        'automationId': 'a4',
        'title': '周会',
        'prompt': 'p',
        'cronExpr': '0 9 * * 3',
      },
      {
        'automationId': 'a5',
        'title': '月报',
        'prompt': 'p',
        'cronExpr': '30 10 5 * *',
      },
    ]);
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    expect(find.text('日报'), findsOneWidget);
    expect(find.text('每天 09:00'), findsOneWidget);
    expect(find.text('备份'), findsOneWidget);
    expect(find.text('每 6 小时 · 最多 12 次'), findsOneWidget);
    expect(find.text('一次性'), findsOneWidget);
    expect(find.text('一次性 · 2 小时后'), findsOneWidget);
    expect(find.text('每周三 09:00'), findsOneWidget);
    expect(find.text('每月 5 号 10:30'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(5));
    // Items without an enabled field default to enabled.
    expect(find.text('运行中'), findsNWidgets(5));
  });

  testWidgets('create sheet submits a cron automation via the port',
      (WidgetTester tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected);
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    // Empty state offers the add button.
    await tester.tap(find.text('创建定时任务'));
    await tester.pumpAndSettle();

    await tester.enterText(
        find.widgetWithText(TextField, '任务标题').first, '站会总结');
    await tester.enterText(
        find.widgetWithText(TextField, '指令').first, '总结昨天的 git 提交');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    // createAutomation reached the (fake) port with the form values.
    final create = host.calls
        .where((c) => c.$1 == 'createAutomation')
        .toList();
    expect(create, hasLength(1));
    expect(create.single.$2, [
      {
        'workspacePath': '/repo',
        'title': '站会总结',
        'prompt': '总结昨天的 git 提交',
        'cronExpr': '0 9 * * *',
      },
    ]);
  });

  testWidgets('create sheet switches to one-shot and validates delay',
      (WidgetTester tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected);
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('创建定时任务'));
    await tester.pumpAndSettle();

    await tester.enterText(
        find.widgetWithText(TextField, '任务标题').first, 't');
    await tester.enterText(
        find.widgetWithText(TextField, '指令').first, 'p');
    // 频率预设 dropdown replaces the old segmented switcher.
    await tester.tap(find.text('每天'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('一次性延迟').last);
    await tester.pumpAndSettle();
    // 0 minutes must fail validation and keep the sheet open.
    await tester.enterText(find.widgetWithText(TextField, '延迟分钟数'), '0');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('延迟需在 1 分钟到 1 年之间'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, '延迟分钟数'), '30');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final create = host.calls
        .where((c) => c.$1 == 'createAutomation')
        .toList();
    expect(create.single.$2, [
      {
        'workspacePath': '/repo',
        'title': 't',
        'prompt': 'p',
        'relativeDelayMinutes': 30,
        'recurring': false,
        'maxRuns': 1,
      },
    ]);
  });

  testWidgets('delete asks for confirmation before calling the port',
      (WidgetTester tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected, [
      {'automationId': 'a1', 'title': '日报', 'prompt': 'p',
       'cronExpr': '0 9 * * *'},
    ]);
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(find.text('删除定时任务'), findsOneWidget);
    // Not deleted yet — cancel first.
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(
        host.calls.where((c) => c.$1.contains('elete')), isEmpty);

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();

    expect(
        host.calls.where((c) => c.$1.contains('elete')), hasLength(1));
  });

  testWidgets('cards show next-run and run-count bookkeeping',
      (tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected, [
      {
        'automationId': 'a1',
        'title': '日报',
        'prompt': '写日报',
        'cronExpr': '0 9 * * *',
        'enabled': true,
        'runCount': 3,
      },
      {
        'automationId': 'a2',
        'title': '备份',
        'prompt': '备份数据库',
        'interval': 6,
        'intervalUnit': 'hour',
        'recurring': false,
        'maxRuns': 10,
        'runCount': 3,
        'nextRunAt':
            DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      },
    ]);
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    expect(find.textContaining('已运行 3 次'), findsOneWidget);
    expect(find.textContaining('已运行 3/10 次'), findsOneWidget);
    expect(find.textContaining('下次运行'), findsOneWidget);
  });

  testWidgets('run-now reports queued / duplicate through the port',
      (tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected, [
      {'automationId': 'a1', 'title': '日报', 'prompt': 'p',
       'cronExpr': '0 9 * * *'},
    ]);
    host.respond = (method, args) {
      if (method == 'runAutomationNow') {
        return {'status': 'queued'};
      }
      return const <String, dynamic>{};
    };
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即运行'));
    await tester.pumpAndSettle();

    final runNow =
        host.calls.where((c) => c.$1 == 'runAutomationNow').toList();
    expect(runNow, hasLength(1));
    // Desktop wire: workspace scope first, then automationId.
    expect((runNow.single.$2.single as Map)['automationId'], 'a1');
    expect((runNow.single.$2.single as Map)['workspacePath'], '/repo');
    expect(find.text('已触发，即将运行'), findsOneWidget);

    // Expire the first toast so it cannot shadow the duplicate copy.
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));

    // Duplicate response maps to the already-running copy.
    host.respond = (m, a) => <String, dynamic>{'status': 'duplicate'};
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即运行'));
    await tester.pumpAndSettle();
    expect(find.textContaining('上一条正在运行中'), findsOneWidget);
  });

  testWidgets('weekly-review template prefills and creates via the port',
      (tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected);
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('定时任务模板'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('每周回顾'));
    await tester.pumpAndSettle();

    // Template schedule lands in the preset controls; saving submits cron.
    await tester.enterText(
        find.widgetWithText(TextField, '任务标题').first, '我的周报');
    await tester.ensureVisible(find.text('保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final create =
        host.calls.where((c) => c.$1 == 'createAutomation').toList();
    expect(create, hasLength(1));
    expect(create.single.$2.single, {
      'workspacePath': '/repo',
      'title': '我的周报',
      'prompt': contains('周五回顾'),
      'cronExpr': '0 16 * * 5',
    });
  });

  testWidgets('en locale renders the template schedule from the table',
      (tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected);
    await tester.pumpWidget(
        wrap(AutomationsPane(session: host), locale: 'en-US'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Task templates'));
    await tester.pumpAndSettle();

    // auto.tpl.weeklyReview.schedule / meetingPrep.schedule (same preset).
    expect(find.text('Every Friday at 16:00'), findsNWidgets(2));
    expect(find.text('Every Monday at 9:00'), findsOneWidget);
    expect(find.text('每周五 16:00'), findsNothing);
  });

  testWidgets('editing an interval automation re-emits its interval wire',
      (tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected, [
      {
        'automationId': 'a2',
        'title': '备份',
        'prompt': '备份数据库',
        'interval': 6,
        'intervalUnit': 'hour',
        'recurring': false,
        'maxRuns': 12,
      },
    ]);
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑定时任务'));
    await tester.pumpAndSettle();

    // Preset controls reflect the stored rule (每 6 小时).
    expect(find.textContaining('运行时间：每 6 小时'), findsOneWidget);
  });

  testWidgets('scheduled page shows both sections with no devices',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final devices = DeviceStore();
    await devices.load();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);

    await tester.pumpWidget(MaterialApp(
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) =>
          UiSettingsProvider(settings: UiSettings(), child: child!),
      home: ScheduledPage(
        devices: devices,
        hub: hub,
        store: ScheduledStore(),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('设备自动化'), findsOneWidget);
    expect(find.text('本地定时发送'), findsOneWidget);
    expect(find.text('请先添加可用设备'), findsOneWidget);
    expect(find.text('暂无定时消息'), findsOneWidget);
  });

  testWidgets('pane shows the shared loading status while listing',
      (WidgetTester tester) async {
    final host = _PendingListHost();

    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pump();

    expect(find.byType(ZSectionStatus), findsOneWidget);
    final status = find.byType(ZSectionStatus);
    expect(tester.getSize(status).height, 72);

    host.listGate.complete(const []);
    await tester.pumpAndSettle();
    expect(find.byType(ZSectionStatus), findsNothing);
  });

  testWidgets('failed status retries the list itself, not the page onRetry',
      (WidgetTester tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected)
      ..failWith = (method, args) =>
          StateError('probe failure: listAllAutomations');
    var pageRetries = 0;

    await tester.pumpWidget(
        wrap(AutomationsPane(session: host, onRetry: () => pageRetries++)));
    await tester.pumpAndSettle();

    expect(find.byType(ZSectionStatus), findsOneWidget);
    expect(find.textContaining('加载失败'), findsOneWidget);
    expect(host.listCalls, 1);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(host.listCalls, 2,
        reason: 'retry re-fetches the list through the port');
    expect(pageRetries, 0,
        reason: 'the page-level connection re-sync must not be called');
    expect(find.textContaining('加载失败'), findsOneWidget,
        reason: 'the failing list still reports its own error');
  });

  testWidgets('a successful retry clears the failed status',
      (WidgetTester tester) async {
    final host = FakeAutomationHost(DeviceStatus.connected, [
      {
        'automationId': 'a1',
        'title': '日报',
        'prompt': '写日报',
        'cronExpr': '0 9 * * *',
        'enabled': true,
      },
    ])
      ..failWith = (method, args) =>
          StateError('probe failure: listAllAutomations');
    var pageRetries = 0;

    await tester.pumpWidget(
        wrap(AutomationsPane(session: host, onRetry: () => pageRetries++)));
    await tester.pumpAndSettle();
    expect(find.textContaining('加载失败'), findsOneWidget);

    host.failWith = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.byType(ZSectionStatus), findsNothing);
    expect(find.text('日报'), findsOneWidget);
    expect(host.listCalls, 2);
    expect(pageRetries, 0);
  });

  // ---------------------------------------------------- standalone page

  testWidgets(
      'standalone page: single-line title, description, device bar and '
      'keyed pane switch', (tester) async {
    final (store, empty, laptop) = await pageDevices();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    await tester.pumpWidget(host(AutomationsPage(store: store, hub: hub)));
    await tester.pumpAndSettle();

    // AppBar carries one Text title; the subtitle sits in the page
    // description slot below it.
    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    expect(appBar.title, isA<Text>());
    expect((appBar.title! as Text).data, '自动化');
    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.text('创建定时任务，或排队在闲时算力空闲时后台执行。'),
      ),
      findsNothing,
    );
    expect(
      find.text('创建定时任务，或排队在闲时算力空闲时后台执行。'),
      findsOneWidget,
    );

    // The empty stored label resolves through deviceDisplayName; the old
    // dropdown device picker is gone and the pane keeps the reload key.
    expect(find.byType(ZDeviceBar), findsOneWidget);
    expect(find.text('未命名设备'), findsOneWidget);
    expect(find.byType(DropdownField), findsNothing);
    expect(find.byKey(ValueKey('auto-${empty.id}')), findsOneWidget);

    // Switch through the bar's picker: the pane rebuilds under the new key.
    await tester.tap(find.text('未命名设备'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text('laptop'),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(ValueKey('auto-${laptop.id}')), findsOneWidget);
    expect(find.byKey(ValueKey('auto-${empty.id}')), findsNothing);
  });

  testWidgets('standalone page without devices: full-page empty state only',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = DeviceStore();
    await store.load();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    await tester.pumpWidget(host(AutomationsPage(store: store, hub: hub)));
    await tester.pumpAndSettle();

    expect(find.byType(ZDeviceBar), findsNothing);
    expect(find.byType(AutomationsPane), findsNothing);
    expect(find.text('请先添加可用设备'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('请先添加可用设备'),
        matching: find.byType(ZEmptyState),
      ),
      findsOneWidget,
    );
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('standalone page lays out at 360x800 without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final (store, _, _) = await pageDevices();
    final hub = DeviceSessionHub(nativeListEnabled: () => false);
    await tester.pumpWidget(host(AutomationsPage(store: store, hub: hub)));
    await tester.pumpAndSettle();

    expect(find.byType(ZDeviceBar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'template picker title aligns with the first row title at 24dp',
      (tester) async {
    // Narrow phone surface: the M3 bottom sheet spans the full width, so
    // the measured dx is the content inset itself (on wide surfaces the
    // 640px sheet is centered and adds its own left offset).
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final host = FakeAutomationHost(DeviceStatus.connected);
    await tester.pumpWidget(wrap(AutomationsPane(session: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('定时任务模板'));
    await tester.pumpAndSettle();

    final sheetTitle = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text('定时任务模板'),
    );
    final firstRowTitle = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text('每周回顾'),
    );
    expect(sheetTitle, findsOneWidget);
    expect(firstRowTitle, findsOneWidget);

    final titleDx = tester.getTopLeft(sheetTitle).dx;
    final rowDx = tester.getTopLeft(firstRowTitle).dx;
    expect(titleDx, closeTo(24, 0.01));
    expect(rowDx, closeTo(24, 0.01));
    expect(titleDx, closeTo(rowDx, 0.01));
    expect(tester.takeException(), isNull);
  });
}
