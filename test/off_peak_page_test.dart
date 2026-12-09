import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/off_peak.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/ui/off_peak_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

import 'helpers/fake_device_session.dart';

/// Fake off-peak device link answering from a local table.
class FakeOffPeakHost implements OffPeakHost {
  @override
  DeviceStatus status;

  final List<Map<String, dynamic>> tasks;
  final Map<String, dynamic> statusInfo;

  /// 3.14 take-a-number probe answers (only reached with [v314]).
  final Map<String, dynamic> supportInfo;
  final Map<String, dynamic> availabilityInfo;

  /// Methods that reject with "no such method" (S4 paths).
  final Set<String> failMethods;

  /// 3.14 status gate handed to the port.
  final bool v314;

  final List<(String, List<Object?>)> calls = [];
  Object Function(String method, List<Object?> args)? failWith;

  FakeOffPeakHost(
    this.status, {
    this.tasks = const [],
    this.statusInfo = const {},
    this.supportInfo = const {},
    this.availabilityInfo = const {},
    this.failMethods = const {},
    this.v314 = false,
  });

  @override
  Map<String, dynamic> offPeakScope = const {
    'workspacePath': '/repo',
    'workspaceIdentity': 'repo-id',
  };

  @override
  Future<WorkspacePrep> prepareWorkspace() async =>
      WorkspacePrep.fromMap(const {});

  @override
  late final OffPeakPort offPeak =
      OffPeakPort(_call, newWire: false, statusV314: v314);

  Future<dynamic> _call(String method, List<Object?> args) async {
    final fail = failWith;
    if (fail != null) {
      throw fail(method, args);
    }
    if (failMethods.contains(method)) throw missing(method);
    calls.add((method, args));
    if (method == 'getCodingPlanSupport') return supportInfo;
    if (method == 'getTakeNumberAvailability') return availabilityInfo;
    if (method.contains('list') || method.contains('List')) return tasks;
    if (method.startsWith('get') || method == 'status') return statusInfo;
    return null;
  }
}

ChannelRpcError missing(String method) =>
    ChannelRpcError('no such method: $method', null);

Widget wrap(Widget child) => MaterialApp(
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) =>
          UiSettingsProvider(settings: UiSettings(), child: child!),
      home: child,
    );

Future<(DeviceStore, DeviceSessionHub)> setupDevice() async {
  SharedPreferences.setMockInitialValues({});
  final store = DeviceStore();
  await store.load();
  await store.addUrl(
      'https://zcode.z.ai/remote/v4?sid=abc&hash=xyz&t=123&mid=m1&name=songsong&app_version=3.8.1');
  return (store, DeviceSessionHub(nativeListEnabled: () => false));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('shows tasks with queue badge and view-result button',
      (WidgetTester tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, tasks: [
      {
        'offPeakTaskId': 't1',
        'title': 'CI 报告',
        'prompt': '分析 CI',
        'status': 'queued',
        'queuePosition': 2,
        'createdAt': DateTime.now().millisecondsSinceEpoch,
      },
      {
        'offPeakTaskId': 't2',
        'title': '文档检查',
        'prompt': '检查文档',
        'status': 'completed',
        'sessionId': 's-9',
        'createdAt': DateTime.now().millisecondsSinceEpoch,
        'startedAt': DateTime.now().millisecondsSinceEpoch - 600000,
        'finishedAt': DateTime.now().millisecondsSinceEpoch,
      },
    ]);

    await tester.pumpWidget(wrap(OffPeakPage(
      store: store,
      hub: hub,
      device: store.devices.first,
      hostOverride: host,
    )));
    await tester.pumpAndSettle();

    // 设置 tab shows the active queue.
    expect(find.text('CI 报告'), findsOneWidget);
    expect(find.text('排队第 2 位'), findsOneWidget); // 排队位置徽标
    expect(find.text('等待闲时算力'), findsOneWidget);
    // 历史 tab holds the terminal runs.
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.text('文档检查'), findsOneWidget);
    expect(find.text('已完成'), findsOneWidget);
    expect(find.text('打开会话'), findsOneWidget);
    expect(find.textContaining('用时 10 分钟'), findsOneWidget);
  });

  testWidgets('quota header shows remaining + earliest window',
      (WidgetTester tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, statusInfo: {
      'available': true,
      'quotaRemainingMinutes': 300,
      'earliestAvailableAt':
          DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch,
    });

    await tester.pumpWidget(wrap(OffPeakPage(
      store: store,
      hub: hub,
      device: store.devices.first,
      hostOverride: host,
    )));
    await tester.pumpAndSettle();

    expect(find.textContaining('剩余额度'), findsOneWidget);
    expect(find.textContaining('5.0 小时'), findsOneWidget);
    expect(find.textContaining('最早可用'), findsOneWidget);
  });

  testWidgets('codingPlanOnly state shows the official error copy',
      (WidgetTester tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, statusInfo: {
      'available': false,
      'reason': 'codingPlanOnly',
    });

    await tester.pumpWidget(wrap(OffPeakPage(
      store: store,
      hub: hub,
      device: store.devices.first,
      hostOverride: host,
    )));
    await tester.pumpAndSettle();

    expect(find.text('闲时任务仅向 Coding Plan 订阅用户开放'), findsOneWidget);
  });

  testWidgets('submit sheet prefills from a template and submits the wire shape',
      (WidgetTester tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected);

    await tester.pumpWidget(wrap(OffPeakPage(
      store: store,
      hub: hub,
      device: store.devices.first,
      hostOverride: host,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.text('新建闲时任务'));
    await tester.pumpAndSettle();

    // Template chip prefills title + prompt.
    await tester.tap(find.text('CI 失败与不稳定测试报告'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, '扫描最近的 CI 运行，列出失败和不稳定测试及其可能原因，并按影响范围给出修复建议。'),
        findsOneWidget);

    await tester.ensureVisible(find.text('创建闲时任务'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建闲时任务'));
    await tester.pumpAndSettle();

    final submit = host.calls
        .where((c) => c.$1 == 'run' || c.$1 == 'submit')
        .toList();
    expect(submit, hasLength(1));
    final wire = submit.single.$2.single as Map<String, dynamic>;
    expect(wire['prompt'], '扫描最近的 CI 运行，列出失败和不稳定测试及其可能原因，并按影响范围给出修复建议。');
    expect(wire['workspacePath'], '/repo');
    expect(wire['workspaceIdentity'], 'repo-id');
    expect(wire['permissionMode'], 'build');
    expect(wire['offPeakTaskId'], isNotEmpty);
  });

  testWidgets('quota failure on submit shows the official error copy',
      (WidgetTester tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected);
    host.failWith = (m, _) =>
        ChannelRpcError('monthly off-peak quota exceeded', null);

    await tester.pumpWidget(wrap(OffPeakPage(
      store: store,
      hub: hub,
      device: store.devices.first,
      hostOverride: host,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.text('新建闲时任务'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.widgetWithText(TextField, '任务指令'), '跑一次分析');
    // 完全访问 avoids the one-time full-access hint toast (it would queue
    // in front of the error snackbar).
    await tester.tap(find.text('权限模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('完全访问').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('创建闲时任务'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建闲时任务'));
    await tester.pumpAndSettle();

    expect(find.text('闲时任务额度已用完，请稍后再试'), findsOneWidget);
    // Sheet stays open for correction / cancel (FAB + sheet title both say
    // 新建闲时任务).
    expect(find.text('新建闲时任务'), findsNWidgets(2));
  });

  testWidgets('paused runs show the #{position} badge', (tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, tasks: [
      {
        'offPeakTaskId': 't1',
        'title': '暂停任务',
        'prompt': 'p',
        'status': 'paused',
        'queuePosition': 3,
      },
    ]);
    await tester.pumpWidget(wrap(OffPeakPage(
      store: store, hub: hub, device: store.devices.first, hostOverride: host,
    )));
    await tester.pumpAndSettle();

    expect(find.text('#3 已暂停'), findsOneWidget); // official paused badge
    expect(find.text('排队第 3 位'), findsNothing);
    // Official idle-task pill: pause icon in violet-600 on violet-50.
    final pause = tester.widget<Icon>(find.byIcon(ZSymbols.pause));
    expect(pause.color, ZColors.violet600);
    expect(pause.size, 16);
    final pill = tester.widget<Container>(find
        .ancestor(of: find.byIcon(ZSymbols.pause), matching: find.byType(Container))
        .first);
    expect((pill.decoration! as BoxDecoration).color, ZColors.violet50);
    expect((pill.decoration! as BoxDecoration).borderRadius,
        BorderRadius.circular(ZRadius.field));
  });

  testWidgets('queued badge uses the official moon icon + idle-task pill',
      (tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, tasks: [
      {
        'offPeakTaskId': 't1',
        'title': '排队任务',
        'prompt': 'p',
        'status': 'queued',
        'queuePosition': 2,
      },
    ]);
    await tester.pumpWidget(wrap(OffPeakPage(
      store: store, hub: hub, device: store.devices.first, hostOverride: host,
    )));
    await tester.pumpAndSettle();

    expect(find.text('排队第 2 位'), findsOneWidget); // 排队位置徽标
    final moon =
        tester.widget<Icon>(find.byIcon(ZSymbols.dark_mode));
    expect(moon.color, ZColors.violet600);
    final pill = tester.widget<Container>(find
        .ancestor(
            of: find.byIcon(ZSymbols.dark_mode),
            matching: find.byType(Container))
        .first);
    final deco = pill.decoration! as BoxDecoration;
    expect(deco.color, ZColors.violet50);
    expect(deco.borderRadius, BorderRadius.circular(ZRadius.field));
  });

  testWidgets('pause action shows the official queue hint',
      (tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, tasks: [
      {
        'offPeakTaskId': 't1',
        'title': '运行中',
        'prompt': 'p',
        'status': 'running',
      },
    ]);
    await tester.pumpWidget(wrap(OffPeakPage(
      store: store, hub: hub, device: store.devices.first, hostOverride: host,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('暂停').last);
    await tester.pumpAndSettle();

    expect(host.calls.where((c) => c.$1 == 'pause'), hasLength(1));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('暂停时长超过队列等待时限的任务，将会被重新放回队列。'),
        findsOneWidget);
  });

  testWidgets('editing an existing run submits the desktop update shape',
      (tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, tasks: [
      {
        'offPeakTaskId': 't9',
        'title': '旧指令',
        'prompt': '原始内容',
        'status': 'queued',
      },
    ]);
    await tester.pumpWidget(wrap(OffPeakPage(
      store: store, hub: hub, device: store.devices.first, hostOverride: host,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();

    expect(find.text('编辑闲时任务'), findsOneWidget);
    // Prefilled from the stored run.
    expect(find.widgetWithText(TextField, '旧指令'), findsOneWidget);

    await tester.enterText(
        find.widgetWithText(TextField, '旧指令'), '改成的新标题');
    await tester.ensureVisible(find.text('保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final updates = host.calls.where((c) => c.$1 == 'updateTask').toList();
    expect(updates, hasLength(1));
    expect(updates.single.$2.single, {
      'offPeakTaskId': 't9',
      'title': '改成的新标题',
      'prompt': '原始内容',
      'permissionMode': 'build',
      'model': null,
      'thoughtLevel': null,
    });
  });

  testWidgets('history tab deletes records through deleteHistory',
      (tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, tasks: [
      {
        'offPeakTaskId': 't2',
        'title': '已结束',
        'prompt': 'p',
        'status': 'completed',
      },
    ]);
    await tester.pumpWidget(wrap(OffPeakPage(
      store: store, hub: hub, device: store.devices.first, hostOverride: host,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除历史记录'));
    await tester.pumpAndSettle();
    // Confirm dialog.
    await tester.tap(find.text('删除历史记录').last);
    await tester.pumpAndSettle();

    expect(host.calls.where((c) => c.$1 == 'deleteHistory'), hasLength(1));
  });

  testWidgets('subscriber banner shows before the first task and dismisses',
      (tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected);
    await tester.pumpWidget(wrap(OffPeakPage(
      store: store, hub: hub, device: store.devices.first, hostOverride: host,
    )));
    await tester.pumpAndSettle();

    expect(find.textContaining('订阅用户新功能体验'), findsOneWidget);
    await tester.tap(find.byIcon(ZSymbols.close));
    await tester.pumpAndSettle();
    expect(find.textContaining('订阅用户新功能体验'), findsNothing);
  });

  testWidgets('quota exhaustion shows the reset countdown line',
      (tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, statusInfo: {
      'available': false,
      'reason': 'quota',
      'quotaResetRemainingMs':
          90 * 60 * 1000, // reads as seconds→fallback path keeps ms here
    });
    await tester.pumpWidget(wrap(OffPeakPage(
      store: store, hub: hub, device: store.devices.first, hostOverride: host,
    )));
    await tester.pumpAndSettle();

    expect(find.text('闲时任务额度已用完，请稍后再试'), findsOneWidget);
    expect(find.textContaining('可在1 小时 30 分钟后再次创建'), findsOneWidget);
  });

  testWidgets('pause and cancel route through the port',
      (WidgetTester tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connected, tasks: [
      {
        'offPeakTaskId': 't1',
        'title': '排队任务',
        'prompt': 'p',
        'status': 'queued',
        'queuePosition': 1,
      },
    ]);

    await tester.pumpWidget(wrap(OffPeakPage(
      store: store,
      hub: hub,
      device: store.devices.first,
      hostOverride: host,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消任务'));
    await tester.pumpAndSettle();
    // confirm dialog before cancelling
    await tester.tap(find.text('取消任务').last);
    await tester.pumpAndSettle();

    final cancel = host.calls.where((c) => c.$1 == 'cancel').toList();
    expect(cancel, hasLength(1));
    expect(cancel.single.$2, [
      {'offPeakTaskId': 't1'}
    ]);
  });

  testWidgets('formatTakeRemaining renders the four official tiers',
      (tester) async {
    await tester.pumpWidget(wrap(Builder(
      builder: (c) => Column(
        children: [
          Text(formatTakeRemaining(c, 30 * 1000)),
          Text(formatTakeRemaining(c, 5 * 60000)),
          Text(formatTakeRemaining(c, 2 * 3600000)),
          Text(formatTakeRemaining(c, 2 * 3600000 + 15 * 60000)),
        ],
      ),
    )));

    expect(find.text('不到 1 分钟'), findsOneWidget);
    expect(find.text('5 分钟'), findsOneWidget);
    expect(find.text('2 小时'), findsOneWidget);
    expect(find.text('2 小时 15 分钟'), findsOneWidget);
  });

  group('3.14 take-a-number header', () {
    Future<void> pumpV314(
      WidgetTester tester, {
      Map<String, dynamic> support = const {},
      Map<String, dynamic> availability = const {},
      Set<String> failMethods = const {},
    }) async {
      final (store, hub) = await setupDevice();
      final host = FakeOffPeakHost(
        DeviceStatus.connected,
        v314: true,
        supportInfo: support,
        availabilityInfo: availability,
        failMethods: failMethods,
      );
      await tester.pumpWidget(wrap(OffPeakPage(
        store: store,
        hub: hub,
        device: store.devices.first,
        hostOverride: host,
      )));
      await tester.pumpAndSettle();
    }

    testWidgets('S1 available shows the positive card, not the legacy header',
        (tester) async {
      await pumpV314(
        tester,
        support: {'supported': true},
        availability: {'canTakeNumber': true},
      );

      expect(find.text('闲时任务可用 · 取号通道开放'), findsOneWidget);
      expect(find.textContaining('剩余额度'), findsNothing);
      expect(find.textContaining('最早可用'), findsNothing);
    });

    testWidgets('S2 limit reached shows the official countdown',
        (tester) async {
      await pumpV314(
        tester,
        support: {'supported': true},
        availability: {
          'canTakeNumber': false,
          'nextTakeAt': DateTime.now()
              .add(const Duration(hours: 2, minutes: 15))
              .millisecondsSinceEpoch,
        },
      );

      expect(find.textContaining('闲时任务额度已用完，可在 2 小时 15 分钟后再次创建'),
          findsOneWidget);
    });

    testWidgets('S3 non-subscriber shows the locked card', (tester) async {
      await pumpV314(
        tester,
        support: {'supported': false},
        availability: {'canTakeNumber': false},
      );

      expect(find.text('闲时任务仅向 Coding Plan 订阅用户开放。'), findsOneWidget);
    });

    testWidgets('S4 failed probe degrades to the muted card', (tester) async {
      await pumpV314(
        tester,
        support: {'supported': true},
        failMethods: {'getTakeNumberAvailability'},
      );

      expect(find.text('暂时无法确认创建资格，请刷新后重试。'), findsOneWidget);
    });
  });

  // No hostOverride: the bar resolves the real DeviceSession from the hub and
  // renders its live status line (the override path carries no status).
  testWidgets('read-only device bar follows the session status',
      (WidgetTester tester) async {
    final (store, hub) = await setupDevice();
    final device = store.devices.first;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
    );
    addTearDown(session.dispose);
    hub.installForTesting(session);

    await tester.pumpWidget(wrap(OffPeakPage(
      store: store,
      hub: hub,
      device: device,
    )));
    await tester.pumpAndSettle();

    expect(find.text('在线'), findsOneWidget);

    session.status = DeviceStatus.error;
    hub.notifyListeners();
    await tester.pump();

    expect(find.text('连接异常'), findsOneWidget);
    expect(find.text('在线'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // Device acceptance W3: landscape (800x360 logical) leaves ~60dp above
  // the FAB while the loading column is ~72dp; the column must scroll
  // instead of overflowing. The connecting host keeps the page in the
  // loading branch with no network future in flight.
  testWidgets('landscape loading state does not overflow', (tester) async {
    final (store, hub) = await setupDevice();
    final host = FakeOffPeakHost(DeviceStatus.connecting);
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(wrap(OffPeakPage(
      store: store,
      hub: hub,
      device: store.devices.first,
      hostOverride: host,
    )));
    // No pumpAndSettle: the loading spinner animates forever.
    await tester.pump();

    expect(find.text('正在获取闲时任务…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
