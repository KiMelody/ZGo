import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/notifications/keepalive_controller.dart';
import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/extension_catalog.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/ui/extension_panels_page.dart';
import 'package:zgo/ui/extensions/extension_hooks_page.dart';
import 'package:zgo/ui/extensions/extension_mcp_page.dart';
import 'package:zgo/ui/extensions/extension_plugins_page.dart';
import 'package:zgo/ui/extensions/extension_skills_page.dart';
import 'package:zgo/ui/extensions/extension_styles_page.dart';
import 'package:zgo/ui/extensions/extension_subagents_page.dart';
import 'package:zgo/ui/settings_page.dart';
import 'package:zgo/ui/task_list_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/device_bar.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import '../helpers/fake_device_session.dart';

const _projectA = {
  'workspacePath': '/repo/app',
  'workspaceIdentity': 'app-id',
  'label': 'ZLinker',
};
const _projectB = {
  'workspacePath': '/repo/other',
  'workspaceIdentity': 'other-id',
  'label': 'Other',
};

/// Records every channel call and answers from one per-channel table.
class FakeDesktop {
  final calls = <(String, String, List<Object?>)>[];
  final handlers = <String, dynamic Function(String, List<Object?>)>{};

  Future<dynamic> call(String channel, String method, List<Object?> args) {
    calls.add((channel, method, args));
    final handler = handlers[channel];
    if (handler == null) throw StateError('unexpected $channel.$method');
    return Future.sync(() => handler(method, args));
  }

  int countOf(String channel) =>
      calls.where((call) => call.$1 == channel).length;
}

class FakeHost extends ChangeNotifier implements ExtensionCatalogHost {
  FakeHost({
    required this.desktop,
    List<Map<String, dynamic>> projects = const [_projectA],
    this.scope = const {'workspacePath': '/repo/app'},
    this.ready = true,
  })  : extensionProjects = List.of(projects),
        extensionCatalogPort = ExtensionCatalogPort(desktop.call);

  final FakeDesktop desktop;
  @override
  final ExtensionCatalogPort extensionCatalogPort;
  @override
  List<Map<String, dynamic>> extensionProjects;
  Map<String, dynamic>? scope;
  bool ready;

  @override
  Map<String, dynamic>? get extensionScope => scope;

  @override
  bool get sessionReady => ready;

  /// Canned model selector source; the overview never opens the sheet, so
  /// an empty prep is enough for the host contract.
  @override
  Future<WorkspacePrep> prepareWorkspace() async => WorkspacePrep.fromMap({});

  @override
  bool get extensionScopeIsProject {
    final path = scope?['workspacePath'];
    return path is String &&
        extensionProjects.any((project) => project['workspacePath'] == path);
  }

  void setProjects(List<Map<String, dynamic>> projects) {
    extensionProjects = List.of(projects);
    notifyListeners();
  }

  void setScope(Map<String, dynamic>? value) {
    scope = value;
    notifyListeners();
  }

  void setReady(bool value) {
    ready = value;
    notifyListeners();
  }
}

Map<String, dynamic> _mcpStatuses(String workspacePath) {
  if (workspacePath == '/repo/other') {
    return {
      'statuses': {
        'only': {'status': 'connected'},
      },
    };
  }
  return {
    'statuses': {
      'alpha': {'status': 'connected'},
      'beta': {
        'status': 'untrusted',
        'workspaceTrust': {
          'declarationDigest': 'digest',
          'sourcePaths': ['$workspacePath/.zcode/config.json'],
          'configuredEnabled': true,
          'trusted': false,
        },
      },
    },
  };
}

Map<String, dynamic> _hooksPayload() => {
      'hooks': [
        {
          'id': 'workspace-hook-1',
          'event': 'SessionStart',
          'command': 'echo start',
          'enabled': true,
          'editable': true,
          'workspaceHook': {
            'workspaceIdentity': '/repo/app',
            'bundleDigest': 'bundle',
            'hookDeclarationDigest': 'decl',
            'trustState': 'pending_trust',
          },
          'location': {'source': 'zcode', 'scope': 'project'},
        },
        {
          'id': 'workspace-hook-2',
          'event': 'Stop',
          'command': 'echo stop',
          'enabled': true,
          'editable': true,
          'workspaceHook': {
            'workspaceIdentity': '/repo/app',
            'bundleDigest': 'bundle',
            'hookDeclarationDigest': 'decl',
            'trustState': 'trusted_persistent',
          },
          'location': {'source': 'zcode', 'scope': 'project'},
        },
        {
          'id': 'user-hook',
          'event': 'Notification',
          'command': 'echo notify',
          'enabled': false,
          'editable': true,
          'location': {'source': 'zcode', 'scope': 'user'},
        },
      ],
      'hooksEnabled': true,
    };

void _installDefaultHandlers(FakeDesktop desktop) {
  desktop.handlers[Channels.mcpSync] = (method, args) {
    final workspace = (args.single as Map)['workspacePath'] as String;
    return _mcpStatuses(workspace);
  };
  desktop.handlers[Channels.pluginManagement] = (method, args) => {
        'plugins': [
          {'id': 'p1', 'name': 'One', 'enabled': true},
          {'id': 'p2', 'name': 'Two', 'enabled': true},
          {'id': 'p3', 'name': 'Three', 'enabled': false},
        ],
        'diagnostics': <Object>[],
      };
  desktop.handlers[Channels.skills] = (method, args) => {
        'skills': [
          {
            'id': 's1',
            'name': 'workspace-skill',
            'scope': 'workspace',
            'enabled': true,
          },
          {
            'id': 's2',
            'name': 'user-skill',
            'scope': 'user',
            'enabled': true,
          },
          {
            'id': 's3',
            'name': 'plugin-skill',
            'scope': 'plugin',
            'enabled': false,
            'pluginName': 'Pack',
          },
        ],
        'capability': <String, dynamic>{},
        'diagnostics': <Object>[],
      };
  desktop.handlers[Channels.hooks] = (method, args) => _hooksPayload();
  desktop.handlers[Channels.subagents] = (method, args) => {
        'agents': [
          {'id': 'u1', 'name': 'code-reviewer', 'scope': 'user', 'enabled': true},
          {'id': 'w1', 'name': 'repo-helper', 'scope': 'workspace', 'enabled': true},
          {
            'id': 'plugin:pack/reviewer',
            'name': 'plugin-reviewer',
            'scope': 'plugin',
            'enabled': false,
          },
          {
            'id': 'general-purpose',
            'name': 'general-purpose',
            'scope': 'built-in',
            'enabled': true,
          },
        ],
        'capability': {'userScopeAvailable': true},
        'diagnostics': <Object>[],
      };
  desktop.handlers[Channels.outputStyle] = (method, args) => {
        'styles': [
          {'id': 'default', 'name': 'Default', 'enabled': true},
          {'id': 'short', 'name': 'Short', 'enabled': false},
        ],
      };
}

Widget wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => CardTheme(
        data: zCardTheme(Theme.of(context).brightness),
        child: UiSettingsProvider(
          settings: UiSettings()..locale = locale,
          child: child!,
        ),
      ),
      home: child,
    );

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Future<FakeHost> _host({
  List<Map<String, dynamic>> projects = const [_projectA],
  Map<String, dynamic>? scope = const {'workspacePath': '/repo/app'},
  bool ready = true,
}) async {
  final desktop = FakeDesktop();
  _installDefaultHandlers(desktop);
  return FakeHost(
    desktop: desktop,
    projects: projects,
    scope: scope,
    ready: ready,
  );
}

Future<(DeviceStore, Device)> _setupDevice() async {
  SharedPreferences.setMockInitialValues({});
  final store = DeviceStore();
  await store.load();
  await store.addUrl(
      'https://zcode.z.ai/remote/v4?sid=abc&hash=xyz&t=123&mid=m1&name=songsong&app_version=3.8.1');
  return (store, store.devices.single);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('device bar', () {
    testWidgets('label fallbacks: null = current, empty = unnamed, else name',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();
      expect(find.text('当前设备'), findsOneWidget);
      expect(find.text('已连接'), findsOneWidget);

      await tester
          .pumpWidget(wrap(ExtensionPanelsPage(host: host, deviceLabel: '')));
      await tester.pumpAndSettle();
      expect(find.text('未命名设备'), findsOneWidget);

      await tester.pumpWidget(
          wrap(ExtensionPanelsPage(host: host, deviceLabel: 'Desk')));
      await tester.pumpAndSettle();
      expect(find.text('Desk'), findsOneWidget);
    });

    testWidgets('not connected shows the full empty state and sends no RPC',
        (tester) async {
      _tall(tester);
      final host = await _host(ready: false);
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();

      expect(find.text('设备未连接'), findsOneWidget);
      expect(find.text('连接到桌面后即可查看扩展信息'), findsOneWidget);
      expect(host.desktop.calls, isEmpty);
    });
  });

  group('overview', () {
    testWidgets('renders the global and project rows with counts',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(
          wrap(ExtensionPanelsPage(host: host, deviceLabel: 'Desk')));
      await tester.pumpAndSettle();

      expect(find.text('全局'), findsNWidgets(3),
          reason: 'section label + two global pills');
      expect(find.text('该桌面的用户级配置'), findsOneWidget);
      expect(find.text('项目'), findsNWidgets(2),
          reason: 'section label + one project pill');
      expect(find.text('项目 + 用户'), findsNWidgets(3));
      expect(find.text('插件'), findsOneWidget);
      expect(find.text('输出风格'), findsOneWidget);
      expect(find.text('MCP 服务器'), findsOneWidget);
      expect(find.text('技能'), findsOneWidget);
      expect(find.text('子智能体'), findsOneWidget);
      expect(find.text('Hooks'), findsOneWidget);
      expect(find.text('3 个 · 2 已启用'), findsOneWidget);
      expect(find.text('当前 Default · 2 个可选'), findsOneWidget);
      expect(find.text('2 个 · 1 已连接 · 1 待信任'), findsOneWidget);
      expect(find.text('3 个 · 2 已启用 · 用户 1'), findsOneWidget);
      expect(find.text('4 个子智能体 · 3 个已启用'), findsOneWidget);
      expect(find.text('3 个 · 2 已启用 · 1 待信任'), findsOneWidget);
      expect(find.textContaining('切换项目不会切换桌面当前任务'), findsOneWidget);
      expect(find.textContaining('项目级插件覆盖仍优先'), findsOneWidget);
      expect(host.desktop.countOf(Channels.mcpSync), 1);
      expect(host.desktop.countOf(Channels.pluginManagement), 1);
      expect(host.desktop.countOf(Channels.skills), 1);
      expect(host.desktop.countOf(Channels.subagents), 1);
      final subagentsPayload = host.desktop.calls
          .lastWhere((call) => call.$1 == Channels.subagents)
          .$3
          .single as Map;
      expect(subagentsPayload, {
        'workspacePath': '/repo/app',
        'workspaceIdentity': 'app-id',
        'mode': 'allRuntimeScopes',
      });
      expect(subagentsPayload.containsKey('label'), isFalse,
          reason: 'the display label never reaches the wire');
      expect(host.desktop.countOf(Channels.hooks), 1);
      expect(host.desktop.countOf(Channels.outputStyle), 1);
    });

    testWidgets('device bar and group labels share one axis with the cards',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(
          wrap(ExtensionPanelsPage(host: host, deviceLabel: 'Desk')));
      await tester.pumpAndSettle();

      final deviceBar = find.byType(ZDeviceBar);
      final pluginRow = find.text('插件');
      final pluginCard =
          find.ancestor(of: pluginRow, matching: find.byType(Card)).first;
      final cardLeft = tester.getTopLeft(pluginCard).dx;
      expect(tester.getTopLeft(deviceBar).dx, cardLeft);
      expect(tester.getTopRight(deviceBar).dx,
          tester.getTopRight(pluginCard).dx);
      expect(tester.getTopLeft(find.text('全局').first).dx, cardLeft);
      expect(tester.getTopLeft(find.text('输出风格')).dx,
          tester.getTopLeft(pluginRow).dx);
    });

    testWidgets(
        'project picker lists only extensionProjects and switches '
        'the project rows and the plugin list without reloading styles',
        (tester) async {
      _tall(tester);
      final host = await _host(projects: const [_projectA, _projectB]);
      addTearDown(host.dispose);

      await tester.pumpWidget(
          wrap(ExtensionPanelsPage(host: host, deviceLabel: 'Desk')));
      await tester.pumpAndSettle();
      expect(find.text('ZLinker'), findsOneWidget);
      expect(find.byIcon(ZSymbols.check), findsNothing);

      await tester.tap(find.text('ZLinker'));
      await tester.pumpAndSettle();

      expect(find.text('选择项目 · Desk'), findsOneWidget);
      expect(find.text('ZLinker'), findsNWidgets(2),
          reason: 'page project bar + picker row');
      expect(find.text('Other'), findsOneWidget);
      expect(find.byIcon(ZSymbols.check), findsOneWidget);

      await tester.tap(find.text('Other'));
      await tester.pumpAndSettle();

      expect(find.text('1 个 · 1 已连接 · 0 待信任'), findsOneWidget);
      expect(find.text('3 个 · 2 已启用'), findsOneWidget);
      expect(host.desktop.countOf(Channels.pluginManagement), 2,
          reason: 'switching projects reloads the plugin list for the project');
      expect(host.desktop.countOf(Channels.outputStyle), 1,
          reason: 'switching projects does not reload the global style row');
      expect(host.desktop.countOf(Channels.mcpSync), 2);
      expect(host.desktop.countOf(Channels.skills), 2);
      expect(host.desktop.countOf(Channels.subagents), 2,
          reason: 'switching projects reloads the subagent list too');
      final lastSubagents = host.desktop.calls
          .lastWhere((call) => call.$1 == Channels.subagents);
      expect((lastSubagents.$3.single as Map)['workspacePath'], '/repo/other');
      final lastMcp =
          host.desktop.calls.lastWhere((call) => call.$1 == Channels.mcpSync);
      expect((lastMcp.$3.single as Map)['workspacePath'], '/repo/other');
      final lastPlugins = host.desktop.calls
          .lastWhere((call) => call.$1 == Channels.pluginManagement);
      expect((lastPlugins.$3.single as Map)['workspacePath'], '/repo/other');

      await tester.tap(find.text('Other'));
      await tester.pumpAndSettle();
      expect(find.byIcon(ZSymbols.check), findsOneWidget);
      await tester.tap(find.text('ZLinker'));
      await tester.pumpAndSettle();
    });

    testWidgets(
        'no projects keeps the global section and disables the '
        'project rows', (tester) async {
      _tall(tester);
      final host = await _host(projects: const [], scope: const {
        'workspacePath': '/repo',
      });
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();

      expect(find.text('暂无项目'), findsOneWidget);
      expect(find.text('当前设备没有可用的项目级扩展'), findsOneWidget);
      expect(find.text('3 个 · 2 已启用'), findsOneWidget);
      expect(find.text('当前 Default · 2 个可选'), findsOneWidget);
      expect(host.desktop.countOf(Channels.mcpSync), 0);
      expect(host.desktop.countOf(Channels.skills), 0);
      expect(host.desktop.countOf(Channels.subagents), 0);
      expect(host.desktop.countOf(Channels.hooks), 0);
      expect(host.desktop.countOf(Channels.pluginManagement), 1);
      final pluginCall = host.desktop.calls
          .firstWhere((call) => call.$1 == Channels.pluginManagement);
      expect((pluginCall.$3.single as Map)['workspacePath'], '/repo');
    });

    testWidgets('without any workspace scope the plugin row is neutral',
        (tester) async {
      _tall(tester);
      final host = await _host(projects: const [], scope: null);
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();

      expect(find.text('暂无工作区上下文'), findsOneWidget);
      expect(find.text('当前 Default · 2 个可选'), findsOneWidget);
      expect(host.desktop.countOf(Channels.pluginManagement), 0);
      expect(host.desktop.countOf(Channels.outputStyle), 1);
    });

    testWidgets('per-row failure and unsupported states stay independent',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);
      host.desktop.handlers[Channels.mcpSync] = (method, args) =>
          throw ChannelRpcError('expected string, received undefined', null);
      host.desktop.handlers[Channels.skills] = (method, args) =>
          throw ChannelRpcError('Method not found: list', null);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();

      expect(find.text('无法读取'), findsOneWidget);
      expect(find.text('当前桌面不支持此扩展分类'), findsOneWidget);
      expect(find.text('3 个 · 2 已启用'), findsOneWidget);
      expect(find.text('3 个 · 2 已启用 · 1 待信任'), findsOneWidget);
    });

    testWidgets('the plugin row opens the real page and reloads counts',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();
      expect(host.desktop.countOf(Channels.pluginManagement), 1);

      await tester.tap(find.text('插件'));
      await tester.pumpAndSettle();

      expect(find.byType(ExtensionPluginsPage), findsOneWidget);
      expect(find.text('已安装'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('插件'),
        ),
        findsOneWidget,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(host.desktop.countOf(Channels.pluginManagement), 3,
          reason: 'overview + subpage + overview reload');
    });

    testWidgets('the style row opens the real page and reloads counts',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();
      expect(host.desktop.countOf(Channels.outputStyle), 1);

      await tester.tap(find.text('输出风格'));
      await tester.pumpAndSettle();

      expect(find.byType(ExtensionStylesPage), findsOneWidget);
      expect(find.text('可选风格'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('输出风格'),
        ),
        findsOneWidget,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(host.desktop.countOf(Channels.outputStyle), 3,
          reason: 'overview + subpage + overview reload');
    });

    testWidgets('the MCP row opens the real page and reloads counts',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();
      expect(host.desktop.countOf(Channels.mcpSync), 1);

      await tester.tap(find.text('MCP 服务器'));
      await tester.pumpAndSettle();

      expect(find.byType(ExtensionMcpPage), findsOneWidget);
      expect(find.text('2 个 · 1 已连接 · 1 待信任'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('MCP 服务器'),
        ),
        findsOneWidget,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(host.desktop.countOf(Channels.mcpSync), 3,
          reason: 'overview + subpage + overview reload');
    });

    testWidgets('the skills row opens the real page and reloads counts',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();
      expect(host.desktop.countOf(Channels.skills), 1);

      await tester.tap(find.text('技能'));
      await tester.pumpAndSettle();

      expect(find.byType(ExtensionSkillsPage), findsOneWidget);
      expect(find.text('项目技能'), findsOneWidget);
      expect(find.text('用户技能'), findsOneWidget);
      expect(find.text('插件技能'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('技能'),
        ),
        findsOneWidget,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(host.desktop.countOf(Channels.skills), 3,
          reason: 'overview + subpage + overview reload');
    });

    testWidgets('the hooks row opens the real page and reloads counts',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();
      expect(host.desktop.countOf(Channels.hooks), 1);

      await tester.tap(find.text('Hooks'));
      await tester.pumpAndSettle();

      expect(find.byType(ExtensionHooksPage), findsOneWidget);
      expect(find.text('项目 Hooks'), findsOneWidget);
      expect(find.text('用户 Hooks'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Hooks'),
        ),
        findsOneWidget,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(host.desktop.countOf(Channels.hooks), 3,
          reason: 'overview + subpage + overview reload');
    });

    testWidgets('the subagents row opens the real page and reloads counts',
        (tester) async {
      _tall(tester);
      final host = await _host();
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();
      expect(host.desktop.countOf(Channels.subagents), 1);
      expect(find.text('4 个子智能体 · 3 个已启用'), findsOneWidget);

      await tester.tap(find.text('子智能体'));
      await tester.pumpAndSettle();

      expect(find.byType(ExtensionSubagentsPage), findsOneWidget);
      expect(find.text('已安装'), findsOneWidget);
      expect(find.text('工作区'), findsOneWidget);
      expect(find.text('插件子智能体'), findsOneWidget);
      expect(find.text('内置子智能体'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('子智能体'),
        ),
        findsOneWidget,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(host.desktop.countOf(Channels.subagents), 3,
          reason: 'overview + subpage + overview reload');
    });

    testWidgets('the subagents row summary follows loading and failure',
        (tester) async {
      _tall(tester);
      final desktop = FakeDesktop();
      _installDefaultHandlers(desktop);
      final read = Completer<dynamic>();
      desktop.handlers[Channels.subagents] = (_, __) => read.future;
      final host = FakeHost(desktop: desktop, projects: const [_projectA]);
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pump();
      await tester.pump();
      expect(
        tester
            .widget<ZSettingsRow>(
              find.widgetWithText(ZSettingsRow, '子智能体'),
            )
            .subtitle,
        '加载中…',
      );

      read.completeError(ChannelRpcError('timeout', null));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ZSettingsRow>(
              find.widgetWithText(ZSettingsRow, '子智能体'),
            )
            .subtitle,
        '无法读取',
      );
    });

    testWidgets('the subagents row summary reads unsupported on a missing '
        'method', (tester) async {
      _tall(tester);
      final desktop = FakeDesktop();
      _installDefaultHandlers(desktop);
      desktop.handlers[Channels.subagents] =
          (_, __) => throw ChannelRpcError('Method not found: list', null);
      final host = FakeHost(desktop: desktop, projects: const [_projectA]);
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<ZSettingsRow>(
              find.widgetWithText(ZSettingsRow, '子智能体'),
            )
            .subtitle,
        '当前桌面不支持此扩展分类',
      );
    });

    testWidgets('renders the English copy and project picker', (tester) async {
      _tall(tester);
      final host = await _host(projects: const [_projectA, _projectB]);
      addTearDown(host.dispose);

      await tester.pumpWidget(
        wrap(ExtensionPanelsPage(host: host), locale: 'en-US'),
      );
      await tester.pumpAndSettle();

      expect(find.text('Extensions'), findsOneWidget);
      expect(find.text('Global'), findsNWidgets(3));
      expect(find.text('Project'), findsNWidgets(2));
      expect(find.text('Project + user'), findsNWidgets(3));
      expect(find.text('Plugins'), findsOneWidget);
      expect(find.text('Output styles'), findsOneWidget);
      expect(find.text('MCP servers'), findsOneWidget);
      expect(find.text('Skills'), findsOneWidget);
      expect(find.text('Subagents'), findsOneWidget);
      expect(find.text('Hooks'), findsOneWidget);
      expect(find.text('3 · 2 enabled'), findsOneWidget);
      expect(find.text('Current Default · 2 available'), findsOneWidget);
      expect(find.text('2 · 1 connected · 1 pending trust'), findsOneWidget);
      expect(find.text('3 · 2 enabled · 1 user'), findsOneWidget);
      expect(find.text('4 subagents · 3 enabled'), findsOneWidget);
      expect(find.text('3 · 2 enabled · 1 pending trust'), findsOneWidget);

      await tester.tap(find.text('ZLinker'));
      await tester.pumpAndSettle();
      expect(find.text('Select project · Current device'), findsOneWidget);
      expect(
        find.textContaining('Switching projects only affects'),
        findsOneWidget,
      );
      expect(find.textContaining('the desktop current task stay unchanged'),
          findsOneWidget);
      expect(
        find.textContaining('a project-level plugin override still wins'),
        findsOneWidget,
      );
    });
    testWidgets('rows keep the loading copy until every read answers',
        (tester) async {
      _tall(tester);
      final desktop = FakeDesktop();
      final mcp = Completer<dynamic>();
      final plugins = Completer<dynamic>();
      final skills = Completer<dynamic>();
      final subagents = Completer<dynamic>();
      final hooks = Completer<dynamic>();
      final styles = Completer<dynamic>();
      desktop.handlers[Channels.mcpSync] = (_, __) => mcp.future;
      desktop.handlers[Channels.pluginManagement] = (_, __) => plugins.future;
      desktop.handlers[Channels.skills] = (_, __) => skills.future;
      desktop.handlers[Channels.subagents] = (_, __) => subagents.future;
      desktop.handlers[Channels.hooks] = (_, __) => hooks.future;
      desktop.handlers[Channels.outputStyle] = (_, __) => styles.future;
      final host = FakeHost(desktop: desktop, projects: const [_projectA]);
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pump();
      await tester.pump();

      expect(find.text('加载中…'), findsNWidgets(6));

      mcp.complete(_mcpStatuses('/repo/app'));
      plugins.complete({
        'plugins': [
          {'id': 'p1', 'enabled': true},
          {'id': 'p2', 'enabled': false},
        ],
      });
      skills.complete({
        'skills': [
          {'id': 's1', 'scope': 'workspace', 'enabled': true},
        ],
      });
      subagents.complete({
        'agents': [
          {'id': 'u1', 'name': 'code-reviewer', 'scope': 'user', 'enabled': true},
        ],
      });
      hooks.complete(_hooksPayload());
      styles.complete({
        'styles': [
          {'id': 'default', 'name': 'Default', 'enabled': true},
        ],
      });
      await tester.pumpAndSettle();

      expect(find.text('加载中…'), findsNothing);
      expect(find.text('2 个 · 1 已启用'), findsOneWidget);
      expect(find.text('1 个子智能体 · 1 个已启用'), findsOneWidget);
    });

    testWidgets('late answers from the previous project are discarded',
        (tester) async {
      _tall(tester);
      final desktop = FakeDesktop();
      _installDefaultHandlers(desktop);
      final firstMcp = Completer<dynamic>();
      final firstPlugins = Completer<dynamic>();
      desktop.handlers[Channels.mcpSync] = (method, args) {
        final workspace = (args.single as Map)['workspacePath'];
        if (workspace == '/repo/app') return firstMcp.future;
        return _mcpStatuses(workspace as String);
      };
      desktop.handlers[Channels.pluginManagement] = (method, args) {
        final workspace = (args.single as Map)['workspacePath'];
        if (workspace == '/repo/app') return firstPlugins.future;
        return {
          'plugins': [
            {'id': 'other', 'enabled': false},
          ],
        };
      };
      final host = FakeHost(
        desktop: desktop,
        projects: const [_projectA, _projectB],
      );
      addTearDown(host.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(host: host)));
      await tester.pump();

      await tester.tap(find.text('ZLinker'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Other'));
      await tester.pumpAndSettle();

      expect(find.text('1 个 · 1 已连接 · 0 待信任'), findsOneWidget);
      expect(find.text('1 个 · 0 已启用'), findsOneWidget);

      firstMcp.complete(_mcpStatuses('/repo/app'));
      firstPlugins.complete({
        'plugins': [
          {'id': 'a', 'enabled': true},
          {'id': 'b', 'enabled': true},
          {'id': 'c', 'enabled': true},
          {'id': 'd', 'enabled': true},
        ],
      });
      await tester.pumpAndSettle();

      expect(find.text('1 个 · 1 已连接 · 0 待信任'), findsOneWidget);
      expect(find.text('2 个 · 1 已连接 · 1 待信任'), findsNothing);
      expect(find.text('1 个 · 0 已启用'), findsOneWidget);
      expect(find.text('4 个 · 4 已启用'), findsNothing);
    });
  });

  group('entry migration', () {
    testWidgets('settings no longer carries the extension entry',
        (tester) async {
      _tall(tester);
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      await tester.pumpWidget(wrap(SettingsPage(
        store: store,
        theme: ThemeController(),
        ui: UiSettings(),
        keepalive: KeepAliveController(),
      )));
      await tester.pumpAndSettle();

      expect(find.text('远程扩展'), findsNothing);
      expect(find.text('扩展管理'), findsNothing);
    });

    testWidgets('device menu opens the panels page when a session exists',
        (tester) async {
      _phone(tester);
      final (store, device) = await _setupDevice();
      final desktop = FakeDesktop();
      _installDefaultHandlers(desktop);
      final session = FakeDeviceSession(
        deviceId: device.id,
        params: device.params!,
        workspaces: const [_projectA],
        channelHandler: (channel, method, args) async {
          final handler = desktop.handlers[channel];
          if (handler == null) return null;
          return handler(method, args);
        },
      );
      addTearDown(session.dispose);
      final hub = DeviceSessionHub(nativeListEnabled: () => false);
      addTearDown(hub.dispose);

      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: hub,
        device: device,
        sessionOverride: session,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byType(PopupMenuButton<String>).first);
      await tester.pumpAndSettle();
      final item = tester.widget<PopupMenuItem<String>>(find.ancestor(
        of: find.text('扩展管理'),
        matching: find.byType(PopupMenuItem<String>),
      ));
      expect(item.enabled, isTrue);

      await tester.tap(find.text('扩展管理'));
      await tester.pumpAndSettle();
      expect(find.byType(ExtensionPanelsPage), findsOneWidget);
    });

    testWidgets('device menu item is disabled without a session',
        (tester) async {
      _phone(tester);
      final (store, device) = await _setupDevice();
      final hub = DeviceSessionHub(nativeListEnabled: () => false);
      addTearDown(hub.dispose);

      await tester.pumpWidget(wrap(TaskListPage(
        store: store,
        hub: hub,
        device: device,
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byType(PopupMenuButton<String>).first);
      await tester.pumpAndSettle();
      final item = tester.widget<PopupMenuItem<String>>(find.ancestor(
        of: find.text('扩展管理'),
        matching: find.byType(PopupMenuItem<String>),
      ));
      expect(item.enabled, isFalse);
    });
  });
}
