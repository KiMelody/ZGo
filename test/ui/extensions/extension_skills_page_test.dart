import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/ui/extensions/extension_skills_page.dart';

import 'extension_page_fakes.dart';

const _project = {
  'workspacePath': '/repo/app',
  'workspaceIdentity': 'app-id',
  'label': 'ZLinker',
};

Map<String, dynamic> _skill({
  required String id,
  required String name,
  String scope = 'workspace',
  String? description,
  bool enabled = true,
  String? pluginName,
}) =>
    {
      'id': id,
      'name': name,
      'path': '/repo/app/.zcode/skills/$id',
      'scope': scope,
      if (description != null) 'description': description,
      'enabled': enabled,
      if (pluginName != null) 'pluginName': pluginName,
      if (pluginName != null) 'pluginId': 'plugin-$pluginName',
    };

Map<String, dynamic> _payload(List<Map<String, dynamic>> skills) => {
      'skills': skills,
      'capability': {'body': 'ignored'},
      'diagnostics': <Object>[],
    };

List<Map<String, dynamic>> _fixture() => [
      _skill(
        id: 'p1',
        name: 'code-review',
        description: '代码审查',
      ),
      _skill(id: 'p2', name: 'release-notes', enabled: false),
      _skill(
        id: 'u1',
        name: 'writing-style',
        scope: 'user',
        description: '写作风格',
      ),
      _skill(id: 'u2', name: 'translate', scope: 'user', enabled: false),
      _skill(
        id: 'pl1',
        name: 'session-stats',
        scope: 'plugin',
        pluginName: 'session-stats',
      ),
      _skill(
        id: 'pl2',
        name: 'pdf-report',
        scope: 'plugin',
        enabled: false,
      ),
    ];

void _install(
  FakeDesktop desktop,
  List<Map<String, dynamic>> Function() skills, {
  dynamic Function(Map<String, dynamic> payload)? onWrite,
}) {
  desktop.handlers[Channels.skills] = (method, args) {
    if (method == 'list') return _payload(skills());
    if (method == 'setEnabled') {
      final payload = Map<String, dynamic>.from(args.single as Map);
      if (onWrite != null) return onWrite(payload);
      return {};
    }
    throw StateError('unexpected $method');
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('renders the three groups and only writable switches',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('技能'), findsOneWidget);
    expect(find.text('ZLinker'), findsOneWidget);
    expect(find.text('6 个 · 3 已启用 · 用户 2'), findsOneWidget);
    expect(find.text('项目技能'), findsOneWidget);
    expect(find.text('用户技能'), findsOneWidget);
    expect(find.text('插件技能'), findsOneWidget);
    expect(find.text('code-review'), findsOneWidget);
    expect(find.text('代码审查'), findsOneWidget);
    expect(find.text('暂无描述'), findsNWidgets(2));
    expect(find.text('session-stats'), findsNWidgets(2));
    expect(find.text('插件内置'), findsOneWidget);
    expect(find.text('跟随插件'), findsNWidgets(2));
    expect(find.byType(Switch), findsNWidgets(4));

    final payload = desktop.callsOf(Channels.skills).single.$3.single as Map;
    expect(payload['provider'], 'glm');
    expect(payload['workspacePath'], '/repo/app');
    expect(payload['workspaceIdentity'], 'app-id');
    expect(payload.containsKey('label'), isFalse);
  });

  testWidgets('rows and section labels share one axis with the card',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    final first = tester.getTopLeft(find.text('code-review')).dx;
    expect(tester.getTopLeft(find.text('release-notes')).dx, first);
    final card = find
        .ancestor(of: find.text('code-review'), matching: find.byType(Card))
        .first;
    expect(
      tester.getTopLeft(find.text('项目技能')).dx,
      tester.getTopLeft(card).dx,
    );
  });

  testWidgets('writes a project skill with the workspace scope',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [_skill(id: 'p1', name: 'code-review')],
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    final writes = desktop
        .callsOf(Channels.skills)
        .where((call) => call.$2 == 'setEnabled')
        .toList();
    expect(writes, hasLength(1));
    final payload = writes.single.$3.single as Map;
    expect(payload['provider'], 'glm');
    expect(payload['skillId'], 'p1');
    expect(payload['enabled'], isFalse);
    expect(payload['scope'], 'workspace');
    expect(payload['workspacePath'], '/repo/app');
    expect(payload['workspaceIdentity'], 'app-id');
    expect(payload.containsKey('label'), isFalse);
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    expect(desktop.callsOf(Channels.skills), hasLength(2));
  });

  testWidgets('writes a user skill with the user scope', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [
        _skill(
          id: 'u1',
          name: 'writing-style',
          scope: 'user',
          enabled: false,
        ),
      ],
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    final payload = desktop
        .callsOf(Channels.skills)
        .firstWhere((call) => call.$2 == 'setEnabled')
        .$3
        .single as Map;
    expect(payload['skillId'], 'u1');
    expect(payload['enabled'], isTrue);
    expect(payload['scope'], 'user');
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
  });

  testWidgets('plugin skills are read-only', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [
        _skill(
          id: 'pl1',
          name: 'session-stats',
          scope: 'plugin',
          pluginName: 'session-stats',
        ),
      ],
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Switch), findsNothing);
    expect(find.text('跟随插件'), findsOneWidget);
    expect(desktop.callsOf(Channels.skills), hasLength(1));
  });

  testWidgets('an unknown scope is grouped read-only', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [
        _skill(id: 'x1', name: 'mystery', scope: 'other'),
      ],
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('用户技能'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    expect(find.text('只读'), findsOneWidget);
    expect(desktop.callsOf(Channels.skills), hasLength(1));
  });

  testWidgets('keeps the old value and reports a failed toggle',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [_skill(id: 'p1', name: 'code-review')],
      onWrite: (payload) => throw ChannelRpcError('write failed', null),
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(find.text('切换 code-review 失败'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
  });

  testWidgets('a double tap sends one skill write', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final write = Completer<dynamic>();
    desktop.handlers[Channels.skills] = (method, args) {
      if (method == 'list') {
        return _payload([
          _skill(id: 'p1', name: 'code-review', enabled: false),
        ]);
      }
      return write.future;
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.tap(find.byType(Switch));
    await tester.pump();

    expect(
      desktop.callsOf(Channels.skills).where((call) => call.$2 == 'setEnabled'),
      hasLength(1),
    );

    write.complete({});
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
  });

  testWidgets('shows the loading state before the list arrives',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final read = Completer<dynamic>();
    desktop.handlers[Channels.skills] = (method, args) => read.future;
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(Switch), findsNothing);

    read.complete(_payload([_skill(id: 'p1', name: 'code-review')]));
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('retries after a failed load', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var attempts = 0;
    desktop.handlers[Channels.skills] = (method, args) {
      attempts++;
      if (attempts == 1) throw ChannelRpcError('timeout', null);
      return _payload([_skill(id: 'p1', name: 'code-review')]);
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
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
    desktop.handlers[Channels.skills] =
        (method, args) => throw ChannelRpcError('Method not found: list', null);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('当前桌面不支持此扩展分类'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('shows the empty state for an empty list', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, () => const []);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('暂无数据'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets('disconnect clears the rows and reconnect reloads',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, () => [_skill(id: 'p1', name: 'code-review')]);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);

    host.setReady(false);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    expect(desktop.callsOf(Channels.skills), hasLength(1));

    host.setReady(true);
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
    expect(desktop.callsOf(Channels.skills), hasLength(2));
  });

  testWidgets('renders the English copy', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(
        ExtensionSkillsPage(host: host, project: _project),
        locale: 'en-US',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Skills'), findsOneWidget);
    expect(find.text('Project skills'), findsOneWidget);
    expect(find.text('User skills'), findsOneWidget);
    expect(find.text('Plugin skills'), findsOneWidget);
    expect(find.text('6 · 3 enabled · 2 user'), findsOneWidget);
    expect(find.text('Follows plugin'), findsNWidgets(2));
    expect(find.text('No description'), findsNWidgets(2));
  });

  testWidgets('filters by name and keeps the summary card unchanged',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'code');
    await tester.pumpAndSettle();

    expect(find.text('code-review'), findsOneWidget);
    expect(find.text('release-notes'), findsNothing);
    expect(find.text('项目技能'), findsOneWidget);
    expect(find.text('用户技能'), findsNothing);
    expect(find.text('插件技能'), findsNothing);
    expect(find.text('1 个'), findsOneWidget);
    expect(find.text('6 个 · 3 已启用 · 用户 2'), findsOneWidget);
  });

  testWidgets('filters by description', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '写作');
    await tester.pumpAndSettle();

    expect(find.text('writing-style'), findsOneWidget);
    expect(find.text('code-review'), findsNothing);
    expect(find.text('项目技能'), findsNothing);
    expect(find.text('用户技能'), findsOneWidget);
    expect(find.text('1 个'), findsOneWidget);
  });

  testWidgets('filters by the owning plugin name', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [
        _skill(
          id: 'pl1',
          name: 'alpha',
          scope: 'plugin',
          pluginName: 'superplugin',
        ),
        _skill(id: 'p1', name: 'beta'),
      ],
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'superplugin');
    await tester.pumpAndSettle();

    expect(find.text('alpha'), findsOneWidget);
    expect(find.text('beta'), findsNothing);
    expect(find.text('插件技能'), findsOneWidget);
    expect(find.text('项目技能'), findsNothing);
  });

  testWidgets('shows the search empty state and clears back to the full list',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, _fixture);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'no-such-skill');
    await tester.pumpAndSettle();

    expect(find.text('没有匹配的技能'), findsOneWidget);
    expect(find.text('项目技能'), findsNothing);
    expect(find.text('用户技能'), findsNothing);
    expect(find.text('插件技能'), findsNothing);
    expect(find.text('6 个 · 3 已启用 · 用户 2'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);

    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();

    expect(find.text('没有匹配的技能'), findsNothing);
    expect(find.text('搜索技能...'), findsOneWidget);
    expect(find.text('项目技能'), findsOneWidget);
    expect(find.text('用户技能'), findsOneWidget);
    expect(find.text('插件技能'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(4));
  });

  testWidgets('keeps the original empty state without a search box',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, () => const []);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionSkillsPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('暂无数据'), findsOneWidget);
    expect(find.text('没有匹配的技能'), findsNothing);
    expect(find.byType(TextField), findsNothing);
  });
}
