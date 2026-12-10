import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/protocol/extension_catalog.dart';
import 'package:zgo/protocol/remote_client.dart';
import 'package:zgo/state/device_session.dart';

import '../helpers/fake_device_session.dart';

StallTimings _timings() => StallTimings(
      healthyWaitTimeout: const Duration(milliseconds: 40),
      rpcTimeout: const Duration(milliseconds: 40),
      dialTimeout: const Duration(milliseconds: 60),
      listReadyTimeout: const Duration(seconds: 300),
      minRebuildInterval: const Duration(milliseconds: 5),
      retryBackoff: const Duration(milliseconds: 60),
    );

class _StubClient extends RemoteClient {
  _StubClient(super.params);

  @override
  Future<void> connect() => Future.value();

  @override
  Future<void> waitPaired({Duration timeout = const Duration(seconds: 60)}) =>
      Future.value();

  @override
  Future<Map<String, dynamic>> bootstrap() async => {
        'workspaces': [
          {'workspacePath': '/repo', 'workspaceIdentity': 'repo-id'},
        ],
      };

  @override
  Future<BridgeSession> openBridge(
    String workspaceKey, {
    String? taskId,
    Map<String, dynamic>? project,
    String? taskHostId,
    Duration timeout = const Duration(seconds: 30),
  }) async =>
      throw StateError('openBridge is not expected in this test');

  @override
  Future<void> dispose() => Future.value();
}

class _Gate implements WorkspaceGate {
  final calls = <(String, String, List<Object?>)>[];

  Future<dynamic> Function(String channel, String method, List<Object?> args)?
      handler;

  @override
  Future<void> waitHealthy({required Duration timeout}) => Future.value();

  @override
  Future<dynamic> call(
    String channel,
    String method,
    List<Object?> args, {
    Duration? timeout,
  }) {
    calls.add((channel, method, List<Object?>.from(args)));
    final h = handler;
    if (h == null) throw StateError('no handler for $channel.$method');
    return h(channel, method, args);
  }
}

RemoteConnectionParams _params() => RemoteConnectionParams.parse(
      'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=1&mid=m&app_version=3.19.1',
    )!;

Future<DeviceSession> _connected(
  _Gate gate, {
  void Function()? onClientCreated,
}) async {
  var created = 0;
  final session = DeviceSession(
    deviceId: 'd1',
    params: _params(),
    timings: _timings(),
    clientFactory: () {
      created++;
      onClientCreated?.call();
      return _StubClient(_params());
    },
    overviewRefreshThrottle: Duration.zero,
  );
  await session.connect();
  session.debugAttachGateForTest(gate);
  expect(created, 1);
  return session;
}

/// Fake session whose active workspace is decoupled from the seeded list:
/// the projection tests need a draft/default/conversation row to be active
/// while the project list still carries real projects.
class _ActiveWorkspaceOverride extends FakeDeviceSession {
  _ActiveWorkspaceOverride({
    required super.deviceId,
    required super.params,
    required super.workspaces,
    required this.active,
  });

  final Map<String, dynamic>? active;

  @override
  Map<String, dynamic>? get activeWorkspace => active;
}

void main() {
  test('extension reads ride the quiet seam: repeated timeouts never feed '
      'the tri-strike ledger (no rebuild)', () async {
    var created = 0;
    final gate = _Gate()
      ..handler = (channel, method, args) async =>
          throw TimeoutException('$channel.$method timed out');
    final session = await _connected(gate, onClientCreated: () => created++);

    // Three rounds of every read: `callChannel` would escalate at three
    // consecutive channel-level failures.
    for (var i = 0; i < 3; i++) {
      for (final call in [
        () => session.extensionCatalogPort.mcpStatuses(
            workspace: const {'workspacePath': '/repo'}),
        () => session.extensionCatalogPort.plugins(
            workspace: const {'workspacePath': '/repo'}),
        () => session.extensionCatalogPort.skills(
            workspace: const {'workspacePath': '/repo'}),
        () => session.extensionCatalogPort.hooks(
            workspace: const {'workspacePath': '/repo'}),
        () => session.extensionCatalogPort.outputStyles(),
      ]) {
        await expectLater(call(), throwsA(isA<TimeoutException>()));
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(created, 1,
        reason: 'using callChannel would tri-strike a channel into a rebuild');
    expect(session.status, DeviceStatus.connected);
    expect(gate.calls, hasLength(15),
        reason: 'one attempt per read, no internal retries');
    await session.dispose();
  });

  test('a write failure also stays off the ledger', () async {
    var created = 0;
    final gate = _Gate()
      ..handler = (channel, method, args) async =>
          throw TimeoutException('$channel.$method timed out');
    final session = await _connected(gate, onClientCreated: () => created++);

    for (var i = 0; i < 4; i++) {
      await expectLater(
        session.extensionCatalogPort.setPluginEnabled(
          workspace: const {'workspacePath': '/repo'},
          pluginId: 'p1',
          enabled: i.isEven,
        ),
        throwsA(isA<TimeoutException>()),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(created, 1);
    expect(session.status, DeviceStatus.connected);
    await session.dispose();
  });

  test('ExtensionCatalogHost exposes the workspace prep the subagent pages '
      'load once per page', () async {
    final fake = FakeDeviceSession(
      deviceId: 'd1',
      params: _params(),
      workspaces: const [
        {'workspacePath': '/repo', 'workspaceIdentity': 'repo-id'},
      ],
    );

    final ExtensionCatalogHost host = fake;
    final prep = await host.prepareWorkspace();

    expect(prep.option('model')?.options, hasLength(2),
        reason: 'the host contract delegates to the existing loader');
    await fake.dispose();
  });

  test('extensionScope projects exactly workspacePath + workspaceIdentity',
      () async {
    final fake = FakeDeviceSession(
      deviceId: 'd1',
      params: _params(),
      workspaces: const [
        {
          'workspacePath': '/repo',
          'workspaceIdentity': 'repo-id',
          'kind': 'conversation',
          'label': 'Repo',
          'workspacePurpose': 'task',
        },
      ],
    );

    final scope = fake.extensionScope;

    expect(scope, {
      'workspacePath': '/repo',
      'workspaceIdentity': 'repo-id',
    });
    for (final banned in const [
      'kind',
      'label',
      'workspacePurpose',
      'workspaceKey',
    ]) {
      expect(scope!.containsKey(banned), isFalse,
          reason: 'the raw bootstrap row must not leak $banned');
    }
    await fake.dispose();
  });

  test('extensionProjects filters conversation/default/draft, keeps worktree '
      'and backfills identity', () async {
    final fake = FakeDeviceSession(
      deviceId: 'd1',
      params: _params(),
      workspaces: const [
        {
          'workspacePath': '/repo/app',
          'workspaceIdentity': 'app-id',
          'label': 'App',
          'workspacePurpose': 'project',
        },
        {
          'workspacePath': '/home/.zcode/workspace/default',
          'workspacePurpose': 'conversation',
          'label': 'Default',
        },
        {
          'workspacePath': '/home/.zcode/workspace/draft-123',
          'kind': 'local',
          'label': 'draft-123',
        },
        {
          'workspacePath': '/repo/worktree',
          'workspaceIdentity': 'wt-id',
          'label': 'Worktree',
          'workspacePurpose': 'project',
        },
        {
          'workspacePath': '/repo/no-identity',
          'label': 'No identity',
        },
        {'workspacePath': '', 'label': 'Empty path'},
      ],
    );

    expect(fake.extensionProjects, [
      {
        'workspacePath': '/repo/app',
        'workspaceIdentity': 'app-id',
        'label': 'App',
      },
      {
        'workspacePath': '/repo/worktree',
        'workspaceIdentity': 'wt-id',
        'label': 'Worktree',
      },
      {
        'workspacePath': '/repo/no-identity',
        'workspaceIdentity': '/repo/no-identity',
        'label': 'No identity',
      },
    ]);
    await fake.dispose();
  });

  test('extensionScopeIsProject matches by path only, never identity', () async {
    final workspaces = [
      {
        'workspacePath': '/repo/app',
        'workspaceIdentity': 'app-id',
        'label': 'App',
      },
      {
        'workspacePath': '/repo/other',
        'workspaceIdentity': 'other-id',
        'label': 'Other',
      },
    ];
    final projectActive = _ActiveWorkspaceOverride(
      deviceId: 'd1',
      params: _params(),
      workspaces: workspaces,
      active: const {
        'workspacePath': '/repo/app',
        'workspaceIdentity': 'echoed-identity',
      },
    );
    expect(projectActive.extensionScopeIsProject, isTrue,
        reason: 'identity is request-echo and must not decide membership');

    final draftActive = _ActiveWorkspaceOverride(
      deviceId: 'd2',
      params: _params(),
      workspaces: workspaces,
      active: const {
        'workspacePath': '/home/.zcode/workspace/draft-1',
        'workspaceIdentity': 'draft-id',
      },
    );
    expect(draftActive.extensionScopeIsProject, isFalse);

    final defaultActive = _ActiveWorkspaceOverride(
      deviceId: 'd3',
      params: _params(),
      workspaces: workspaces,
      active: const {
        'workspacePath': '/home/.zcode/workspace/default',
        'workspaceIdentity': 'default-id',
      },
    );
    expect(defaultActive.extensionScopeIsProject, isFalse);

    final conversationActive = _ActiveWorkspaceOverride(
      deviceId: 'd4',
      params: _params(),
      workspaces: workspaces,
      active: const {
        'workspacePath': '/repo/chat',
        'workspaceIdentity': 'chat-id',
        'workspacePurpose': 'conversation',
      },
    );
    expect(conversationActive.extensionScopeIsProject, isFalse);

    final noActive = _ActiveWorkspaceOverride(
      deviceId: 'd5',
      params: _params(),
      workspaces: workspaces,
      active: null,
    );
    expect(noActive.extensionScope, isNull);
    expect(noActive.extensionScopeIsProject, isFalse);
    expect(noActive.extensionProjects, hasLength(2),
        reason: 'the project list does not depend on an active workspace');

    await projectActive.dispose();
    await draftActive.dispose();
    await defaultActive.dispose();
    await conversationActive.dispose();
    await noActive.dispose();
  });

  test('extensionScope is null when no workspace is active', () async {
    // A real session that never opened a workspace reports no scope.
    final session = DeviceSession(
      deviceId: 'd2',
      params: _params(),
      timings: _timings(),
    );
    expect(session.extensionScope, isNull);
    expect(session.sessionReady, isFalse);
    await session.dispose();

    final fake = FakeDeviceSession(
      deviceId: 'd3',
      params: _params(),
      workspaces: const [],
    );
    expect(fake.extensionScope, isNull);
    expect(fake.sessionReady, isTrue,
        reason: 'a seeded fake reports connected + no error');
    await fake.dispose();
  });

  test('sessionReady requires connected, not kicked and no error', () async {
    final fake = FakeDeviceSession(
      deviceId: 'd1',
      params: _params(),
      workspaces: const [
        {'workspacePath': '/repo', 'workspaceIdentity': 'repo-id'},
      ],
    );

    expect(fake.sessionReady, isTrue);

    fake.kicked = true;
    expect(fake.sessionReady, isFalse);
    fake.kicked = false;
    fake.error = 'boom';
    expect(fake.sessionReady, isFalse);
    fake.error = null;
    fake.status = DeviceStatus.disconnected;
    expect(fake.sessionReady, isFalse);
    fake.status = DeviceStatus.connected;
    expect(fake.sessionReady, isTrue);
    await fake.dispose();
  });

  test('the catalog port exposes the five channels through one seam', () async {
    final gate = _Gate()
      ..handler = (channel, method, args) async => switch (channel) {
            Channels.mcpSync => {'statuses': {}},
            Channels.pluginManagement => {'plugins': [], 'diagnostics': []},
            Channels.skills => {'skills': <Object>[]},
            Channels.hooks => {'hooks': <Object>[]},
            Channels.outputStyle => {'styles': <Object>[]},
            _ => throw StateError('unexpected $channel'),
          };
    final session = await _connected(gate);
    final port = session.extensionCatalogPort;

    await port.mcpStatuses(workspace: const {'workspacePath': '/repo'});
    await port.plugins(workspace: const {'workspacePath': '/repo'});
    await port.skills(workspace: const {'workspacePath': '/repo'});
    await port.hooks(workspace: const {'workspacePath': '/repo'});
    await port.outputStyles();

    expect(gate.calls.map((c) => c.$1), [
      Channels.mcpSync,
      Channels.pluginManagement,
      Channels.skills,
      Channels.hooks,
      Channels.outputStyle,
    ]);
    expect(port, isA<ExtensionCatalogPort>());
    await session.dispose();
  });
}
