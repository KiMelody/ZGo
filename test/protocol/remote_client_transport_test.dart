import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/protocol/ipc_codec.dart';
import 'package:zgo/protocol/relay_client.dart';
import 'package:zgo/protocol/relay_transport.dart';
import 'package:zgo/protocol/relay_v2.dart';
import 'package:zgo/protocol/remote_client.dart';

/// Fake transport for payload-layer smoke tests — no sockets, no timers.
class FakeRelayTransport implements RelayTransport {
  final _payloads = StreamController<Map<String, dynamic>>.broadcast();
  final _failures = StreamController<RelayFailure>.broadcast();
  final stateNotifier = ValueNotifier<RelayState>(RelayState.paired);
  final sent = <Map<String, dynamic>>[];
  final diagnostics = <Map<String, dynamic>>[];
  bool started = false;

  @override
  Stream<Map<String, dynamic>> get payloads => _payloads.stream;

  @override
  ValueListenable<RelayState> get stateListenable => stateNotifier;

  @override
  RelayState get state => stateNotifier.value;

  @override
  Stream<RelayFailure> get failures => _failures.stream;

  @override
  Future<void> start() async => started = true;

  @override
  void sendPayload(Map<String, dynamic> payload) => sent.add(payload);

  @override
  void sendMobileDiagnostic(String event, [Map<String, dynamic>? fields]) {
    diagnostics.add({'event': event, ...?fields});
  }

  void deliver(Map<String, dynamic> payload) => _payloads.add(payload);

  @override
  Future<void> dispose() async {
    await _payloads.close();
    await _failures.close();
    stateNotifier.dispose();
  }
}

RemoteConnectionParams paramsOf(String query) =>
    RemoteConnectionParams.parse('https://zcode.z.ai/remote/v4?$query')!;

void main() {
  test('V1 link constructs the proof RelayClient', () async {
    final client = RemoteClient(paramsOf('sid=s&hash=h&t=1&mid=m'));
    expect(client.relay, isA<RelayClient>());
    await client.dispose();
  });

  test('V2 link constructs the account-JWT RelayV2Transport', () async {
    final client = RemoteClient(
      paramsOf('sid=s&mid=m'),
      jwtProvider: () async => 'jwt',
    );
    expect(client.relay, isA<RelayV2Transport>());
    await client.dispose();
  });

  test('bootstrap rides a fake transport unchanged (payload passthrough)',
      () async {
    final fake = FakeRelayTransport();
    final client = RemoteClient(
      paramsOf('sid=s&mid=m'),
      transportFactory: (_) => fake,
    );
    expect(identical(client.relay, fake), isTrue);

    final future = client.bootstrap();
    await Future<void>.delayed(Duration.zero);
    final request = fake.sent.single;
    expect(request['zcode_type'], 'bootstrap-request');
    final requestId = request['requestId'] as String;

    fake.deliver({
      'zcode_type': 'bootstrap-response',
      'requestId': requestId,
      // Live desktop version: frame top level, outside `result` (3.16.3).
      'desktopAppVersion': '3.16.3',
      'result': {
        'workspaces': [
          {'workspacePath': '/repo'},
        ],
      },
    });
    final result = await future;
    expect(result['workspaces'], hasLength(1));
    expect(result['desktopAppVersion'], '3.16.3',
        reason: 'the live version must survive the result unwrap');

    // sendMobileDiagnostic is relay-layer telemetry, forwarded verbatim.
    client.sendMobileDiagnostic('state-transition', {'state': 'paired'});
    expect(fake.diagnostics.single['event'], 'state-transition');
    expect(fake.diagnostics.single['state'], 'paired');

    await client.dispose();
  });

  group('bridge recovery failure memory', () {
    late FakeRelayTransport fake;
    late List<String> logs;
    late RemoteClient client;

    setUp(() {
      fake = FakeRelayTransport();
      logs = [];
      client = RemoteClient(
        paramsOf('sid=s&mid=m'),
        onLog: logs.add,
        transportFactory: (_) => fake,
      );
    });

    tearDown(() async => client.dispose());

    /// Recovery runs on unawaited stream listeners, so tests wait on the
    /// observable wire traffic instead of a future.
    Future<void> settle(bool Function() condition, String description) async {
      for (var i = 0; i < 500; i++) {
        if (condition()) return;
        await Future<void>.delayed(Duration.zero);
      }
      fail('timed out waiting for $description');
    }

    int sentCount(String type, {String? key}) => fake.sent
        .where((p) =>
            p['zcode_type'] == type &&
            (key == null || p['workspaceKey'] == key))
        .length;

    Map<String, dynamic> lastSent(String type, {String? key}) =>
        fake.sent.lastWhere((p) =>
            p['zcode_type'] == type &&
            (key == null || p['workspaceKey'] == key));

    void deliverBridgeReady(
      Map<String, dynamic> request,
      String key, {
      String? initialTaskId,
      String? bridgeWorkspaceKey,
      String? bridgeWorkspacePath,
    }) {
      fake.deliver({
        'zcode_type': 'workspace-bridge-ready',
        'bridgeSessionId': request['bridgeSessionId'],
        'bridge': {
          'bridgeSessionId': request['bridgeSessionId'],
          'bridgeGeneration': request['bridgeGeneration'],
          'workspaceKey': bridgeWorkspaceKey ?? key,
          // The desktop fills these; the task-view frame copies them
          // verbatim (it compares them strictly against its own bridge).
          'workspacePath': bridgeWorkspacePath ?? key,
          'recoveryId': 'recovery-$key',
          if (initialTaskId != null) 'initialTaskId': initialTaskId,
        },
      });
    }

    Future<BridgeSession> open(String key, {String? initialTaskId}) async {
      final future = client.openBridge(key);
      await settle(
        () => sentCount('workspace-bridge-open', key: key) == 1,
        'bridge-open for $key',
      );
      deliverBridgeReady(
        lastSent('workspace-bridge-open', key: key),
        key,
        initialTaskId: initialTaskId,
      );
      return future;
    }

    void degrade(BridgeSession session) {
      fake.deliver({
        'zcode_type': 'bridge-degraded',
        'bridgeSessionId': session.bridge['bridgeSessionId'],
        'reason': 'rpc-transport-fault',
      });
    }

    void answerReconnect(
      Map<String, dynamic> request, {
      required bool success,
      String? error,
    }) {
      fake.deliver({
        'zcode_type': 'workspace-reconnect-response',
        'requestId': request['requestId'],
        'workspaceKey': request['workspaceKey'],
        'success': success,
        if (error != null) 'error': error,
      });
    }

    test('window-missed key skips reconnect-request on the next recovery',
        () async {
      final session = await open('draft-a');

      degrade(session);
      await settle(
        () => sentCount('workspace-reconnect-request') == 1,
        'first reconnect-request',
      );
      answerReconnect(
        lastSent('workspace-reconnect-request'),
        success: false,
        error: '远程 workspace 不在当前窗口中，无法重连: /draft/a',
      );
      await settle(
        () => sentCount('workspace-bridge-open', key: 'draft-a') == 2,
        'reopen after the window miss',
      );
      deliverBridgeReady(lastSent('workspace-bridge-open', key: 'draft-a'),
          'draft-a');
      await settle(() => session.degraded.value == null, 'first recovery');

      degrade(session);
      await settle(
        () => sentCount('workspace-bridge-open', key: 'draft-a') == 3,
        'direct reopen for the remembered workspace',
      );
      expect(
        sentCount('workspace-reconnect-request'),
        1,
        reason: 'a remembered window miss must not pay the doomed round-trip',
      );
      expect(
        logs,
        contains(
            '[bridge] skip reconnect (window-missed remembered): draft-a'),
      );

      deliverBridgeReady(lastSent('workspace-bridge-open', key: 'draft-a'),
          'draft-a');
      await settle(() => session.degraded.value == null, 'second recovery');
      expect(session.recovered.value, 2);
    });

    test('other reconnect failures are not remembered', () async {
      final session = await open('draft-b');

      degrade(session);
      await settle(
        () => sentCount('workspace-reconnect-request') == 1,
        'first reconnect-request',
      );
      answerReconnect(
        lastSent('workspace-reconnect-request'),
        success: false,
        error: 'workspace connect failed',
      );
      await settle(
        () => sentCount('workspace-bridge-open', key: 'draft-b') == 2,
        'reopen after a non-deterministic failure',
      );
      deliverBridgeReady(lastSent('workspace-bridge-open', key: 'draft-b'),
          'draft-b');
      await settle(() => session.degraded.value == null, 'first recovery');

      degrade(session);
      await settle(
        () => sentCount('workspace-reconnect-request') == 2,
        'reconnect-request retried on the next recovery',
      );
      expect(
        logs.where((l) => l.contains('window-missed remembered')),
        isEmpty,
      );
      answerReconnect(lastSent('workspace-reconnect-request'), success: true);
      await settle(() => session.degraded.value == null, 'second recovery');
      expect(
        sentCount('workspace-bridge-open', key: 'draft-b'),
        2,
        reason: 'a successful reconnect does not reopen',
      );
    });

    test('memory is scoped to the workspace key', () async {
      final a = await open('draft-a');
      final b = await open('draft-b');

      degrade(a);
      await settle(
        () => sentCount('workspace-reconnect-request', key: 'draft-a') == 1,
        'reconnect-request for draft-a',
      );
      answerReconnect(
        lastSent('workspace-reconnect-request', key: 'draft-a'),
        success: false,
        error: '远程 workspace 不在当前窗口中，无法重连: /draft/a',
      );
      await settle(
        () => sentCount('workspace-bridge-open', key: 'draft-a') == 2,
        'reopen of draft-a',
      );
      deliverBridgeReady(lastSent('workspace-bridge-open', key: 'draft-a'),
          'draft-a');
      await settle(() => a.degraded.value == null, 'recovery of draft-a');

      // Degrading b recovers every active bridge; a must skip its
      // reconnect-request while b still sends one.
      degrade(b);
      await settle(
        () => sentCount('workspace-reconnect-request', key: 'draft-b') == 1,
        'reconnect-request for draft-b',
      );
      expect(
        sentCount('workspace-reconnect-request', key: 'draft-a'),
        1,
        reason: 'draft-a stays on the reopen path',
      );
      await settle(
        () => sentCount('workspace-bridge-open', key: 'draft-a') == 3,
        'reopen of draft-a while draft-b recovers',
      );

      answerReconnect(
        lastSent('workspace-reconnect-request', key: 'draft-b'),
        success: true,
      );
      deliverBridgeReady(lastSent('workspace-bridge-open', key: 'draft-a'),
          'draft-a');
      await settle(
        () => a.degraded.value == null && b.degraded.value == null,
        'both bridges healthy',
      );
    });
    test('rpc-frame-ack carries the bridge identity from the ready reply',
        () async {
      final session = await open('draft-ack');

      // A channel body the attached ChannelClient ignores (non-list
      // header): enough to exercise the transport ack path.
      final writer = ValueWriter();
      encodeValue(writer, 'ack-shape-probe');
      final body = writer.toBytes();

      fake.sent.clear();
      fake.deliver({
        'zcode_type': 'rpc-frame',
        'bridgeSessionId': session.bridge['bridgeSessionId'],
        'bridgeGeneration': session.bridge['bridgeGeneration'],
        'messageSeq': 1,
        'fragmentIndex': 0,
        'fragmentCount': 1,
        'messageBytes': body.length,
        'dataBase64': base64.encode(body),
      });
      await settle(
        () => sentCount('rpc-frame-ack') == 1,
        'rpc-frame-ack for the delivered frame',
      );

      final ack = lastSent('rpc-frame-ack');
      expect(ack['bridgeSessionId'], session.bridge['bridgeSessionId']);
      expect(ack['bridgeGeneration'], session.bridge['bridgeGeneration']);
      expect(ack['recoveryId'], 'recovery-draft-ack');
      expect(ack['ackMessageSeq'], 1);
    });

    test('a late markDegraded after dispose is a no-op', () async {
      final session = await open('draft-late');
      session.dispose();

      expect(() => session.markDegraded('late'), returnsNormally);
    });

    test('disposing a bridge mid-reopen swallows the late recovery writes',
        () async {
      // A workspace switch can dispose the bridge while a recovery reopen
      // is in flight. The late reply must not attach a new stack or write
      // the disposed ValueNotifiers (10-28 PMA110 unhandled FlutterError).
      final session = await open('draft-c');

      degrade(session);
      await settle(
        () => sentCount('workspace-reconnect-request') == 1,
        'first reconnect-request',
      );
      answerReconnect(
        lastSent('workspace-reconnect-request'),
        success: false,
        error: '远程 workspace 不在当前窗口中，无法重连: /draft/c',
      );
      await settle(
        () => sentCount('workspace-bridge-open', key: 'draft-c') == 2,
        'reopen after the window miss',
      );
      deliverBridgeReady(
          lastSent('workspace-bridge-open', key: 'draft-c'), 'draft-c');
      await settle(() => session.degraded.value == null, 'first recovery');

      degrade(session);
      await settle(
        () => sentCount('workspace-bridge-open', key: 'draft-c') == 3,
        'direct reopen for the remembered workspace',
      );
      final reopen = lastSent('workspace-bridge-open', key: 'draft-c');
      final bridgeId = session.bridge['bridgeSessionId'];
      final generation = session.bridge['bridgeGeneration'];

      session.dispose();
      deliverBridgeReady(reopen, 'draft-c');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // The late reply must not swap a fresh stack into the disposed
      // session (the attach guard, not only the markDegraded guard).
      expect(session.bridge['bridgeSessionId'], bridgeId);
      expect(session.bridge['bridgeGeneration'], generation);
    });

    // R5 task-view wiring: the desktop requests the view with
    // `mobile-task-view-request{epoch}` and expects strict
    // `mobile-task-view-update` frames back.
    int taskViewCount() => sentCount('mobile-task-view-update');

    List<Map<String, dynamic>> taskViewFrames() => fake.sent
        .where((p) => p['zcode_type'] == 'mobile-task-view-update')
        .toList();

    void requestTaskView(String epoch) {
      fake.deliver({
        'zcode_type': 'mobile-task-view-request',
        'epoch': epoch,
      });
    }

    test('openBridge sends no task-view frame', () async {
      // Establish a desktop epoch first: only then could anything in the
      // open path emit a task-view frame. The ready reply carries an
      // initialTaskId on purpose, so an accidental report through the
      // tracker would be visible.
      requestTaskView('epoch-1');
      await Future<void>.delayed(Duration.zero);
      await open('tv-open', initialTaskId: 'task-desk');
      await Future<void>.delayed(Duration.zero);

      expect(taskViewCount(), 0,
          reason: 'the open reply initialTaskId is not the phone view');
      expect(sentCount('mobile-view-state-update'), 1,
          reason: 'the legacy frame still goes out exactly once');
    });

    test('a request without an epoch sends no task-view frame', () async {
      await open('tv-noepoch');
      requestTaskView('');
      await Future<void>.delayed(Duration.zero);
      expect(taskViewCount(), 0, reason: 'old desktops / malformed frames');
    });

    test('a request after open resends the last reported view', () async {
      final session = await open('tv-request');
      await client.sendMobileViewState(
        workspaceKey: 'tv-request',
        taskId: 'task-1',
      );
      await Future<void>.delayed(Duration.zero);
      fake.sent.clear();

      requestTaskView('epoch-1');
      await settle(() => taskViewCount() >= 1, 'task-view frame');

      final frame = taskViewFrames().last;
      expect(frame['epoch'], 'epoch-1');
      expect(frame['seq'], 1, reason: 'the first frame of an epoch is 1');
      expect(frame['bridgeSessionId'], session.transport.bridgeSessionId,
          reason: 'the identity the open request generated');
      expect(frame['bridgeGeneration'], session.transport.bridgeGeneration);
      expect(frame['view'], {'workspacePath': 'tv-request', 'taskId': 'task-1'},
          reason: 'the resend must carry the last reported view');
    });

    test('a bootstrap epoch seeds the first frame', () async {
      final bootstrap = client.bootstrap();
      await settle(
        () => sentCount('bootstrap-request') == 1,
        'bootstrap-request',
      );
      fake.deliver({
        'zcode_type': 'bootstrap-response',
        'requestId': lastSent('bootstrap-request')['requestId'],
        // The live desktop rides the version outside `result`.
        'desktopAppVersion': '4.0.0.10870',
        'result': {
          'workspaces': [
            {'workspacePath': 'tv-seed'},
          ],
          'mobileTaskViewEpoch': 'handshake-1',
        },
      });
      await bootstrap;

      await open('tv-seed');
      await client.sendMobileViewState(
        workspaceKey: 'tv-seed',
        taskId: 'task-1',
      );
      await settle(() => taskViewCount() >= 1, 'task-view frame');

      final frame = taskViewFrames().single;
      expect(frame['epoch'], 'handshake-1',
          reason: 'the handshake epoch seeds the sender before any request');
      expect(frame['seq'], 1);
      expect(sentCount('mobile-view-state-update'), 2,
          reason: 'the legacy frame still goes out (open + the report)');
    });

    test('a bootstrap without a desktop version still seeds the epoch',
        () async {
      final bootstrap = client.bootstrap();
      await settle(
        () => sentCount('bootstrap-request') == 1,
        'bootstrap-request',
      );
      fake.deliver({
        'zcode_type': 'bootstrap-response',
        'requestId': lastSent('bootstrap-request')['requestId'],
        'result': {
          'workspaces': [
            {'workspacePath': 'tv-seed-bare'},
          ],
          'mobileTaskViewEpoch': 'handshake-2',
        },
      });
      await bootstrap;

      await open('tv-seed-bare');
      await client.sendMobileViewState(
        workspaceKey: 'tv-seed-bare',
        taskId: 'task-1',
      );
      await settle(() => taskViewCount() >= 1, 'task-view frame');

      final frame = taskViewFrames().single;
      expect(frame['epoch'], 'handshake-2',
          reason: 'the bare result carries the same epoch');
      expect(frame['seq'], 1);
    });

    test('a relay drop keeps the frame out until a new request arrives',
        () async {
      final session = await open('tv-drop');
      requestTaskView('epoch-1');
      await settle(() => taskViewCount() >= 1, 'first frame');
      expect(taskViewFrames().single['seq'], 1);

      // The relay leaves the paired state: the desktop epoch dies with it.
      fake.stateNotifier.value = RelayState.reconnecting;
      final beforeReport = taskViewCount();
      await client.sendMobileViewState(
        workspaceKey: 'tv-drop',
        taskId: 'task-1',
      );
      await Future<void>.delayed(Duration.zero);
      expect(taskViewCount(), beforeReport,
          reason: 'no epoch: the drop cleared it before the report');
      expect(sentCount('mobile-view-state-update'), 2,
          reason: 'the legacy frame is not gated');

      // Re-pair: bridge recovery runs, but the stale epoch must not resend
      // anything — only a new request frame brings a usable epoch.
      fake.stateNotifier.value = RelayState.paired;
      await settle(
        () => sentCount('workspace-reconnect-request') == 1,
        'reconnect-request after the re-pair',
      );
      answerReconnect(lastSent('workspace-reconnect-request'), success: true);
      await settle(() => session.degraded.value == null, 'bridge recovery');
      await Future<void>.delayed(Duration.zero);
      expect(taskViewCount(), beforeReport,
          reason: 'recovery alone must not send a frame of the dead epoch');

      requestTaskView('epoch-2');
      await settle(() => taskViewCount() > beforeReport, 'new epoch frame');
      final frame = taskViewFrames().last;
      expect(frame['epoch'], 'epoch-2');
      expect(frame['seq'], 1, reason: 'a new epoch starts the sequence over');
      expect(frame['view'], {'workspacePath': 'tv-drop', 'taskId': 'task-1'},
          reason: 'the view reported during the drop is still current');
    });

    test('the view copies the ready reply bridge values', () async {
      await open('tv-copy');
      requestTaskView('epoch-1');
      await client.sendMobileViewState(
        workspaceKey: 'tv-copy',
        taskId: 'task-9',
      );
      await settle(() => taskViewCount() >= 1, 'task-view frame');

      final view = taskViewFrames().last['view'] as Map;
      expect(view['workspacePath'], 'tv-copy',
          reason: 'straight from the ready reply bridge object');
      expect(view['taskId'], 'task-9');
      expect(view.containsKey('workspaceIdentity'), isFalse);
    });

    test('a null task id reports no view', () async {
      await open('tv-null');
      requestTaskView('epoch-1');
      await client.sendMobileViewState(workspaceKey: 'tv-null');
      await settle(() => taskViewCount() >= 1, 'task-view frame');
      expect(taskViewFrames().last['view'], isNull);
    });

    test('no task-view frame goes out while the bridge is degraded', () async {
      final session = await open('tv-degraded');
      degrade(session);
      await settle(() => session.degraded.value != null, 'degraded');

      requestTaskView('epoch-1');
      await client.sendMobileViewState(
        workspaceKey: 'tv-degraded',
        taskId: 'task-1',
      );
      await Future<void>.delayed(Duration.zero);

      expect(taskViewCount(), 0,
          reason: 'the gate blocks and keeps the dirty flag');

      // A successful reconnect-request clears `degraded` and bumps
      // `recovered`; the linked listener then resends the pending view.
      await settle(
        () => sentCount('workspace-reconnect-request') == 1,
        'reconnect-request',
      );
      answerReconnect(
        lastSent('workspace-reconnect-request'),
        success: true,
      );
      await settle(() => taskViewCount() >= 1, 'resend after recovery');
      expect(taskViewCount(), 1, reason: 'one recovery, one resend');
    });

    test('a reopened bridge uses the new session id and generation', () async {
      final session = await open('tv-reopen');
      requestTaskView('epoch-1');
      await client.sendMobileViewState(
        workspaceKey: 'tv-reopen',
        taskId: 'task-1',
      );
      await settle(() => taskViewCount() >= 1, 'first frame');

      degrade(session);
      await settle(
        () => sentCount('workspace-reconnect-request') == 1,
        'reconnect-request',
      );
      answerReconnect(
        lastSent('workspace-reconnect-request'),
        success: false,
        error: '远程 workspace 不在当前窗口中，无法重连: /w/tv-reopen',
      );
      await settle(
        () => sentCount('workspace-bridge-open', key: 'tv-reopen') == 2,
        'reopen',
      );
      final reopen = lastSent('workspace-bridge-open', key: 'tv-reopen');
      deliverBridgeReady(reopen, 'tv-reopen');
      await settle(() => session.degraded.value == null, 'recovery');
      await settle(() => taskViewCount() >= 2, 'resend after the reopen');

      final frame = taskViewFrames().last;
      expect(frame['bridgeSessionId'], reopen['bridgeSessionId']);
      expect(frame['bridgeGeneration'], reopen['bridgeGeneration']);
    });

    test('each recovery resends exactly one frame', () async {
      final session = await open('tv-once');
      requestTaskView('epoch-1');
      await client.sendMobileViewState(
        workspaceKey: 'tv-once',
        taskId: 'task-1',
      );
      await settle(() => taskViewCount() >= 1, 'first frame');
      fake.sent.clear();
      var resent = 0;

      for (var round = 0; round < 2; round++) {
        final before = session.recovered.value;
        degrade(session);
        await settle(
          () => sentCount('workspace-reconnect-request') == 1,
          'reconnect-request $round',
        );
        answerReconnect(
          lastSent('workspace-reconnect-request'),
          success: true,
        );
        await settle(
          () => session.recovered.value > before,
          'recovery $round',
        );
        resent += taskViewCount();
        expect(taskViewCount(), 1,
            reason: 'each recovery resends exactly one frame');
        fake.sent.clear();
      }
      expect(resent, 2, reason: 'two recoveries, two resends');
    });

    test('a handshake without an epoch never produces a frame', () async {
      // Old desktop: the bootstrap result carries no mobileTaskViewEpoch
      // (nothing seeds the tracker) and no request frame ever arrives. View
      // reports keep emitting the legacy frame only.
      final session = await open('old-desk');
      await client.sendMobileViewState(
        workspaceKey: 'old-desk',
        taskId: 'task-1',
      );
      await Future<void>.delayed(Duration.zero);

      expect(taskViewCount(), 0,
          reason: 'no epoch means the tracker never emits');
      expect(sentCount('mobile-view-state-update'), 2,
          reason: 'the legacy frame still goes out (open + the report)');
      expect(session.bridge['workspacePath'], 'old-desk');
    });

    test('no task-view frame once the bridge is disposed', () async {
      final session = await open('tv-disposed');
      requestTaskView('epoch-1');
      session.dispose();
      await Future<void>.delayed(Duration.zero);

      await client.sendMobileViewState(
        workspaceKey: 'tv-disposed',
        taskId: 'task-1',
      );
      await Future<void>.delayed(Duration.zero);
      expect(taskViewCount(), 0);
    });

    test('sendMobileViewState follows the reported workspace bridge', () async {
      final a = await open('tv-ws-a');
      final b = await open('tv-ws-b');
      requestTaskView('epoch-1');
      await settle(() => taskViewCount() >= 1, 'first frame through a');
      expect(taskViewFrames().single['bridgeSessionId'],
          a.transport.bridgeSessionId);

      await client.sendMobileViewState(
        workspaceKey: 'tv-ws-b',
        taskId: 'task-b',
      );
      await settle(() => taskViewCount() >= 2, 'frame through b');

      final frame = taskViewFrames().last;
      expect(frame['bridgeSessionId'], b.transport.bridgeSessionId,
          reason: 'the report re-selects the bridge of its own workspace');
      expect(frame['view'], {'workspacePath': 'tv-ws-b', 'taskId': 'task-b'});
    });

    test('a bridge keyed by identity reports the task view with its identity',
        () async {
      final opening = client.openBridge('repo-id');
      await settle(
        () => sentCount('workspace-bridge-open', key: 'repo-id') == 1,
        'bridge-open for repo-id',
      );
      deliverBridgeReady(
        lastSent('workspace-bridge-open', key: 'repo-id'),
        'repo-id',
        bridgeWorkspaceKey: 'repo-id',
        bridgeWorkspacePath: '/w/repo',
      );
      await opening;

      requestTaskView('epoch-1');
      await client.sendMobileViewState(
        workspaceKey: 'repo-id',
        taskId: 'task-1',
      );
      await settle(
        () => taskViewFrames().any((f) => f['view'] != null),
        'task-view frame with a view',
      );

      expect(taskViewFrames().last['view'], {
        'workspacePath': '/w/repo',
        'workspaceIdentity': 'repo-id',
        'taskId': 'task-1',
      });
    }, skip: '等用户裁定 P2-2');

    test('client dispose detaches the task-view recovery listener', () async {
      final stall = _StallingRelayTransport();
      final local = RemoteClient(
        paramsOf('sid=s&mid=m'),
        transportFactory: (_) => stall,
      );
      final opening = local.openBridge('tv-dispose');
      await settle(
        () => stall.sent.any((p) =>
            p['zcode_type'] == 'workspace-bridge-open' &&
            p['workspaceKey'] == 'tv-dispose'),
        'bridge-open for tv-dispose',
      );
      final openRequest = stall.sent.lastWhere(
          (p) => p['zcode_type'] == 'workspace-bridge-open');
      stall.deliver({
        'zcode_type': 'workspace-bridge-ready',
        'bridgeSessionId': openRequest['bridgeSessionId'],
        'bridge': {
          'bridgeSessionId': openRequest['bridgeSessionId'],
          'bridgeGeneration': openRequest['bridgeGeneration'],
          'workspaceKey': 'tv-dispose',
          'workspacePath': 'tv-dispose',
        },
      });
      final session = await opening;
      expect(_hasListeners(session.recovered), isTrue,
          reason: 'adoptBridge attaches the recovery listener');

      final disposing = local.dispose();
      // The synchronous head of dispose() runs through `_taskView.dispose()`
      // and parks on the payload subscription's cancel (the fake's onCancel
      // gate), so the bridge is still alive for the listener check.
      expect(_hasListeners(session.recovered), isFalse,
          reason: '_taskView.dispose must detach the listener first');
      stall.cancelGate.complete();
      await disposing;
    });
  });
}

/// A fake relay whose payload subscription parks on cancel until the test
/// releases [cancelGate]. `RemoteClient.dispose()` calls `_taskView.dispose()`
/// before `_payloadSub.cancel()`, so the pause exposes the listener state
/// between those two steps.
class _StallingRelayTransport extends FakeRelayTransport {
  final cancelGate = Completer<void>();
  late final StreamController<Map<String, dynamic>> _delayedPayloads =
      StreamController<Map<String, dynamic>>.broadcast(
    onCancel: () => cancelGate.future,
  );

  @override
  Stream<Map<String, dynamic>> get payloads => _delayedPayloads.stream;

  @override
  void deliver(Map<String, dynamic> payload) => _delayedPayloads.add(payload);

  @override
  Future<void> dispose() async {
    await _delayedPayloads.close();
    await super.dispose();
  }
}

/// `hasListeners` is protected on [ChangeNotifier]; a dynamic read keeps the
/// assertion local to the test without widening the production API.
bool _hasListeners(ValueNotifier<int> notifier) =>
    (notifier as dynamic).hasListeners as bool;
