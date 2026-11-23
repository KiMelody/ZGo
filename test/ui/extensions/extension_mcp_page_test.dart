import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/ui/extensions/extension_mcp_page.dart';

import 'extension_page_fakes.dart';

const _project = {
  'workspacePath': '/repo/app',
  'workspaceIdentity': 'app-id',
  'label': 'ZLinker',
};

Map<String, dynamic> _trust({
  bool trusted = false,
  String digest = 'digest',
  List<String>? sourcePaths,
  bool configuredEnabled = true,
}) =>
    {
      'declarationDigest': digest,
      'sourcePaths': sourcePaths ?? const ['/repo/app/.zcode/config.json'],
      'configuredEnabled': configuredEnabled,
      'trusted': trusted,
    };

Map<String, dynamic> _status({
  required String status,
  Map<String, dynamic>? trust,
  String? scope,
  String transport = 'stdio',
  int toolCount = 0,
  String? error,
}) =>
    {
      'status': status,
      if (trust != null) 'workspaceTrust': trust,
      if (scope != null) 'scope': scope,
      'transport': transport,
      'toolCount': toolCount,
      if (error != null) 'error': error,
    };

Map<String, dynamic> _payload(Map<String, Map<String, dynamic>> statuses) =>
    {'statuses': statuses};

void _installRead(
  FakeDesktop desktop,
  Map<String, dynamic> Function() statuses,
) {
  desktop.handlers[Channels.mcpSync] = (method, args) {
    if (method == 'listWorkspaceMcpServerStatuses') return statuses();
    throw StateError('unexpected $method');
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('renders the trust states in priority order', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _installRead(
      desktop,
      () => _payload({
        'alpha': _status(status: 'connected'),
        'beta': _status(status: 'untrusted', trust: _trust()),
        'gamma': _status(status: 'connected', trust: _trust(trusted: true)),
        'delta': _status(status: 'disabled', trust: _trust()),
        'epsilon': _status(status: 'connected', trust: _trust(digest: '')),
        'zeta': _status(
          status: 'connected',
          trust: _trust(
            sourcePaths: const ['/repo/other/.zcode/config.json'],
          ),
        ),
        'eta': _status(status: 'connected', trust: _trust(), scope: 'user'),
      }),
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('MCP 服务器'), findsNWidgets(2));
    expect(find.text('ZLinker'), findsOneWidget);
    expect(find.text('7 个 · 5 已连接 · 1 待信任'), findsOneWidget);
    expect(find.text('只读'), findsOneWidget);
    expect(find.text('用户级，只读'), findsNWidgets(2));
    expect(find.text('缺少信任摘要'), findsOneWidget);
    expect(find.text('桌面已停用'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(2));
    expect(tester.widget<Switch>(find.byType(Switch).at(0)).value, isFalse);
    expect(tester.widget<Switch>(find.byType(Switch).at(1)).value, isTrue);

    final payload = desktop.callsOf(Channels.mcpSync).single.$3.single as Map;
    expect(payload['mode'], 'status');
    expect(payload['workspacePath'], '/repo/app');
    expect(payload['workspaceIdentity'], 'app-id');
    expect(payload.containsKey('label'), isFalse);
  });

  testWidgets('writes trust, backfills and re-reads the list', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var trusted = false;
    desktop.handlers[Channels.mcpSync] = (method, args) {
      if (method == 'listWorkspaceMcpServerStatuses') {
        return _payload({
          'beta': _status(
            status: trusted ? 'connected' : 'untrusted',
            trust: _trust(trusted: trusted),
          ),
        });
      }
      if (method == 'setWorkspaceMcpTrust') {
        final payload = Map<String, dynamic>.from(args.single as Map);
        expect(payload['trusted'], isTrue);
        trusted = true;
        return {'accepted': true};
      }
      throw StateError('unexpected $method');
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 个 · 0 已连接 · 1 待信任'), findsOneWidget);

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    final writes = desktop
        .callsOf(Channels.mcpSync)
        .where((call) => call.$2 == 'setWorkspaceMcpTrust')
        .toList();
    expect(writes, hasLength(1));
    final payload = writes.single.$3.single as Map;
    expect(payload['workspacePath'], '/repo/app');
    expect(payload['workspaceIdentity'], 'app-id');
    expect(payload['serverName'], 'beta');
    expect(payload['declarationDigest'], 'digest');
    expect(payload['trusted'], isTrue);
    expect(payload.containsKey('mode'), isFalse);
    expect(desktop.callsOf(Channels.mcpSync), hasLength(3));
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
    expect(find.text('1 个 · 1 已连接 · 0 待信任'), findsOneWidget);
  });

  testWidgets('a rejected write shows the reason and re-reads', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var writes = 0;
    desktop.handlers[Channels.mcpSync] = (method, args) {
      if (method == 'listWorkspaceMcpServerStatuses') {
        return _payload({
          'beta': _status(status: 'untrusted', trust: _trust()),
        });
      }
      if (method == 'setWorkspaceMcpTrust') {
        writes++;
        return {
          'accepted': false,
          'reasonCode': 'workspace_mcp_declaration_changed',
        };
      }
      throw StateError('unexpected $method');
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(writes, 1);
    expect(find.text('声明已变化，请重试'), findsOneWidget);
    expect(desktop.callsOf(Channels.mcpSync), hasLength(3));
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
  });

  testWidgets('an unknown rejection reason is shown verbatim', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    desktop.handlers[Channels.mcpSync] = (method, args) {
      if (method == 'listWorkspaceMcpServerStatuses') {
        return _payload({
          'beta': _status(status: 'untrusted', trust: _trust()),
        });
      }
      if (method == 'setWorkspaceMcpTrust') {
        return {'accepted': false, 'reasonCode': 'workspace_mcp_new_reason'};
      }
      throw StateError('unexpected $method');
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(find.text('workspace_mcp_new_reason'), findsOneWidget);
  });

  testWidgets('a double tap sends one trust write', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final write = Completer<dynamic>();
    desktop.handlers[Channels.mcpSync] = (method, args) {
      if (method == 'listWorkspaceMcpServerStatuses') {
        return _payload({
          'beta': _status(status: 'untrusted', trust: _trust()),
        });
      }
      return write.future;
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.tap(find.byType(Switch));
    await tester.pump();

    expect(
      desktop
          .callsOf(Channels.mcpSync)
          .where((call) => call.$2 == 'setWorkspaceMcpTrust'),
      hasLength(1),
    );

    write.complete({'accepted': true});
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('shows the loading state before the list arrives',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final read = Completer<dynamic>();
    desktop.handlers[Channels.mcpSync] = (method, args) => read.future;
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(Switch), findsNothing);

    read.complete(_payload({
      'beta': _status(status: 'untrusted', trust: _trust()),
    }));
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('retries after a failed load', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var attempts = 0;
    desktop.handlers[Channels.mcpSync] = (method, args) {
      attempts++;
      if (attempts == 1) throw ChannelRpcError('timeout', null);
      return _payload({
        'beta': _status(status: 'untrusted', trust: _trust()),
      });
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();
    expect(find.text('无法读取'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(attempts, 2);
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('shows unsupported without a retry action', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    desktop.handlers[Channels.mcpSync] =
        (method, args) => throw ChannelRpcError(
              'Method not found: listWorkspaceMcpServerStatuses',
              null,
            );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('当前桌面不支持此扩展分类'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('shows the empty state for an empty list', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _installRead(desktop, () => _payload({}));
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('暂无数据'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets('disconnect clears the rows and reconnect reloads',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _installRead(
      desktop,
      () => _payload({
        'beta': _status(status: 'untrusted', trust: _trust()),
      }),
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);

    host.setReady(false);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    expect(desktop.callsOf(Channels.mcpSync), hasLength(1));

    host.setReady(true);
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
    expect(desktop.callsOf(Channels.mcpSync), hasLength(2));
  });

  testWidgets('shows no-workspace context without sending RPC', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionMcpPage(host: host, project: const {'label': 'Broken'})),
    );
    await tester.pumpAndSettle();

    expect(find.text('暂无工作区上下文'), findsOneWidget);
    expect(find.textContaining('扩展开关需要桌面工作区'), findsOneWidget);
    expect(desktop.calls, isEmpty);
  });

  testWidgets('renders the English copy', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _installRead(
      desktop,
      () => _payload({
        'alpha': _status(status: 'connected'),
        'beta': _status(status: 'untrusted', trust: _trust()),
      }),
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(
        ExtensionMcpPage(host: host, project: _project),
        locale: 'en-US',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('MCP servers'), findsNWidgets(2));
    expect(find.text('2 · 1 connected · 1 pending trust'), findsOneWidget);
    expect(find.text('Read-only'), findsOneWidget);
    expect(find.text('Untrusted · stdio · 0 tools'), findsOneWidget);
  });
}
