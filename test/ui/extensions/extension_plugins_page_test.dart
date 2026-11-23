import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/ui/extensions/extension_plugins_page.dart';

import 'extension_page_fakes.dart';

const _project = {
  'workspacePath': '/repo/app',
  'workspaceIdentity': 'app-id',
  'label': 'ZLinker',
};

List<Map<String, dynamic>> _plugins() => [
      {
        'id': 'p1',
        'name': 'agent-switch',
        'version': '0.1.0',
        'enabled': true,
        'enabledSource': 'user',
      },
      {
        'id': 'p2',
        'name': 'deja',
        'version': '0.4.2',
        'enabled': true,
        'enabledSource': 'user',
      },
      {
        'id': 'p3',
        'name': 'pdf-tools',
        'version': '1.2.0',
        'enabled': false,
        'enabledSource': 'user',
      },
    ];

Map<String, dynamic> _catalog() => {
      'plugins': _plugins(),
      'diagnostics': <Object>[],
    };

void _install(
  FakeDesktop desktop, {
  dynamic Function(Map<String, dynamic> payload)? onWrite,
}) {
  desktop.handlers[Channels.pluginManagement] = (method, args) {
    if (method == 'listPlugins') return _catalog();
    if (method == 'setPluginEnabled') {
      final payload = Map<String, dynamic>.from(args.single as Map);
      if (onWrite != null) return onWrite(payload);
      return {'enabled': payload['enabled']};
    }
    throw StateError('unexpected $method');
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('renders the user-scope list from the selected project',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionPluginsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('插件'), findsOneWidget);
    expect(find.text('该桌面的用户级配置'), findsOneWidget);
    expect(find.text('3 个 · 2 已启用'), findsOneWidget);
    expect(find.text('已安装'), findsOneWidget);
    expect(find.text('agent-switch'), findsOneWidget);
    expect(find.text('0.1.0 · 用户级'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(3));
    expect(find.textContaining('以桌面端的项目覆盖为准'), findsOneWidget);

    final payload =
        desktop.callsOf(Channels.pluginManagement).single.$3.single as Map;
    expect(payload['workspacePath'], '/repo/app');
    expect(payload['workspaceIdentity'], 'app-id');
    expect(payload['configScope'], 'user');
    expect(payload.containsKey('label'), isFalse);
  });

  testWidgets('falls back to the active workspace when no project is selected',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();

    expect(find.byType(Switch), findsNWidgets(3));
    final payload =
        desktop.callsOf(Channels.pluginManagement).single.$3.single as Map;
    expect(payload['workspacePath'], '/repo/app');
    expect(payload.containsKey('workspaceIdentity'), isFalse);
    expect(payload['configScope'], 'user');
  });

  testWidgets('shows no-workspace context without sending RPC', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop, scope: null);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();

    expect(find.text('暂无工作区上下文'), findsOneWidget);
    expect(find.textContaining('扩展开关需要桌面工作区'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    expect(desktop.calls, isEmpty);
  });

  testWidgets('shows the loading state before the list arrives',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final pending = Completer<dynamic>();
    desktop.handlers[Channels.pluginManagement] =
        (method, args) => pending.future;
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(Switch), findsNothing);

    pending.complete(_catalog());
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsNWidgets(3));
  });

  testWidgets('retries after a failed load', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var attempts = 0;
    desktop.handlers[Channels.pluginManagement] = (method, args) {
      attempts++;
      if (attempts == 1) {
        throw ChannelRpcError('timeout', null);
      }
      return _catalog();
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();
    expect(find.text('无法读取'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(attempts, 2);
    expect(find.byType(Switch), findsNWidgets(3));
  });

  testWidgets('shows unsupported without a retry action', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    desktop.handlers[Channels.pluginManagement] = (method, args) =>
        throw ChannelRpcError('Method not found: listPlugins', null);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();

    expect(find.text('当前桌面不支持此扩展分类'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('shows the empty state for an empty list', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    desktop.handlers[Channels.pluginManagement] = (method, args) => {
          'plugins': <Object>[],
          'diagnostics': <Object>[],
        };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();

    expect(find.text('暂无数据'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets('toggles with the user scope and backfills the returned value',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch).at(2));
    await tester.pumpAndSettle();

    final writes = desktop
        .callsOf(Channels.pluginManagement)
        .where((call) => call.$2 == 'setPluginEnabled')
        .toList();
    expect(writes, hasLength(1));
    final payload = writes.single.$3.single as Map;
    expect(payload['workspacePath'], '/repo/app');
    expect(payload['pluginId'], 'p3');
    expect(payload['enabled'], isTrue);
    expect(payload['scope'], 'user');
    expect(payload.containsKey('configScope'), isFalse);
    expect(tester.widget<Switch>(find.byType(Switch).at(2)).value, isTrue);
    expect(find.text('3 个 · 3 已启用'), findsOneWidget);
  });

  testWidgets('keeps the old value and reports a failed toggle',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, onWrite: (payload) {
      throw ChannelRpcError('write failed', null);
    });
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch).at(0));
    await tester.pumpAndSettle();

    expect(find.text('切换 agent-switch 失败'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch).at(0)).value, isTrue);
    expect(find.text('3 个 · 2 已启用'), findsOneWidget);
  });

  testWidgets('a double tap sends one write', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final write = Completer<dynamic>();
    desktop.handlers[Channels.pluginManagement] = (method, args) {
      if (method == 'listPlugins') return _catalog();
      return write.future;
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch).at(2));
    await tester.tap(find.byType(Switch).at(2));
    await tester.pump();

    expect(desktop.countOf(Channels.pluginManagement), 2,
        reason: 'one list read plus one write');

    write.complete({'enabled': true});
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(find.byType(Switch).at(2)).value, isTrue);
  });

  testWidgets('disconnect clears the rows and reconnect reloads',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionPluginsPage(host: host)));
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsNWidgets(3));

    host.setReady(false);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    expect(desktop.countOf(Channels.pluginManagement), 1);

    host.setReady(true);
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsNWidgets(3));
    expect(desktop.countOf(Channels.pluginManagement), 2);
  });

  testWidgets('renders the English copy', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionPluginsPage(host: host), locale: 'en-US'),
    );
    await tester.pumpAndSettle();

    expect(find.text('Plugins'), findsOneWidget);
    expect(find.text('Installed'), findsOneWidget);
    expect(find.text('3 · 2 enabled'), findsOneWidget);
    expect(find.text('0.1.0 · User-level'), findsOneWidget);
    expect(find.textContaining('the desktop override wins'), findsOneWidget);
  });
}
