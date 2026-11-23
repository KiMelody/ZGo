import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/extension_catalog.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/ui/extension_panels_page.dart';
import 'package:zgo/ui/settings_page.dart';
import 'package:zgo/ui/widgets/dropdown_field.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/notifications/keepalive_controller.dart';
import 'package:zgo/protocol/connection_params.dart';

import '../helpers/fake_device_session.dart';

/// Fake extension host: a connected session whose port answers from
/// programmable tables. Implements [Listenable] so a test can flip
/// `sessionReady` / `extensionScope` and watch the page react.
class FakeExtensionHost extends ChangeNotifier implements ExtensionCatalogHost {
  DeviceStatus status = DeviceStatus.connected;
  bool kicked = false;
  String? error;

  Map<String, dynamic>? scope = const {'workspacePath': '/repo'};

  /// Per-channel answers; an entry may also throw to model a read failure.
  final Map<String, dynamic Function(String method, List<Object?> args)>
      handlers = {};

  /// Every (channel, method, args) triple in call order.
  final List<(String, String, List<Object?>)> calls = [];

  @override
  Map<String, dynamic>? get extensionScope => scope;

  @override
  bool get sessionReady =>
      status == DeviceStatus.connected && !kicked && error == null;

  @override
  late final ExtensionCatalogPort extensionCatalogPort =
      ExtensionCatalogPort(_call);

  Future<dynamic> _call(
      String channel, String method, List<Object?> args) async {
    calls.add((channel, method, args));
    final handler = handlers[channel];
    if (handler == null) throw StateError('unexpected $channel.$method');
    return handler(method, args);
  }

  void flip({Map<String, dynamic>? newScope, bool? ready}) {
    if (newScope != null) scope = newScope;
    if (ready != null) {
      status = ready ? DeviceStatus.connected : DeviceStatus.disconnected;
    }
    notifyListeners();
  }
}

const Map<String, dynamic Function(String, List<Object?>)> _emptyHandlers = {
  Channels.mcpSync: _mcpEmpty,
  Channels.pluginManagement: _pluginsEmpty,
  Channels.memory: _memoriesEmpty,
  Channels.hooks: _hooksEmpty,
  Channels.outputStyle: _stylesEmpty,
};

dynamic _mcpEmpty(String method, List<Object?> args) =>
    <String, dynamic>{'statuses': <String, dynamic>{}};
dynamic _pluginsEmpty(String method, List<Object?> args) => <String, dynamic>{
      'plugins': <Object>[],
      'diagnostics': <Object>[],
    };
dynamic _memoriesEmpty(String method, List<Object?> args) => <Object>[];
dynamic _hooksEmpty(String method, List<Object?> args) =>
    <String, dynamic>{'hooks': <Object>[]};
dynamic _stylesEmpty(String method, List<Object?> args) =>
    <String, dynamic>{'styles': <Object>[]};

Widget wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => UiSettingsProvider(
        settings: UiSettings()..locale = locale,
        child: child!,
      ),
      home: child,
    );

/// Tall viewport: the five sections stack well past the default 600px and
/// these tests assert content, not scrolling.
void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Future<DeviceStore> _store() async {
  SharedPreferences.setMockInitialValues({});
  final store = DeviceStore();
  await store.addUrl(
      'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=1&mid=m&deviceName=Desk');
  return store;
}

Future<FakeExtensionHost> _host() async {
  final host = FakeExtensionHost();
  host.handlers.addAll(_emptyHandlers);
  return host;
}

Widget page(DeviceStore store, FakeExtensionHost host,
        {String locale = 'zh-CN'}) =>
    wrap(
      ExtensionPanelsPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
        host: host,
      ),
      locale: locale,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('sections', () {
    testWidgets('renders all five sections with their rows', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.mcpSync] = (method, args) => {
            'statuses': {
              'codegraph': {
                'status': 'connected',
                'transport': 'stdio',
                'toolCount': 7,
              },
              'calc': {'status': 'failed', 'error': 'boom'},
            },
          };
      host.handlers[Channels.pluginManagement] = (method, args) => {
            'plugins': [
              {
                'id': 'p1',
                'name': 'Anet',
                'version': '1.2.0',
                'enabled': true,
                'enabledSource': 'user',
              },
              {'id': 'p2', 'name': 'Plain', 'enabled': false},
            ],
            'diagnostics': <Object>[],
          };
      host.handlers[Channels.memory] = (method, args) => [
            {
              'id': 'm1',
              'label': 'Repo memory',
              'files': [
                {'name': 'notes.md', 'path': '/repo/notes.md'},
                {'name': 'todo.md', 'path': '/repo/todo.md'},
              ],
            },
            {'id': 'm2', 'label': 'Empty memory', 'files': <Object>[]},
          ];
      host.handlers[Channels.hooks] = (method, args) => {
            'hooks': [
              {
                'id': 'h1',
                'event': 'PreToolUse',
                'command': 'echo hi',
                'enabled': true,
              },
            ],
            'hooksEnabled': false,
          };
      host.handlers[Channels.outputStyle] = (method, args) => {
            'styles': [
              {
                'id': 's1',
                'name': 'Concise',
                'description': 'short',
                'enabled': true,
                'isBuiltIn': true,
              },
            ],
          };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      expect(find.text('MCP 服务器'), findsOneWidget);
      expect(find.text('插件'), findsOneWidget);
      expect(find.text('项目记忆'), findsOneWidget);
      expect(find.text('Hooks'), findsOneWidget);
      expect(find.text('输出风格'), findsOneWidget);

      // MCP row: name + translated status + caption.
      expect(find.text('codegraph'), findsOneWidget);
      expect(find.text('已连接'), findsOneWidget);
      expect(find.textContaining('stdio'), findsOneWidget);
      expect(find.textContaining('7 个工具'), findsOneWidget);
      expect(find.text('失败'), findsOneWidget);
      expect(find.textContaining('boom'), findsOneWidget);

      // Plugin row: version + source tri-state.
      expect(find.text('Anet'), findsOneWidget);
      expect(find.textContaining('1.2.0'), findsOneWidget);
      expect(find.textContaining('用户级'), findsOneWidget);
      expect(find.textContaining('默认'), findsOneWidget);
      expect(find.byType(Switch), findsNWidgets(2));

      // Memory: group labels + file names; empty group renders the row alone.
      expect(find.text('Repo memory'), findsOneWidget);
      expect(find.text('notes.md'), findsOneWidget);
      expect(find.text('todo.md'), findsOneWidget);
      expect(find.text('Empty memory'), findsOneWidget);

      // Hooks: global switch note + row, no Switch.
      expect(find.text('Hooks 已关闭'), findsOneWidget);
      expect(find.text('PreToolUse'), findsOneWidget);
      expect(find.textContaining('echo hi'), findsOneWidget);

      // Output style: name + built-in marker + state.
      expect(find.text('Concise'), findsOneWidget);
      expect(find.textContaining('内置'), findsOneWidget);
    });

    testWidgets('unknown MCP status and plugin source fall back to the '
        'unknown copy', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.mcpSync] = (method, args) => {
            'statuses': {
              'weird': {'status': 'quarantined', 'transport': 'sse'},
            },
          };
      host.handlers[Channels.pluginManagement] = (method, args) => {
            'plugins': [
              {
                'id': 'p1',
                'name': 'Odd',
                'enabled': false,
                'enabledSource': 'marketplace',
              },
              {
                'id': 'p2',
                'name': 'Scoped',
                'enabled': true,
                'enabledSource': 'workspace',
              },
            ],
            'diagnostics': <Object>[],
          };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      expect(find.text('未知'), findsOneWidget);
      // The raw status token stays in the caption, never as the badge.
      expect(find.textContaining('quarantined'), findsOneWidget);
      expect(find.textContaining('未知来源'), findsOneWidget);
      expect(find.textContaining('工作区级'), findsOneWidget);
    });

    testWidgets('hooks and output styles render no Switch and no edit entry',
        (tester) async {
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.hooks] = (method, args) => {
            'hooks': [
              {'id': 'h1', 'event': 'PreToolUse', 'command': 'x', 'enabled': true},
              {'id': 'h2', 'event': 'Stop', 'command': 'y', 'enabled': false},
            ],
            'hooksEnabled': true,
          };
      host.handlers[Channels.outputStyle] = (method, args) => {
            'styles': [
              {'id': 's1', 'name': 'A', 'enabled': true, 'isBuiltIn': false},
              {'id': 's2', 'name': 'B', 'enabled': false, 'isBuiltIn': true},
            ],
          };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      expect(find.byType(Switch), findsNothing);
      expect(find.byIcon(ZSymbols.edit), findsNothing);
      // Per-channel filtering: hooks only ever probes loadHooks, output-style
      // only listStyles, and the whole round carries no write method.
      final hookMethods =
          host.calls.where((c) => c.$1 == Channels.hooks).map((c) => c.$2);
      final styleMethods = host.calls
          .where((c) => c.$1 == Channels.outputStyle)
          .map((c) => c.$2);
      expect(hookMethods.toSet(), {'loadHooks'});
      expect(styleMethods.toSet(), {'listStyles'});
      expect(
        host.calls.map((c) => c.$2),
        isNot(contains(anyOf('setPluginEnabled', 'saveHooks', 'setHookEnabled',
            'setOutputStyle'))),
      );
    });
  });

  group('empty states', () {
    testWidgets('a not-ready session shows the device-not-connected copy',
        (tester) async {
      final store = await _store();
      final host = await _host()..status = DeviceStatus.disconnected;
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      expect(find.text('设备未连接'), findsOneWidget);
      expect(find.text('连接到桌面后即可查看扩展信息'), findsOneWidget);
      expect(find.text('MCP 服务器'), findsNothing);
      expect(host.calls, isEmpty);
    });

    testWidgets('a ready session without an active workspace shows the '
        'no-workspace copy', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host()..scope = null;
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      expect(find.text('暂无活跃工作区'), findsOneWidget);
      expect(find.text('工作区就绪后会自动加载扩展信息'), findsOneWidget);
      expect(find.text('设备未连接'), findsNothing);
      expect(host.calls, isEmpty);
    });

    testWidgets('a null host is the same as a not-ready session',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      await store.addUrl(
          'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=1&mid=m&deviceName=Desk');
      await tester.pumpWidget(wrap(ExtensionPanelsPage(
        store: store,
        hub: DeviceSessionHub(nativeListEnabled: () => false),
      )));
      await tester.pumpAndSettle();

      expect(find.text('设备未连接'), findsOneWidget);
    });

    testWidgets('a state flip out of the empty state auto-loads all five '
        'domains', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host()
        ..status = DeviceStatus.disconnected
        ..scope = null;
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();
      expect(find.text('设备未连接'), findsOneWidget);
      expect(host.calls, isEmpty);

      // Session becomes ready and a workspace appears in one notification —
      // no manual retry.
      host.status = DeviceStatus.connected;
      host.scope = const {'workspacePath': '/repo'};
      host.notifyListeners();
      await tester.pumpAndSettle();

      expect(find.text('设备未连接'), findsNothing);
      expect(find.text('MCP 服务器'), findsOneWidget);
      expect(
        host.calls.map((c) => c.$1).toSet(),
        {
          Channels.mcpSync,
          Channels.pluginManagement,
          Channels.memory,
          Channels.hooks,
          Channels.outputStyle,
        },
      );
    });

    testWidgets('a workspace appearing while connected triggers the loads',
        (tester) async {
      final store = await _store();
      final host = await _host()..scope = null;
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();
      expect(find.text('暂无活跃工作区'), findsOneWidget);

      host.flip(newScope: const {'workspacePath': '/repo'});
      await tester.pumpAndSettle();

      expect(find.text('暂无活跃工作区'), findsNothing);
      expect(host.calls, isNotEmpty);
    });
  });

  group('per-section degradation', () {
    testWidgets('a failing read shows that section empty state + retry, '
        'leaving the others intact', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      var failMcp = true;
      host.handlers[Channels.mcpSync] = (method, args) {
        if (failMcp) throw StateError('nope');
        return {
          'statuses': {
            'codegraph': {'status': 'connected'},
          },
        };
      };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      // Every empty section shares the neutral copy; the MCP retry is the
      // first one on the page.
      expect(find.text('暂无数据'), findsWidgets);
      expect(find.text('插件'), findsOneWidget);
      expect(find.text('项目记忆'), findsOneWidget);

      failMcp = false;
      await tester.tap(find.text('重试').first);
      await tester.pumpAndSettle();

      expect(find.text('codegraph'), findsOneWidget);
    });
  });

  group('plugin pending', () {
    testWidgets('a pending toggle blocks re-entry until the answer lands',
        (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      final completer = Completer<dynamic>();
      host.handlers[Channels.pluginManagement] = (method, args) {
        if (method == 'listPlugins') {
          return {
            'plugins': [
              {'id': 'p1', 'name': 'Anet', 'enabled': false},
            ],
            'diagnostics': <Object>[],
          };
        }
        return completer.future;
      };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(Switch));
      await tester.pump();

      // In flight: the row's Switch is disabled and the value has not moved
      // (no optimistic flip).
      expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
      expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);

      completer.complete({'enabled': true});
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      expect(
        host.calls.where((c) => c.$2 == 'setPluginEnabled'),
        hasLength(1),
        reason: 'the pending state must swallow duplicate taps',
      );
    });
  });

  group('read-only rows', () {
    testWidgets('an omitted hooksEnabled hides the header note', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.hooks] = (method, args) => {
            'hooks': [
              {'id': 'h1', 'event': 'Stop', 'command': 'x', 'enabled': true},
            ],
          };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      expect(find.text('Hooks 已开启'), findsNothing);
      expect(find.text('Hooks 已关闭'), findsNothing);
      expect(find.text('Stop'), findsOneWidget);
    });

    testWidgets('the six MCP statuses all map to localized copy',
        (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.mcpSync] = (method, args) => {
            'statuses': {
              for (final status in const [
                'connecting',
                'connected',
                'disabled',
                'disconnected',
                'failed',
                'untrusted',
              ])
                status: {'status': status},
            },
          };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      for (final copy in const ['连接中', '已连接', '已停用', '未连接', '失败', '未信任']) {
        expect(find.text(copy), findsOneWidget, reason: 'missing $copy');
      }
    });

    testWidgets('a memory directory with no files renders the group row only',
        (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.memory] = (method, args) => [
            {'id': 'm1', 'label': 'Empty memory', 'files': <Object>[]},
          ];
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      expect(find.text('Empty memory'), findsOneWidget);
      // No file-count caption when there is nothing to count.
      expect(find.textContaining('个文件'), findsNothing);
    });
  });

  group('plugin toggle', () {
    testWidgets('pending → response backfill keeps the answered value',
        (tester) async {
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.pluginManagement] = (method, args) {
        if (method == 'listPlugins') {
          return {
            'plugins': [
              {'id': 'p1', 'name': 'Anet', 'enabled': false},
            ],
            'diagnostics': <Object>[],
          };
        }
        return {'plugin': {'id': 'p1', 'name': 'Anet', 'enabled': true},
          'enabled': true};
      };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();

      final toggle =
          host.calls.lastWhere((c) => c.$2 == 'setPluginEnabled');
      expect(toggle.$1, Channels.pluginManagement);
      final payload = toggle.$3.single as Map;
      expect(payload['pluginId'], 'p1');
      expect(payload['enabled'], isTrue);
      expect(payload['scope'], 'workspace');
      expect(payload['workspacePath'], '/repo');
      expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
    });

    testWidgets('a response without `enabled` falls back to the submitted '
        'value', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.pluginManagement] = (method, args) {
        if (method == 'listPlugins') {
          return {
            'plugins': [
              {'id': 'p1', 'name': 'Anet', 'enabled': true},
            ],
            'diagnostics': <Object>[],
          };
        }
        return <String, dynamic>{};
      };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a failed toggle keeps the original value and shows a '
        'SnackBar', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.pluginManagement] = (method, args) {
        if (method == 'listPlugins') {
          return {
            'plugins': [
              {'id': 'p1', 'name': 'Anet', 'enabled': true},
            ],
            'diagnostics': <Object>[],
          };
        }
        throw StateError('refused');
      };
      await tester.pumpWidget(page(store, host));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('Anet'), findsWidgets);
    });
  });

  group('device selection', () {
    testWidgets('defaults to the first resolvable device and hides devices '
        'without a parseable link', (tester) async {
      _tall(tester);
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      await store.addUrl('not-a-url', label: 'Broken');
      final first = await store.addUrl(
          'https://zcode.z.ai/remote/v4?sid=a&hash=h&t=1&mid=m&name=Alpha',
          label: 'Alpha');
      await store.addUrl(
          'https://zcode.z.ai/remote/v4?sid=b&hash=h&t=1&mid=m&name=Beta',
          label: 'Beta');
      final hub = DeviceSessionHub(nativeListEnabled: () => false);
      final alpha = FakeDeviceSession(
        deviceId: first.id,
        params: RemoteConnectionParams.parse(first.url)!,
        workspaces: const [
          {'workspacePath': '/alpha', 'workspaceIdentity': 'alpha-id'},
        ],
        channelHandler: (channel, method, args) async => switch (channel) {
          Channels.mcpSync => {
              'statuses': {
                'alpha-server': {'status': 'connected'},
              },
            },
          _ => _emptyHandlers[channel]!(method, args),
        },
      );
      hub.installForTesting(alpha);
      addTearDown(hub.dispose);
      addTearDown(alpha.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(store: store, hub: hub)));
      await tester.pumpAndSettle();

      expect(find.text('Alpha'), findsOneWidget);
      expect(find.text('Beta'), findsNothing);
      expect(find.text('alpha-server'), findsOneWidget);
    });

    testWidgets('switching the dropdown re-routes the reads to the other '
        'session', (tester) async {
      _tall(tester);
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      final a = await store.addUrl(
          'https://zcode.z.ai/remote/v4?sid=a&hash=h&t=1&mid=m&name=Alpha',
          label: 'Alpha');
      final b = await store.addUrl(
          'https://zcode.z.ai/remote/v4?sid=b&hash=h&t=1&mid=m&name=Beta',
          label: 'Beta');
      final hub = DeviceSessionHub(nativeListEnabled: () => false);
      FakeDeviceSession sessionFor(
          Device device, String workspace, String server) {
        return FakeDeviceSession(
          deviceId: device.id,
          params: RemoteConnectionParams.parse(device.url)!,
          workspaces: [
            {
              'workspacePath': workspace,
              'workspaceIdentity': '$workspace-id',
            },
          ],
          channelHandler: (channel, method, args) async => switch (channel) {
            Channels.mcpSync => {
                'statuses': {
                  server: {'status': 'connected'},
                },
              },
            _ => _emptyHandlers[channel]!(method, args),
          },
        );
      }

      final alpha = sessionFor(a, '/alpha', 'alpha-server');
      final beta = sessionFor(b, '/beta', 'beta-server');
      hub.installForTesting(alpha);
      hub.installForTesting(beta);
      addTearDown(hub.dispose);
      addTearDown(alpha.dispose);
      addTearDown(beta.dispose);

      await tester.pumpWidget(wrap(ExtensionPanelsPage(store: store, hub: hub)));
      await tester.pumpAndSettle();
      expect(find.text('alpha-server'), findsOneWidget);
      expect(find.text('beta-server'), findsNothing);

      await tester.tap(find.byType(DropdownField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Beta').last);
      await tester.pumpAndSettle();

      expect(find.text('beta-server'), findsOneWidget);
      expect(find.text('alpha-server'), findsNothing);
      // The routed session received the five reads; the other one did not
      // grow a second round.
      expect(
        beta.channelCalls.map((c) => c.$1).toSet(),
        {
          Channels.mcpSync,
          Channels.pluginManagement,
          Channels.memory,
          Channels.hooks,
          Channels.outputStyle,
        },
      );
      expect(
        alpha.channelCalls.where((c) => c.$1 == Channels.mcpSync).length,
        1,
        reason: 'one initial round only — the switch goes to the other session',
      );
    });
  });

  group('settings entry', () {
    Future<void> pumpSettings(WidgetTester tester, {bool withHub = true}) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings();
      final hub = DeviceSessionHub(nativeListEnabled: () => false);
      addTearDown(hub.dispose);
      await tester.pumpWidget(wrap(SettingsPage(
        store: store,
        theme: theme,
        ui: ui,
        keepalive: KeepAliveController(),
        hub: withHub ? hub : null,
      )));
      await tester.pumpAndSettle();
    }

    testWidgets('hides the extension entry without a hub', (tester) async {
      _tall(tester);
      await pumpSettings(tester, withHub: false);
      expect(find.text('远程扩展'), findsNothing);
    });

    testWidgets('shows the entry with a hub and opens the panels page',
        (tester) async {
      _tall(tester);
      await pumpSettings(tester);
      expect(find.text('远程扩展'), findsWidgets);

      await tester.tap(find.widgetWithText(ListTile, '远程扩展'));
      await tester.pumpAndSettle();

      expect(find.byType(ExtensionPanelsPage), findsOneWidget);
      // No devices stored: the page's own "add a device first" copy.
      expect(find.text('请先添加可用设备'), findsOneWidget);
    });
  });

  group('en copy', () {
    testWidgets('renders the English strings, not the raw keys',
        (tester) async {
      final store = await _store();
      final host = await _host()..status = DeviceStatus.disconnected;
      await tester.pumpWidget(page(store, host, locale: 'en-US'));
      await tester.pumpAndSettle();

      expect(find.text('Remote extensions'), findsOneWidget);
      expect(find.text('Device not connected'), findsOneWidget);
      expect(find.text('Connect to the desktop to view extension details'),
          findsOneWidget);
      expect(find.text('settings.extensions.notConnected'), findsNothing);
    });

    testWidgets('section headers and row copy are English', (tester) async {
      _tall(tester);
      final store = await _store();
      final host = await _host();
      host.handlers[Channels.mcpSync] = (method, args) => {
            'statuses': {
              'codegraph': {'status': 'connected', 'toolCount': 2},
            },
          };
      host.handlers[Channels.outputStyle] = (method, args) => {
            'styles': [
              {'id': 's1', 'name': 'Concise', 'enabled': true,
                'isBuiltIn': true},
            ],
          };
      await tester.pumpWidget(page(store, host, locale: 'en-US'));
      await tester.pumpAndSettle();

      expect(find.text('MCP servers'), findsOneWidget);
      expect(find.text('Output styles'), findsOneWidget);
      expect(find.text('Connected'), findsOneWidget);
      expect(find.text('2 tools'), findsOneWidget);
      expect(find.textContaining('Built-in'), findsOneWidget);
      expect(find.text('Enabled'), findsWidgets);
    });
  });
}
