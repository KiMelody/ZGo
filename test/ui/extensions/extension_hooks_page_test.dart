import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/ui/extensions/extension_hooks_page.dart';

import 'extension_page_fakes.dart';

const _project = {
  'workspacePath': '/repo/app',
  'workspaceIdentity': 'app-id',
  'label': 'ZLinker',
};

Map<String, dynamic> _hook({
  required String id,
  required String event,
  String command = 'echo hook',
  bool enabled = true,
  bool editable = true,
  String source = 'zcode',
  String scope = 'project',
  String? trustState = 'trusted_persistent',
  String? bundleDigest = 'bundle',
  String? declarationDigest = 'decl',
  String? identity = '/repo/app',
  String? type,
  String? matcher,
  List<String>? args,
  String? directoryPath,
}) {
  final hook = <String, dynamic>{
    'id': id,
    'event': event,
    'command': command,
    'enabled': enabled,
    'editable': editable,
    if (type != null) 'type': type,
    if (matcher != null) 'matcher': matcher,
    if (args != null) 'args': args,
    'location': {
      'source': source,
      'scope': scope,
      if (directoryPath != null) 'directoryPath': directoryPath,
    },
  };
  if (trustState != null) {
    hook['workspaceHook'] = {
      if (identity != null) 'workspaceIdentity': identity,
      if (bundleDigest != null) 'bundleDigest': bundleDigest,
      if (declarationDigest != null) 'hookDeclarationDigest': declarationDigest,
      'trustState': trustState,
    };
  }
  return hook;
}

Map<String, dynamic> _payload(
  List<Map<String, dynamic>> hooks, {
  bool? hooksEnabled = true,
  Map<String, dynamic>? snapshot,
}) =>
    {
      'hooks': hooks,
      if (hooksEnabled != null) 'hooksEnabled': hooksEnabled,
      'workspaceHookSnapshot': snapshot ?? const {'bundleDigest': 'bundle'},
    };

void _install(
  FakeDesktop desktop,
  List<Map<String, dynamic>> Function() hooks, {
  bool? hooksEnabled = true,
  dynamic Function(String method, Map<String, dynamic> payload)? onWrite,
}) {
  desktop.handlers[Channels.hooks] = (method, args) {
    if (method == 'loadHooks') {
      return _payload(hooks(), hooksEnabled: hooksEnabled);
    }
    if (method == 'saveHooks' || method == 'grantWorkspaceHookTrust') {
      final payload = Map<String, dynamic>.from(args.single as Map);
      if (onWrite != null) return onWrite(method, payload);
      return method == 'grantWorkspaceHookTrust'
          ? {'accepted': true}
          : <String, dynamic>{};
    }
    throw StateError('unexpected $method');
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('renders both groups and every trust gate', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
        desktop,
        () => [
              _hook(id: 'h1', event: 'PreToolUse', command: 'python guard.py'),
              _hook(
                id: 'h2',
                event: 'Stop',
                command: 'bash notify.sh',
                trustState: 'pending_trust',
              ),
              _hook(
                id: 'h3',
                event: 'SessionEnd',
                command: 'blocked',
                trustState: 'blocked_untrusted',
              ),
              _hook(
                id: 'h4',
                event: 'PreCompact',
                command: 'policy',
                trustState: 'blocked_policy',
              ),
              _hook(
                id: 'h5',
                event: 'Notification',
                command: 'nodigest',
                trustState: 'pending_trust',
                declarationDigest: null,
              ),
              _hook(
                id: 'h6',
                event: 'SubagentStop',
                command: 'other',
                trustState: 'pending_trust',
                identity: '/repo/other',
              ),
              _hook(
                id: 'h8',
                event: 'SessionStart',
                command: 'plugin hook',
                source: 'plugin',
                trustState: null,
              ),
              _hook(
                id: 'h9',
                event: 'PostToolUse',
                command: 'agent hook',
                source: 'agents',
                trustState: null,
              ),
              _hook(
                id: 'h10',
                event: 'PostToolUse',
                command: 'claude hook',
                source: 'claude',
                trustState: null,
              ),
              _hook(
                id: 'h11',
                event: 'Unknown',
                command: 'unknown',
                trustState: 'mystery',
              ),
              _hook(
                id: 'h12',
                event: 'IdentityNull',
                command: 'null identity',
                trustState: 'pending_trust',
                identity: null,
              ),
              _hook(
                id: 'h7',
                event: 'UserPromptSubmit',
                command: 'bash context.sh',
                scope: 'user',
                enabled: false,
                trustState: null,
              ),
            ]);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Hooks'), findsOneWidget);
    expect(find.text('ZLinker'), findsOneWidget);
    expect(find.text('12 个 · 11 已启用 · 7 待信任'), findsOneWidget);
    expect(find.textContaining('Hooks 总开关：已开启'), findsOneWidget);
    expect(find.text('项目 Hooks'), findsOneWidget);
    expect(find.text('用户 Hooks'), findsOneWidget);
    expect(find.text('已信任 · python guard.py'), findsOneWidget);
    expect(find.text('待信任 · bash notify.sh'), findsOneWidget);
    expect(find.text('待信任 · null identity'), findsOneWidget);
    expect(find.text('已阻止'), findsOneWidget);
    expect(find.text('策略阻止'), findsOneWidget);
    expect(find.text('信任状态未知'), findsOneWidget);
    expect(find.text('缺少信任摘要'), findsOneWidget);
    expect(find.text('项目不匹配'), findsOneWidget);
    expect(find.text('跟随插件'), findsOneWidget);
    expect(find.text('agents 来源，只读'), findsOneWidget);
    expect(find.text('claude 来源，只读'), findsOneWidget);
    expect(find.text('信任'), findsNWidgets(2));
    expect(find.byType(Switch), findsNWidgets(4));
    expect(
        tester.widget<Switch>(find.byType(Switch).at(0)).onChanged, isNotNull);
    expect(tester.widget<Switch>(find.byType(Switch).at(1)).onChanged, isNull);
    expect(tester.widget<Switch>(find.byType(Switch).at(2)).onChanged, isNull);
    expect(
        tester.widget<Switch>(find.byType(Switch).at(3)).onChanged, isNotNull);

    final payload = desktop.callsOf(Channels.hooks).single.$3.single as Map;
    expect(payload['workspacePath'], '/repo/app');
    expect(payload['workspaceIdentity'], 'app-id');
    expect(payload.containsKey('label'), isFalse);
  });

  testWidgets('trust confirm writes digests and re-reads the trust state',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var trusted = false;
    desktop.handlers[Channels.hooks] = (method, args) {
      if (method == 'loadHooks') {
        return _payload([
          _hook(
            id: 'h1',
            event: 'Stop',
            command: 'bash notify.sh',
            trustState: trusted ? 'trusted_persistent' : 'pending_trust',
          ),
        ]);
      }
      if (method == 'grantWorkspaceHookTrust') {
        trusted = true;
        return {'accepted': true};
      }
      throw StateError('unexpected $method');
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(TextButton, '信任'));
    await tester.pumpAndSettle();
    expect(find.text('信任 Hook'), findsOneWidget);
    expect(find.textContaining('该 Hook 可在沙盒外运行'), findsOneWidget);
    expect(find.text('bash notify.sh'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, '取消'));
    await tester.pumpAndSettle();
    expect(
      desktop
          .callsOf(Channels.hooks)
          .where((call) => call.$2 == 'grantWorkspaceHookTrust'),
      isEmpty,
    );

    await tester.tap(find.widgetWithText(TextButton, '信任'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '信任'));
    await tester.pumpAndSettle();

    final grants = desktop
        .callsOf(Channels.hooks)
        .where((call) => call.$2 == 'grantWorkspaceHookTrust')
        .toList();
    expect(grants, hasLength(1));
    final payload = grants.single.$3.single as Map;
    expect(payload['workspacePath'], '/repo/app');
    expect(payload['workspaceIdentity'], 'app-id');
    expect(payload['bundleDigest'], 'bundle');
    expect(payload['hookDeclarationDigest'], 'decl');
    expect(find.text('信任'), findsNothing);
    expect(find.text('已信任 · bash notify.sh'), findsOneWidget);
    expect(desktop.callsOf(Channels.hooks), hasLength(3));
  });

  testWidgets('a rejected trust write maps the reason and re-reads',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [
        _hook(
          id: 'h1',
          event: 'Stop',
          command: 'bash notify.sh',
          trustState: 'pending_trust',
        ),
      ],
      onWrite: (method, payload) {
        if (method == 'grantWorkspaceHookTrust') {
          return {
            'accepted': false,
            'reasonCode': 'workspace_hooks_blocked_by_policy',
          };
        }
        return <String, dynamic>{};
      },
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(TextButton, '信任'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '信任'));
    await tester.pumpAndSettle();

    expect(find.text('桌面策略不允许'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '信任'), findsOneWidget);
    expect(desktop.callsOf(Channels.hooks), hasLength(3));
  });

  testWidgets('saves the full snapshot, disables the group and re-reads',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var hooks = [
      _hook(id: 'h1', event: 'Stop', command: 'echo one'),
      _hook(id: 'h2', event: 'Start', command: 'echo two'),
    ];
    hooks[1]['custom'] = 'keep';
    final save = Completer<dynamic>();
    Map<String, dynamic>? saved;
    desktop.handlers[Channels.hooks] = (method, args) {
      if (method == 'loadHooks') return _payload(hooks);
      if (method == 'saveHooks') {
        saved = Map<String, dynamic>.from(args.single as Map);
        return save.future;
      }
      throw StateError('unexpected $method');
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch).at(0));
    await tester.pump();

    expect(saved, isNotNull);
    final sent = (saved!['hooks'] as List).cast<Map>();
    expect(sent, hasLength(2));
    expect(sent[0]['id'], 'h1');
    expect(sent[0]['enabled'], isFalse);
    expect(sent[1]['id'], 'h2');
    expect(sent[1]['enabled'], isTrue);
    expect(sent[1]['custom'], 'keep');
    expect(saved!['workspacePath'], '/repo/app');
    expect(saved!['workspaceIdentity'], 'app-id');
    expect(tester.widget<Switch>(find.byType(Switch).at(0)).onChanged, isNull);
    expect(tester.widget<Switch>(find.byType(Switch).at(1)).onChanged, isNull);

    await tester.tap(find.byType(Switch).at(1));
    await tester.pump();
    expect(
      desktop.callsOf(Channels.hooks).where((call) => call.$2 == 'saveHooks'),
      hasLength(1),
    );

    hooks = [
      {...hooks[0], 'enabled': false},
      hooks[1],
    ];
    save.complete(<String, dynamic>{});
    await tester.pumpAndSettle();

    expect(tester.widget<Switch>(find.byType(Switch).at(0)).value, isFalse);
    expect(tester.widget<Switch>(find.byType(Switch).at(1)).value, isTrue);
    expect(desktop.callsOf(Channels.hooks), hasLength(3));
  });

  testWidgets('a failed re-read after a save blocks every further write',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var reads = 0;
    var saves = 0;
    final save = Completer<dynamic>();
    final failingRead = Completer<dynamic>();
    desktop.handlers[Channels.hooks] = (method, args) {
      if (method == 'loadHooks') {
        reads++;
        if (reads == 1) {
          return _payload([
            _hook(id: 'h1', event: 'Stop', command: 'echo one'),
            _hook(id: 'h2', event: 'Start', command: 'echo two'),
          ]);
        }
        if (reads == 2) return failingRead.future;
        return _payload([
          _hook(id: 'h1', event: 'Stop', command: 'echo one', enabled: false),
          _hook(id: 'h2', event: 'Start', command: 'echo two'),
        ]);
      }
      if (method == 'saveHooks') {
        saves++;
        return save.future;
      }
      throw StateError('unexpected $method');
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch).at(0));
    await tester.pump();
    expect(saves, 1);

    save.complete(<String, dynamic>{});
    await tester.pump();
    expect(reads, 2);

    failingRead.completeError(ChannelRpcError('timeout', null));
    await tester.pumpAndSettle();

    expect(find.text('无法完整读取，暂不能修改'), findsOneWidget);
    expect(find.textContaining('Hooks 总开关'), findsNothing);
    expect(tester.widget<Switch>(find.byType(Switch).at(0)).onChanged, isNull);
    expect(tester.widget<Switch>(find.byType(Switch).at(1)).onChanged, isNull);

    await tester.tap(find.byType(Switch).at(1));
    await tester.pumpAndSettle();
    expect(saves, 1, reason: 'a stale snapshot must not be written again');
  });

  testWidgets('an incomplete snapshot disables every write', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    desktop.handlers[Channels.hooks] = (method, args) {
      if (method == 'loadHooks') {
        return {
          'hooks': [
            _hook(id: 'h1', event: 'Stop', command: 'echo one'),
            'broken',
          ],
          'hooksEnabled': true,
          'workspaceHookSnapshot': {'bundleDigest': 'bundle'},
        };
      }
      if (method == 'saveHooks') {
        throw StateError('must not save an incomplete snapshot');
      }
      throw StateError('unexpected $method');
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('无法完整读取，暂不能修改'), findsOneWidget);
    expect(find.byType(Switch), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(
      desktop.callsOf(Channels.hooks).where((call) => call.$2 == 'saveHooks'),
      isEmpty,
    );
  });

  testWidgets('hides the global switch note when the field is absent',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
      desktop,
      () => [_hook(id: 'h1', event: 'Stop')],
      hooksEnabled: null,
    );
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Hooks 总开关'), findsNothing);
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('shows the loading state before the list arrives',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final read = Completer<dynamic>();
    desktop.handlers[Channels.hooks] = (method, args) => read.future;
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.textContaining('Hooks 总开关'), findsNothing);

    read.complete(_payload([_hook(id: 'h1', event: 'Stop')]));
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('retries after a failed load', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var attempts = 0;
    desktop.handlers[Channels.hooks] = (method, args) {
      attempts++;
      if (attempts == 1) throw ChannelRpcError('timeout', null);
      return _payload([_hook(id: 'h1', event: 'Stop')]);
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();
    expect(find.text('无法读取'), findsOneWidget);
    expect(find.textContaining('Hooks 总开关'), findsNothing);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(attempts, 2);
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('shows unsupported without a retry action', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    desktop.handlers[Channels.hooks] = (method, args) =>
        throw ChannelRpcError('Method not found: loadHooks', null);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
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
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    expect(find.text('暂无数据'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets('disconnect clears the rows and reconnect reloads',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, () => [_hook(id: 'h1', event: 'Stop')]);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);

    host.setReady(false);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    expect(desktop.callsOf(Channels.hooks), hasLength(1));

    host.setReady(true);
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsOneWidget);
    expect(desktop.callsOf(Channels.hooks), hasLength(2));
  });

  testWidgets('renders the English copy', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
        desktop,
        () => [
              _hook(id: 'h1', event: 'Stop', command: 'bash notify.sh'),
              _hook(
                id: 'h2',
                event: 'SessionStart',
                command: 'bash start.sh',
                trustState: 'pending_trust',
              ),
              _hook(
                id: 'h3',
                event: 'UserPromptSubmit',
                command: 'bash context.sh',
                scope: 'user',
                trustState: null,
              ),
            ]);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(
        ExtensionHooksPage(host: host, project: _project),
        locale: 'en-US',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Hooks'), findsOneWidget);
    expect(find.text('Project hooks'), findsOneWidget);
    expect(find.text('User hooks'), findsOneWidget);
    expect(
      find.textContaining('Hooks master switch: on'),
      findsOneWidget,
    );
    expect(find.text('Trust'), findsOneWidget);
    expect(find.text('Trusted · bash notify.sh'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Trust'));
    await tester.pumpAndSettle();
    expect(find.text('Trust hook'), findsOneWidget);
    expect(
      find.textContaining('This hook can run outside the sandbox'),
      findsOneWidget,
    );
    expect(find.widgetWithText(OutlinedButton, 'Cancel'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Trust'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets('matches every searchable hook field', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
        desktop,
        () => [
              _hook(
                id: 'h1',
                event: 'PreToolUse',
                command: 'python guard.py',
                type: 'command',
                matcher: '*.dart',
                args: const ['--strict', '--verbose'],
                directoryPath: '/repo/app/hooks',
              ),
            ]);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    Future<void> search(String query) async {
      await tester.enterText(find.byType(TextField), query);
      await tester.pumpAndSettle();
    }

    await search('pretooluse');
    expect(find.text('PreToolUse'), findsOneWidget);
    await search('COMMAND');
    expect(find.text('PreToolUse'), findsOneWidget);
    await search('.dart');
    expect(find.text('PreToolUse'), findsOneWidget);
    await search('guard');
    expect(find.text('PreToolUse'), findsOneWidget);
    await search('verbose');
    expect(find.text('PreToolUse'), findsOneWidget);
    await search('/repo/app/hooks');
    expect(find.text('PreToolUse'), findsOneWidget);

    await search('missing');
    expect(find.text('PreToolUse'), findsNothing);
    expect(find.text('没有匹配的钩子。'), findsOneWidget);
  });

  testWidgets('filters groups and counts while the summary stays full',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
        desktop,
        () => [
              _hook(id: 'h1', event: 'PreToolUse', command: 'python guard.py'),
              _hook(
                id: 'h2',
                event: 'Stop',
                command: 'bash notify.sh',
                trustState: 'pending_trust',
              ),
              _hook(
                id: 'h3',
                event: 'UserPromptSubmit',
                command: 'bash context.sh',
                scope: 'user',
                trustState: null,
                enabled: false,
              ),
            ]);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    const summary = '3 个 · 2 已启用 · 1 待信任';
    expect(find.text(summary), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'pre');
    await tester.pumpAndSettle();

    expect(find.text('PreToolUse'), findsOneWidget);
    expect(find.text('Stop'), findsNothing);
    expect(find.text('项目 Hooks'), findsOneWidget);
    expect(find.text('用户 Hooks'), findsNothing);
    expect(find.text('1 个'), findsOneWidget);
    expect(find.text(summary), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'zzz');
    await tester.pumpAndSettle();

    expect(find.text('没有匹配的钩子。'), findsOneWidget);
    expect(find.text('项目 Hooks'), findsNothing);
    expect(find.text('用户 Hooks'), findsNothing);
    expect(find.text(summary), findsOneWidget);

    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();

    expect(find.text('没有匹配的钩子。'), findsNothing);
    expect(find.text('搜索钩子...'), findsOneWidget);
    expect(find.text('项目 Hooks'), findsOneWidget);
    expect(find.text('用户 Hooks'), findsOneWidget);
    expect(find.text('2 个'), findsOneWidget);
    expect(find.text('1 个'), findsOneWidget);
    expect(find.text(summary), findsOneWidget);
  });

  testWidgets('row actions keep working under a search query',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(
        desktop,
        () => [
              _hook(id: 'h1', event: 'Stop', command: 'bash notify.sh'),
              _hook(
                id: 'h2',
                event: 'PreToolUse',
                command: 'python guard.py',
                trustState: 'pending_trust',
              ),
            ]);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionHooksPage(host: host, project: _project)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'PreToolUse');
    await tester.pumpAndSettle();

    expect(find.widgetWithText(TextButton, '信任'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '信任'));
    await tester.pumpAndSettle();
    expect(find.text('信任 Hook'), findsOneWidget);
    await tester.tap(find.widgetWithText(OutlinedButton, '取消'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'Stop');
    await tester.pumpAndSettle();

    expect(find.byType(Switch), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    final writes = desktop
        .callsOf(Channels.hooks)
        .where((call) => call.$2 == 'saveHooks')
        .toList();
    expect(writes, hasLength(1));
  });
}
