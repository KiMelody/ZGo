import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/ui/extensions/extension_status_sheet.dart';

import 'extension_page_fakes.dart';

Map<String, dynamic> _mcpPayload() => {
      'statuses': {
        'alpha': {'status': 'connected', 'transport': 'stdio', 'toolCount': 1},
        'beta': {
          'status': 'untrusted',
          'workspaceTrust': {
            'declarationDigest': 'digest-b',
            'sourcePaths': ['/repo/app/.zcode/config.json'],
            'trusted': false,
          },
        },
        'gamma': {
          'status': 'connected',
          'workspaceTrust': {
            'declarationDigest': 'digest-c',
            'sourcePaths': ['/repo/app/.zcode/config.json'],
            'trusted': true,
          },
        },
      },
    };

Map<String, dynamic> _skillsPayload() => {
      'skills': [
        {'id': 's1', 'name': 'one', 'scope': 'workspace', 'enabled': true},
        {'id': 's2', 'name': 'two', 'scope': 'workspace', 'enabled': false},
        {'id': 's3', 'name': 'three', 'scope': 'user', 'enabled': true},
        {'id': 's4', 'name': 'four', 'scope': 'plugin', 'enabled': false},
      ],
      'capability': {'body': 'ignored'},
      'diagnostics': <Object>[],
    };

Map<String, dynamic> _hooksPayload() => {
      'hooks': [
        {
          'id': 'h1',
          'event': 'Stop',
          'command': 'echo one',
          'enabled': true,
          'editable': true,
          'workspaceHook': {
            'workspaceIdentity': '/repo/app',
            'bundleDigest': 'bundle',
            'hookDeclarationDigest': 'decl-1',
            'trustState': 'trusted_persistent',
          },
          'location': {'source': 'zcode', 'scope': 'project'},
        },
        {
          'id': 'h2',
          'event': 'Start',
          'command': 'echo two',
          'enabled': true,
          'editable': true,
          'workspaceHook': {
            'workspaceIdentity': '/repo/app',
            'bundleDigest': 'bundle',
            'hookDeclarationDigest': 'decl-2',
            'trustState': 'pending_trust',
          },
          'location': {'source': 'zcode', 'scope': 'project'},
        },
        {
          'id': 'h3',
          'event': 'Notification',
          'command': 'echo three',
          'enabled': false,
          'editable': true,
          'location': {'source': 'zcode', 'scope': 'user'},
        },
      ],
      'hooksEnabled': true,
    };

void _install(FakeDesktop desktop) {
  desktop.handlers[Channels.mcpSync] = (method, args) {
    if (method == 'listWorkspaceMcpServerStatuses') return _mcpPayload();
    throw StateError('unexpected $method');
  };
  desktop.handlers[Channels.skills] = (method, args) {
    if (method == 'list') return _skillsPayload();
    throw StateError('unexpected $method');
  };
  desktop.handlers[Channels.hooks] = (method, args) {
    if (method == 'loadHooks') return _hooksPayload();
    throw StateError('unexpected $method');
  };
}

Widget _wrapSheet(FakeHost host,
        {VoidCallback? onManage, String locale = 'zh-CN'}) =>
    wrap(
      Scaffold(
        body: SingleChildScrollView(
          child: ExtensionStatusSheet(host: host, onManage: onManage),
        ),
      ),
      locale: locale,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('shows the project counts and sends only read RPCs',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop, scopeIsProject: true);
    addTearDown(host.dispose);
    var managed = 0;

    await tester.pumpWidget(_wrapSheet(host, onManage: () => managed++));
    await tester.pumpAndSettle();

    expect(find.text('扩展状态'), findsOneWidget);
    expect(find.text('只读状态'), findsOneWidget);
    expect(find.text('/repo/app'), findsOneWidget);
    expect(find.text('3 个 · 2 已连接 · 1 待信任'), findsOneWidget);
    expect(find.text('4 个 · 2 已启用'), findsOneWidget);
    expect(find.text('3 个 · 1 待信任'), findsOneWidget);
    expect(find.text('管理扩展'), findsOneWidget);
    expect(desktop.calls, hasLength(3));
    expect(
      desktop.calls.map((call) => call.$2).toSet(),
      {'listWorkspaceMcpServerStatuses', 'list', 'loadHooks'},
    );

    await tester.tap(find.text('管理扩展'));
    expect(managed, 1);
  });

  testWidgets('disconnected shows the neutral state without RPC',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(
      desktop: desktop,
      ready: false,
      scopeIsProject: true,
    );
    addTearDown(host.dispose);

    await tester.pumpWidget(_wrapSheet(host, onManage: () {}));
    await tester.pumpAndSettle();

    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.textContaining('连接到桌面'), findsOneWidget);
    expect(find.text('管理扩展'), findsOneWidget);
    expect(desktop.calls, isEmpty);
  });

  testWidgets('no scope shows the neutral state without RPC', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop, scope: null);
    addTearDown(host.dispose);

    await tester.pumpWidget(_wrapSheet(host));
    await tester.pumpAndSettle();

    expect(find.text('暂无活跃工作区'), findsOneWidget);
    expect(find.textContaining('工作区就绪后可查看扩展状态'), findsOneWidget);
    expect(desktop.calls, isEmpty);
  });

  testWidgets('a session workspace shows the neutral state without RPC',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(
      desktop: desktop,
      scope: const {'workspacePath': '/repo/draft-1'},
    );
    addTearDown(host.dispose);

    await tester.pumpWidget(_wrapSheet(host));
    await tester.pumpAndSettle();

    expect(find.text('当前为会话工作区，尚无项目级扩展'), findsOneWidget);
    expect(find.textContaining('打开项目后可查看项目级扩展'), findsOneWidget);
    expect(desktop.calls, isEmpty);
  });

  testWidgets('one failed domain does not hide the others', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    desktop.handlers[Channels.mcpSync] =
        (method, args) => throw ChannelRpcError('timeout', null);
    final host = FakeHost(desktop: desktop, scopeIsProject: true);
    addTearDown(host.dispose);

    await tester.pumpWidget(_wrapSheet(host));
    await tester.pumpAndSettle();

    expect(find.text('无法读取'), findsOneWidget);
    expect(find.text('4 个 · 2 已启用'), findsOneWidget);
    expect(find.text('3 个 · 1 待信任'), findsOneWidget);
    expect(desktop.calls, hasLength(3));
  });

  testWidgets('shows per-row loading before the three reads answer',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final mcp = Completer<dynamic>();
    final skills = Completer<dynamic>();
    final hooks = Completer<dynamic>();
    desktop.handlers[Channels.mcpSync] = (method, args) => mcp.future;
    desktop.handlers[Channels.skills] = (method, args) => skills.future;
    desktop.handlers[Channels.hooks] = (method, args) => hooks.future;
    final host = FakeHost(desktop: desktop, scopeIsProject: true);
    addTearDown(host.dispose);

    await tester.pumpWidget(_wrapSheet(host));
    await tester.pump();
    await tester.pump();

    expect(find.text('加载中…'), findsNWidgets(3));

    mcp.complete(_mcpPayload());
    skills.complete(_skillsPayload());
    hooks.complete(_hooksPayload());
    await tester.pumpAndSettle();

    expect(find.text('3 个 · 2 已连接 · 1 待信任'), findsOneWidget);
    expect(find.text('4 个 · 2 已启用'), findsOneWidget);
    expect(find.text('3 个 · 1 待信任'), findsOneWidget);
  });

  testWidgets('disconnect clears and reconnect reloads', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop, scopeIsProject: true);
    addTearDown(host.dispose);

    await tester.pumpWidget(_wrapSheet(host));
    await tester.pumpAndSettle();
    expect(desktop.calls, hasLength(3));

    host.setReady(false);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(desktop.calls, hasLength(3));

    host.setReady(true);
    await tester.pumpAndSettle();
    expect(find.text('3 个 · 2 已连接 · 1 待信任'), findsOneWidget);
    expect(desktop.calls, hasLength(6));
  });

  testWidgets('a scope change reloads against the new workspace',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop, scopeIsProject: true);
    addTearDown(host.dispose);

    await tester.pumpWidget(_wrapSheet(host));
    await tester.pumpAndSettle();
    expect(find.text('/repo/app'), findsOneWidget);

    host.setScope(const {'workspacePath': '/repo/other'});
    await tester.pumpAndSettle();

    expect(find.text('/repo/other'), findsOneWidget);
    expect(desktop.calls, hasLength(6));
    final lastMcp =
        desktop.calls.lastWhere((call) => call.$1 == Channels.mcpSync);
    expect((lastMcp.$3.single as Map)['workspacePath'], '/repo/other');
  });

  testWidgets('hides the manage entry when no callback is provided',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop, scopeIsProject: true);
    addTearDown(host.dispose);

    await tester.pumpWidget(_wrapSheet(host));
    await tester.pumpAndSettle();

    expect(find.text('管理扩展'), findsNothing);
  });

  testWidgets('renders the English copy', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop, scopeIsProject: true);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      _wrapSheet(host, onManage: () {}, locale: 'en-US'),
    );
    await tester.pumpAndSettle();

    expect(find.text('Extension status'), findsOneWidget);
    expect(find.text('Read-only'), findsOneWidget);
    expect(find.text('3 · 2 connected · 1 pending trust'), findsOneWidget);
    expect(find.text('4 · 2 enabled'), findsOneWidget);
    expect(find.text('3 · 1 pending trust'), findsOneWidget);
    expect(find.text('Manage extensions'), findsOneWidget);
  });
}
