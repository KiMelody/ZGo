import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/ipc_codec.dart';
import 'package:zgo/protocol/remote_client.dart' show BridgeSession;

/// Workflow-run controls + fallback reads (task
/// 11-24-alignment-workflow-controls Wave 1, research
/// workflow-controls-evidence §R1/§R2):
///
/// - `cancelBackgroundWork` / `resumeWorkflowRun` /
///   `amendWorkflowRunSettings` are V4 envelope commands; payloads are
///   pinned by positive AND negative assertions (protocol-guidelines §7).
/// - `fault.command.capabilityUnsupported` arrives as a rejected ack, never
///   an exception, and only that exact pair may disable a capability.
/// - `conversationWorkflowRunsV4` / `conversationWorkflowRunArtifactsV4`
///   ride the `zcode-agent` channel with one argument object; `limit` clamps
///   to 1..64 and unsupported reads degrade to an empty list.
void main() {
  group('workflow control commands', () {
    test('cancelBackgroundWork sends {workId} and keeps the raw ack', () async {
      final t = _RecordingTransport();

      final ack = await t.cancelBackgroundWork('s1', 'run-1') as Map;

      expect(t.commands.single.$1, 'cancelBackgroundWork');
      expect(t.commands.single.$2, {'workId': 'run-1'});
      expect(ack['status'], 'accepted');
    });

    test('stopSubagent sends the strict {taskId, executionId} pair', () async {
      final t = _RecordingTransport();

      final ack = await t.stopSubagent(
        's1',
        taskId: 'task-1',
        executionId: 'exec-1',
      );

      final call = t.commands.single;
      expect(call.$1, 'stopSubagent');
      expect(call.$2, {'taskId': 'task-1', 'executionId': 'exec-1'});
      // Negative assertions: sessionId / workId never ride the payload (the
      // official schema is `.strict()` over exactly these two keys).
      expect(call.$2.keys.toSet(), {'taskId', 'executionId'});
      expect(call.$2.containsKey('sessionId'), isFalse);
      expect(call.$2.containsKey('workId'), isFalse);
      expect(ack['status'], 'accepted');
    });

    test('stopSubagent answers the raw ack map for caller classification',
        () async {
      final t = _RecordingTransport()
        ..ack = const {
          'status': 'rejected',
          'reasonCode': 'fault.command.capabilityUnsupported',
        };

      final ack = await t.stopSubagent(
        's1',
        taskId: 'task-1',
        executionId: 'exec-1',
      );

      expect(ack['status'], 'rejected');
      expect(ack['reasonCode'], 'fault.command.capabilityUnsupported');
      expect(t.commands, hasLength(1));
    });

    test('resumeWorkflowRun sends {workId, name}', () async {
      final t = _RecordingTransport();

      final ack = await t.resumeWorkflowRun(
        's1',
        workId: 'run-1',
        name: '架构重构',
      );

      expect(t.commands.single.$1, 'resumeWorkflowRun');
      expect(t.commands.single.$2, {'workId': 'run-1', 'name': '架构重构'});
      expect(ack['status'], 'accepted');
    });

    test('resumeWorkflowRun omits an absent or empty name', () async {
      final t = _RecordingTransport();

      await t.resumeWorkflowRun('s1', workId: 'run-1');
      await t.resumeWorkflowRun('s1', workId: 'run-1', name: '');

      expect(t.commands, hasLength(2));
      for (final c in t.commands) {
        expect(c.$2, {'workId': 'run-1'});
        // Negative assertion: no stray name field, no null placeholder.
        expect(c.$2.containsKey('name'), isFalse);
        expect(c.$2.containsKey('label'), isFalse);
      }
    });

    test('amendWorkflowRunSettings sends only the supplied fields', () async {
      final t = _RecordingTransport();

      await t.amendWorkflowRunSettings(
        's1',
        workId: 'run-1',
        subagentModel: 'glm-5',
        maxConcurrency: 3,
      );
      await t.amendWorkflowRunSettings('s1', workId: 'run-1');
      await t.amendWorkflowRunSettings(
        's1',
        workId: 'run-1',
        maxConcurrency: 1,
      );
      await t.amendWorkflowRunSettings(
        's1',
        workId: 'run-1',
        subagentModel: 'glm-5',
      );

      expect(t.commands.map((c) => c.$1).toSet(), {'amendWorkflowRunSettings'});
      expect(t.commands[0].$2, {
        'workId': 'run-1',
        'subagentModel': 'glm-5',
        'maxConcurrency': 3,
      });
      expect(t.commands[1].$2, {'workId': 'run-1'});
      expect(t.commands[2].$2, {'workId': 'run-1', 'maxConcurrency': 1});
      expect(t.commands[3].$2, {'workId': 'run-1', 'subagentModel': 'glm-5'});
      // Negative assertion: an absent field never ships as null.
      expect(t.commands[1].$2.containsKey('subagentModel'), isFalse);
      expect(t.commands[1].$2.containsKey('maxConcurrency'), isFalse);
      expect(t.commands[2].$2.containsKey('subagentModel'), isFalse);
      expect(t.commands[3].$2.containsKey('maxConcurrency'), isFalse);
    });

    test('amendWorkflowRunSettings useSessionModel sends an explicit null',
        () async {
      final t = _RecordingTransport();

      await t.amendWorkflowRunSettings(
        's1',
        workId: 'run-1',
        useSessionModel: true,
      );

      expect(t.commands.single.$1, 'amendWorkflowRunSettings');
      expect(t.commands.single.$2, {
        'workId': 'run-1',
        // Explicit null is the official "switch to session model" signal;
        // omission means "keep the run's current model".
        'subagentModel': null,
      });
      expect(t.commands.single.$2.containsKey('subagentModel'), isTrue);
      expect(t.commands.single.$2.containsKey('maxConcurrency'), isFalse);
    });

    test('a capability-unsupported ack keeps its reason code intact', () async {
      final t = _RecordingTransport()
        ..ack = const {
          'status': 'rejected',
          'reasonCode': 'fault.command.capabilityUnsupported',
        };

      final ack = await t.resumeWorkflowRun('s1', workId: 'run-1');

      expect(ack['status'], 'rejected');
      expect(ack['reasonCode'], 'fault.command.capabilityUnsupported');
    });
  });

  group('isCapabilityUnsupportedAck', () {
    test('matches the rejected + capabilityUnsupported pair', () {
      expect(
        isCapabilityUnsupportedAck(const {
          'status': 'rejected',
          'reasonCode': 'fault.command.capabilityUnsupported',
        }),
        isTrue,
      );
    });

    test('business rejections do not match', () {
      expect(
        isCapabilityUnsupportedAck(const {
          'status': 'rejected',
          'reasonCode': 'fault.command.workflowRunResumeRejected.not_found',
        }),
        isFalse,
      );
      expect(
        isCapabilityUnsupportedAck(const {
          'status': 'rejected',
          'reasonCode': 'fault.command.workflowRunSettingsRejected.unchanged',
        }),
        isFalse,
      );
    });

    test('accepted / noop / missing reason do not match', () {
      expect(isCapabilityUnsupportedAck(const {'status': 'accepted'}), isFalse);
      expect(isCapabilityUnsupportedAck(const {'status': 'noop'}), isFalse);
      expect(
        isCapabilityUnsupportedAck(const {
          'status': 'rejected',
          'message': 'unsupported',
        }),
        isFalse,
      );
      expect(isCapabilityUnsupportedAck(const {}), isFalse);
    });
  });

  group('workflow fallback reads', () {
    test('conversationWorkflowRunsV4 sends {...scope, sessionId}', () async {
      final wire = _Wire(
        (_) => const {
          'runs': [
            {'runId': 'run-1', 'status': 'running', 'resumable': false},
            {'runId': 'run-2', 'status': 'stopped', 'resumable': true},
          ],
        },
      );

      final runs = await wire.transport.conversationWorkflowRunsV4('sess-1');

      expect(runs, hasLength(2));
      expect(runs.first['runId'], 'run-1');
      expect(runs.last['resumable'], isTrue);

      final args = wire.callArgs('conversationWorkflowRunsV4');
      expect(args.single, {
        'workspacePath': '/repo/app',
        'workspaceIdentity': 'app-id',
        'sessionId': 'sess-1',
      });
      // Negative assertion: limit stays off the payload when not supplied.
      expect(args.single.containsKey('limit'), isFalse);
      expect(args.single.containsKey('runId'), isFalse);
    });

    test('conversationWorkflowRunsV4 clamps limit to 1..64', () async {
      final wire = _Wire((_) => const {'runs': []});

      await wire.transport.conversationWorkflowRunsV4('sess-1', limit: 0);
      await wire.transport.conversationWorkflowRunsV4('sess-1', limit: 100);
      await wire.transport.conversationWorkflowRunsV4('sess-1', limit: 7);

      final args = wire.callArgs('conversationWorkflowRunsV4');
      expect(args, hasLength(3));
      expect(args[0]['limit'], 1);
      expect(args[1]['limit'], 64);
      expect(args[2]['limit'], 7);
    });

    test('conversationWorkflowRunsV4 accepts a bare list answer', () async {
      final wire = _Wire(
        (_) => [
          {'runId': 'run-1', 'status': 'running'},
        ],
      );

      final runs = await wire.transport.conversationWorkflowRunsV4('sess-1');

      expect(runs.single['runId'], 'run-1');
    });

    test('conversationWorkflowRunsV4 degrades to [] when the method is '
        'missing', () async {
      final wire = _Wire(
        (_) => throw ChannelRpcError(
          'Method not found: conversationWorkflowRunsV4',
          null,
        ),
      );

      final runs = await wire.transport.conversationWorkflowRunsV4('sess-1');

      expect(runs, isEmpty);
    });

    test('conversationWorkflowRunArtifactsV4 sends {scope, sessionId, '
        'runId}', () async {
      final wire = _Wire(
        (_) => const {
          'artifacts': [
            {
              'id': 'art-1',
              'kind': 'file',
              'version': 2,
              'versions': [
                {'version': 1, 'bytes': 10},
                {'version': 2, 'bytes': 42},
              ],
            },
          ],
        },
      );

      final artifacts = await wire.transport
          .conversationWorkflowRunArtifactsV4('sess-1', runId: 'run-1');

      expect(artifacts.single['id'], 'art-1');
      expect(artifacts.single['kind'], 'file');

      final args = wire.callArgs('conversationWorkflowRunArtifactsV4');
      expect(args.single, {
        'workspacePath': '/repo/app',
        'workspaceIdentity': 'app-id',
        'sessionId': 'sess-1',
        'runId': 'run-1',
      });
      // Negative assertion: no limit on the artifact read.
      expect(args.single.containsKey('limit'), isFalse);
    });

    test('conversationWorkflowRunArtifactsV4 degrades to [] on a channel '
        'rejection', () async {
      final wire = _Wire(
        (_) => throw ChannelRpcError(
          'channel zcode-agent timed out after 1000ms',
          null,
        ),
      );

      final artifacts = await wire.transport
          .conversationWorkflowRunArtifactsV4('sess-1', runId: 'run-1');

      expect(artifacts, isEmpty);
    });
  });
}

/// Envelope-command recorder: overrides [ConversationTransport.sendCommand]
/// and answers [ack] so payload assertions never touch the wire.
class _RecordingTransport extends ConversationTransport {
  _RecordingTransport() : super(session: _FakeBridgeSession(), scope: const {});

  final List<(String, Map<String, dynamic>)> commands = [];

  /// Ack answered to every command (default plain accepted).
  Map<String, dynamic> ack = const {'status': 'accepted'};

  @override
  Future<dynamic> sendCommand(
    String? sessionId,
    String type,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 30),
    Map<String, dynamic>? channelExtra,
    int attempt = 0,
    String? rootCommandId,
    bool reconcile = true,
    String? supersedeCommandId,
    DateTime? ledgerSentAt,
    int notFoundRetries = 0,
  }) async {
    commands.add((type, payload));
    return ack;
  }
}

/// Capturing harness for the channel reads: a [ConversationTransport] over a
/// fake bridge whose channel client answers every RPC from [respond] and
/// records the calls (mirrors background_bash_output_test's `_Wire`).
class _Wire {
  _Wire(Object? Function(String method) respond) {
    final calls = <(String, String, List<Object?>)>[];
    transport = ConversationTransport(
      session: _FakeBridgeSession(
        _channelClient((channel, method, args) {
          calls.add((channel, method, args));
          if (method == 'helloConversationV4' ||
              method == 'initializeConversationV4') {
            return const {'connectionId': 'conn-test'};
          }
          return respond(method);
        }),
      ),
      scope: const {
        'workspacePath': '/repo/app',
        'workspaceIdentity': 'app-id',
      },
    );
    _calls = calls;
  }

  late final ConversationTransport transport;
  late final List<(String, String, List<Object?>)> _calls;

  /// Channel parameters of every call to [method], in order.
  List<Map<String, dynamic>> callArgs(String method) => [
        for (final c in _calls)
          if (c.$2 == method) c.$3.single as Map<String, dynamic>,
      ];
}

/// Channel client that resolves every `call` synchronously out of [respond];
/// a throw becomes a resPromiseError frame (channel rejection).
ChannelClient _channelClient(
  Object? Function(String channel, String method, List<Object?> args) respond,
) {
  late final ChannelClient client;
  client = ChannelClient(sendBody: (body) {
    final reader = ValueReader(body);
    final header = decodeValue(reader) as List;
    final arg = decodeValue(reader);
    final id = header[1] as int;
    Object? payload;
    var type = ChannelClient.resPromiseSuccess;
    try {
      payload = respond(
        '${header[2]}',
        '${header[3]}',
        arg is List ? arg : <Object?>[arg],
      );
    } catch (e) {
      type = ChannelClient.resPromiseError;
      payload = {'message': '$e'};
    }
    final w = ValueWriter();
    encodeValue(w, [type, id]);
    encodeValue(w, payload);
    client.handleMessage(w.toBytes());
  });
  final init = ValueWriter();
  encodeValue(init, [ChannelClient.resInitialize, 0]);
  client.handleMessage(init.toBytes());
  return client;
}

/// Bridge stand-in: [channels], [recovered], [degraded] and [waitHealthy]
/// are the only members the transport touches.
class _FakeBridgeSession implements BridgeSession {
  _FakeBridgeSession([ChannelClient? channels])
    : channels = channels ?? ChannelClient(sendBody: (_) {});

  @override
  final ChannelClient channels;

  @override
  final ValueNotifier<int> recovered = ValueNotifier(0);

  @override
  final ValueNotifier<String?> degraded = ValueNotifier(null);

  @override
  DateTime? lastDegradedAt;

  @override
  void markDegraded(String reason) {
    lastDegradedAt = DateTime.now();
    degraded.value = reason;
  }

  @override
  Future<void> waitHealthy({
    Duration timeout = const Duration(seconds: 45),
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
