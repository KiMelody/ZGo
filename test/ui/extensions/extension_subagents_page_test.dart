import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/ui/extensions/extension_subagents_page.dart';
import 'package:zgo/ui/extensions/subagent_form_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import 'extension_page_fakes.dart';

const _project = {
  'workspacePath': '/repo/app',
  'workspaceIdentity': 'app-id',
  'label': 'ZLinker',
};

Map<String, dynamic> _agent({
  required String id,
  required String name,
  String scope = 'user',
  String? source,
  String? description,
  bool enabled = true,
  String? path,
  Map<String, dynamic>? modelSelection,
  Map<String, dynamic>? modelSelectionOverride,
  bool inheritParentModel = false,
}) =>
    {
      'id': id,
      'name': name,
      'scope': scope,
      if (source != null) 'source': source,
      if (description != null) 'description': description,
      'enabled': enabled,
      if (path != null) 'path': path,
      if (modelSelection != null) 'modelSelection': modelSelection,
      if (modelSelectionOverride != null)
        'modelSelectionOverride': modelSelectionOverride,
      if (inheritParentModel) 'inheritParentModel': true,
    };

Map<String, dynamic> _payload(
  List<Map<String, dynamic>> agents, {
  Map<String, dynamic>? capability = const {'userScopeAvailable': true},
  List<Object?> diagnostics = const [],
}) =>
    {
      'agents': agents,
      if (capability != null) 'capability': capability,
      'diagnostics': diagnostics,
    };

List<Map<String, dynamic>> _fixture() => [
      _agent(
        id: 'u1',
        name: 'code-reviewer',
        description: '代码审查',
        path: '/home/u/.zcode/agents/code-reviewer.md',
      ),
      _agent(
        id: 'u2',
        name: 'translate',
        enabled: false,
        path: '/home/u/.zcode/agents/translate.md',
      ),
      _agent(
        id: 'w1',
        name: 'repo-helper',
        scope: 'workspace',
        path: '/repo/app/.zcode/agents/repo-helper.md',
      ),
      _agent(
        id: 'plugin:pack/reviewer',
        name: 'plugin-reviewer',
        scope: 'plugin',
        modelSelection: const {'providerId': 'glm', 'modelId': 'glm-5'},
      ),
      _agent(
        id: 'general-purpose',
        name: 'general-purpose',
        scope: 'built-in',
        inheritParentModel: true,
      ),
      _agent(id: 'Explore', name: 'Explore', scope: 'built-in'),
      _agent(id: 'x1', name: 'mystery', scope: 'other', enabled: false),
    ];

void _install(
  FakeDesktop desktop,
  List<Map<String, dynamic>> Function() agents, {
  Map<String, dynamic>? capability = const {'userScopeAvailable': true},
  List<Object?> diagnostics = const [],
  dynamic Function(String method, Map<String, dynamic> payload)? onWrite,
}) {
  desktop.handlers[Channels.subagents] = (method, args) {
    if (method == 'list') {
      return _payload(
        agents(),
        capability: capability,
        diagnostics: diagnostics,
      );
    }
    final payload =
        args.isEmpty ? <String, dynamic>{} : Map<String, dynamic>.from(
            args.single as Map);
    if (onWrite != null) return onWrite(method, payload);
    return {};
  };
}

Future<FakeHost> _host(
  FakeDesktop desktop, {
  bool ready = true,
}) async {
  final host = FakeHost(desktop: desktop, ready: ready);
  return host;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('renders the four groups, counts, switches and model summaries',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.text('子智能体'),
      ),
      findsOneWidget,
    );
    expect(find.text('ZLinker'), findsOneWidget);
    expect(find.text('7 个子智能体 · 5 个已启用'), findsOneWidget);
    expect(find.text('已安装'), findsOneWidget);
    expect(find.text('工作区'), findsOneWidget);
    expect(find.text('插件子智能体'), findsOneWidget);
    expect(find.text('内置子智能体'), findsOneWidget);
    expect(find.text('3 个'), findsOneWidget);
    expect(find.text('2 个'), findsOneWidget);
    expect(find.text('1 个'), findsNWidgets(2));
    expect(find.text('code-reviewer'), findsOneWidget);
    expect(find.text('代码审查'), findsOneWidget);
    expect(find.text('暂无描述'), findsNWidgets(6));
    expect(
      tester
          .widget<ZSettingsRow>(
            find.widgetWithText(ZSettingsRow, 'plugin-reviewer'),
          )
          .subtitle,
      '暂无描述',
      reason: 'a plugin: row with no description uses the normal fallback',
    );
    expect(find.text('mystery'), findsOneWidget);
    expect(find.text('暂不支持编辑'), findsOneWidget);
    expect(find.text('glm-5'), findsOneWidget);
    expect(find.text('跟随主模型'), findsOneWidget);
    expect(find.text('继承默认'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(2));

    final payload = desktop.callsOf(Channels.subagents).single.$3.single as Map;
    expect(payload, {
      'workspacePath': '/repo/app',
      'workspaceIdentity': 'app-id',
      'mode': 'allRuntimeScopes',
    });
    expect(payload.containsKey('label'), isFalse);
  });

  testWidgets('only user rows carry a switch and the toggle follows locally',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();

    final writes = desktop
        .callsOf(Channels.subagents)
        .where((call) => call.$2 == 'setEnabled')
        .toList();
    expect(writes, hasLength(1));
    final payload = writes.single.$3.single as Map;
    expect(payload, {'agentId': 'u1', 'enabled': false});
    expect(payload.keys.toSet(), {'agentId', 'enabled'});
    expect(tester.widget<Switch>(find.byType(Switch).first).value, isFalse);
    expect(desktop.countOf(Channels.subagents), 2,
        reason: 'the local echo replaces a full reload');
  });

  testWidgets('a failing toggle keeps the old value and reports the name',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [_agent(id: 'u1', name: 'code-reviewer')],
      onWrite: (method, payload) =>
          throw ChannelRpcError('write failed', null),
    );
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(find.text('切换 code-reviewer 失败'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
  });

  testWidgets('a double tap sends one setEnabled write', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final write = Completer<dynamic>();
    desktop.handlers[Channels.subagents] = (method, args) {
      if (method == 'list') {
        return _payload([_agent(id: 'u1', name: 'code-reviewer')]);
      }
      return write.future;
    };
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.tap(find.byType(Switch));
    await tester.pump();

    expect(
      desktop
          .callsOf(Channels.subagents)
          .where((call) => call.$2 == 'setEnabled'),
      hasLength(1),
    );

    write.complete({});
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
  });

  testWidgets('the plugin / built-in entry opens the override sheet',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('plugin-reviewer'));
    await tester.pumpAndSettle();
    expect(find.text('plugin-reviewer · 模型覆盖'), findsOneWidget);
    expect(find.text('选择模型…'), findsOneWidget);

    Navigator.of(tester.element(find.text('plugin-reviewer · 模型覆盖'))).pop();
    await tester.pumpAndSettle();
    expect(find.text('plugin-reviewer · 模型覆盖'), findsNothing);

    await tester.tap(find.text('general-purpose'));
    await tester.pumpAndSettle();
    expect(find.text('general-purpose · 模型覆盖'), findsOneWidget);
    expect(find.text('跟随主模型'), findsWidgets);
  });

  testWidgets('a plugin id without the plugin: prefix is read-only',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [
        _agent(id: 'plain-id', name: 'plain-plugin', scope: 'plugin'),
      ],
    );
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('暂不支持模型覆盖'), findsNWidgets(2));
    expect(find.byIcon(ZSymbols.chevron_right), findsNothing);

    await tester.tap(find.text('plain-plugin'));
    await tester.pumpAndSettle();
    expect(find.text('plain-plugin · 模型覆盖'), findsNothing);
  });

  testWidgets('an unknown scope stays read-only even with a plugin source',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [
        _agent(
          id: 'plugin:pack/hidden',
          name: 'hidden-plugin',
          scope: 'other',
          source: 'plugin',
        ),
      ],
    );
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    final row = tester.widget<ZSettingsRow>(
      find.widgetWithText(ZSettingsRow, 'hidden-plugin'),
    );
    expect(row.onTap, isNull);
    expect(row.trailing, isNull);
    expect(row.subtitle, '暂无描述');
    expect(find.byIcon(ZSymbols.chevron_right), findsNothing);

    await tester.tap(find.text('hidden-plugin'));
    await tester.pumpAndSettle();
    expect(find.text('hidden-plugin · 模型覆盖'), findsNothing);
  });

  testWidgets('workspace and unknown-scope rows stay read-only', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [
        _agent(id: 'w1', name: 'repo-helper', scope: 'workspace'),
        _agent(id: 'x1', name: 'mystery', scope: 'other'),
      ],
    );
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Switch), findsNothing);
    expect(find.text('暂不支持编辑'), findsOneWidget);

    await tester.tap(find.text('mystery'));
    await tester.pumpAndSettle();
    expect(find.byType(SubagentFormPage), findsNothing);
  });

  testWidgets('a disabled user scope hides switches and the create action',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      _fixture,
      capability: const {'userScopeAvailable': false},
    );
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Switch), findsNothing);
    expect(find.byTooltip('新建子智能体'), findsNothing);
    expect(find.textContaining('当前阶段用户级子智能体仅支持桌面端。'),
        findsOneWidget);
    expect(find.text('plugin-reviewer'), findsOneWidget);
    expect(find.text('暂无描述'), findsNWidgets(6));
    expect(find.text('暂不支持模型覆盖'), findsNothing);
  });

  testWidgets('a missing capability block reads as available', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, () => [_agent(id: 'u1', name: 'code-reviewer')],
        capability: null);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Switch), findsOneWidget);
    expect(find.byTooltip('新建子智能体'), findsOneWidget);
  });

  testWidgets('diagnostics append to the page note', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [_agent(id: 'u1', name: 'code-reviewer')],
      diagnostics: const [
        {'message': 'user scope wrote to a read-only directory'},
      ],
    );
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('user scope wrote to a read-only directory'),
      findsOneWidget,
    );
  });

  testWidgets('filters by name and description and keeps the summary',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'translate');
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.text('translate'),
      ),
      findsOneWidget,
    );
    expect(find.text('code-reviewer'), findsNothing);
    expect(find.text('已安装'), findsOneWidget);
    expect(find.text('工作区'), findsNothing);
    expect(find.text('7 个子智能体 · 5 个已启用'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '代码审查');
    await tester.pumpAndSettle();
    expect(find.text('code-reviewer'), findsOneWidget);
    expect(find.text('translate'), findsNothing);

    await tester.enterText(find.byType(TextField), 'no-such-agent');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的子智能体'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);

    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();
    expect(find.text('搜索子智能体...'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(2));
  });

  testWidgets('shows the loading state before the list arrives', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final read = Completer<dynamic>();
    desktop.handlers[Channels.subagents] = (method, args) => read.future;
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(Switch), findsNothing);

    read.complete(_payload([_agent(id: 'u1', name: 'code-reviewer')]));
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('retries after a failed load', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var attempts = 0;
    desktop.handlers[Channels.subagents] = (method, args) {
      attempts++;
      if (attempts == 1) throw ChannelRpcError('timeout', null);
      return _payload([_agent(id: 'u1', name: 'code-reviewer')]);
    };
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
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
    desktop.handlers[Channels.subagents] = (method, args) =>
        throw ChannelRpcError('Method not found: list', null);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('当前桌面不支持此扩展分类'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('shows the empty state without a search box', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, () => const []);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('暂无数据'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets('disconnect clears the rows and reconnect reloads',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, () => [_agent(id: 'u1', name: 'code-reviewer')]);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);

    host.setReady(false);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    expect(desktop.countOf(Channels.subagents), 1);

    host.setReady(true);
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
    expect(desktop.countOf(Channels.subagents), 2);
  });

  testWidgets('renders the English copy', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(
        ExtensionSubagentsPage(host: host, project: _project),
        locale: 'en-US',
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.text('Subagents'),
      ),
      findsOneWidget,
    );
    expect(find.text('Installed'), findsOneWidget);
    expect(find.text('Workspace'), findsOneWidget);
    expect(find.text('Plugin subagents'), findsOneWidget);
    expect(find.text('Built-in subagents'), findsOneWidget);
    expect(find.text('7 subagents · 5 enabled'), findsOneWidget);
    expect(find.text('No description'), findsNWidgets(6));
    expect(find.text('Editing is unsupported'), findsOneWidget);
    expect(find.text('Follow main model'), findsOneWidget);
  });

  testWidgets('renders on a 360dp viewport at 1.3 text scale', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = await _host(desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSubagentsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    final error = tester.takeException();
    expect(error, isNull);
    expect(find.text('子智能体'), findsWidgets);
  });
}
