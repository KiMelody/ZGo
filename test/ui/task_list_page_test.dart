import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart'
    show CommandSuspendedException;
import 'package:zgo/protocol/conversation_state.dart';
import 'package:zgo/protocol/task_group_resolver.dart';
import 'package:zgo/protocol/task_groups.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/state/task_directory.dart';
import 'package:zgo/ui/chat/chat_page.dart';
import 'package:zgo/ui/desktop_settings_page.dart';
import 'package:zgo/ui/task_list_page.dart';
import 'package:zgo/ui/task_ordering.dart';
import 'package:zgo/ui/task_search_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/dropdown_field.dart';
import 'package:zgo/ui/widgets/search_field.dart';
import 'package:zgo/ui/widgets/swipe_actions.dart';
import 'package:zgo/ui/widgets/task_branch_chip.dart';

import '../helpers/fake_device_session.dart';

export '../helpers/fake_device_session.dart' show FakeDeviceSession;

/// Counts refreshTaskOverview pulls: the cadence driver is the thing under
/// test, and the base fake never connects, so the real method would no-op
/// invisibly.
class _CountingSession extends FakeDeviceSession {
  _CountingSession({
    required super.deviceId,
    required super.params,
    super.workspaces,
  });

  int overviewRefreshes = 0;

  @override
  Future<void> refreshTaskOverview({bool bypassThrottle = false}) async {
    overviewRefreshes += 1;
  }
}

Future<(DeviceStore, Device)> setupDevice() async {
  SharedPreferences.setMockInitialValues({});
  final store = DeviceStore();
  await store.load();
  await store.addUrl(
      'https://zcode.z.ai/remote/v4?sid=abc&hash=xyz&t=123&mid=m1&name=songsong&app_version=3.8.1');
  return (store, store.devices.single);
}

/// Reload whose RPC round-trip the test controls — the replace-window
/// (pointer-dead list) test holds the gate open mid-reload.
class _GatedReloadSession extends FakeDeviceSession {
  _GatedReloadSession({
    required super.deviceId,
    required super.params,
    super.entries,
    super.workspaces,
    super.relayTasks,
  });

  final Completer<void> gate = Completer<void>();

  @override
  Future<void> reloadTasks() => gate.future;

  /// The desktop-sidebar test enters the window through a row action (the
  /// dual-pane narrows no refresh button): answer the command without a
  /// client, then hang the reload on [gate].
  @override
  Future<dynamic> setTaskArchived(String sessionId, bool archived) async => {};
}

/// A [TaskGroupResolver] answering a fixed view without touching the
/// desktop index — the UI-side seam for the 3.17.1 direct-read path.
class _StubGroupResolver extends TaskGroupResolver {
  _StubGroupResolver(this.view)
      : super(
          homeOf: () => null,
          readRange: (path, offset, length) async => Uint8List(0),
        );

  final GroupedTaskView? view;

  @override
  Future<GroupedTaskView?> load() async => view;
}

GroupedTaskView groupView({
  List<TaskGroupInfo> groups = const [],
  List<TaskGroupMember> members = const [],
  Map<String, int> order = const {},
}) {
  final byGroup = <String, List<TaskGroupMember>>{};
  for (final m in members) {
    byGroup.putIfAbsent(m.groupId, () => []).add(m);
  }
  return GroupedTaskView(
    groups: groups,
    membersByGroup: byGroup,
    groupSortOrder: order,
  );
}

TaskGroupInfo groupInfo(
  String id,
  String title, {
  String color = 'blue',
  int createdAt = 5,
}) =>
    TaskGroupInfo(id: id, title: title, color: color, createdAt: createdAt);

TaskGroupMember groupMember(
  String groupId,
  String taskId, {
  String workspaceKey = 'app-id',
  int effectiveSort = 0,
}) =>
    TaskGroupMember(
      groupId: groupId,
      workspaceKey: workspaceKey,
      taskId: taskId,
      effectiveSort: effectiveSort,
    );

Widget wrap(Widget child) => MaterialApp(
      theme: buildDarkTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) =>
          UiSettingsProvider(settings: UiSettings(), child: child!),
      home: child,
    );

/// Same page wrapper with an explicit locale (new UI surfaces lock the
/// rendered en copy — i18n spec §2.10).
Widget wrapLocale(Widget child, String locale) => MaterialApp(
      theme: buildDarkTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => UiSettingsProvider(
        settings: UiSettings()..locale = locale,
        child: child!,
      ),
      home: child,
    );

/// Logical 390×844 phone viewport (below the 768 dual-pane breakpoint).
void usePhone(WidgetTester tester) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.reset);
}

/// Logical 1280×900 desktop viewport (dual-pane layout).
void useDesktop(WidgetTester tester) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(1280, 900);
  addTearDown(tester.view.reset);
}

/// The workspace card that carries [title] (name → ancestor Card; declared
/// before the first test so every card assertion shares it).
Finder cardOf(String title) => find.ancestor(
      of: find.text(title),
      matching: find.byType(Card),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('renders workspace card with tasks and phase pills',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '修复登录',
          'phase': 'running',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
        {
          'sessionId': 's2',
          'title': '写周报',
          'phase': 'completedSuccess',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    // finite pumps: the running pill's spinner never settles
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('当前设备上的工作区和任务'), findsOneWidget);
    expect(find.text('app'), findsWidgets); // workspace title from path
    expect(find.text('本地'), findsOneWidget);
    // R6: the header's second line merges 路径 · 时间 into one caption.
    expect(find.textContaining('/repo/app'), findsOneWidget);
    expect(find.text('修复登录'), findsOneWidget);
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text('已完成'), findsOneWidget);
    expect(find.textContaining('1 个工作区 · 2 个任务'), findsOneWidget);
  });

  testWidgets('overflow menu exposes the desktop settings entry',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();

    expect(find.text('桌面设置'), findsOneWidget,
        reason: 'the deskSet case branch needs a reachable menu item');
    expect(find.text('新任务默认'), findsOneWidget);
  });

  testWidgets('overflow menu opens the desktop settings page',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('桌面设置'));
    await tester.pumpAndSettle();

    expect(find.byType(DesktopSettingsPage), findsOneWidget);
  });

  testWidgets(
      'conversation workspaces own no card; rows merge into default and '
      'open under their own draft scope', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {
          'workspacePath': '/home/default',
          'workspaceIdentity': 'default-id',
          'label': 'default',
        },
        // Live 3.16.2 shape (acceptance round 1, 2026-10-22): draft rows
        // carry NO workspacePurpose — the path is the only signal.
        {
          'workspacePath': '/home/.zcode/workspace/draft-1',
          'label': 'draft-1',
        },
      ],
      relayTasks: [
        {
          'taskId': 'draft-session',
          'title': '',
          'workspacePath': '/home/.zcode/workspace/draft-1',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // Only the default workspace card exists — the draft directory is a
    // display group member, not a card of its own.
    expect(find.text('default'), findsOneWidget);
    expect(find.text('draft-1'), findsNothing);
    // Empty title renders the official untitled placeholder, not a filter.
    expect(find.text('未命名任务'), findsOneWidget);

    await tester.tap(find.text('未命名任务'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // The row keeps its true draft workspace for the bridge scope (opening
    // under the display group would dead-end commands).
    expect(session.openWorkspaceCalls, hasLength(1));
    final (ws, taskId) = session.openWorkspaceCalls.single;
    expect(workspaceKeyOf(ws), '/home/.zcode/workspace/draft-1');
    expect(taskId, 'draft-session');
    expect(find.byType(ChatPage), findsOneWidget);
  });

  testWidgets(
      'a conversation row merged into the default card carries the 「对话」 '
      'chip', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {
          'workspacePath': '/home/default',
          'workspaceIdentity': 'default-id',
          'label': 'default',
        },
        {
          'workspacePath': '/home/.zcode/workspace/draft-1',
          'label': 'draft-1',
        },
      ],
      relayTasks: [
        {
          'taskId': 'draft-session',
          'title': '纯对话',
          'workspacePath': '/home/.zcode/workspace/draft-1',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('纯对话'), findsOneWidget);
    // Row-level chip only: the default card header keeps its own kind.
    expect(find.text('对话'), findsOneWidget);
    expect(find.text('本地'), findsOneWidget);
  });

  testWidgets('an ordinary task row carries no 「对话」 chip', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '普通任务',
          'phase': 'idle',
          'lastActivityAt': now,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('普通任务'), findsOneWidget);
    expect(find.text('对话'), findsNothing);
  });

  testWidgets('awaiting + conversation renders 「等待确认」 → 「对话」 → time',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 'awaiting-draft',
          'title': '等待确认的会话',
          'phase': 'running',
          'lastActivityAt': now,
          'pendingInteraction': {'kind': 'permission'},
          'workspacePath': '/home/.zcode/workspace/draft-1',
        },
      ],
      workspaces: [
        {
          'workspacePath': '/home/default',
          'workspaceIdentity': 'default-id',
          'label': 'default',
        },
        {
          'workspacePath': '/home/.zcode/workspace/draft-1',
          'label': 'draft-1',
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final awaiting = find.text('等待确认');
    final chip = find.text('对话');
    final time = find.text('刚刚');
    expect(awaiting, findsOneWidget);
    expect(chip, findsOneWidget);
    expect(time, findsOneWidget);
    expect(
      tester.getTopLeft(awaiting).dx,
      lessThan(tester.getTopLeft(chip).dx),
    );
    expect(tester.getTopLeft(chip).dx, lessThan(tester.getTopLeft(time).dx));
  });

  testWidgets(
      'desktop sidebar hides purpose-marked conversation workspace folders',
      (tester) async {
    useDesktop(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {
          'workspacePath': '/home/default',
          'workspaceIdentity': 'default-id',
          'label': 'default',
        },
        // Future-compat shape: a desktop that DOES carry the schema enum
        // outside the draft- path convention must still merge. The live
        // 3.16.2 shape (no purpose) is covered by the test above.
        {
          'workspacePath': '/home/conv-workspace',
          'workspacePurpose': 'conversation',
          'label': 'conv-workspace',
        },
      ],
      relayTasks: [
        {
          'taskId': 'draft-session',
          'title': '对话行',
          'workspacePath': '/home/conv-workspace',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('default'), findsOneWidget);
    expect(find.text('conv-workspace'), findsNothing);
    expect(find.text('对话行'), findsOneWidget);
  });

  testWidgets(
      'a project-root workspace completed from the resolver owns a card',
      (tester) async {
    // research/07 方案 A: bootstrap misses workspaces of other desktop
    // windows; DeviceSession appends project roots as synthetic entries.
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {
          'workspacePath': '/home/default',
          'workspaceIdentity': 'default-id',
          'label': 'default',
        },
        {
          'kind': 'local',
          'label': 'chat',
          'workspacePath': r'F:\chat',
          'workspacePurpose': 'project',
        },
      ],
      relayTasks: [
        {
          'taskId': 'chat-task',
          'title': '来自其他窗口的任务',
          'workspacePath': r'F:\chat',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('chat'), findsWidgets,
        reason: 'the card label is the project name');
    // Only the active workspace starts expanded; open the completed card.
    await tester.tap(find.text('chat').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('来自其他窗口的任务'), findsOneWidget);
    expect(find.textContaining('2 个工作区'), findsOneWidget);
  });

  testWidgets('tapping a task pushes the native ChatPage (no suspend)',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '修复登录',
          'phase': 'running',
          'lastActivityAt': 1,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    final hub = DeviceSessionHub(nativeListEnabled: () => true);
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: hub,
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('修复登录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatPage), findsOneWidget);
    expect(find.text('任务会话'), findsOneWidget);
    expect(find.text('修复登录'), findsOneWidget); // chat app-bar title
  });

  testWidgets('＋ starts a draft ChatPage', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('新建任务'));
    await tester.pumpAndSettle();

    expect(find.byType(ChatPage), findsOneWidget);
    expect(find.text('新建任务'), findsWidgets); // title + tooltip
    expect(find.text('输入消息开始新任务'), findsOneWidget); // draft hint
  });

  testWidgets('empty workspace shows the empty hint', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();
    expect(find.text('暂无任务'), findsOneWidget);
  });

  testWidgets('11-01 §3: a non-active card before the first overview lands '
      'shows the loading skeleton, not the empty copy', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
      ],
    )..taskOverviewLoaded = false; // cold start: no task pull has landed
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('beta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.descendant(
          of: cardOf('beta'), matching: find.byType(CircularProgressIndicator)),
      findsOneWidget,
      reason: 'the rows are still in flight — an empty-state copy would be a '
          'lie',
    );
    expect(
      find.descendant(of: cardOf('beta'), matching: find.text('暂无任务')),
      findsNothing,
    );
  });

  testWidgets('11-01 §3: a subscribed sidecar that has not delivered its '
      'snapshot shows the skeleton', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
      ],
    );
    // beta carries one ARCHIVED relay row: it never shows in the timeline
    // half, but it makes beta a sidecar candidate. The sidecar state never
    // receives a frame → not ready.
    session.applyRelayOverview([
      {
        'taskId': 't-old',
        'title': '旧任务',
        'workspacePath': '/repo/beta',
        'workspaceIdentity': 'beta',
        'archived': true,
        'createdAt': 1,
        'updatedAt': 5,
        'displayStatus': 'idle',
      },
    ]);
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(session.sidecarReadiness['beta'], isFalse,
        reason: 'the sidecar is subscribed but has not delivered a snapshot');
    await tester.tap(find.text('beta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.descendant(
          of: cardOf('beta'), matching: find.byType(CircularProgressIndicator)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: cardOf('beta'), matching: find.text('暂无任务')),
      findsNothing,
    );
  });

  testWidgets('11-01 §3: once the overview landed, an empty relay-only card '
      'keeps the empty copy', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
      ],
    ); // taskOverviewLoaded defaults true in the fake
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('beta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.descendant(of: cardOf('beta'), matching: find.text('暂无任务')),
      findsOneWidget,
      reason: 'no sidecar subscription and a landed overview = the empty '
          'state is genuine',
    );
  });

  testWidgets('online connection shows no banner card', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();
    expect(find.text('ZCode 远程控制'), findsOneWidget);
    expect(find.text('已连接到当前桌面窗口'), findsOneWidget);
    // 连接正常时没有提示卡，也没有降级卡；列表首项是分区标题行。
    expect(find.textContaining('本次连接可以查看'), findsNothing);
    expect(find.text('原生列表不可用'), findsNothing);
    expect(find.text('当前设备上的工作区和任务'), findsOneWidget);
    final listTop = tester.getTopLeft(find.byType(ListView).first).dy;
    final headerTop =
        tester.getTopLeft(find.text('当前设备上的工作区和任务')).dy;
    expect(headerTop - listTop, lessThanOrEqualTo(16),
        reason: '连接正常时列表首项是分区标题行，不应再有卡片或 12dp 间距');
  });

  testWidgets('long-press a task row opens the action sheet', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '修复登录',
          'phase': 'running',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.longPress(find.text('修复登录'));
    // finite pumps: the running pill's spinner never settles
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('停止'), findsOneWidget);
    expect(find.text('暂停'), findsOneWidget);
    expect(find.text('恢复'), findsOneWidget);
  });

  testWidgets('the latest running task row gets the official highlight',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '旧任务',
          'phase': 'completedSuccess',
          'lastActivityAt': now - 100000,
        },
        {
          'sessionId': 's2',
          'title': '正在跑',
          'phase': 'running',
          'lastActivityAt': now,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final row = tester.widget<InkWell>(find.ancestor(
      of: find.text('正在跑'),
      matching: find.byType(InkWell),
    ));
    final material = tester.widget<Material>(find.ancestor(
      of: find.text('正在跑'),
      matching: find.byType(Material),
    ).first);
    expect(material.color, Colors.white.withValues(alpha: 0.1));
    expect(row.onLongPress, isNotNull);

    final oldRow = tester.widget<Material>(find.ancestor(
      of: find.text('旧任务'),
      matching: find.byType(Material),
    ).first);
    expect(oldRow.color, Colors.transparent);
  });

  testWidgets('dual-pane at ≥768: IDE sidebar + divider, tap opens in pane',
      (tester) async {
    useDesktop(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '修复登录',
          'phase': 'completedSuccess',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // IDE sidebar chrome — not the mobile card list.
    expect(find.text('新建任务'), findsWidgets);
    expect(find.text('搜索'), findsOneWidget);
    expect(find.text('项目'), findsOneWidget);
    expect(find.text('选择左侧任务查看会话'), findsOneWidget);
    expect(find.text('当前设备上的工作区和任务'), findsNothing);

    await tester.tap(find.text('修复登录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatPage), findsOneWidget);
    expect(find.text('任务会话'), findsOneWidget);
    final chatPage = tester.widget<ChatPage>(find.byType(ChatPage));
    expect(chatPage.embedded, isTrue);
    // Sidebar still visible side by side.
    expect(find.text('项目'), findsOneWidget);
  });

  testWidgets('desktop sidebar workspace rows carry the group palette dot '
      '(C2 parity)', (tester) async {
    useDesktop(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '修复登录',
          'phase': 'completedSuccess',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
        {
          'sessionId': 's2',
          'title': '另一个任务',
          'phase': 'completedSuccess',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
      taskGroupResolverFactory: (_) => _StubGroupResolver(groupView(
        groups: [groupInfo('g1', '重点任务组', color: 'blue')],
        members: [groupMember('g1', 's1', workspaceKey: '/repo/app')],
      )),
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // The grouped task's sidebar row carries the group's palette dot; the
    // ungrouped row stays plain. Same palette mapping as the mobile card.
    Finder dotIn(String title) => find.descendant(
          of: find.ancestor(of: find.text(title), matching: find.byType(Row)).first,
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration! as BoxDecoration).shape == BoxShape.circle,
          ),
        );

    final dot = tester.widget<Container>(dotIn('修复登录').first);
    final deco = dot.decoration! as BoxDecoration;
    expect(deco.color, ZColors.sky500);
    expect(deco.shape, BoxShape.circle);
    expect(dotIn('另一个任务'), findsNothing);
  });

  testWidgets('reload window: the list is pointer-dead until the reload RPC '
      'returns (D1)', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = _GatedReloadSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '修复登录',
          'phase': 'completedSuccess',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    IgnorePointer listGate() => tester.widget<IgnorePointer>(
        find.ancestor(
            of: find.byType(RefreshIndicator), matching: find.byType(IgnorePointer)).first);
    expect(listGate().ignoring, isFalse);

    // Refresh (now in the overflow menu, variant A) → the reload RPC hangs
    // on the gate: the window is open and the list ignores pointers.
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('刷新工作区和任务'));
    await tester.pump();
    expect(listGate().ignoring, isTrue);

    // A row tap inside the window must not open the chat.
    await tester.tap(find.text('修复登录'), warnIfMissed: false);
    await tester.pump();
    expect(find.byType(ChatPage), findsNothing);

    // RPC returns → the gate lifts and the same row opens the chat.
    session.gate.complete();
    await tester.pumpAndSettle();
    expect(listGate().ignoring, isFalse);
    await tester.tap(find.text('修复登录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(ChatPage), findsOneWidget);
  });

  testWidgets('the reload window shows a thin progress bar (B-02)',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = _GatedReloadSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '修复登录',
          'phase': 'completedSuccess',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(LinearProgressIndicator), findsNothing,
        reason: 'idle page — no replace window, no bar');

    // Refresh moved into the overflow menu (variant A).
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('刷新工作区和任务'));
    await tester.pump();
    final bars = find.byType(LinearProgressIndicator);
    expect(bars, findsOneWidget);
    expect(tester.getSize(bars).height, lessThanOrEqualTo(2),
        reason: 'a hairline trace, not a full-width band');

    session.gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing,
        reason: 'the bar leaves with the window');
  });

  testWidgets('the cadence stamps 「最后同步 hh:mm」 once a pull completes '
      '(B-02)', (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = _CountingSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // The entry pull landed: one caption line with a zero-padded clock.
    final stamp = find.textContaining(RegExp(r'^最后同步 \d{2}:\d{2}$'));
    expect(stamp, findsOneWidget);
    // Capture the card instance to prove the 30 s tick repaints only the
    // stamp text (11-19 task-list-scroll acceptance 3).
    final cardBeforeTick = tester.widget(find.byType(Card).first);

    // A tick 30s later pulls again and re-stamps the line.
    await tester.pump(const Duration(seconds: 30));
    await tester.pump();
    expect(session.overviewRefreshes, greaterThanOrEqualTo(2));
    expect(
      find.textContaining(RegExp(r'^最后同步 \d{2}:\d{2}$')),
      findsOneWidget,
    );
    expect(
      identical(cardBeforeTick, tester.widget(find.byType(Card).first)),
      isTrue,
      reason: 'the 30 s cadence must not rebuild the list/page anymore — '
          'only the ValueNotifier-driven stamp text repaints',
    );

    // Replace the page so the periodic timer is disposed.
    await tester.pumpWidget(wrap(const SizedBox.shrink()));
  });

  testWidgets('the reload bar also covers the desktop sidebar (B-02)',
      (tester) async {
    useDesktop(tester);
    final (store, device) = await setupDevice();
    final session = _GatedReloadSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '修复登录',
          'phase': 'completedSuccess',
          'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
      // A relay anchor for the same id: an anchor-less live row reads as a
      // draft, and draft rows disable every task action (no reload entry).
      relayTasks: [
        {
          'taskId': 's1',
          'title': '修复登录',
          'workspacePath': '/repo/app',
          'displayStatus': 'idle',
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // The dual-pane sidebar owns no refresh button; a row action is the
    // page-level reload entry here (archive → reloadTasks). The sheet's
    // archive ListTile is scoped inside the bottom sheet — the sidebar
    // header carries the same word.
    await tester.longPress(find.text('修复登录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final archiveItem = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.widgetWithText(ListTile, '归档'),
    );
    expect(archiveItem, findsOneWidget, reason: 'the row action sheet');
    expect(
      tester.widget<ListTile>(archiveItem).enabled,
      isTrue,
      reason: 'a session-index row is not a draft',
    );
    await tester.tap(archiveItem);
    await tester.pump();
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget,
        reason: 'the sidebar tree is the only list surface in dual-pane');

    session.gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets(
      'dual-pane landscape consumes cutout insets once (853×384, left 45/top 40)',
      (tester) async {
    // Real-device landscape surface (25019PNF3C @600dpi): MIUI top status
    // strip ~40 + punch-hole left inset ~45. Regression lock for the
    // dual-pane SafeArea: sidebar header clears the status strip, the tree
    // is not pushed right by the raw inset, and the embedded composer moves
    // with the pane instead of eating the inset a second time.
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(853, 384);
    addTearDown(tester.view.reset);

    Future<void> pumpPane({required bool cutout}) async {
      // Unmount the previous phase first: pumping a same-type root updates
      // the Element in place and the pane would keep the previously opened
      // session (its breadcrumb title duplicates the tree row).
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      tester.view.padding = cutout
          ? const FakeViewPadding(left: 45, top: 40)
          : const FakeViewPadding();
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's1',
            'title': '修复登录',
            'phase': 'completedSuccess',
            'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/app'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    Future<void> openSession() async {
      await tester.tap(find.text('修复登录'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 100));
    }

    // Cutout surface: the sidebar header starts below the status strip.
    await pumpPane(cutout: true);
    expect(
      tester.getRect(find.byIcon(ZSymbols.arrow_back)).top,
      greaterThanOrEqualTo(40),
    );
    final treeInset = tester.getTopLeft(find.text('app')).dx;
    final navInset = tester.getTopLeft(find.text('搜索')).dx;

    await openSession();
    final fieldInset = tester.getTopLeft(find.byType(TextField).first).dx;
    // C6 landscape compact header: the caption is gone on this surface;
    // anchor on the pane app-bar title instead (scoped to AppBar — the same
    // session title also exists as the sidebar tree row).
    Finder paneTitle() => find.descendant(
      of: find.byType(AppBar),
      matching: find.text('修复登录'),
    );
    final titleInset = tester.getTopLeft(paneTitle()).dx;

    // Control surface: same size, zero insets.
    await pumpPane(cutout: false);
    final treeControl = tester.getTopLeft(find.text('app')).dx;
    final navControl = tester.getTopLeft(find.text('搜索')).dx;
    await openSession();
    final fieldControl = tester.getTopLeft(find.byType(TextField).first).dx;
    final titleControl = tester.getTopLeft(paneTitle()).dx;

    // Tree-vs-nav offset back to the inset-free geometry: the tree must not
    // be pushed right by the raw horizontal inset.
    expect(treeInset - navInset, closeTo(treeControl - navControl, 2));
    // Composer offset vs the pane (title) identical on both surfaces, and
    // its absolute shift equals the pane's: the inset is consumed once for
    // the whole pane, never by the composer alone.
    expect(fieldInset - titleInset, closeTo(fieldControl - titleControl, 2));
    expect(fieldInset - fieldControl, closeTo(titleInset - titleControl, 2));
  });

  testWidgets(
      'dual-pane immersive cutout: color blocks reach the screen edge '
      '(853×384, §7.1)', (tester) async {
    // Same real-device landscape surface as above, but locking the
    // immersive form: SafeArea lives inside each column, so the sidebar
    // color block and the divider extend behind the cutout / status strip
    // (no scaffold-background color seam) while each column consumes only
    // its own screen-edge inset (left/right explicitly interleaved false).
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(853, 384);
    addTearDown(tester.view.reset);

    // Unique by construction: the only darkSidebar ColoredBox, and the
    // rounded chat card measured as the DecoratedBox inside the only
    // fromLTRB(0, 8, 8, 8) margin (getRect on the Padding itself would
    // include its own padding — the card's visual edge is the child).
    Finder sidebarBlock() => find.byWidgetPredicate(
        (w) => w is ColoredBox && w.color == ZColors.darkSidebar);
    Finder card() => find
        .descendant(
          of: find.byWidgetPredicate((w) =>
              w is Padding &&
              w.padding == const EdgeInsets.fromLTRB(0, 8, 8, 8)),
          matching: find.byType(DecoratedBox),
        )
        .first;

    Future<void> pumpPane(FakeViewPadding padding) async {
      // Unmount the previous phase first (same reason as above: in-place
      // root updates would keep the previous pane state around).
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      tester.view.padding = padding;
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': '/repo/app'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
    }

    // Control: zero insets — card hugs the right edge (8px margin), block
    // at x=0.
    await pumpPane(const FakeViewPadding());
    expect(tester.getRect(sidebarBlock()).left, 0);
    final controlCard = tester.getRect(card());
    expect(controlCard.right, 853 - 8);

    // Measured device form (left 45 / top 40): the sidebar block extends to
    // the screen edge behind the punch hole, the header clears the status
    // strip, and the card still hugs the right edge — a zero right inset
    // must not be inflated by the sidebar column's SafeArea.
    await pumpPane(const FakeViewPadding(left: 45, top: 40));
    expect(tester.getRect(sidebarBlock()).left, 0);
    expect(
      tester.getRect(find.byIcon(ZSymbols.arrow_back)).top,
      greaterThanOrEqualTo(40),
    );
    expect(tester.getRect(card()).right, 853 - 8);

    // Flipped form (right 45): the right pane consumes the right inset on
    // its own — card pulled in by exactly 45 — while its left edge (and the
    // sidebar block) stay untouched by the left column.
    await pumpPane(const FakeViewPadding(right: 45, top: 40));
    expect(tester.getRect(sidebarBlock()).left, 0);
    final flippedCard = tester.getRect(card());
    expect(flippedCard.right, 853 - 45 - 8);
    expect(flippedCard.left, controlCard.left);
  });

  testWidgets('single column below 768: official mobile header, no sidebar',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    expect(find.text('ZCode 远程控制'), findsOneWidget);
    expect(find.text('已连接到当前桌面窗口'), findsOneWidget);
    expect(find.text('当前设备上的工作区和任务'), findsOneWidget);
    expect(find.text('项目'), findsNothing);
    expect(find.text('选择左侧任务查看会话'), findsNothing);
  });

  testWidgets('desktop search nav opens the unified search page (actions '
      'tab) and picks a slash', (tester) async {
    useDesktop(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.text('搜索'));
    await tester.pumpAndSettle();

    // D6: the command sheet is retired — the sidebar entry pushes the
    // unified search page, landing on the actions tab.
    expect(find.byType(TaskSearchPage), findsOneWidget);
    expect(find.text('/compact'), findsOneWidget);
    await tester.tap(find.text('/compact'));
    await tester.pumpAndSettle();

    expect(find.byType(ChatPage), findsOneWidget);
    // The action pre-fills a NEW chat with the insert text (`/name `).
    expect(find.textContaining('/compact'), findsWidgets);
  });

  testWidgets('767 stays single column, 768 goes dual-pane', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(767, 844);
    addTearDown(tester.view.reset);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    expect(find.text('项目'), findsNothing);

    tester.view.physicalSize = const Size(768, 844);
    await tester.pump();
    expect(find.text('项目'), findsOneWidget);
  });

  // ---- collapse model (web) ----

  Future<(DeviceStore, Device, FakeDeviceSession)> setupTwoWorkspaces(
      WidgetTester tester, {
    WorkspaceOpenResult? coldFailure,
    Set<String> coldKeys = const {},
    String locale = 'zh-CN',
  }) async {
    usePhone(tester);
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
      // relay overview row for beta — the merged-source data non-active
      // workspace cards render.
      relayTasks: [
        {
          'taskId': 'rb1',
          'title': '中继任务乙',
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ],
    );
    if (coldFailure != null) {
      session.lastWorkspaceOpenFailure = coldFailure;
    }
    if (coldKeys.isNotEmpty) {
      session.coldWorkspaceKeys = coldKeys;
    }
    await tester.pumpWidget(wrapLocale(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    ), locale));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    return (store, device, session);
  }

  testWidgets('default: only the active workspace is expanded', (tester) async {
    await setupTwoWorkspaces(tester);
    // alpha (first workspace) is active → expanded with task rows.
    expect(find.text('任务甲'), findsOneWidget);
    expect(find.text('任务乙'), findsOneWidget);
    expect(
      find.descendant(
          of: cardOf('alpha'), matching: find.byIcon(ZSymbols.keyboard_arrow_up)),
      findsOneWidget,
    );
    // beta is collapsed by default (chevron down, no task rows inside).
    expect(
      find.descendant(
          of: cardOf('beta'), matching: find.byIcon(ZSymbols.keyboard_arrow_down)),
      findsOneWidget,
    );
    expect(
      find
          .descendant(of: cardOf('beta'), matching: find.text('任务甲'))
          .evaluate()
          .isEmpty,
      isTrue,
    );
  });

  testWidgets('tapping the expanded active card collapses it (both ways)',
      (tester) async {
    await setupTwoWorkspaces(tester);

    await tester.tap(find.text('alpha'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('任务甲'), findsNothing);
    expect(
      find.descendant(
          of: cardOf('alpha'), matching: find.byIcon(ZSymbols.keyboard_arrow_down)),
      findsOneWidget,
    );

    // …and tapping again re-expands it.
    await tester.tap(find.text('alpha'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('任务甲'), findsOneWidget);
  });

  testWidgets('tapping a collapsed workspace expands it without switching',
      (tester) async {
    // Mobile home: the header tap expands/collapses only —
    // switching workspaces happens when opening a task (bridge-open rides
    // the taskId).
    final (_, _, session) = await setupTwoWorkspaces(tester);

    await tester.tap(find.text('beta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // beta expanded and shows its relay-sourced row…
    expect(
      find.descendant(of: cardOf('beta'), matching: find.text('中继任务乙')),
      findsOneWidget,
    );
    // …but the active workspace did NOT change.
    expect(session.activeWorkspace?['workspaceIdentity'], 'alpha');
  });

  testWidgets(
      'a failed cross-workspace open blocks the ＋ chat push and says why',
      (tester) async {
    // The bridge could not be pointed at beta (both addressing legs failed):
    // pushing a draft chat would subscribe under alpha's scope and dead-end
    // every command. The page must stay put and show the localized copy.
    final (_, _, session) = await setupTwoWorkspaces(tester);
    session.openWorkspaceSucceeds = false;

    await tester.tap(find.descendant(
      of: cardOf('beta'),
      matching: find.byTooltip('新建任务'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatPage), findsNothing);
    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.chatNew]);
    expect(find.textContaining('该工作区未在桌面端打开'), findsOneWidget);
  });

  testWidgets(
      'a failed cross-workspace task open blocks the chat push and says why',
      (tester) async {
    final (_, _, session) = await setupTwoWorkspaces(tester);
    session.openWorkspaceSucceeds = false;

    await tester.tap(find.text('beta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.descendant(
      of: cardOf('beta'),
      matching: find.text('中继任务乙'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatPage), findsNothing);
    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.openTask]);
    expect(find.textContaining('该工作区未在桌面端打开'), findsOneWidget);
  });

  testWidgets('a workspace-unreachable failure renders localized copy',
      (tester) async {
    // R3: the session's latest failed open is a typed result, never the
    // desktop's raw refusal text.
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    )..lastWorkspaceOpenFailure =
        const WorkspaceOpenUnreachable('目标工作区不在当前桌面窗口中');
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    expect(find.textContaining('该工作区未在桌面端打开'), findsOneWidget);
    expect(find.textContaining('不在当前桌面窗口中'), findsNothing);
  });

  testWidgets(
      'a cold-runtime failure shows no banner card and marks the card',
      (tester) async {
    // 链路是通的，只是工作区的智能体运行时没有启动：这属于工作区级信息，
    // 顶部不再显示提示卡，由工作区卡片的「休眠」标记承担
    // (design 11-17-cold-workspace-badge §4/§5)。
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    )
      ..lastWorkspaceOpenFailure = const WorkspaceOpenRuntimeNotRunning(
          'ZCode Agent runtime is not running.')
      ..coldWorkspaceKeys = {'/repo/app'};
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    // 连接正常：没有提示卡，也不是降级卡。
    expect(find.textContaining('本次连接可以查看'), findsNothing);
    expect(find.text('当前工作区需在桌面端打开'), findsNothing);
    expect(find.textContaining('任务列表与静态进度可用'), findsNothing);
    expect(find.text('原生列表不可用'), findsNothing,
        reason: 'the device link is healthy — the list must not read degraded');
    expect(find.text('重试'), findsNothing,
        reason: 'no device-level retry for a workspace-local runtime');
    // The workspace card owns the cold information.
    expect(
      find.descendant(of: cardOf('/repo/app'), matching: find.text('休眠')),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
    expect(find.textContaining('该工作区未在桌面端打开'), findsNothing);
    expect(find.textContaining('runtime is not running'), findsNothing,
        reason: 'the desktop English message must never leak into the UI');
  });

  testWidgets(
      'only cold-evidence workspaces carry the marker; phase pills unchanged',
      (tester) async {
    await setupTwoWorkspaces(tester, coldKeys: {'alpha'});
    expect(
      find.descendant(of: cardOf('alpha'), matching: find.text('休眠')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: cardOf('beta'), matching: find.text('休眠')),
      findsNothing,
      reason: 'unknown is not warm: no evidence means no marker',
    );
    // The marker coexists with the phase pill; it must not replace or alter
    // the row phase copy.
    expect(
      find.descendant(of: cardOf('alpha'), matching: find.text('已完成')),
      findsWidgets,
    );
    expect(
      find.descendant(
        of: cardOf('alpha'),
        matching: find.byTooltip('新建任务'),
      ),
      findsOneWidget,
      reason: 'the title row keeps its existing actions',
    );
  });

  testWidgets('the cold marker renders its English copy', (tester) async {
    // New UI surface: lock the en table value, not just the key
    // (i18n spec §2.10).
    await setupTwoWorkspaces(
      tester,
      coldKeys: {'beta'},
      locale: 'en-US',
    );
    expect(
      find.descendant(of: cardOf('beta'), matching: find.text('asleep')),
      findsOneWidget,
    );
    expect(find.text('休眠'), findsNothing);
  });

  testWidgets('a provider-not-ready failure renders provider guidance',
      (tester) async {
    // The wake reached initializeWorkspace, which refused because the
    // desktop has no usable model provider. The banner must point at the
    // provider configuration instead of the runtime-start action.
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    )..lastWorkspaceOpenFailure =
        const WorkspaceOpenProviderNotReady('provider_not_ready');
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    expect(find.text('桌面端模型服务未就绪'), findsOneWidget);
    expect(find.textContaining('请先在桌面 ZCode 中配置模型'), findsOneWidget);
    expect(find.text('当前工作区需在桌面端打开'), findsNothing,
        reason: 'provider readiness is not the cold-runtime action');
    expect(find.textContaining('该工作区的智能体运行时未启动'), findsNothing);
    expect(find.textContaining('provider_not_ready'), findsNothing,
        reason: 'the desktop code must never leak into the UI');
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a task open that re-points the bridge shows the in-flight bar',
      (tester) async {
    // The cold-wake path can hold the open for 2-4s; the list must show the
    // same 2dp replace-window bar the reload path uses instead of reading
    // like a dead tap.
    final (_, _, session) = await setupTwoWorkspaces(
      tester,
      coldFailure: const WorkspaceOpenProviderNotReady('provider_not_ready'),
    );
    session.openWorkspaceSucceeds = false;
    session.openWorkspaceFailure =
        const WorkspaceOpenProviderNotReady('provider_not_ready');
    final gate = Completer<void>();
    session.openWorkspaceGate = gate.future;

    await tester.tap(find.text('beta'));
    await tester.pump();
    await tester.tap(find.descendant(
      of: cardOf('beta'),
      matching: find.text('中继任务乙'),
    ));
    await tester.pump();

    expect(find.byType(LinearProgressIndicator), findsWidgets,
        reason: 'the open/wake window is visible');

    gate.complete();
    await tester.pumpAndSettle();

    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.openTask]);
    expect(find.byType(SnackBar), findsNothing,
        reason: 'the provider banner is the single explanation');
    expect(find.text('桌面端模型服务未就绪'), findsOneWidget);
  });

  testWidgets('a cold-runtime failed ＋ open stays on the card marker alone',
      (tester) async {
    // "No new interaction": the card's 「休眠」 marker is the workspace-level
    // explanation, so a repeated cold failure must not stack a toast (the
    // P0 dedupe predicate is evidence-based).
    final (_, _, session) = await setupTwoWorkspaces(
      tester,
      coldFailure: const WorkspaceOpenRuntimeNotRunning(
          'ZCode Agent runtime is not running.'),
      coldKeys: {'beta'},
    );
    session.openWorkspaceSucceeds = false;
    session.openWorkspaceFailure = const WorkspaceOpenRuntimeNotRunning(
        'ZCode Agent runtime is not running.');

    await tester.tap(find.descendant(
      of: cardOf('beta'),
      matching: find.byTooltip('新建任务'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatPage), findsNothing);
    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.chatNew]);
    expect(find.textContaining('任务列表与静态进度可用'), findsNothing);
    expect(find.byType(SnackBar), findsNothing,
        reason: 'the card marker already says the runtime is cold');
    expect(
      find.descendant(of: cardOf('beta'), matching: find.text('休眠')),
      findsOneWidget,
    );
    expect(find.textContaining('该工作区未在桌面端打开'), findsNothing);
  });

  testWidgets('a cold-runtime failed task open stays on the card marker alone',
      (tester) async {
    final (_, _, session) = await setupTwoWorkspaces(
      tester,
      coldFailure: const WorkspaceOpenRuntimeNotRunning(
          'ZCode Agent runtime is not running.'),
      coldKeys: {'beta'},
    );
    session.openWorkspaceSucceeds = false;
    session.openWorkspaceFailure = const WorkspaceOpenRuntimeNotRunning(
        'ZCode Agent runtime is not running.');

    await tester.tap(find.text('beta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.descendant(
      of: cardOf('beta'),
      matching: find.text('中继任务乙'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatPage), findsNothing);
    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.openTask]);
    expect(find.textContaining('任务列表与静态进度可用'), findsNothing);
    expect(find.byType(SnackBar), findsNothing,
        reason: 'the card marker is the single explanation');
    expect(
      find.descendant(of: cardOf('beta'), matching: find.text('休眠')),
      findsOneWidget,
    );
    expect(find.textContaining('该工作区未在桌面端打开'), findsNothing);
  });

  testWidgets('a cold-runtime failed sidebar new task stays silent',
      (tester) async {
    // The wide layout's sidebar entry goes through the same failure-copy
    // helper as the card surfaces: the predicate is session evidence, not
    // banner visibility, so the cold-runtime toast is suppressed here too
    // (the wide layout has no marker surface; the list stays the state).
    useDesktop(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app', 'workspaceIdentity': 'app'},
      ],
    )..lastWorkspaceOpenFailure = const WorkspaceOpenRuntimeNotRunning(
        'ZCode Agent runtime is not running.');
    session.openWorkspaceSucceeds = false;
    session.openWorkspaceFailure = const WorkspaceOpenRuntimeNotRunning(
        'ZCode Agent runtime is not running.');
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('新建任务').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.chatNew]);
    expect(find.byType(ChatPage), findsNothing);
    expect(find.byType(SnackBar), findsNothing,
        reason: 'the cold-runtime failure is deduplicated, not toasted');
  });

  testWidgets('a transport-failure open keeps its toast', (tester) async {
    // Only the cold-runtime class is deduplicated; every other failure has
    // no workspace-level banner counterpart, so its toast is the only
    // explanation and must stay.
    final (_, _, session) = await setupTwoWorkspaces(tester);
    session.openWorkspaceSucceeds = false;
    session.openWorkspaceFailure =
        WorkspaceOpenTransportFailure(Exception('link broken'));

    await tester.tap(find.descendant(
      of: cardOf('beta'),
      matching: find.byTooltip('新建任务'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatPage), findsNothing);
    expect(find.byType(SnackBar), findsOneWidget,
        reason: 'a non-cold failure keeps its toast');
    expect(find.textContaining('该工作区未在桌面端打开'), findsOneWidget,
        reason: 'the transport failure maps to the unreachable toast copy');
  });

  testWidgets('a transport failure keeps the generic degraded banner',
      (tester) async {
    // Negative guard: only the typed cold-runtime failure earns the
    // workspace-level copy; a transport failure keeps the pre-existing
    // fallback title and its raw reason.
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    )..lastWorkspaceOpenFailure =
        WorkspaceOpenTransportFailure(Exception('link broken'));
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    expect(find.text('原生列表不可用'), findsOneWidget);
    expect(find.text('当前工作区需在桌面端打开'), findsNothing);
    expect(find.textContaining('任务列表与静态进度可用'), findsNothing);
  });

  testWidgets('the empty-list fallback keeps its own copy', (tester) async {
    // The shared fallback title stays on the no-data whole-page fallback;
    // the workspace-level cold copy must not leak into it (negative guard).
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: const [],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    expect(find.text('原生列表不可用'), findsOneWidget);
    expect(find.text('当前工作区需在桌面端打开'), findsNothing);
  });

  testWidgets('an unclassified error keeps the runtime copy off the banner',
      (tester) async {
    // Exact-variant rule: only the cold-runtime result earns the runtime
    // copy; every other failure keeps its pre-existing raw text.
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    )..error = 'ZCODE_AGENT_PROVIDER_NOT_READY: provider not ready';
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    expect(find.textContaining('该工作区的智能体运行时未启动'), findsNothing);
    expect(find.textContaining('provider not ready'), findsOneWidget);
  });

  testWidgets('a cold-runtime failure re-opens even the active workspace',
      (tester) async {
    // A failed cold open leaves the banner and the active index stale. The
    // next task tap must re-point the bridge (and clear the error on
    // success) instead of skipping straight into chat.
    final (_, _, session) = await setupTwoWorkspaces(tester);
    session.lastWorkspaceOpenFailure =
        const WorkspaceOpenRuntimeNotRunning(
            'ZCode Agent runtime is not running.');

    await tester.tap(find.text('任务甲'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(session.openWorkspaceCalls, hasLength(1));
    expect(
      session.openWorkspaceCalls.single.$1['workspaceIdentity'],
      'alpha',
      reason: 'the tap must re-open the active workspace, not skip the open',
    );
    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.openTask]);
    expect(find.byType(ChatPage), findsOneWidget);
  });

  testWidgets('a cold-runtime failure re-opens even the active ＋',
      (tester) async {
    final (_, _, session) = await setupTwoWorkspaces(tester);
    session.lastWorkspaceOpenFailure =
        const WorkspaceOpenRuntimeNotRunning(
            'ZCode Agent runtime is not running.');

    await tester.tap(find.descendant(
      of: cardOf('alpha'),
      matching: find.byTooltip('新建任务'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.chatNew]);
    expect(find.byType(ChatPage), findsOneWidget);
  });

  testWidgets(
      'a cold-runtime failure re-opens from the desktop sidebar new task',
      (tester) async {
    // The wide layout's sidebar entry is not a workspace card ＋; it must
    // honor the same typed-failure rule instead of opening a draft under a
    // stale bridge.
    useDesktop(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app', 'workspaceIdentity': 'app'},
      ],
    )..lastWorkspaceOpenFailure = const WorkspaceOpenRuntimeNotRunning(
        'ZCode Agent runtime is not running.');
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('新建任务').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(session.openWorkspacePurposes, [WorkspaceOpenPurpose.chatNew]);
    expect(find.byType(ChatPage), findsOneWidget);
  });

  testWidgets('a cleared cold-runtime failure does not force a re-open',
      (tester) async {
    // Relay re-pair (and every successful open) clears the remembered
    // failure; the tap must read the CURRENT field instead of forcing an
    // extra bridge open on every visit.
    final (_, _, session) = await setupTwoWorkspaces(tester);
    session.lastWorkspaceOpenFailure =
        const WorkspaceOpenRuntimeNotRunning(
            'ZCode Agent runtime is not running.');
    await session.openWorkspace(session.activeWorkspace!);
    session.openWorkspaceCalls.clear();

    await tester.tap(find.text('任务甲'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(session.openWorkspaceCalls, isEmpty,
        reason: 'the remembered failure is gone: no forced bridge churn');
    expect(find.byType(ChatPage), findsOneWidget);
  });

  testWidgets('an open failure never reads as online', (tester) async {
    // AppBar 副标题与降级卡都由类型化失败推导：失败的打开不得显示在线文案，
    // 分区标题行仍渲染在降级卡之后。
    usePhone(tester);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      workspaces: [
        {'workspacePath': '/repo/app'},
      ],
    )..lastWorkspaceOpenFailure =
        const WorkspaceOpenUnreachable('目标工作区不在当前桌面窗口中');
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pumpAndSettle();

    expect(find.textContaining('已连接到当前桌面窗口'), findsNothing,
        reason: 'the AppBar subtitle must not claim an online link');
    expect(find.text('当前设备上的工作区和任务'), findsOneWidget);
    expect(find.textContaining('该工作区未在桌面端打开'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('an aborted open blocks the chat without a failure copy',
      (tester) async {
    // Superseded/no-client opens are not failures: no toast, no banner for
    // them — the chat push is simply skipped.
    final (_, _, session) = await setupTwoWorkspaces(tester);
    session.openWorkspaceSucceeds = false;
    session.openWorkspaceFailure = const WorkspaceOpenAborted();

    await tester.tap(find.descendant(
      of: cardOf('beta'),
      matching: find.byTooltip('新建任务'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatPage), findsNothing);
    expect(find.textContaining('该工作区未在桌面端打开'), findsNothing);
    expect(find.textContaining('该工作区的智能体运行时未启动'), findsNothing);
  });

  testWidgets('live-ready active workspace still renders relay-only rows',
      (tester) async {
    // TaskDirectory merge anchor (CONTEXT.md「Task Directory」): relay 打底、
    // live 按 id 胜出 —— live-ready 不得把索引里没有的 relay 任务挤掉卡片。
    // 旧卡片实现是 live-ready 整面替换，曾把这样的行藏掉（C2）。
    usePhone(tester);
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
          'lastActivityAt': now,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
      ],
      // Relay-only row of the ACTIVE workspace: live index (ready, has s1)
      // does not contain ra1 — the card must still render it.
      relayTasks: [
        {
          'taskId': 'ra1',
          'title': '中继任务甲',
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(
      find.descendant(of: cardOf('alpha'), matching: find.text('任务甲')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: cardOf('alpha'), matching: find.text('中继任务甲')),
      findsOneWidget,
    );
  });

  testWidgets('default ordering sorts merged card rows by recency',
      (tester) async {
    // The directory's source order is the relay overview's with live-only
    // rows appended at the tail — the 默认(更新时间) sort must actively
    // order by lastActivityAt so a live-only row lands mid-list.
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final hour = 3600000;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      // Live-only row (no relay counterpart), 13h old — must sort between
      // the fresh and the 2-day-old relay rows, not after them.
      entries: [
        {
          'sessionId': 's1',
          'title': '中位任务',
          'phase': 'completedSuccess',
          'lastActivityAt': now - 13 * hour,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
      ],
      relayTasks: [
        {
          'taskId': 'r1',
          'title': '新中继',
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
        {
          'taskId': 'r2',
          'title': '旧中继',
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
          'displayStatus': 'idle',
          'updatedAt': now - 48 * hour,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final order = tester
        .widgetList<Text>(find.byWidgetPredicate((w) =>
            w is Text &&
            const ['新中继', '中位任务', '旧中继'].contains(w.data)))
        .map((t) => t.data)
        .toList();
    expect(order, ['新中继', '中位任务', '旧中继']);
  });

  testWidgets(
      'workspace cards order by newest task activity — wire and completed '
      '(synthesized) entries share the key (R1/R2)', (tester) async {
    // The card chip's key is max(lastActivityAt) over the card's
    // non-archived rows; the CARD ORDER must read the same data (completion
    // entries no longer default to the tail). The wire order below is the
    // broken old order — stale first, fresh synthesized last — so passing
    // requires the explicit sort.
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 1600);
    addTearDown(tester.view.reset);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    const hour = 3600000;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        // Live-only row of app: 1h old (carries its own key — the seeded
        // index is "subscribed" to the first workspace, not this one).
        {
          'sessionId': 's1',
          'title': '应用任务',
          'phase': 'completedSuccess',
          'lastActivityAt': now - hour,
          'workspacePath': '/repo/app',
          'workspaceIdentity': 'app-id',
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/stale', 'workspaceIdentity': 'stale'},
        // Keyless workspace: no path, no identity → no directory at all.
        {'label': 'orphan'},
        {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        // 3.16.2 completion entry (synthesized from the project resolver):
        // must sort by its own activity, not stay appended at the tail.
        {
          'kind': 'local',
          'label': 'chat',
          'workspacePath': r'F:\chat',
          'workspacePurpose': 'project',
        },
      ],
      relayTasks: [
        {
          'taskId': 'r-stale',
          'title': '旧中继任务',
          'workspacePath': '/repo/stale',
          'workspaceIdentity': 'stale',
          'displayStatus': 'idle',
          'updatedAt': now - 21 * hour,
        },
        {
          'taskId': 'r-chat',
          'title': '合成工作区任务',
          'workspacePath': r'F:\chat',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final order = tester
        .widgetList<Text>(find.byWidgetPredicate((w) =>
            w is Text &&
            const ['chat', 'app', 'stale', 'orphan'].contains(w.data)))
        .map((t) => t.data)
        .toList();
    expect(order, ['chat', 'app', 'stale', 'orphan']);
  });

  testWidgets(
      'empty workspaces sink below active ones, ordered by title (R1)',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 1200);
    addTearDown(tester.view.reset);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '活跃任务',
          'phase': 'completedSuccess',
          'lastActivityAt': now,
        },
      ],
      workspaces: [
        // Active first with the live row; the two empty ones arrive
        // zulu-then-bravo, so their order must come from the title
        // tiebreak, not the incoming list.
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        {'workspacePath': '/repo/zulu', 'workspaceIdentity': 'zulu'},
        {'workspacePath': '/repo/bravo', 'workspaceIdentity': 'bravo'},
      ],
      relayTasks: [
        {
          // Archived-only activity must NOT lift bravo: the card key is the
          // non-archived max, so bravo keeps the null key — below alpha,
          // and before zulu by title.
          'taskId': 'r-bravo',
          'title': '归档任务',
          'workspacePath': '/repo/bravo',
          'workspaceIdentity': 'bravo',
          'displayStatus': 'idle',
          'updatedAt': now,
          'archived': true,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final order = tester
        .widgetList<Text>(find.byWidgetPredicate((w) =>
            w is Text && const ['alpha', 'bravo', 'zulu'].contains(w.data)))
        .map((t) => t.data)
        .toList();
    expect(order, ['alpha', 'bravo', 'zulu']);
  });

  testWidgets('archive view groups follow the same activity order (R4)',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 1200);
    addTearDown(tester.view.reset);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    const hour = 3600000;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': 'alpha 活任务',
          'phase': 'completedSuccess',
          'lastActivityAt': now - hour,
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
        {'workspacePath': '/repo/gamma', 'workspaceIdentity': 'gamma'},
      ],
      relayTasks: [
        {
          'taskId': 'a-arch',
          'title': 'alpha 归档',
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
          'displayStatus': 'idle',
          'updatedAt': now - 30 * hour,
          'archived': true,
        },
        // beta has archived rows only → null key → last, despite the
        // freshest archived activity.
        {
          'taskId': 'b-arch',
          'title': 'beta 归档',
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': 'idle',
          'updatedAt': now,
          'archived': true,
        },
        {
          'taskId': 'g-live',
          'title': 'gamma 活任务',
          'workspacePath': '/repo/gamma',
          'workspaceIdentity': 'gamma',
          'displayStatus': 'idle',
          'updatedAt': now - 100 * hour,
        },
        {
          'taskId': 'g-arch',
          'title': 'gamma 归档',
          'workspacePath': '/repo/gamma',
          'workspaceIdentity': 'gamma',
          'displayStatus': 'idle',
          'updatedAt': now - 200 * hour,
          'archived': true,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看归档'));
    await tester.pumpAndSettle();

    final order = tester
        .widgetList<Text>(find.byWidgetPredicate((w) =>
            w is Text && const ['alpha', 'beta', 'gamma'].contains(w.data)))
        .map((t) => t.data)
        .toList();
    expect(order, ['alpha', 'gamma', 'beta']);
  });

  testWidgets('收起全部 collapses everything, then active re-expands alone',
      (tester) async {
    await setupTwoWorkspaces(tester);

    // Collapse-all moved into the overflow menu (variant A).
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收起全部工作区'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('任务甲'), findsNothing);
    expect(find.text('任务乙'), findsNothing);
    expect(
      find.descendant(
          of: cardOf('alpha'), matching: find.byIcon(ZSymbols.keyboard_arrow_down)),
      findsOneWidget,
    );

    // Tapping the (collapsed) active workspace expands just that one.
    await tester.tap(find.text('alpha'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('任务甲'), findsOneWidget);
  });

  testWidgets('desktop sidebar folders share the same toggle', (tester) async {
    useDesktop(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          'sessionId': 's1',
          'title': '侧栏任务',
          'phase': 'completedSuccess',
          'lastActivityAt': now,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('侧栏任务'), findsOneWidget);

    await tester.tap(find.text('alpha'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('侧栏任务'), findsNothing);

    await tester.tap(find.text('alpha'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('侧栏任务'), findsOneWidget);
  });

  testWidgets('整理任务 panel: timeline grouping and created-time sorting',
      (tester) async {
    await setupTwoWorkspaces(tester);

    await tester.tap(find.byTooltip('整理任务'));
    await tester.pumpAndSettle();
    expect(find.text('按工作区'), findsOneWidget);
    expect(find.text('按时间线'), findsOneWidget);
    expect(find.text('创建时间'), findsOneWidget);
    expect(find.text('更新时间'), findsOneWidget);

    await tester.tap(find.text('按时间线'));
    await tester.pumpAndSettle();
    // Timeline buckets appear with the workspace name in each row.
    expect(find.text('今天'), findsOneWidget);
    expect(find.text('alpha · 刚刚'), findsWidgets);

    // Sort by created time: 任务乙 (newer createdAt) now comes first.
    await tester.tap(find.text('创建时间'));
    await tester.pumpAndSettle();
    final order = tester
        .widgetList<Text>(find.byWidgetPredicate((w) =>
            w is Text &&
            (w.data == '任务甲' || w.data == '任务乙')))
        .map((t) => t.data)
        .toList();
    expect(order, ['任务乙', '任务甲']);
  });

  // ---- R4 (11-24-alignment-ui-self-fixes): home unread view ----
  group('R4 unread view', () {
    const organizePrefsKey = 'zgo_task_organize_v1';

    Future<void> pumpUnreadHome(
      WidgetTester tester, {
      required List<Map<String, dynamic>> relayTasks,
      String locale = 'zh-CN',
      Map<String, Object?>? organize,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      if (organize != null) {
        SharedPreferences.setMockInitialValues({
          organizePrefsKey: jsonEncode(organize),
        });
      }
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
          {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
        ],
        relayTasks: relayTasks,
      );
      await tester.pumpWidget(wrapLocale(
        TaskListPage(
          store: store,
          hub: DeviceSessionHub(nativeListEnabled: () => false),
          device: device,
          sessionOverride: session,
        ),
        locale,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('switching to unread lists only unread tasks once, pinned '
        'included and the pinned group hidden', (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      await pumpUnreadHome(tester, relayTasks: [
        {
          'taskId': 'u-alpha',
          'title': '未读任务',
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
          'displayStatus': 'idle',
          'updatedAt': now - 1000,
          'unreadAt': now - 500,
        },
        {
          'taskId': 'r-alpha',
          'title': '已读任务',
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
          'displayStatus': 'idle',
          'updatedAt': now - 2000,
        },
        {
          'taskId': 'u-pinned',
          'title': '置顶未读',
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': 'idle',
          'updatedAt': now - 3000,
          'unreadAt': now - 3000,
          'pinned': true,
        },
      ]);

      await tester.tap(find.byTooltip('整理任务'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按未读'));
      await tester.pumpAndSettle();

      expect(find.text('未读任务'), findsOneWidget);
      expect(find.text('置顶未读'), findsOneWidget);
      expect(find.text('已读任务'), findsNothing);
      expect(find.text('已置顶'), findsNothing);
      expect(find.text('alpha · 刚刚'), findsOneWidget);
      expect(find.text('beta · 刚刚'), findsOneWidget);
    });

    testWidgets('no unread tasks shows the empty state', (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      await pumpUnreadHome(tester, relayTasks: [
        {
          'taskId': 'r-alpha',
          'title': '已读任务',
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ]);

      await tester.tap(find.byTooltip('整理任务'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按未读'));
      await tester.pumpAndSettle();

      expect(find.text('暂无未读任务'), findsOneWidget);
      expect(find.text('已读任务'), findsNothing);
    });

    testWidgets('a persisted unread group opens the home in the unread view',
        (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      await pumpUnreadHome(
        tester,
        organize: {
          'groupBy': 'unread',
          'sortBy': 'updated',
          'cardSort': 'activity',
        },
        relayTasks: [
          {
            'taskId': 'u-alpha',
            'title': '未读任务',
            'workspacePath': '/repo/alpha',
            'workspaceIdentity': 'alpha',
            'displayStatus': 'idle',
            'updatedAt': now - 1000,
            'unreadAt': now - 500,
          },
          {
            'taskId': 'r-alpha',
            'title': '已读任务',
            'workspacePath': '/repo/alpha',
            'workspaceIdentity': 'alpha',
            'displayStatus': 'idle',
            'updatedAt': now - 2000,
          },
          {
            'taskId': 'u-pinned',
            'title': '置顶未读',
            'workspacePath': '/repo/beta',
            'workspaceIdentity': 'beta',
            'displayStatus': 'idle',
            'updatedAt': now - 3000,
            'unreadAt': now - 3000,
            'pinned': true,
          },
        ],
      );

      expect(find.text('未读任务'), findsOneWidget);
      expect(find.text('置顶未读'), findsOneWidget);
      expect(find.text('已读任务'), findsNothing);
      expect(find.text('已置顶'), findsNothing);

      await tester.tap(find.byTooltip('整理任务'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<RadioGroup<String>>(find.byType(RadioGroup<String>).first)
            .groupValue,
        'unread',
      );
    });

    testWidgets('English tidy panel uses By unread and the empty state uses '
        'No unread tasks', (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      await pumpUnreadHome(tester, locale: 'en-US', relayTasks: [
        {
          'taskId': 'r-alpha',
          'title': 'Read task',
          'workspacePath': '/repo/alpha',
          'workspaceIdentity': 'alpha',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ]);

      await tester.tap(find.byTooltip('Tidy tasks'));
      await tester.pumpAndSettle();
      expect(find.text('By unread'), findsOneWidget);

      await tester.tap(find.text('By unread'));
      await tester.pumpAndSettle();
      expect(find.text('No unread tasks'), findsOneWidget);
    });
  });

  group('providers entry capability gate (3.12.3 model-provider removal)', () {
    Future<(DeviceStore, Device, FakeDeviceSession)> setupGateSession(
      WidgetTester tester, {
      required Future<dynamic> Function(
              String channel, String method, List<Object?> args)
          channelHandler,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': '/repo/app'},
        ],
        channelHandler: channelHandler,
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      return (store, device, session);
    }

    Future<void> openOverflowMenu(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
    }

    PopupMenuItem<String> providersItem(WidgetTester tester) =>
        tester.widget<PopupMenuItem<String>>(
          find.widgetWithText(PopupMenuItem<String>, '模型设置'),
        );

    testWidgets('failed probe disables the entry with the placeholder copy',
        (tester) async {
      var getAllCalls = 0;
      final (_, _, session) = await setupGateSession(
        tester,
        channelHandler: (channel, method, args) async {
          if (channel == 'model-provider') {
            getAllCalls += 1;
            throw ChannelRpcError(
                "Channel name '$channel' timed out after 1000ms", null);
          }
          return null;
        },
      );
      // The menu itself fires this fire-and-forget; awaiting it up front
      // makes the disabled verdict deterministic for the first open.
      expect(await session.probeModelProvider(), isFalse);

      await openOverflowMenu(tester);
      expect(providersItem(tester).enabled, isFalse);
      expect(find.text('当前桌面端版本不支持'), findsOneWidget);

      // Session-lifetime cache: a re-probe (second menu open) must not
      // re-issue the channel call.
      expect(await session.probeModelProvider(), isFalse);
      expect(getAllCalls, 1);
    });

    testWidgets('successful probe keeps the entry tappable (old desktops)',
        (tester) async {
      var getAllCalls = 0;
      final (_, _, session) = await setupGateSession(
        tester,
        channelHandler: (channel, method, args) async {
          if (channel == 'model-provider') {
            getAllCalls += 1;
            return <Map<String, dynamic>>[];
          }
          return null;
        },
      );
      expect(await session.probeModelProvider(), isTrue);

      await openOverflowMenu(tester);
      expect(providersItem(tester).enabled, isTrue);
      expect(find.text('当前桌面端版本不支持'), findsNothing);

      // Success is cached for the session lifetime too.
      expect(await session.probeModelProvider(), isTrue);
      expect(getAllCalls, 1);
    });

    testWidgets('non-channel-level failure stays unknown (not cached)',
        (tester) async {
      final (_, _, session) = await setupGateSession(
        tester,
        channelHandler: (channel, method, args) async => throw StateError('boom'),
      );
      // An unrelated error proves nothing about the channel — the probe
      // reports unknown-as-available and must NOT cache it.
      expect(await session.probeModelProvider(), isTrue);
      expect(session.modelProviderAvailable, isNull);
      expect(await session.probeModelProvider(), isTrue);
    });
  });

  group('timeline task groups (3.17.1 direct read)', () {
    Future<FakeDeviceSession> setupTimeline(
      WidgetTester tester, {
      required GroupedTaskView? view,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's1',
            'title': '未分组任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now,
          },
          {
            'sessionId': 's2',
            'title': '组内任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now - 10,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
        taskGroupResolverFactory: (_) => _StubGroupResolver(view),
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      // Switch to the timeline grouping (the only grouped surface).
      await tester.tap(find.byTooltip('整理任务'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按时间线'));
      await tester.pumpAndSettle();
      return session;
    }

    GroupedTaskView groupedView() => groupView(
          groups: [groupInfo('g1', '重点任务组')],
          members: [groupMember('g1', 's2', effectiveSort: -3)],
          order: {'g1': 4},
        );

    testWidgets('grouped tasks render under a title header, rest stays flat',
        (tester) async {
      await setupTimeline(tester, view: groupedView());
      expect(find.text('重点任务组'), findsOneWidget);
      expect(find.text('组内任务'), findsOneWidget);
      // The ungrouped task keeps its day bucket — no second header set.
      expect(find.text('今天'), findsOneWidget);
      expect(find.text('未分组任务'), findsOneWidget);
    });

    testWidgets('empty groups keep the flat timeline', (tester) async {
      await setupTimeline(tester, view: groupView());
      expect(find.text('今天'), findsOneWidget);
      expect(find.text('未分组任务'), findsOneWidget);
      expect(find.text('组内任务'), findsOneWidget);
    });

    testWidgets('a desktop without the group tables keeps the flat timeline',
        (tester) async {
      await setupTimeline(tester, view: null);
      expect(find.text('今天'), findsOneWidget);
      expect(find.text('未分组任务'), findsOneWidget);
    });
  });

  group('task group member visibility (desktop renderer filters)', () {
    Future<FakeDeviceSession> pumpTimeline(
      WidgetTester tester, {
      required List<Map<String, dynamic>> workspaces,
      required List<Map<String, dynamic>> entries,
      required List<Map<String, dynamic>> relayTasks,
      required GroupedTaskView view,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: entries,
        workspaces: workspaces,
        relayTasks: relayTasks,
        taskGroupResolverFactory: (_) => _StubGroupResolver(view),
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.tap(find.byTooltip('整理任务'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按时间线'));
      await tester.pumpAndSettle();
      return session;
    }

    testWidgets('a pinned member never enters its group; the pinned card '
        'still shows it', (tester) async {
      const wsPath = r'F:\tmp\ws-a';
      final now = DateTime.now().millisecondsSinceEpoch;
      await pumpTimeline(
        tester,
        workspaces: [
          {'workspacePath': wsPath},
        ],
        entries: [
          {
            'sessionId': 's-pin',
            'title': '置顶任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now,
          },
          {
            'sessionId': 's-free',
            'title': '组内任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now - 10,
          },
        ],
        relayTasks: [
          {
            'taskId': 's-pin',
            'title': '置顶任务',
            'workspacePath': wsPath,
            'pinned': true,
            'displayStatus': 'idle',
            'updatedAt': now,
          },
        ],
        view: groupView(
          groups: [
            groupInfo('g1', '重点任务组', createdAt: 1),
            groupInfo('g2', '可见组', createdAt: 2),
          ],
          members: [
            groupMember('g1', 's-pin', workspaceKey: wsPath),
            groupMember('g2', 's-free', workspaceKey: wsPath),
          ],
          order: {'g1': 1, 'g2': 2},
        ),
      );

      expect(find.text('已置顶'), findsOneWidget);
      expect(find.text('置顶任务'), findsOneWidget,
          reason: 'the pinned card is the pinned task\'s only rendering — '
              'not the group section and not a day bucket');
      expect(find.text('重点任务组'), findsNothing,
          reason: 'the group has no visible member left, so no header');
      expect(find.text('可见组'), findsOneWidget);
      expect(find.text('组内任务'), findsOneWidget);
    });

    testWidgets('a dangling member cannot claim a same-id copy in another '
        'workspace', (tester) async {
      const wsPath = r'F:\tmp\ws-a';
      const danglingPath = r'F:\tmp\ws-b';
      final now = DateTime.now().millisecondsSinceEpoch;
      await pumpTimeline(
        tester,
        workspaces: [
          {'workspacePath': wsPath},
        ],
        entries: [
          {
            'sessionId': 's-shared',
            'title': '真身任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now,
          },
        ],
        relayTasks: const [],
        view: groupView(
          groups: [groupInfo('g1', '重点任务组', createdAt: 1)],
          members: [
            // The real copy's workspace, spelled differently (Windows
            // folding must still match).
            groupMember('g1', 's-shared', workspaceKey: r'F:/tmp/WS-A'),
            // A dangling member (no desktop row in ws-b) sharing the id.
            groupMember('g1', 's-shared', workspaceKey: danglingPath),
          ],
          order: {'g1': 1},
        ),
      );

      expect(find.text('重点任务组'), findsOneWidget);
      expect(find.text('真身任务'), findsOneWidget,
          reason: 'only the member in the directory row\'s own workspace '
              'matches; the dangling ws-b member must not render the copy '
              'a second time');
    });
  });

  group('task sheet token usage line (3.12.3)', () {
    Future<FakeDeviceSession> setupSheet(
      WidgetTester tester, {
      required Future<dynamic> Function(
              String channel, String method, List<Object?> args)
          channelHandler,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's1',
            'title': '修复登录',
            'phase': 'completedSuccess',
            'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
        channelHandler: channelHandler,
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.longPress(find.text('修复登录'));
      await tester.pumpAndSettle();
      return session;
    }

    testWidgets('shows compacted total tokens and request count',
        (tester) async {
      final session = await setupSheet(
        tester,
        channelHandler: (c, m, a) async =>
            m == 'getTaskTokenUsage'
                ? {'totalTokens': 123456, 'modelRequestCount': 12}
                : null,
      );
      expect(find.textContaining('12.3万'), findsOneWidget);
      expect(find.textContaining('12 次请求'), findsOneWidget);
      // One-shot: exactly one usage RPC fired for the sheet.
      expect(
        session.channelCalls.where((c) => c.$2 == 'getTaskTokenUsage'),
        hasLength(1),
      );
    });

    testWidgets('hides the row when the desktop rejects the call',
        (tester) async {
      await setupSheet(
        tester,
        channelHandler: (c, m, a) async {
          if (m == 'getTaskTokenUsage') {
            throw ChannelRpcError('Method not found: $m', null);
          }
          return null;
        },
      );
      expect(find.textContaining('Token 用量'), findsNothing);
      // The sheet itself still opens.
      expect(find.byType(BottomSheet), findsOneWidget);
    });

    testWidgets('a reload re-issues the usage query (cache invalidation)',
        (tester) async {
      var usage = <String, dynamic>{
        'totalTokens': 123456,
        'modelRequestCount': 12,
      };
      final session = await setupSheet(
        tester,
        channelHandler: (c, m, a) async =>
            m == 'getTaskTokenUsage' ? usage : null,
      );
      expect(find.textContaining('12.3万'), findsOneWidget);

      // Close the sheet, grow the desktop-side number, refresh the list:
      // the reload must drop the cached future, not pin the first answer.
      await tester.tapAt(const Offset(20, 30));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      usage = {'totalTokens': 234567, 'modelRequestCount': 24};
      // Refresh moved into the overflow menu (variant A).
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('刷新工作区和任务'));
      await tester.pumpAndSettle();

      // Re-open: a fresh RPC fires and the new value lands on the sheet.
      await tester.longPress(find.text('修复登录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('23.5万'), findsOneWidget);
      expect(find.textContaining('24 次请求'), findsOneWidget);
      expect(
        session.channelCalls.where((c) => c.$2 == 'getTaskTokenUsage'),
        hasLength(2),
      );
    });
  });

  testWidgets('archive view follows the relay archived bit only (R1)',
      (tester) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
      entries: [
        {
          // Live frame carrying the legacy archived field WITHOUT a relay
          // counterpart — must stay visible (relay is the sole authority).
          'sessionId': 'live1',
          'title': 'live归档假象',
          'phase': 'completedSuccess',
          'lastActivityAt': now,
          'archived': true,
        },
      ],
      workspaces: [
        {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
      ],
      relayTasks: [
        {
          'taskId': 'r1',
          'title': '真归档任务',
          'workspacePath': '/repo/app',
          'workspaceIdentity': 'app-id',
          'displayStatus': 'idle',
          'updatedAt': now - 5,
          'archived': true,
        },
      ],
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('live归档假象'), findsOneWidget);
    expect(find.text('真归档任务'), findsNothing);

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看归档'));
    await tester.pumpAndSettle();
    expect(find.text('真归档任务'), findsOneWidget);
    expect(find.text('live归档假象'), findsNothing);
  });

  group('archive delete (3.17.1 deleteArchivedTask(s))', () {
    /// One archived relay row on '/repo/app'; opens the archive view.
    Future<FakeDeviceSession> setupArchiveSession(
      WidgetTester tester, {
      String? desktopVersion,
      Future<dynamic> Function(
              String channel, String method, List<Object?> args)?
          channelHandler,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        desktopVersionOverride: desktopVersion,
        entries: const [],
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
        relayTasks: [
          {
            'taskId': 'a1',
            'title': '归档任务一',
            'workspacePath': '/repo/app',
            'workspaceIdentity': 'app-id',
            'displayStatus': 'idle',
            'updatedAt': now - 5,
            'archived': true,
          },
        ],
        channelHandler: channelHandler,
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看归档'));
      await tester.pumpAndSettle();
      return session;
    }

    testWidgets('delete-all entry shows on 3.17.1 (gate open)',
        (tester) async {
      await setupArchiveSession(tester, desktopVersion: '3.17.1');
      expect(find.text('全部删除'), findsOneWidget);
    });

    // Separate testWidgets: a second pumpWidget in the SAME test would reuse
    // the page State (archive view left open), and the entry menu read
    // 退出归档视图 instead of 查看归档.
    testWidgets('delete-all entry hides below 3.17.1 (gate closed)',
        (tester) async {
      await setupArchiveSession(tester, desktopVersion: '3.16.3');
      expect(find.text('全部删除'), findsNothing);
    });

    testWidgets('clear-archive batches per workspace scope and reports '
        'the three buckets', (tester) async {
      final batches = <Map<String, dynamic>>[];
      await setupArchiveSession(
        tester,
        desktopVersion: '3.17.1',
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'deleteArchivedTasks':
              final payload = (args.single as Map).cast<String, dynamic>();
              batches.add(payload);
              return {
                'deletedTaskIds': payload['taskIds'],
                'skippedTaskIds': const <String>[],
                'failedTaskIds': const <String>[],
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
            case 'previewArchivedTaskDeletion':
            case 'previewArchivedTaskDeletions':
            case 'permanentlyDeleteArchivedTask':
              // 3.17.1 desktop: the controller methods do not exist — the
              // tightened unknown-method wording is what degrades.
              throw ChannelRpcError('Method not found: $method', null);
          }
          return null;
        },
      );

      await tester.tap(find.text('全部删除'));
      await tester.pumpAndSettle();
      // Official confirmation copy, count-interpolated.
      expect(find.text('删除这 1 个归档会话？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '全部删除'));
      await tester.pumpAndSettle();

      // One wire batch per workspace group — the group's OWN scope.
      expect(batches, hasLength(1));
      expect(batches.single, {
        'workspacePath': '/repo/app',
        'workspaceIdentity': 'app-id',
        'taskIds': ['a1'],
      });
      // Official three-bucket result toast.
      expect(find.text('成功 1 项，失败 0 项，已变化跳过 0 项'), findsOneWidget);
      // Tombstoned locally — the row is gone before any push arrives.
      expect(find.text('归档任务一'), findsNothing);
    });

    /// Long-press → sheet → 删除 → confirm on the archived row; the callers
    /// record the wire method the page actually picked.
    Future<void> deleteViaSheet(WidgetTester tester) async {
      await tester.longPress(find.text('归档任务一'));
      await tester.pumpAndSettle();
      // The sheet's ListTile, not the row's swipe action (same label).
      await tester.tap(find.widgetWithText(ListTile, '删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
    }

    Future<dynamic> Function(String, String, List<Object?>)
        recordingHandler(List<String> methods, {Object? onArchivedDelete}) =>
            (channel, method, args) async {
              methods.add(method);
              switch (method) {
                case 'deleteArchivedTask':
                  return onArchivedDelete;
                case 'deleteTask':
                  return const {'taskId': 'a1'};
                case 'listTaskList':
                  return const {
                    'items': <dynamic>[],
                    'total': 0,
                    'hasMore': false,
                  };
                case 'listPinnedTaskIds':
                case 'listArchivedTasks':
                  return const <dynamic>[];
                case 'previewArchivedTaskDeletion':
                case 'permanentlyDeleteArchivedTask':
                  // 3.17.1 desktop: controller methods absent.
                  throw ChannelRpcError('Method not found: $method', null);
              }
              return null;
            };

    testWidgets('archived row delete routes to deleteArchivedTask on 3.17.1',
        (tester) async {
      final methods = <String>[];
      await setupArchiveSession(
        tester,
        desktopVersion: '3.17.1',
        channelHandler: recordingHandler(methods, onArchivedDelete: const {'taskId': 'a1'}),
      );

      await deleteViaSheet(tester);
      expect(methods, contains('deleteArchivedTask'));
      expect(methods, isNot(contains('deleteTask')));
      // Tombstone: the row dropped locally.
      expect(find.text('归档任务一'), findsNothing);
    });

    testWidgets('null answer (row changed underneath) skips with the toast',
        (tester) async {
      final methods = <String>[];
      await setupArchiveSession(
        tester,
        desktopVersion: '3.17.1',
        channelHandler: recordingHandler(methods, onArchivedDelete: null),
      );

      await deleteViaSheet(tester);
      expect(find.text('任务已变化，跳过删除'), findsOneWidget);
      expect(methods, isNot(contains('deleteTask')));
    });

    testWidgets('below 3.17.1 the archived row keeps the deleteTask route',
        (tester) async {
      final methods = <String>[];
      await setupArchiveSession(
        tester,
        desktopVersion: '3.16.3',
        channelHandler: recordingHandler(methods),
      );

      await deleteViaSheet(tester);
      expect(methods, contains('deleteTask'));
      expect(methods, isNot(contains('deleteArchivedTask')));
    });
  });

  group('archive view filter row (11-24 §5)', () {
    /// Two workspaces with archived rows: alpha ('归档 alpha 一' / '归档 alpha
    /// 二') and beta ('归档 Beta'). The seeds split 更新时间 and 创建时间:
    /// a-old is the newest CREATED row, a-new the newest UPDATED one, so the
    /// two orderings disagree and each assertion can tell them apart. Alpha
    /// has no live rows, so its card key is null and its group sorts after
    /// beta — stable across runs.
    Future<FakeDeviceSession> setupFilterSession(
      WidgetTester tester, {
      String desktopVersion = '3.18.0',
      Future<dynamic> Function(String, String, List<Object?>)? channelHandler,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      const hour = 3600000;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        desktopVersionOverride: desktopVersion,
        entries: [
          {
            'sessionId': 'beta-live',
            'title': 'beta 活任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now - 10 * hour,
            'workspacePath': '/repo/beta',
            'workspaceIdentity': 'beta',
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
          {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
        ],
        relayTasks: [
          {
            'taskId': 'a-old',
            'title': '归档 alpha 一',
            'workspacePath': '/repo/alpha',
            'workspaceIdentity': 'alpha',
            'displayStatus': 'idle',
            'updatedAt': now - 30 * hour,
            'createdAt': now - 2 * hour,
            'archived': true,
          },
          {
            'taskId': 'a-new',
            'title': '归档 alpha 二',
            'workspacePath': '/repo/alpha',
            'workspaceIdentity': 'alpha',
            'displayStatus': 'idle',
            'updatedAt': now - 2 * hour,
            'createdAt': now - 40 * hour,
            'archived': true,
          },
          {
            'taskId': 'b-arch',
            'title': '归档 Beta',
            'workspacePath': '/repo/beta',
            'workspaceIdentity': 'beta',
            'displayStatus': 'idle',
            'updatedAt': now - 5 * hour,
            'createdAt': now - 6 * hour,
            'archived': true,
          },
        ],
        channelHandler: channelHandler,
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      // Organize prefs land through SharedPreferences' async read.
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看归档'));
      await tester.pumpAndSettle();
      return session;
    }

    /// Row titles in list order (workspace group header labels are not
    /// matched — the titles carry the discriminator).
    List<String> archiveRowTitles(WidgetTester tester) {
      final texts = tester
          .widgetList<Text>(find.byWidgetPredicate((w) =>
              w is Text && (w.data ?? '').startsWith('归档')))
          .map((t) => t.data!)
          .toList();
      return texts;
    }

    Future<void> typeSearch(WidgetTester tester, String value) async {
      final field = find.byType(SearchField);
      expect(field, findsOneWidget);
      await tester.enterText(field, value);
      await tester.pumpAndSettle();
    }

    Future<void> pickDropdown(
      WidgetTester tester,
      String key,
      String option,
    ) async {
      final dropdown = find.byKey(ValueKey(key));
      expect(dropdown, findsOneWidget, reason: 'the $key dropdown');
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      // The overlay item; the closed button keeps its own label text.
      await tester.tap(find.text(option).last);
      await tester.pumpAndSettle();
    }

    testWidgets('search keeps only title matches, case-insensitively',
        (tester) async {
      await setupFilterSession(tester);

      await typeSearch(tester, 'BETA');
      expect(archiveRowTitles(tester), ['归档 Beta']);
      expect(find.text('永久删除筛选结果'), findsOneWidget);
      expect(find.text('全部永久删除'), findsNothing);
    });

    testWidgets('the project filter keeps the selected workspace and its '
        'dropdown options do not collapse', (tester) async {
      await setupFilterSession(tester);

      await pickDropdown(tester, 'archive-project-filter', 'alpha');
      expect(archiveRowTitles(tester), ['归档 alpha 二', '归档 alpha 一']);
      expect(find.text('永久删除筛选结果'), findsOneWidget);

      // The unfiltered source still feeds the option list.
      await tester.tap(find.byKey(const ValueKey('archive-project-filter')));
      await tester.pumpAndSettle();
      expect(find.text('beta'), findsOneWidget,
          reason: 'a filtered project must not drop the other options');
      await tester.tap(find.text('所有项目').last);
      await tester.pumpAndSettle();
      expect(archiveRowTitles(tester),
          ['归档 alpha 二', '归档 alpha 一', '归档 Beta']);
    });

    testWidgets('search and project combine; every group sorts by the '
        'archive ordering', (tester) async {
      await setupFilterSession(tester);

      await typeSearch(tester, '归档');
      await pickDropdown(tester, 'archive-project-filter', 'alpha');
      expect(archiveRowTitles(tester), ['归档 alpha 二', '归档 alpha 一']);

      // 更新时间 is newest-first; 创建时间 re-sorts by createdAt, which the
      // seeds deliberately invert.
      await pickDropdown(tester, 'archive-sort', '创建时间');
      expect(archiveRowTitles(tester), ['归档 alpha 一', '归档 alpha 二']);
      expect(find.text('永久删除筛选结果'), findsOneWidget);
    });

    testWidgets('the archive ordering is saved and survives a re-entry; '
        'the home ordering is untouched', (tester) async {
      await setupFilterSession(tester);

      await pickDropdown(tester, 'archive-sort', '创建时间');
      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString('zgo_task_organize_v1')!)
          as Map<String, dynamic>;
      expect(saved['archiveSort'], 'created');
      expect(saved['sortBy'], 'updated',
          reason: 'the archive choice must not move the home order');

      // Leave the archive view and re-enter: the choice is read back.
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('退出归档视图'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看归档'));
      await tester.pumpAndSettle();
      expect(find.text('创建时间'), findsOneWidget);
      expect(archiveRowTitles(tester),
          ['归档 alpha 一', '归档 alpha 二', '归档 Beta']);
    });

    testWidgets('3.18.0 shows the permanent-delete copy without and with '
        'a filter', (tester) async {
      await setupFilterSession(tester);
      expect(find.text('全部永久删除'), findsOneWidget);
      await typeSearch(tester, 'alpha');
      expect(find.text('永久删除筛选结果'), findsOneWidget);
      expect(find.text('全部永久删除'), findsNothing);
    });

    testWidgets('3.17.1 keeps the legacy copy and taps route straight to '
        'the legacy flow for the filtered scope', (tester) async {
      final batches = <Map<String, dynamic>>[];
      await setupFilterSession(
        tester,
        desktopVersion: '3.17.1',
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'deleteArchivedTasks':
              batches.add((args.single as Map).cast<String, dynamic>());
              return {
                'deletedTaskIds': (args.single as Map)['taskIds'],
                'skippedTaskIds': const <String>[],
                'failedTaskIds': const <String>[],
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      expect(find.text('全部删除'), findsOneWidget);
      expect(find.text('全部永久删除'), findsNothing);
      await typeSearch(tester, 'Beta');
      expect(find.text('删除筛选结果'), findsOneWidget);
      expect(find.text('全部永久删除'), findsNothing);

      await tester.tap(find.text('删除筛选结果'));
      await tester.pumpAndSettle();
      // No precheck layer on the legacy desktop: the old confirmation opens
      // with the filtered count (1).
      expect(find.text('删除这 1 个归档会话？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '全部删除'));
      await tester.pumpAndSettle();
      expect(batches, hasLength(1));
      expect(batches.single['taskIds'], ['b-arch'],
          reason: 'the filter narrows the delete scope');
    });

    testWidgets('a filtered delete sends only the filtered ids to the precheck',
        (tester) async {
      final previews = <List<Object?>>[];
      await setupFilterSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              final payload = (args.single as Map).cast<String, dynamic>();
              previews.add(payload['addresses'] as List<Object?>);
              return {
                'results': [
                  for (final address in (payload['addresses'] as List))
                    {
                      'preview': {
                        'sessionId': (address as Map)['taskId'],
                        'revision': 'rev-${address['taskId']}',
                        'sessionIds': [address['taskId']],
                        'forks': <Object?>[],
                        'retainedArtifacts': <Object?>[],
                        'deletedFiles': 0,
                        'incomplete': false,
                      },
                    },
                ],
              };
            case 'previewArchivedTaskDeletion':
            case 'permanentlyDeleteArchivedTask':
              throw StateError('not this test');
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await typeSearch(tester, 'Beta');
      await tester.tap(find.text('永久删除筛选结果'));
      await tester.pumpAndSettle();
      // Confirmation count comes from the same filtered groups.
      expect(find.text('永久删除这 1 个归档会话？'), findsOneWidget);
      expect(previews, hasLength(1));
      expect(
        (previews.single.single as Map)['taskId'],
        'b-arch',
        reason: 'the precheck must only receive the filtered rows',
      );
    });

    testWidgets('filtered empty keeps the controls and offers the no-match '
        'copy instead of the delete entry', (tester) async {
      await setupFilterSession(tester);

      await typeSearch(tester, 'zzz');
      expect(find.text('没有匹配的归档会话'), findsOneWidget);
      expect(find.text('全部永久删除'), findsNothing);
      expect(find.byType(SearchField), findsOneWidget,
          reason: 'the controls must stay so the filter can be relaxed');
    });

    testWidgets('an empty archive skips the filter row entirely',
        (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
        relayTasks: const [],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看归档'));
      await tester.pumpAndSettle();

      expect(find.text('没有归档的任务'), findsOneWidget);
      expect(find.byType(SearchField), findsNothing);
      expect(find.text('全部永久删除'), findsNothing);
    });

    testWidgets(
      'persisted archiveSort is read back on cold mount without moving home '
      'sort, and invalid values fall back to updated',
      (tester) async {
        usePhone(tester);
        final now = DateTime.now().millisecondsSinceEpoch;
        const hour = 3600000;

        Future<void> mountWithPrefs(Map<String, Object> initialPrefs) async {
          SharedPreferences.setMockInitialValues(initialPrefs);
          final store = DeviceStore();
          await store.load();
          await store.addUrl(
            'https://zcode.z.ai/remote/v4?sid=abc&hash=xyz&t=123'
            '&mid=m1&name=songsong&app_version=3.18.0',
          );
          final device = store.devices.single;
          final session = FakeDeviceSession(
            deviceId: device.id,
            params: device.params!,
            desktopVersionOverride: '3.18.0',
            workspaces: [
              {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
            ],
            relayTasks: [
              {
                'taskId': 'a-old',
                'title': '归档 alpha 一',
                'workspacePath': '/repo/alpha',
                'workspaceIdentity': 'alpha',
                'displayStatus': 'idle',
                'updatedAt': now - 30 * hour,
                'createdAt': now - 2 * hour,
                'archived': true,
              },
              {
                'taskId': 'a-new',
                'title': '归档 alpha 二',
                'workspacePath': '/repo/alpha',
                'workspaceIdentity': 'alpha',
                'displayStatus': 'idle',
                'updatedAt': now - 2 * hour,
                'createdAt': now - 40 * hour,
                'archived': true,
              },
            ],
          );
          await tester.pumpWidget(wrap(TaskListPage(
            key: UniqueKey(),
            store: store,
            hub: DeviceSessionHub(nativeListEnabled: () => false),
            device: device,
            sessionOverride: session,
          )));
          await tester.pumpAndSettle();
          await tester.tap(find.byIcon(Icons.more_vert));
          await tester.pumpAndSettle();
          await tester.tap(find.text('查看归档'));
          await tester.pumpAndSettle();
        }

        // Cold mount reads saved archiveSort = 'created'.
        await mountWithPrefs({
          'zgo_task_organize_v1': jsonEncode({
            'groupBy': 'workspace',
            'sortBy': 'updated',
            'cardSort': 'activity',
            'archiveSort': 'created',
          }),
        });
        expect(find.text('创建时间'), findsOneWidget);
        expect(archiveRowTitles(tester), ['归档 alpha 一', '归档 alpha 二']);

        // Invalid or missing archiveSort falls back safely to 'updated'.
        await mountWithPrefs({
          'zgo_task_organize_v1': jsonEncode({
            'groupBy': 'workspace',
            'sortBy': 'created',
            'cardSort': 'activity',
            'archiveSort': 'bogus',
          }),
        });
        expect(find.text('更新时间'), findsOneWidget);
        expect(archiveRowTitles(tester), ['归档 alpha 二', '归档 alpha 一']);
      },
    );

    testWidgets(
      'a disappearing selected workspace falls back to all without asserting '
      'and stays all if it reappears',
      (tester) async {
        final session = await setupFilterSession(tester);
        final originalTasks = List<Map<String, dynamic>>.from(
          session.relayTasks,
        );
        final betaOnly = [
          for (final t in originalTasks)
            if (t['workspaceIdentity'] == 'beta') t,
        ];

        await pickDropdown(tester, 'archive-project-filter', 'alpha');
        expect(archiveRowTitles(tester), ['归档 alpha 二', '归档 alpha 一']);
        expect(find.text('永久删除筛选结果'), findsOneWidget);

        // Refresh removes all archived rows in alpha.
        session.applyRelayOverview(betaOnly);
        session.notifyMergedChanged();
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final dd = tester.widget<DropdownField<String>>(
          find.byKey(const ValueKey('archive-project-filter')),
        );
        expect(dd.value, 'all');
        expect(archiveRowTitles(tester), ['归档 Beta']);
        expect(find.text('全部永久删除'), findsOneWidget);

        // Alpha reappears later: must stay at 所有项目, not re-lock to alpha.
        session.applyRelayOverview(originalTasks);
        session.notifyMergedChanged();
        await tester.pumpAndSettle();

        final ddAfter = tester.widget<DropdownField<String>>(
          find.byKey(const ValueKey('archive-project-filter')),
        );
        expect(ddAfter.value, 'all');
        expect(
          archiveRowTitles(tester),
          ['归档 alpha 二', '归档 alpha 一', '归档 Beta'],
        );
      },
    );

    testWidgets(
      'clear search restores all rows and untitled rows do not match search',
      (tester) async {
        final session = await setupFilterSession(tester);
        final now = DateTime.now().millisecondsSinceEpoch;
        session.applyRelayOverview([
          ...session.relayTasks,
          {
            'taskId': 'u1',
            'title': '',
            'workspacePath': '/repo/beta',
            'workspaceIdentity': 'beta',
            'displayStatus': 'idle',
            'updatedAt': now - 1000,
            'createdAt': now - 1000,
            'archived': true,
          },
        ]);
        session.notifyMergedChanged();
        await tester.pumpAndSettle();

        expect(find.text('未命名任务'), findsOneWidget);
        // Searching for fallback label must not match an empty title.
        await typeSearch(tester, '未命名');
        expect(find.text('没有匹配的归档会话'), findsOneWidget);
        expect(find.text('未命名任务'), findsNothing);

        // Tapping the clear button clears the query and restores everything.
        await tester.tap(find.byTooltip('清除搜索'));
        await tester.pumpAndSettle();
        expect(find.text('未命名任务'), findsOneWidget);
        expect(find.text('全部永久删除'), findsOneWidget);
        expect(find.text('永久删除筛选结果'), findsNothing);
      },
    );

    testWidgets(
      'a project-filtered delete sends only the selected workspace ids to '
      'precheck',
      (tester) async {
        final previews = <List<Object?>>[];
        await setupFilterSession(
          tester,
          channelHandler: (channel, method, args) async {
            if (method == 'previewArchivedTaskDeletions') {
              final payload = (args.single as Map).cast<String, dynamic>();
              previews.add(payload['addresses'] as List<Object?>);
              return {
                'results': [
                  for (final address in (payload['addresses'] as List))
                    {
                      'preview': {
                        'sessionId': (address as Map)['taskId'],
                        'revision': 'rev-${address['taskId']}',
                        'sessionIds': [address['taskId']],
                        'forks': <Object?>[],
                        'retainedArtifacts': <Object?>[],
                        'deletedFiles': 0,
                        'incomplete': false,
                      },
                    },
                ],
              };
            }
            return null;
          },
        );

        await pickDropdown(tester, 'archive-project-filter', 'alpha');
        await tester.tap(find.text('永久删除筛选结果'));
        await tester.pumpAndSettle();

        expect(find.text('永久删除这 2 个归档会话？'), findsOneWidget);
        expect(previews, hasLength(1));
        expect(
          [for (final a in previews.single) (a as Map)['taskId']],
          ['a-new', 'a-old'],
        );
      },
    );

    testWidgets(
      'en-US archive filter copy and 360dp narrow layout render without '
      'overflow',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final (store, device) = await setupDevice();
        final now = DateTime.now().millisecondsSinceEpoch;
        const longWs = 'very-long-workspace-repository-name-0123456789';
        final session = FakeDeviceSession(
          deviceId: device.id,
          params: device.params!,
          desktopVersionOverride: '3.18.0',
          workspaces: [
            {'workspacePath': '/repo/$longWs', 'workspaceIdentity': 'long-ws'},
          ],
          relayTasks: [
            {
              'taskId': 'a1',
              'title': 'Alpha archived task',
              'workspacePath': '/repo/$longWs',
              'workspaceIdentity': 'long-ws',
              'displayStatus': 'idle',
              'updatedAt': now - 1000,
              'createdAt': now - 2000,
              'archived': true,
            },
          ],
        );

        final ui = UiSettings()..locale = 'en-US';
        await tester.pumpWidget(UiSettingsProvider(
          settings: ui,
          child: MaterialApp(
            theme: buildLightTheme(),
            home: TaskListPage(
              store: store,
              hub: DeviceSessionHub(nativeListEnabled: () => false),
              device: device,
              sessionOverride: session,
            ),
          ),
        ));
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pumpAndSettle();
        // Discard any pre-existing AppBar PopupMenu narrow-layout warnings
        // before entering the archive view under test.
        tester.takeException();
        await tester.tap(find.text('View archive'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('Search archived sessions'), findsOneWidget);
        expect(find.text('Project'), findsOneWidget);
        expect(find.text('All projects'), findsOneWidget);
        expect(find.text('Permanently delete all'), findsOneWidget);

        // Selecting a long workspace name ellipses in 1 line without overflow.
        await pickDropdown(tester, 'archive-project-filter', longWs);
        expect(tester.takeException(), isNull);
        expect(
          find.text('Permanently delete filtered results'),
          findsOneWidget,
        );
        final selectedText = tester.widget<Text>(find.descendant(
          of: find.byKey(const ValueKey('archive-project-filter')),
          matching: find.text(longWs),
        ));
        expect(selectedText.maxLines, 1);
        expect(selectedText.overflow, TextOverflow.ellipsis);

        // Search mismatch shows the en-US noResults copy and clear tooltip.
        await typeSearch(tester, 'nomatch');
        expect(tester.takeException(), isNull);
        expect(find.text('No matching archived sessions'), findsOneWidget);
        expect(find.byTooltip('Clear search'), findsOneWidget);
      },
    );
  });

  group("task open scope follows the task's true workspace (09-19)", () {
    Future<FakeDeviceSession> setupScopeSession(
      WidgetTester tester, {
      required List<Map<String, dynamic>> workspaces,
      required List<Map<String, dynamic>> relayTasks,
      bool timeline = true,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: const [],
        workspaces: workspaces,
        relayTasks: relayTasks,
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      if (timeline) {
        await tester.tap(find.byTooltip('整理任务'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('按时间线'));
        await tester.pumpAndSettle();
        // The tidy sheet stays open on selection (existing behavior) —
        // dismiss it via the modal barrier so the rows are tappable.
        await tester.tapAt(const Offset(20, 30));
        await tester.pumpAndSettle();
      }
      return session;
    }

    Future<void> tapTask(WidgetTester tester, String title) async {
      await tester.tap(find.text(title));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('active=A + task of unlisted B: openWorkspace keyed B',
        (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = await setupScopeSession(tester, workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
      ], relayTasks: [
        {
          'taskId': 'tb1',
          'title': '整理记忆',
          'workspacePath': '/repo/beta',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ]);

      await tapTask(tester, '整理记忆');

      expect(session.openWorkspaceCalls, hasLength(1));
      final (ws, taskId) = session.openWorkspaceCalls.single;
      expect(workspaceKeyOf(ws), '/repo/beta');
      expect(taskId, 'tb1');
      expect(find.byType(ChatPage), findsOneWidget);
    });

    testWidgets('pinned card of a foreign workspace no longer rides active',
        (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = await setupScopeSession(tester,
          timeline: false,
          workspaces: [
            {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
          ],
          relayTasks: [
            {
              'taskId': 'tp1',
              'title': '置顶跨区',
              'workspacePath': '/repo/beta',
              'pinned': true,
              'displayStatus': 'idle',
              'updatedAt': now,
            },
          ]);
      // The card labels the TRUE workspace (used to show the active one).
      expect(find.textContaining('beta'), findsWidgets);

      await tapTask(tester, '置顶跨区');

      expect(session.openWorkspaceCalls, hasLength(1));
      final (ws, taskId) = session.openWorkspaceCalls.single;
      expect(workspaceKeyOf(ws), '/repo/beta');
      expect(taskId, 'tp1');
      expect(find.byType(ChatPage), findsOneWidget);
    });

    testWidgets('key semantics: task identity survives the fallback map',
        (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = await setupScopeSession(tester, workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        // Listed by path only, while the task row carries an identity: the
        // directory key ('beta-id') matches no entry and the fallback map
        // must keep the identity so the bridge opens with the same key.
        {'workspacePath': '/repo/beta'},
      ], relayTasks: [
        {
          'taskId': 'ti1',
          'title': '跨区任务',
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta-id',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ]);

      await tapTask(tester, '跨区任务');

      expect(session.openWorkspaceCalls, hasLength(1));
      final (ws, taskId) = session.openWorkspaceCalls.single;
      expect(workspaceKeyOf(ws), 'beta-id');
      expect(ws['workspaceIdentity'], 'beta-id');
      expect(ws['workspacePath'], '/repo/beta');
      expect(taskId, 'ti1');
    });

    testWidgets('key semantics: path-only task against identity-first entry',
        (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = await setupScopeSession(tester, workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta-id'},
      ], relayTasks: [
        {
          'taskId': 'tj1',
          'title': '跨区任务',
          'workspacePath': '/repo/beta',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ]);

      await tapTask(tester, '跨区任务');

      expect(session.openWorkspaceCalls, hasLength(1));
      final (ws, taskId) = session.openWorkspaceCalls.single;
      // No identity on the row — the fallback carries the path only and
      // workspaceKeyOf falls back to it (nothing fabricated).
      expect(workspaceKeyOf(ws), '/repo/beta');
      expect(ws.containsKey('workspaceIdentity'), isFalse);
      expect(taskId, 'tj1');
    });

    testWidgets('undeterminable ownership: SnackBar, no ChatPage, no reopen',
        (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = await setupScopeSession(tester, workspaces: [
        {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
      ], relayTasks: [
        {
          'taskId': 'tx1',
          'title': '无主任务',
          'displayStatus': 'idle',
          'updatedAt': now,
        },
      ]);

      await tapTask(tester, '无主任务');

      expect(session.openWorkspaceCalls, isEmpty);
      expect(find.byType(ChatPage), findsNothing);
      expect(find.text('无法确定会话归属，未打开该任务'), findsOneWidget);

      // Drain the SnackBar auto-dismiss timer.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });

    testWidgets('active-workspace card row: straight to chat, no reopen',
        (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's1',
            'title': '区内任务',
            'phase': 'completedSuccess',
            'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('区内任务'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // Identical-map judgment: the active workspace is NOT re-opened.
      expect(session.openWorkspaceCalls, isEmpty);
      expect(find.byType(ChatPage), findsOneWidget);
    });
  });

  group('task overview refresh cadence (Addendum 3)', () {
    /// Cadence page on a counting session; every caller ends its test by
    /// pumping a replacement widget so the periodic timer is disposed
    /// (flutter_test fails on pending timers otherwise).
    Future<_CountingSession> setupCadence(
      WidgetTester tester, {
      Duration interval = const Duration(milliseconds: 100),
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = _CountingSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': '/repo/app'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
        overviewInterval: interval,
      )));
      await tester.pump();
      return session;
    }

    testWidgets('pulls once on page entry', (tester) async {
      final session = await setupCadence(tester);
      expect(session.overviewRefreshes, 1);
      await tester.pumpWidget(wrap(const SizedBox.shrink()));
    });

    testWidgets('pulls periodically while visible (injected interval)',
        (tester) async {
      final session = await setupCadence(tester);
      await tester.pump(const Duration(milliseconds: 350));
      expect(session.overviewRefreshes, 4); // entry + ticks @100/200/300ms
      await tester.pumpWidget(wrap(const SizedBox.shrink()));
    });

    testWidgets('paused app stops the cadence; resumed pulls at once',
        (tester) async {
      final session = await setupCadence(tester);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 250));
      expect(session.overviewRefreshes, 1,
          reason: 'paused must stop the periodic ticks');

      tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(session.overviewRefreshes, 2,
          reason: 'resume must refresh at once, not wait out a tick');
      await tester.pump(const Duration(milliseconds: 100));
      expect(session.overviewRefreshes, 3, reason: 'the cadence re-arms');
      await tester.pumpWidget(wrap(const SizedBox.shrink()));
    });

    testWidgets('disposing the page cancels the cadence', (tester) async {
      final session = await setupCadence(tester);
      await tester.pumpWidget(wrap(const SizedBox.shrink()));
      final after = session.overviewRefreshes;
      await tester.pump(const Duration(milliseconds: 250));
      expect(session.overviewRefreshes, after);
    });
  });

  testWidgets('tidy panel opens scrollable on landscape without overflow',
      (tester) async {
    // Landscape phone surface (767 wide keeps the single-pane layout under
    // the 768 dual-pane breakpoint; 390 tall is the P0 height budget).
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(767, 390);
    addTearDown(tester.view.reset);
    final (store, device) = await setupDevice();
    final session = FakeDeviceSession(
      deviceId: device.id,
      params: device.params!,
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
    )));
    await tester.pump();

    await tester.tap(find.byTooltip('整理任务').first);
    await tester.pumpAndSettle();

    // No RenderFlex overflow on the 390px-tall landscape surface, and the
    // sheet body rides the capped scrollable skeleton.
    expect(tester.takeException(), isNull);
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );
    // The radio rows stay reachable through the scroll.
    await tester.scrollUntilVisible(
      find.text('排序方式'),
      200,
      scrollable: find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(Scrollable),
      ),
    );
  });

  // ---- C1 (10-05): draft-aware task list + delete routing ----
  //
  // A fork draft exists ONLY in the live sessions-index (no registry
  // anchor): task mutations can never resolve it (matches=0, live evidence
  // 12.png) while the V4 deleteSession command can (A-2). The sheet gates
  // the four registry ops on draft rows; the delete confirm routes drafts
  // straight to deleteSession and falls back to it once when a registered
  // row's registry resolve comes back empty.
  group('C1 draft-aware list: sheet gating + delete routing', () {
    // The session goes through hub.installForTesting (not sessionOverride)
    // so session notifications rebuild the page — the tombstone-driven
    // instant row removal is part of what these tests assert.
    Future<(DeviceStore, Device, FakeDeviceSession)> setupC1(
      WidgetTester tester, {
      required List<Map<String, dynamic>> relayTasks,
      Future<dynamic> Function(String channel, String method,
              List<Object?> args)?
          channelHandler,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 'fork1',
            'title': 'Fork 草稿',
            'phase': 'completedSuccess',
            'lastActivityAt': now,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
        relayTasks: relayTasks,
        channelHandler: channelHandler,
      );
      final hub = DeviceSessionHub(nativeListEnabled: () => false)
        ..installForTesting(session);
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: hub,
        device: device,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      return (store, device, session);
    }

    // Registered (relay-anchored) twin of the fixture row: same id, so the
    // directory merge anchors it and sessionOnlyIds must NOT contain it.
    Map<String, dynamic> registeredRelayRow() => {
          'taskId': 'fork1',
          'title': 'Fork 草稿',
          'workspacePath': '/repo/app',
          'workspaceIdentity': 'app-id',
          'displayStatus': 'idle',
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
        };

    Finder sheetTile(String label) => find.widgetWithText(ListTile, label);

    /// long-press → sheet → 删除 → confirm dialog → danger button.
    Future<void> deleteViaSheet(WidgetTester tester) async {
      await tester.longPress(find.text('Fork 草稿'));
      await tester.pumpAndSettle();
      await tester.tap(sheetTile('删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
    }

    testWidgets('draft row: the four registry ops are disabled, delete stays',
        (tester) async {
      // No relay row → the live-only row is a draft (sessionOnlyIds).
      final (_, _, session) = await setupC1(tester, relayTasks: const []);
      await tester.longPress(find.text('Fork 草稿'));
      await tester.pumpAndSettle();

      expect(tester.widget<ListTile>(sheetTile('置顶')).enabled, isFalse);
      expect(tester.widget<ListTile>(sheetTile('重命名')).enabled, isFalse);
      expect(tester.widget<ListTile>(sheetTile('归档')).enabled, isFalse);
      expect(
          tester.widget<ListTile>(sheetTile('标记为未读')).enabled, isFalse);
      expect(tester.widget<ListTile>(sheetTile('删除')).enabled, isTrue);

      // A disabled tile must not fire its registry mutation.
      await tester.tap(sheetTile('置顶'));
      await tester.pumpAndSettle();
      expect(
        session.channelCalls.where((c) => c.$2 == 'setTaskPinned'),
        isEmpty,
      );
    });

    testWidgets('registered row: the four ops stay enabled (unchanged)',
        (tester) async {
      await setupC1(tester, relayTasks: [registeredRelayRow()]);
      await tester.longPress(find.text('Fork 草稿'));
      await tester.pumpAndSettle();

      expect(tester.widget<ListTile>(sheetTile('置顶')).enabled, isTrue);
      expect(tester.widget<ListTile>(sheetTile('重命名')).enabled, isTrue);
      expect(tester.widget<ListTile>(sheetTile('归档')).enabled, isTrue);
      expect(tester.widget<ListTile>(sheetTile('标记为未读')).enabled, isTrue);
    });

    // The swipe tray has no disabled state to lean on (Step 3 check P2-1):
    // draft rows OMIT archive/unread outright — a dead tap could only end
    // in the matches=0 error. Delete stays on both row kinds.
    testWidgets('draft row: swipe tray keeps delete only, no archive/unread',
        (tester) async {
      await setupC1(tester, relayTasks: const []);

      final labels = tester
          .widget<SwipeActionsRow>(find.byType(SwipeActionsRow))
          .actions
          .map((a) => a.label)
          .toList();

      expect(labels, ['删除']);
      expect(find.text('归档'), findsNothing);
      expect(find.text('标记为未读'), findsNothing);
    });

    testWidgets('registered row: swipe tray keeps all three actions',
        (tester) async {
      await setupC1(tester, relayTasks: [registeredRelayRow()]);

      final labels = tester
          .widget<SwipeActionsRow>(find.byType(SwipeActionsRow))
          .actions
          .map((a) => a.label)
          .toList();

      expect(labels, containsAll(['归档', '标记为未读', '删除']));
      expect(labels, hasLength(3));
    });

    testWidgets(
        'draft row delete: routes to the V4 session command, never deleteTask',
        (tester) async {
      final (_, _, session) = await setupC1(tester, relayTasks: const []);

      await deleteViaSheet(tester);

      expect(
        session.conversationCalls.where((c) => c.$1 == 'deleteSession'),
        hasLength(1),
      );
      expect(session.conversationCalls.last.$2, ['fork1']);
      expect(
        session.channelCalls.where((c) => c.$2 == 'deleteTask'),
        isEmpty,
        reason: 'the registry op can never resolve a draft (matches=0)',
      );
      // The tombstone must drop the row at once — no resurrection window.
      expect(find.text('Fork 草稿'), findsNothing);
    });

    testWidgets(
        'registered row delete: deleteTask success path keeps working '
        '(no regression, no fallback)', (tester) async {
      final (_, _, session) =
          await setupC1(tester, relayTasks: [registeredRelayRow()]);

      await deleteViaSheet(tester);

      expect(
        session.channelCalls.where((c) => c.$2 == 'deleteTask'),
        hasLength(1),
      );
      expect(
        session.conversationCalls.where((c) => c.$1 == 'deleteSession'),
        isEmpty,
      );
      expect(find.text('Fork 草稿'), findsNothing);
    });

    testWidgets(
        'registered row delete hitting matches=0 falls back to deleteSession '
        'once and presents success', (tester) async {
      final (_, _, session) = await setupC1(
        tester,
        relayTasks: [registeredRelayRow()],
        channelHandler: (channel, method, args) async {
          if (method == 'deleteTask') {
            // The live matches=0 shape (research-emulator.md A-1).
            throw ChannelRpcError(
                '列表 mutation 无法解析唯一 source, taskId=fork1', null);
          }
          return null;
        },
      );

      await deleteViaSheet(tester);

      expect(
        session.conversationCalls.where((c) => c.$1 == 'deleteSession'),
        hasLength(1),
        reason: 'the registry row vanished under the tap — one session-'
            'command fallback (design D4)',
      );
      expect(find.textContaining('操作失败'), findsNothing);
      expect(find.text('Fork 草稿'), findsNothing);
    });

    testWidgets(
        'unrelated deleteTask failure: no fallback, the error surfaces '
        'humanized (busy maps via businessErrorCopy)', (tester) async {
      final (_, _, session) = await setupC1(
        tester,
        relayTasks: [registeredRelayRow()],
        channelHandler: (channel, method, args) async {
          if (method == 'deleteTask') {
            throw ChannelRpcError('会话正在进行中，稍后再试', null);
          }
          return null;
        },
      );

      await deleteViaSheet(tester);

      expect(
        session.conversationCalls.where((c) => c.$1 == 'deleteSession'),
        isEmpty,
        reason: 'only the resolve-failure shape may fall back',
      );
      // _runOp routes through businessErrorCopy: the busy wire text
      // maps to tasks.error.sessionBusy instead of surfacing raw.
      expect(find.textContaining('会话正在处理中，请稍后重试'), findsOneWidget);
      expect(find.textContaining('ChannelRpcError'), findsNothing);

      // Drain the SnackBar auto-dismiss timer.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });

    testWidgets(
        'a suspended deleteSession surfaces the pending notice through the '
        '_runOp prefix, not the raw sentinel', (tester) async {
      final (_, _, session) = await setupC1(tester, relayTasks: const []);
      session.deleteSessionResults.add(
        CommandSuspendedException(commandId: 'del-1', sessionId: 'fork1'),
      );

      await deleteViaSheet(tester);

      // The ledger still owns the delete: keep the tasks.opFailed prefix
      // but announce the pending confirmation instead of a failure.
      expect(find.text('操作失败: 连接中断，正在确认命令结果'), findsOneWidget);
      expect(find.textContaining('CommandSuspendedException'), findsNothing);
      expect(
        session.conversationCalls.where((c) => c.$1 == 'deleteSession'),
        hasLength(1),
      );
      // A suspension is not a completion: the row must stay.
      expect(find.text('Fork 草稿'), findsOneWidget);

      // Drain the SnackBar auto-dismiss timer.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });
  });

  // ---- 10-16 multi-copy home correction (归属纠正, design
  // multi-copy-home-correction R2/层 3) ----
  group('multi-copy home correction', () {
    // Same C1 fixture recipe: a live row + a seeded relay overview, the
    // session installed through the hub so its notifications rebuild the
    // page (the group-key flip is part of what these tests assert).
    Future<(DeviceStore, Device, FakeDeviceSession)> setupMultiCopy(
      WidgetTester tester, {
      required List<Map<String, dynamic>> relayTasks,
      Future<dynamic> Function(String channel, String method,
              List<Object?> args)?
          channelHandler,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 'fork1',
            'title': 'Fork 草稿',
            'phase': 'completedSuccess',
            'lastActivityAt': now,
          },
        ],
        // Both pollution workspaces are listed (the bridge lists every
        // workspace, the polluted one included). The multi-copy row's group
        // is the cold pick — /repo/mirror — so the ROW lives in the mirror
        // card; the app card (active, expanded) is where it must land after
        // the correction.
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
          {'workspacePath': '/repo/mirror'},
        ],
        relayTasks: relayTasks,
        channelHandler: channelHandler,
      );
      final hub = DeviceSessionHub(nativeListEnabled: () => false)
        ..installForTesting(session);
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: hub,
        device: device,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      return (store, device, session);
    }

    // True home row: the listed workspace's path, carrying its identity. The
    // mirror is path-only and lex-smaller than the canonical 'app-id' key
    // ('/'(0x2F) < 'a') — the cold pick lands on the MIRROR, which is what
    // the user then corrects.
    Map<String, dynamic> trueHomeRow() => {
          'taskId': 'fork1',
          'title': 'Fork 草稿',
          'workspacePath': '/repo/app',
          'workspaceIdentity': 'app-id',
          'displayStatus': 'idle',
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
        };
    Map<String, dynamic> mirrorRow() => {
          'taskId': 'fork1',
          'title': 'Fork 草稿',
          'workspacePath': '/repo/mirror',
          'displayStatus': 'idle',
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
        };

    Finder sheetTile(String label) => find.widgetWithText(ListTile, label);
    Finder inDialog(Finder f) =>
        find.descendant(of: find.byType(AlertDialog), matching: f);

    /// Multi-copy fixtures put the row under the (collapsed, non-active)
    /// mirror card — expand it, then long-press the row into the sheet.
    Future<void> openSheet(
      WidgetTester tester, {
      bool inMirrorCard = true,
    }) async {
      if (inMirrorCard) {
        await tester.tap(find.text('mirror'));
        await tester.pumpAndSettle();
      }
      await tester.longPress(find.text('Fork 草稿'));
      await tester.pumpAndSettle();
    }

    /// sheet → 归属纠正 → dialog.
    Future<void> openCorrection(WidgetTester tester) async {
      await openSheet(tester);
      await tester.tap(sheetTile('归属纠正'));
      await tester.pumpAndSettle();
    }

    testWidgets('multi-copy row: the sheet carries 归属纠正 above 删除',
        (tester) async {
      await setupMultiCopy(tester, relayTasks: [trueHomeRow(), mirrorRow()]);
      await openSheet(tester);

      expect(sheetTile('归属纠正'), findsOneWidget);
      expect(sheetTile('删除'), findsOneWidget);
    });

    testWidgets('single-copy row: no 归属纠正 entry', (tester) async {
      // Single copy: no pollution — the row groups into the true home's
      // card (active, expanded) and the entry stays out.
      await setupMultiCopy(tester, relayTasks: [trueHomeRow()]);
      await openSheet(tester, inMirrorCard: false);

      expect(sheetTile('归属纠正'), findsNothing);
      expect(sheetTile('删除'), findsOneWidget);
    });

    testWidgets('dialog: default = the row the list shows (cold pick) + '
        '当前显示 tag + unchecked checkbox; confirm without deletion writes '
        'the anchor and fires no deleteTask', (tester) async {
      final (_, _, session) = await setupMultiCopy(
        tester,
        relayTasks: [trueHomeRow(), mirrorRow()],
      );
      await openCorrection(tester);

      // One radio per relay copy; the default selection (and the tag) is the
      // directory's shown row — the cold pick, candidate index 1 (the
      // lex-smaller mirror). Checkbox: off (the deletion is opt-in).
      expect(find.byType(RadioListTile<int>), findsNWidgets(2));
      expect(
        tester
            .widget<RadioGroup<int>>(find.byType(RadioGroup<int>))
            .groupValue,
        1,
      );
      expect(inDialog(find.text('当前显示')), findsOneWidget);
      expect(
        tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isFalse,
      );

      // Pick the true home and confirm without the delete option.
      await tester.tap(inDialog(find.text('app')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();

      expect(session.taskHomeStore.homeKeys['fork1'], 'app-id',
          reason: 'source ④: the anchor lands canonicalized');
      expect(session.taskDirectory.allEntries().single.$2, 'app-id',
          reason: 'the group flips to the adjudicated true home');
      expect(session.channelCalls.where((c) => c.$2 == 'deleteTask'), isEmpty);
    });

    testWidgets('dialog: checking the deletion turns the confirm button red '
        'and sends per-copy deleteTask scopes; the true row stays visible',
        (tester) async {
      final (_, _, session) = await setupMultiCopy(
        tester,
        relayTasks: [trueHomeRow(), mirrorRow()],
      );
      await openCorrection(tester);

      await tester.tap(inDialog(find.text('app')));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();

      // The destructive option on → danger-styled confirm (delete-dialog
      // recipe).
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存'))
            .style
            ?.backgroundColor
            ?.resolve(<WidgetState>{}),
        Theme.of(tester.element(find.byType(AlertDialog))).colorScheme.error,
      );

      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();

      // One deleteTask for the mirror, carrying the MIRROR's own scope (the
      // merged scope would address the true row).
      final deletes = session.channelCalls
          .where((c) => c.$1 == 'zcode-task' && c.$2 == 'deleteTask')
          .toList();
      expect(deletes.map((c) => c.$3.single), [
        {'workspacePath': '/repo/mirror', 'taskId': 'fork1'},
      ]);
      expect(session.taskHomeStore.locallyDeletedTaskIds, isEmpty,
          reason: 'no tombstone — it is per-id and would hide the true row');
      expect(find.text('Fork 草稿'), findsOneWidget,
          reason: 'the true row stays visible');
    });
  });

  // ---- C2 (10-05): task-list UX batch — B2 radio freeze / B7 empty group /
  // B8 group dot / B9 sheet object title ----
  group('C2 task-list UX: radio sync, empty group, group dot, sheet title', () {
    testWidgets('tidy panel radio switches its visual at once, sheet stays '
        'open (B2)', (tester) async {
      await setupTwoWorkspaces(tester);

      await tester.tap(find.byTooltip('整理任务'));
      await tester.pumpAndSettle();

      // Both radio groups live in the sheet; the sheet is its own route, so
      // their groupValue only moves when the SHEET rebuilds (the B2 freeze).
      // (A third group — card order, 10-30 — sits after these two.)
      Finder groupOf() => find.byType(RadioGroup<String>).first;
      Finder sortOf() => find.byType(RadioGroup<String>).at(1);
      expect(tester.widget<RadioGroup<String>>(groupOf()).groupValue,
          'workspace');
      expect(tester.widget<RadioGroup<String>>(sortOf()).groupValue,
          'updated');

      await tester.tap(find.text('按时间线'));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(tester.widget<RadioGroup<String>>(groupOf()).groupValue,
          'timeline');

      await tester.tap(find.text('创建时间'));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(tester.widget<RadioGroup<String>>(sortOf()).groupValue,
          'created');
    });

    testWidgets('0-task workspace shows the 0 count; expanding shows the '
        'empty hint (B7)', (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      // beta carries no relay rows and is not active — the empty group.
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's1',
            'title': '任务甲',
            'phase': 'completedSuccess',
            'lastActivityAt': now,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
          {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Collapsed header already says 「0 个任务」 (hidden before B7).
      expect(
        find.descendant(
            of: cardOf('beta'), matching: find.text('0 个任务')),
        findsOneWidget,
      );

      await tester.tap(find.text('beta'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.descendant(
            of: cardOf('beta'), matching: find.text('暂无任务')),
        findsOneWidget,
      );
    });

    testWidgets('workspace-view rows carry the task group dot (B8)',
        (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's1',
            'title': '未分组任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now,
          },
          {
            'sessionId': 's2',
            'title': '组内任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now - 10,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
        taskGroupResolverFactory: (_) => _StubGroupResolver(groupView(
          groups: [groupInfo('g1', 'cron')],
          members: [groupMember('g1', 's2', effectiveSort: -3)],
        )),
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      // Let the grouped-view read land and the page rebuild.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Default (workspace) grouping: the grouped row carries the group's
      // blue palette dot — the same marker the timeline header renders.
      // No unread/pill noise in this fixture, so the dot count is exact.
      Finder skyDot() => find.byWidgetPredicate((w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          (w.decoration! as BoxDecoration).color == ZColors.sky500 &&
          (w.decoration! as BoxDecoration).shape == BoxShape.circle);
      expect(skyDot(), findsOneWidget);
      // The dot sits on the grouped row (its InkWell), not the sibling's.
      Finder dotRow() => find.ancestor(of: skyDot(), matching: find.byType(InkWell));
      expect(
        find.descendant(of: dotRow(), matching: find.text('组内任务')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dotRow(), matching: find.text('未分组任务')),
        findsNothing,
      );
    });

    testWidgets('long-press sheet opens with the task title and workspace '
        'chip; a long title ellipsizes (B9)', (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final longTitle = '一个特别特别长的任务标题' * 12;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's1',
            'title': longTitle,
            'phase': 'completedSuccess',
            'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.longPress(find.text(longTitle));
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsOneWidget);
      // Object title row is the sheet's first row (no usage line in this
      // fixture), carrying the workspace chip beside it.
      final titleText = tester.widget<Text>(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text(longTitle),
        ),
      );
      expect(titleText.maxLines, 1);
      expect(titleText.overflow, TextOverflow.ellipsis);
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('app'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('archived rows keep the sheet workspace chip via the raw '
        'origin fallback (B9 P2)', (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [],
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
          // The archived row's workspace must be listed for the archive
          // view to render its group; the sheet's wsKey lookup still
          // misses (allEntries filters archived), so the chip rides the
          // raw origin fallback.
          {'workspacePath': '/repo/gone', 'workspaceIdentity': 'gone-id'},
        ],
        // Archived rows are filtered out of allEntries, so the sheet's
        // wsKey lookup misses — the chip must survive on the row's own
        // origin fields, even for a workspace no longer in the list.
        relayTasks: [
          {
            'taskId': 'ra1',
            'title': '归档任务',
            'workspacePath': '/repo/gone',
            'workspaceIdentity': 'gone-id',
            'displayStatus': 'idle',
            'archived': true,
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Mobile reaches the archived view through the overflow menu.
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看归档'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.longPress(find.text('归档任务'));
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('gone'),
        ),
        findsOneWidget,
        reason: 'archived row keeps its workspace chip via raw fallback',
      );
    });
  });

  group('default group title fallback (D5, official B3)', () {
    Future<FakeDeviceSession> pumpGrouped(
      WidgetTester tester, {
      required String groupId,
      required String title,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's2',
            'title': '组内任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
        taskGroupResolverFactory: (_) => _StubGroupResolver(groupView(
          groups: [groupInfo(groupId, title)],
          members: [groupMember(groupId, 's2', effectiveSort: -3)],
          order: {groupId: 4},
        )),
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.tap(find.byTooltip('整理任务'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按时间线'));
      await tester.pumpAndSettle();
      return session;
    }

    testWidgets('empty wire title of the cron default group localizes',
        (tester) async {
      await pumpGrouped(
        tester,
        groupId: 'zcode-default-group-cron',
        title: '',
      );
      expect(find.text('定时任务'), findsOneWidget);
      expect(find.text('组内任务'), findsOneWidget);
    });

    testWidgets('id-equal wire title falls back too; off-peak group maps '
        'to its own lexicon key', (tester) async {
      await pumpGrouped(
        tester,
        groupId: 'zcode-default-group-off-peak',
        title: 'zcode-default-group-off-peak',
      );
      expect(find.text('闲时任务'), findsOneWidget);
    });

    testWidgets('named groups keep their wire title untouched',
        (tester) async {
      await pumpGrouped(tester, groupId: 'g1', title: '自定义组');
      expect(find.text('自定义组'), findsOneWidget);
    });
  });

  group('mobile search entry (D6)', () {
    testWidgets('the header search button opens the unified search page',
        (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: const [],
        workspaces: [
          {'workspacePath': '/repo/app'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(ZSymbols.search));
      await tester.pumpAndSettle();

      expect(find.byType(TaskSearchPage), findsOneWidget);
      // Lands on the 全部 tab with the search hint visible.
      expect(find.text('搜索任务、命令与文件'), findsOneWidget);
    });
  });

  // ---- 10-30: card-to-card order — activity (default) / name A→Z / Z→A ----
  //
  // Three workspace cards whose idle-tier activity order
  // (alpha > 工作区 > zeta) is deliberately different from the codepoint order
  // (alpha < zeta < 工作区, CJK codepoints sort after ASCII). Every stamp sits
  // outside the 120 s active window, so this group pins the idle-tier baseline
  // (the dual-tier active front is covered by its own tests). The active first
  // workspace (zeta) keeps two live rows so the card-internal order stays
  // observable.
  group('workspace card order (10-30)', () {
    const organizePrefsKey = 'zgo_task_organize_v1';
    const cardTitles = ['alpha', 'zeta', '工作区'];

    Future<void> pumpCardSort(
      WidgetTester tester, {
      Map<String, Object?>? organize,
    }) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      if (organize != null) {
        SharedPreferences.setMockInitialValues({
          organizePrefsKey: jsonEncode(organize),
        });
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        // zeta is the active (first) workspace: its rows come from the live
        // sessions-index, and it is expanded by default. The four stamps sit
        // ~2 minutes back — outside the 120 s active window — so the card and
        // row orders stay on the idle-tier recency baseline this group pins.
        entries: [
          {
            'sessionId': 'z-new',
            'title': '新任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now - 123000,
          },
          {
            'sessionId': 'z-old',
            'title': '旧任务',
            'phase': 'completedSuccess',
            'lastActivityAt': now - 124000,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/zeta', 'workspaceIdentity': 'zeta'},
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
          {'workspacePath': '/repo/工作区', 'workspaceIdentity': '工作区'},
        ],
        relayTasks: [
          {
            'taskId': 'ta',
            'title': '任务甲',
            'workspacePath': '/repo/alpha',
            'workspaceIdentity': 'alpha',
            'displayStatus': 'idle',
            'updatedAt': now - 121000,
          },
          {
            'taskId': 'tw',
            'title': '任务乙',
            'workspacePath': '/repo/工作区',
            'workspaceIdentity': '工作区',
            'displayStatus': 'idle',
            'updatedAt': now - 122000,
          },
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    /// Card titles in the order the list lays them out (y position).
    List<String> cardOrder(WidgetTester tester) {
      final y = {
        for (final title in cardTitles)
          title: tester.getTopLeft(find.text(title)).dy,
      };
      return [...cardTitles]..sort((a, b) => y[a]!.compareTo(y[b]!));
    }

    Future<void> openSheet(WidgetTester tester) async {
      await tester.tap(find.byTooltip('整理任务'));
      await tester.pumpAndSettle();
    }

    Future<void> closeSheet(WidgetTester tester) async {
      await tester.tapAt(const Offset(20, 30));
      await tester.pumpAndSettle();
    }

    Finder cardSortGroup() => find.byType(RadioGroup<String>).last;

    testWidgets('idle cards keep the recency order (no active card); the '
        'panel shows the three-way card order group', (tester) async {
      await pumpCardSort(tester);

      // No card is inside the 120 s window, so the idle tier orders by
      // descending max(lastActivityAt): alpha > 工作区 > zeta.
      expect(cardOrder(tester), ['alpha', '工作区', 'zeta']);

      await openSheet(tester);
      expect(find.byType(RadioGroup<String>), findsNWidgets(3));
      expect(tester.widget<RadioGroup<String>>(cardSortGroup()).groupValue,
          'activity');
      expect(find.text('卡片排序'), findsOneWidget);
      expect(find.text('按最近活动'), findsOneWidget);
      expect(find.text('按名称 A→Z'), findsOneWidget);
      expect(find.text('按名称 Z→A'), findsOneWidget);
    });

    testWidgets('name A→Z sorts by codepoint (en before CJK), persists, and '
        'keeps the task rows sorted by updated', (tester) async {
      await pumpCardSort(tester);

      await openSheet(tester);
      await tester.tap(find.text('按名称 A→Z'));
      await tester.pumpAndSettle();
      // The sheet stays open and its visual follows the selection.
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(tester.widget<RadioGroup<String>>(cardSortGroup()).groupValue,
          'nameAsc');

      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString(organizePrefsKey)!);
      expect(saved['cardSort'], 'nameAsc');
      expect(saved['groupBy'], 'workspace',
          reason: 'the same prefs record keeps the other keys');

      await closeSheet(tester);
      // 'alpha' < 'zeta' < '工作区' (U+5DE5 sorts after ASCII).
      expect(cardOrder(tester), ['alpha', 'zeta', '工作区']);
      // The card-internal order keeps the idle-tier recency rule: both rows
      // sit outside the 120 s window, so updated mode sorts newest first.
      expect(
        tester.getTopLeft(find.text('新任务')).dy,
        lessThan(tester.getTopLeft(find.text('旧任务')).dy),
      );
    });

    testWidgets('name Z→A is the exact reverse of A→Z', (tester) async {
      await pumpCardSort(tester);

      await openSheet(tester);
      await tester.tap(find.text('按名称 A→Z'));
      await tester.pumpAndSettle();
      await closeSheet(tester);
      final ascending = cardOrder(tester);

      await openSheet(tester);
      await tester.tap(find.text('按名称 Z→A'));
      await tester.pumpAndSettle();
      await closeSheet(tester);

      expect(cardOrder(tester), ascending.reversed.toList());
    });

    testWidgets('a persisted cardSort restores after a page restart',
        (tester) async {
      await pumpCardSort(tester, organize: {
        'groupBy': 'workspace',
        'sortBy': 'updated',
        'cardSort': 'nameDesc',
      });

      expect(cardOrder(tester), ['工作区', 'zeta', 'alpha']);

      await openSheet(tester);
      expect(tester.widget<RadioGroup<String>>(cardSortGroup()).groupValue,
          'nameDesc');
    });

    testWidgets('archives without cardSort fall back to activity; illegal '
        'values do too', (tester) async {
      // Old archive: the key predates 10-30 (no cardSort at all).
      await pumpCardSort(tester, organize: {
        'groupBy': 'workspace',
        'sortBy': 'updated',
      });
      expect(cardOrder(tester), ['alpha', '工作区', 'zeta']);

      // Garbage in the key is ignored the same way.
      await tester.pumpWidget(wrap(const SizedBox.shrink()));
      await tester.pump();
      await pumpCardSort(tester, organize: {
        'groupBy': 'workspace',
        'sortBy': 'updated',
        'cardSort': 'bogus',
      });
      expect(cardOrder(tester), ['alpha', '工作区', 'zeta']);

      await openSheet(tester);
      expect(tester.widget<RadioGroup<String>>(cardSortGroup()).groupValue,
          'activity');
    });
  });

  // ---- 10-31: dual-tier active order (multi-card jitter fix) ----
  //
  // The activity order is two-tiered: cards/rows active inside
  // [activeOrderWindow] (120 s) sort by name/title in codepoint order with a
  // total-order tiebreak, everything else keeps the recency order. The pure
  // comparators are the unit-test seam: "several rebuilds at the same now" is
  // exactly "one comparator evaluated repeatedly against one clock snapshot".
  group('dual-tier active order (10-31)', () {
    const organizePrefsKey = 'zgo_task_organize_v1';

    DateTime t0() => DateTime(2026, 10, 31, 12);

    int ago(DateTime now, int seconds) =>
        now.subtract(Duration(seconds: seconds)).millisecondsSinceEpoch;

    Map<String, dynamic> card(String identity) => {
          'workspacePath': '/repo/$identity',
          'workspaceIdentity': identity,
        };

    /// Cards in comparator order, as workspace keys (titles can collide).
    List<String> cardKeys(
      List<(Map<String, dynamic>, int?)> cards,
      DateTime now,
    ) {
      final sorted = [...cards]
        ..sort((a, b) => compareWorkspaceCardsByActivity(
              a.$1,
              a.$2,
              b.$1,
              b.$2,
              now,
            ));
      return [for (final (ws, _) in sorted) workspaceKeyOf(ws) ?? ''];
    }

    /// A merged row. The order keys on the RELAY title (`relayTitle`), so by
    /// default it mirrors [title] (relay source); pass [relayTitle] to model
    /// a live/relay title divergence, or `relay: false` for a row that has
    /// not reached the overview yet (no relay title → session-id key).
    SessionEntry row(
      String id,
      String title,
      int atMs, {
      String? relayTitle,
      bool relay = true,
    }) =>
        SessionEntry({
          'sessionId': id,
          'title': title,
          'lastActivityAt': atMs,
          if (relay) 'relayTitle': relayTitle ?? title,
        });

    /// Rows in comparator order, as session ids.
    List<String> rowIds(
      List<SessionEntry> rows,
      DateTime now, {
      bool stabilizeActive = true,
    }) {
      final sorted = [...rows]
        ..sort((a, b) => compareSessionEntriesByUpdated(
              a,
              b,
              now: now,
              stabilizeActive: stabilizeActive,
            ));
      return [for (final e in sorted) e.sessionId];
    }

    List<String> cardOrder(WidgetTester tester, List<String> titles) {
      final y = {
        for (final title in titles) title: tester.getTopLeft(find.text(title)).dy,
      };
      return [...titles]..sort((a, b) => y[a]!.compareTo(y[b]!));
    }

    /// Cards in comparator order with a persisted fallback key each —
    /// (workspace, live key, persisted key).
    List<String> cardKeysWithFallback(
      List<(Map<String, dynamic>, int?, int?)> cards,
      DateTime now,
    ) {
      final sorted = [...cards]
        ..sort((a, b) => compareWorkspaceCardsByActivity(
              a.$1,
              a.$2,
              b.$1,
              b.$2,
              now,
              fallbackActivityA: a.$3,
              fallbackActivityB: b.$3,
            ));
      return [for (final (ws, _, _) in sorted) workspaceKeyOf(ws) ?? ''];
    }

    test('11-01 §4: a live-null card falls back to its persisted idle key '
        '(the active tier stays live-only)', () {
      final now = t0();
      final alpha = card('alpha');
      final zulu = card('zulu');
      // Cold start: neither card has live rows. The persisted recency order
      // puts zulu first; without the fallback both null keys tie and the
      // title order would give alpha first.
      expect(
        cardKeysWithFallback(
          [(alpha, null, ago(now, 900)), (zulu, null, ago(now, 800))],
          now,
        ),
        ['zulu', 'alpha'],
      );
      // The persisted key never joins the ACTIVE tier: even 1 s old it
      // sorts behind a live-active card.
      expect(
        cardKeysWithFallback(
          [(zulu, null, ago(now, 1)), (alpha, ago(now, 2), null)],
          now,
        ),
        ['alpha', 'zulu'],
      );
      // A live key wins over the persisted fallback for the idle order.
      expect(
        cardKeysWithFallback(
          [(alpha, ago(now, 900), ago(now, 1)), (zulu, ago(now, 800), null)],
          now,
        ),
        ['zulu', 'alpha'],
      );
    });

    testWidgets('11-01 §4: the page orders idle cards by the persisted key '
        'while their live rows are missing', (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        // alpha is live and just active: it leads the active tier on its own
        // live key. beta/zulu have no live rows (cold start) — only the
        // persisted keys order them.
        entries: [
          {
            'sessionId': 'sa',
            'title': '任务甲',
            'phase': 'completedSuccess',
            'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
          {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
          {'workspacePath': '/repo/zulu', 'workspaceIdentity': 'zulu'},
        ],
      );
      // beta/zulu have no live rows (cold start): their persisted keys put
      // zulu first, while the title order would put beta first.
      session.workspaceActivityStore.record('beta', 800);
      session.workspaceActivityStore.record('zulu', 900);
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        cardOrder(tester, ['alpha', 'beta', 'zulu']),
        ['alpha', 'zulu', 'beta'],
        reason: 'the persisted idle keys keep the pre-cold-start order',
      );
    });

    test('AC1: concurrent streaming cards keep the name order even when the '
        'activity keys flip', () {
      final now = t0();
      final zulu = card('zulu');
      final alpha = card('alpha');
      // Each frame one streaming card leads the other by a millisecond — the
      // pre-10-31 millisecond key swapped them every frame; the active tier
      // does not read the key.
      for (final frame in [
        [(zulu, ago(now, 1)), (alpha, ago(now, 2))],
        [(zulu, ago(now, 2)), (alpha, ago(now, 1))],
        [(zulu, ago(now, 0)), (alpha, ago(now, 0))],
        [(alpha, ago(now, 1)), (zulu, ago(now, 2))],
      ]) {
        expect(cardKeys(frame, now), ['alpha', 'zulu']);
      }
    });

    test('AC2: an idle card with brand-new activity rises on the next sort',
        () {
      final now = t0();
      final alpha = card('alpha');
      final zulu = card('zulu');
      // Both idle: recency puts alpha (200 s) ahead of zulu (300 s).
      expect(
        cardKeys([(zulu, ago(now, 300)), (alpha, ago(now, 200))], now),
        ['alpha', 'zulu'],
      );
      // The event lands ≈0 ms from now — inside the window, no wait.
      expect(
        cardKeys([(zulu, ago(now, 0)), (alpha, ago(now, 200))], now),
        ['zulu', 'alpha'],
      );
    });

    test('AC3: the 120 s boundary is exact and demotion lands in the idle '
        'tier', () {
      final now = t0();
      final alpha = card('alpha');
      final zulu = card('zulu');
      // The classification itself is exact.
      expect(isActiveForOrder(ago(now, 119) - 1, now), isTrue);
      expect(isActiveForOrder(ago(now, 120), now), isFalse);

      // Both cards active: the front tier sorts by name, alpha first.
      expect(
        cardKeys([(zulu, ago(now, 1)), (alpha, ago(now, 119) - 1)], now),
        ['alpha', 'zulu'],
      );
      // alpha hits exactly 120_000 ms: it demotes behind the still-active
      // zulu on the next evaluation.
      final demoted = [(zulu, ago(now, 1)), (alpha, ago(now, 120))];
      expect(cardKeys(demoted, now), ['zulu', 'alpha']);
      // Same snapshot, repeated rebuilds (any source order): no movement.
      expect(cardKeys(demoted.reversed.toList(), now), ['zulu', 'alpha']);
      expect(cardKeys(demoted, now), ['zulu', 'alpha']);
    });

    test('window widening: 90 s is active, 150 s is idle', () {
      final now = t0();
      expect(isActiveForOrder(ago(now, 90), now), isTrue);
      expect(isActiveForOrder(ago(now, 150), now), isFalse);
    });

    test('alternating live frames cannot trade two active rows', () {
      // Each output frame bumps the OTHER row's lastActivityAt; the active
      // tier deliberately ignores that key, so the pair never swaps.
      final now = t0();
      List<SessionEntry> frame({required bool aIsNewer}) => [
            row('s-a', 'a task', ago(now, aIsNewer ? 1 : 3)),
            row('s-b', 'b task', ago(now, aIsNewer ? 3 : 1)),
          ];
      expect(rowIds(frame(aIsNewer: true), now), ['s-a', 's-b']);
      expect(rowIds(frame(aIsNewer: false), now), ['s-a', 's-b']);
      // Worst case: the incoming list order follows the freshly bumped row.
      expect(
        rowIds(frame(aIsNewer: false).reversed.toList(), now),
        ['s-a', 's-b'],
      );
    });

    test('AC4: same-title cards break on the key; active rows on the session '
        'id', () {
      final now = t0();
      final b = {
        'label': 'same',
        'workspacePath': '/repo/b',
        'workspaceIdentity': 'b',
      };
      final a = {
        'label': 'same',
        'workspacePath': '/repo/a',
        'workspaceIdentity': 'a',
      };
      expect(cardKeys([(b, ago(now, 0)), (a, ago(now, 0))], now), ['a', 'b']);
      expect(
        cardKeys([(b, ago(now, 0)), (a, ago(now, 0))].reversed.toList(), now),
        ['a', 'b'],
      );

      final rows = [
        row('s3', '', ago(now, 1)),
        row('s2', 'same', ago(now, 2)),
        row('s1', '', ago(now, 3)),
        row('s4', 'same', ago(now, 4)),
      ];
      // Empty titles first, session id total order inside each title group.
      expect(rowIds(rows, now), ['s1', 's3', 's2', 's4']);
      expect(rowIds(rows.reversed.toList(), now), ['s1', 's3', 's2', 's4']);
    });

    test('AC5: the active tier outranks idle cards even with a later name',
        () {
      final now = t0();
      expect(
        cardKeys([
          (card('zulu'), ago(now, 1)),
          (card('alpha'), ago(now, 300)),
          (card('bravo'), null),
        ], now),
        ['zulu', 'alpha', 'bravo'],
      );
      // Two active cards: the name decides, not the activity key.
      expect(
        cardKeys([
          (card('zulu'), ago(now, 1)),
          (card('alpha'), ago(now, 1)),
        ], now),
        ['alpha', 'zulu'],
      );
    });

    test('row order: active rows by title/session id, idle rows by recency',
        () {
      final now = t0();
      final rows = [
        row('idle-new', 'aaa', ago(now, 121)),
        row('active-b', 'b task', ago(now, 1)),
        row('active-a', 'a task', ago(now, 2)),
        row('idle-old', 'zzz', ago(now, 500)),
      ];
      expect(
        rowIds(rows, now),
        ['active-a', 'active-b', 'idle-new', 'idle-old'],
      );
      // Opting out (archive rows only) keeps the plain recency comparator —
      // the fresh row wins regardless of its title.
      expect(
        rowIds(rows, now, stabilizeActive: false),
        ['active-b', 'active-a', 'idle-new', 'idle-old'],
      );
    });

    test('row AC3: 119_999 ms is active, 120_000 ms is idle', () {
      final now = t0();
      final a = row('a', 'a task', ago(now, 120));
      final b = row('b', 'b task', ago(now, 119) - 1);
      // The tier beats the title: b is still active.
      expect(rowIds([a, b], now), ['b', 'a']);
      // At 120_000 ms both are idle at the same instant → title order.
      final bIdle = row('b', 'b task', ago(now, 120));
      expect(rowIds([a, bIdle], now), ['a', 'b']);
    });

    test('row order: idle ties fall to title then session id', () {
      final now = t0();
      final same = ago(now, 121);
      final rows = [
        row('s2', 'same', same),
        row('s1', 'same', same),
        row('s0', '', same),
      ];
      expect(rowIds(rows, now), ['s0', 's1', 's2']);
    });

    // ---- 11-21: active-order key stabilization (relay title) ----

    test('matching live/relay titles keep the codepoint name order', () {
      final now = t0();
      final rows = [
        row('s-3', 'C', ago(now, 1)),
        row('s-1', 'A', ago(now, 2)),
        row('s-2', 'B', ago(now, 3)),
      ];
      expect(rowIds(rows, now), ['s-1', 's-2', 's-3']);
    });

    test('live-title churn and the live/relay source switch never move an '
        'active row: the key reads the relay title', () {
      final now = t0();
      // The relay titles say alpha before zulu (s-a first); the live titles
      // say the opposite (s-b first) — the relay key must win, and no live
      // frame may reorder the pair.
      final churned = [
        row('s-b', 'aaa', ago(now, 1), relayTitle: 'zulu'),
        row('s-a', 'zzz', ago(now, 2), relayTitle: 'alpha'),
      ];
      expect(rowIds(churned, now), ['s-a', 's-b']);
      // Auto-naming keeps rewriting the live titles; order unchanged.
      final renamed = [
        row('s-b', 'bbb 新', ago(now, 1), relayTitle: 'zulu'),
        row('s-a', 'yyy 新', ago(now, 2), relayTitle: 'alpha'),
      ];
      expect(rowIds(renamed, now), ['s-a', 's-b']);
      // Source switch: the live frame now spells exactly the relay title (or
      // lags it) — still the same key, still the same order.
      final switched = [
        row('s-b', 'zulu', ago(now, 1)),
        row('s-a', 'alpha', ago(now, 2)),
      ];
      expect(rowIds(switched, now), ['s-a', 's-b']);
      expect(rowIds(switched.reversed.toList(), now), ['s-a', 's-b']);
    });

    test('idle ties break on the relay title, not the live title', () {
      final now = t0();
      final same = ago(now, 500);
      final rows = [
        row('s-1', 'aaa', same, relayTitle: 'zzz'),
        row('s-2', 'zzz', same, relayTitle: 'aaa'),
      ];
      expect(rowIds(rows, now), ['s-2', 's-1']);
    });

    test('a row without a relay title sorts by session id until the relay '
        'title arrives, then jumps exactly once', () {
      final now = t0();
      // Both rows predate the overview (live-only): the key is ('', session
      // id), the live titles are irrelevant.
      final before = [
        row('s-2', 'b title', ago(now, 1), relay: false),
        row('s-1', 'a title', ago(now, 2), relay: false),
      ];
      expect(rowIds(before, now), ['s-1', 's-2']);
      expect(rowIds(before.reversed.toList(), now), ['s-1', 's-2']);
      // The overview lands with titles that reverse the pair: one allowed
      // jump, then stable for every rebuild/input order.
      final after = [
        row('s-2', 'b title', ago(now, 1), relayTitle: 'aaa'),
        row('s-1', 'a title', ago(now, 2), relayTitle: 'zzz'),
      ];
      expect(rowIds(after, now), ['s-2', 's-1']);
      expect(rowIds(after.reversed.toList(), now), ['s-2', 's-1']);
      expect(rowIds(after, now), ['s-2', 's-1']);
    });

    testWidgets('AC6: archive view card groups follow the dual-tier order',
        (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      const hour = 3600000;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': '/repo/zulu', 'workspaceIdentity': 'zulu'},
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        ],
        relayTasks: [
          // Both workspaces carry a live row inside the 120 s window plus one
          // archived row, so both reach the archive view with an ACTIVE card
          // key. Recency would put zulu first; the front tier sorts by name.
          {
            'taskId': 'z-live',
            'title': 'zulu 活任务',
            'workspacePath': '/repo/zulu',
            'workspaceIdentity': 'zulu',
            'displayStatus': 'idle',
            'updatedAt': now - 1000,
          },
          {
            'taskId': 'a-live',
            'title': 'alpha 活任务',
            'workspacePath': '/repo/alpha',
            'workspaceIdentity': 'alpha',
            'displayStatus': 'idle',
            'updatedAt': now - 2000,
          },
          {
            'taskId': 'z-arch',
            'title': 'zulu 归档',
            'workspacePath': '/repo/zulu',
            'workspaceIdentity': 'zulu',
            'displayStatus': 'idle',
            'updatedAt': now - 2 * hour,
            'archived': true,
          },
          {
            'taskId': 'a-arch',
            'title': 'alpha 归档',
            'workspacePath': '/repo/alpha',
            'workspaceIdentity': 'alpha',
            'displayStatus': 'idle',
            'updatedAt': now - 3 * hour,
            'archived': true,
          },
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看归档'));
      await tester.pumpAndSettle();

      final order = tester
          .widgetList<Text>(find.byWidgetPredicate((w) =>
              w is Text && const ['alpha', 'zulu'].contains(w.data)))
          .map((t) => t.data)
          .toList();
      expect(order, ['alpha', 'zulu']);
    });

    testWidgets('AC2/AC3: clock-driven promotion and demotion land on the '
        'next rebuild', (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final start = t0();

      Future<void> pumpCards(
        DateTime now, {
        required int zuluSecondsAgo,
        required int alphaSecondsAgo,
      }) {
        return withClock(Clock.fixed(now), () async {
          final session = FakeDeviceSession(
            deviceId: device.id,
            params: device.params!,
            workspaces: [
              {'workspacePath': '/repo/zulu', 'workspaceIdentity': 'zulu'},
              {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
            ],
            relayTasks: [
              {
                'taskId': 'z',
                'title': 'zulu 任务',
                'workspacePath': '/repo/zulu',
                'workspaceIdentity': 'zulu',
                'displayStatus': 'idle',
                'updatedAt': now
                    .subtract(Duration(seconds: zuluSecondsAgo))
                    .millisecondsSinceEpoch,
              },
              {
                'taskId': 'a',
                'title': 'alpha 任务',
                'workspacePath': '/repo/alpha',
                'workspaceIdentity': 'alpha',
                'displayStatus': 'idle',
                'updatedAt': now
                    .subtract(Duration(seconds: alphaSecondsAgo))
                    .millisecondsSinceEpoch,
              },
            ],
          );
          await tester.pumpWidget(wrap(TaskListPage(
            store: store,
            hub: DeviceSessionHub(nativeListEnabled: () => false),
            device: device,
            sessionOverride: session,
          )));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
        });
      }

      // Promotion: both idle → recency puts alpha first; a fresh zulu event
      // takes the front tier on that build.
      await pumpCards(start, zuluSecondsAgo: 300, alphaSecondsAgo: 200);
      expect(cardOrder(tester, ['alpha', 'zulu']), ['alpha', 'zulu']);
      await pumpCards(start, zuluSecondsAgo: 0, alphaSecondsAgo: 200);
      expect(cardOrder(tester, ['alpha', 'zulu']), ['zulu', 'alpha']);

      // Demotion: both active at start (title order), alpha crosses the
      // window on the next rebuild while zulu stays active.
      await pumpCards(start, zuluSecondsAgo: 0, alphaSecondsAgo: 30);
      expect(cardOrder(tester, ['alpha', 'zulu']), ['alpha', 'zulu']);
      final later = start.add(const Duration(seconds: 31));
      await pumpCards(later, zuluSecondsAgo: 31, alphaSecondsAgo: 121);
      expect(cardOrder(tester, ['alpha', 'zulu']), ['zulu', 'alpha']);
      // Same clock snapshot again: the order is stable.
      await pumpCards(later, zuluSecondsAgo: 31, alphaSecondsAgo: 121);
      expect(cardOrder(tester, ['alpha', 'zulu']), ['zulu', 'alpha']);
    });

    testWidgets('the mobile card stabilizes active rows by title (R2)',
        (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's-b',
            'title': 'b 任务',
            'phase': 'running',
            'lastActivityAt': now - 1000,
          },
          {
            'sessionId': 's-a',
            'title': 'a 任务',
            'phase': 'running',
            'lastActivityAt': now - 2000,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Both rows are active; the title order wins over the (older) recency.
      expect(
        tester.getTopLeft(find.text('a 任务')).dy,
        lessThan(tester.getTopLeft(find.text('b 任务')).dy),
      );
    });

    testWidgets('the timeline stabilizes active rows (11-21: buckets opt in)',
        (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      SharedPreferences.setMockInitialValues({
        organizePrefsKey: jsonEncode({
          'groupBy': 'timeline',
          'sortBy': 'updated',
          'cardSort': 'activity',
        }),
      });
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's-b',
            'title': 'b 任务',
            'phase': 'running',
            'lastActivityAt': now - 1000,
          },
          {
            'sessionId': 's-a',
            'title': 'a 任务',
            'phase': 'running',
            'lastActivityAt': now - 2000,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // 11-21: the day buckets opt into the dual-tier order — both rows are
      // active, so the relay-title/session-id key decides over recency.
      expect(
        tester.getTopLeft(find.text('a 任务')).dy,
        lessThan(tester.getTopLeft(find.text('b 任务')).dy),
      );
    });

    testWidgets('the desktop sidebar folder stabilizes active rows by title '
        '(R2)', (tester) async {
      useDesktop(tester);
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 's-b',
            'title': 'b 任务',
            'phase': 'running',
            'lastActivityAt': now - 1000,
          },
          {
            'sessionId': 's-a',
            'title': 'a 任务',
            'phase': 'running',
            'lastActivityAt': now - 2000,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        tester.getTopLeft(find.text('a 任务')).dy,
        lessThan(tester.getTopLeft(find.text('b 任务')).dy),
      );
    });

    // ---- 11-21: pinned groups and created mode join the stable order ----

    Map<String, dynamic> pinnedTask(
      String id,
      String title,
      int updatedAt, {
      String workspace = '/repo/other',
    }) =>
        {
          'taskId': id,
          'title': title,
          'workspacePath': workspace,
          'workspaceIdentity': 'other-id',
          'displayStatus': 'idle',
          'pinned': true,
          'updatedAt': updatedAt,
        };

    /// Both pinned rows are inside the active window, so the relay-title key
    /// decides — b is newer but must sit behind a. The tasks belong to an
    /// UNLISTED workspace so the pinned card is their only rendering (no
    /// duplicate titles to disambiguate).
    Future<FakeDeviceSession> pumpPinnedPair(WidgetTester tester) async {
      final (store, device) = await setupDevice();
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
        ],
        relayTasks: [
          pinnedTask('p-b', 'b 置顶', now - 1000),
          pinnedTask('p-a', 'a 置顶', now - 2000),
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      return session;
    }

    testWidgets('the mobile pinned group orders active rows by the relay title',
        (tester) async {
      usePhone(tester);
      final session = await pumpPinnedPair(tester);

      expect(find.text('已置顶'), findsOneWidget);
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('pinned-card:p-a'))).dy,
        lessThan(
            tester.getTopLeft(find.byKey(const ValueKey('pinned-card:p-b'))).dy),
      );

      // Concurrent active frames: the live rows bump the OTHER row's stamp
      // and even spell the titles in the opposite order — the pinned order
      // keys on the relay title and must not move.
      final now = DateTime.now().millisecondsSinceEpoch;
      session.deliver({
        'toSeq': 2,
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'workspaceId': 'ws-1',
            'sessions': [
              {
                'sessionId': 'p-b',
                'title': 'aaa 改名',
                'phase': 'running',
                'lastActivityAt': now,
              },
              {
                'sessionId': 'p-a',
                'title': 'zzz 改名',
                'phase': 'running',
                'lastActivityAt': now - 1,
              },
            ],
          },
        },
      });
      await tester.pump();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('pinned-card:p-a'))).dy,
        lessThan(
            tester.getTopLeft(find.byKey(const ValueKey('pinned-card:p-b'))).dy),
      );
    });

    testWidgets('the desktop pinned section uses the same stable order',
        (tester) async {
      useDesktop(tester);
      await pumpPinnedPair(tester);

      expect(find.text('已置顶'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('a 置顶')).dy,
        lessThan(tester.getTopLeft(find.text('b 置顶')).dy),
      );
    });

    testWidgets('created mode breaks equal stamps on the session id, not the '
        'title', (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      SharedPreferences.setMockInitialValues({
        organizePrefsKey: jsonEncode({
          'groupBy': 'workspace',
          'sortBy': 'created',
          'cardSort': 'activity',
        }),
      });
      final now = DateTime.now().millisecondsSinceEpoch;
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          // Equal createdAt: the id order (s-1 first) must beat the title
          // order (a 任务 first) — the tiebreak deliberately has no title leg.
          {
            'sessionId': 's-2',
            'title': 'a 任务',
            'phase': 'completedSuccess',
            'createdAt': now - 5000,
            'lastActivityAt': now - 1000,
          },
          {
            'sessionId': 's-1',
            'title': 'z 任务',
            'phase': 'completedSuccess',
            'createdAt': now - 5000,
            'lastActivityAt': now - 2000,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        tester.getTopLeft(find.text('z 任务')).dy,
        lessThan(tester.getTopLeft(find.text('a 任务')).dy),
      );
    });

  });

  group('worktree branch chip', () {
    const wsPath = '/repo/app';
    const wtPath = '/repo/app/.worktrees/feat';
    const branchName = 'feat/login';

    Map<String, dynamic> worktreeTask(
      String id, {
      String title = '分支任务',
      bool pinned = false,
      bool archived = false,
      String? worktreeRoot = wtPath,
      String? cwd = wtPath,
      String workspacePath = wsPath,
      String workspaceIdentity = 'app-id',
    }) =>
        {
          'taskId': id,
          'title': title,
          'workspacePath': workspacePath,
          'workspaceIdentity': workspaceIdentity,
          'displayStatus': 'idle',
          'createdAt': 1,
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
          if (pinned) 'pinned': true,
          if (archived) 'archived': true,
          if (worktreeRoot != null) 'worktreeRoot': worktreeRoot,
          if (cwd != null) 'cwd': cwd,
        };

    Widget wrapLocale(Widget child, String locale) => MaterialApp(
          theme: buildDarkTheme(),
          darkTheme: buildDarkTheme(),
          builder: (context, child) =>
              UiSettingsProvider(settings: UiSettings()..locale = locale, child: child!),
          home: child,
        );

    Future<FakeDeviceSession> pumpList(
      WidgetTester tester, {
      required List<Map<String, dynamic>> relayTasks,
      bool desktop = false,
      String? branch = branchName,
      String branchPath = wtPath,
      String locale = 'zh-CN',
    }) async {
      if (desktop) {
        useDesktop(tester);
      } else {
        usePhone(tester);
      }
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': wsPath, 'workspaceIdentity': 'app-id'},
        ],
        relayTasks: relayTasks,
      );
      session.debugSeedTaskBranch(branchPath, branch);
      final page = TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      );
      await tester.pumpWidget(locale == 'zh-CN' ? wrap(page) : wrapLocale(page, locale));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      return session;
    }

    testWidgets('mobile task row shows the cached worktree branch',
        (tester) async {
      await pumpList(tester, relayTasks: [worktreeTask('t1')]);

      expect(find.text('分支任务'), findsOneWidget);
      expect(find.byType(TaskBranchChip), findsOneWidget);
      expect(find.text(branchName), findsOneWidget);
    });

    testWidgets('no branch name or no worktreeRoot -> no chip', (tester) async {
      await pumpList(
        tester,
        relayTasks: [
          worktreeTask('t1', title: '无分支任务'),
          worktreeTask('t2',
              title: '普通任务', worktreeRoot: null, cwd: null),
        ],
        // The cache carries the plain workspace path, but membership comes
        // from the RELAY row's worktreeRoot only.
        branchPath: wsPath,
        branch: 'feat/should-not-show',
      );

      expect(find.text('无分支任务'), findsOneWidget);
      expect(find.text('普通任务'), findsOneWidget);
      expect(find.byType(TaskBranchChip), findsNothing);
      expect(find.text('feat/should-not-show'), findsNothing);
    });

    testWidgets('pinned card shows the same read-only chip', (tester) async {
      await pumpList(
        tester,
        relayTasks: [
          // Foreign workspace: the workspace card cannot render it, so the
          // pinned card is the only surface the chip can come from.
          worktreeTask(
            't1',
            pinned: true,
            workspacePath: '/repo/other',
            workspaceIdentity: 'other-id',
          ),
        ],
      );

      expect(find.text('已置顶'), findsOneWidget);
      expect(find.byType(TaskBranchChip), findsOneWidget);
      expect(find.text(branchName), findsOneWidget);
    });

    testWidgets('desktop sidebar row shows the chip', (tester) async {
      await pumpList(
        tester,
        relayTasks: [worktreeTask('t1')],
        desktop: true,
      );

      expect(find.byType(TaskBranchChip), findsOneWidget);
      expect(find.text(branchName), findsOneWidget);
    });

    testWidgets('archive view never shows the chip', (tester) async {
      await pumpList(
        tester,
        relayTasks: [
          worktreeTask('t1', title: '归档任务', archived: true),
        ],
      );
      expect(find.text('归档任务'), findsNothing);

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看归档'));
      await tester.pumpAndSettle();

      expect(find.text('归档任务'), findsOneWidget);
      expect(find.byType(TaskBranchChip), findsNothing);
    });

    testWidgets('the chip is display-only: no tap target, no button semantics',
        (tester) async {
      final handle = tester.ensureSemantics();
      await pumpList(tester, relayTasks: [worktreeTask('t1')]);

      final chip = find.byType(TaskBranchChip);
      expect(chip, findsOneWidget);
      expect(find.descendant(of: chip, matching: find.byType(InkWell)),
          findsNothing);
      expect(find.descendant(of: chip, matching: find.byType(GestureDetector)),
          findsNothing);
      final node = tester.getSemantics(chip);
      expect(node.getSemanticsData().flagsCollection.isButton, isFalse,
          reason: 'the chip must not read as an actionable button');
      handle.dispose();
    });

    testWidgets('the chip role is translated (en table)', (tester) async {
      final handle = tester.ensureSemantics();
      await pumpList(
        tester,
        relayTasks: [worktreeTask('t1')],
        locale: 'en-US',
      );

      final node = tester.getSemantics(find.byType(TaskBranchChip));
      expect(node.getSemanticsData().label, contains('Worktree branch'),
          reason: 'the role copy must come from the en table, not the key');
      handle.dispose();
    });
  });

  group('scroll perf (11-19 task-list-scroll)', () {
    Map<String, dynamic> relayRow(
      String id,
      String title,
      String path, {
      required int updatedAt,
    }) =>
        {
          'taskId': id,
          'title': title,
          'workspacePath': path,
          'workspaceIdentity': path.split('/').last,
          'updatedAt': updatedAt,
          'status': 'idle',
        };

    testWidgets(
        'a row keeps its open swipe tray when activity reorders the cards',
        (tester) async {
      usePhone(tester);
      // Two expanded cards + rows have to fit at once so the position
      // assertions never depend on scroll offsets.
      tester.view.physicalSize = const Size(390, 1600);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
          {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
        ],
        relayTasks: [
          relayRow('a1', 'Alpha 任务', '/repo/alpha', updatedAt: 3000),
          relayRow('b1', 'Beta 任务', '/repo/beta', updatedAt: 1000),
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Alpha starts on top (newer activity).
      expect(
        tester.getTopLeft(find.text('alpha')).dy,
        lessThan(tester.getTopLeft(find.text('beta')).dy),
      );

      // Expand beta, then drag its row fully open.
      await tester.tap(find.text('beta'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.drag(find.text('Beta 任务'), const Offset(-120, 0));
      await tester.pump(const Duration(milliseconds: 300));

      ExcludeSemantics trayOf(String id) => tester.widget<ExcludeSemantics>(
            find
                .descendant(
                  of: find.byKey(ValueKey('task:$id')),
                  matching: find.byType(ExcludeSemantics),
                )
                .first,
          );

      expect(trayOf('b1').excluding, isFalse,
          reason: 'the drag opened beta\'s tray');
      expect(trayOf('a1').excluding, isTrue,
          reason: 'alpha did not open anything');

      // Beta's task overtakes alpha's: the card order flips.
      session.applyRelayOverview([
        relayRow('a1', 'Alpha 任务', '/repo/alpha', updatedAt: 1000),
        relayRow('b1', 'Beta 任务', '/repo/beta', updatedAt: 5000),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        tester.getTopLeft(find.text('beta')).dy,
        lessThan(tester.getTopLeft(find.text('alpha')).dy),
        reason: 'the activity flip reorders the cards',
      );
      // The value keys move the State with the row: beta keeps its open
      // tray, the swapped slot does not inherit it (PRD acceptance 2).
      expect(trayOf('b1').excluding, isFalse,
          reason: 'the open tray follows the row identity, not the slot');
      expect(trayOf('a1').excluding, isTrue,
          reason: 'the swapped-in row must not look open');
    });

    testWidgets('one rebuild materializes the directory once (shared read)',
        (tester) async {
      usePhone(tester);
      final (store, device) = await setupDevice();
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        entries: [
          {
            'sessionId': 'a1',
            'title': 'Alpha 任务',
            'phase': 'idle',
            'lastActivityAt': 3000,
          },
        ],
        workspaces: [
          {'workspacePath': '/repo/alpha', 'workspaceIdentity': 'alpha'},
          {'workspacePath': '/repo/beta', 'workspaceIdentity': 'beta'},
        ],
        relayTasks: [
          relayRow('a1', 'Alpha 任务', '/repo/alpha', updatedAt: 3000),
          relayRow('b1', 'Beta 任务', '/repo/beta', updatedAt: 1000),
        ],
      );
      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final materializations = session.taskHome.materializations;
      expect(materializations, greaterThanOrEqualTo(1));

      // One directory invalidation → every card/row in the rebuild reads the
      // same view: exactly one new materialization, not one per consumer.
      session.applyRelayOverview([
        relayRow('a1', 'Alpha 任务', '/repo/alpha', updatedAt: 4000),
        relayRow('b1', 'Beta 任务', '/repo/beta', updatedAt: 1000),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(session.taskHome.materializations, materializations + 1);
    });
  });
}
