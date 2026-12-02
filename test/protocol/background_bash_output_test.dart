import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/ipc_codec.dart';
import 'package:zgo/protocol/remote_client.dart' show BridgeSession;

/// R3 background activity output (task 11-24-alignment-core-gaps): the v4
/// read is runtime-probed, and only a tightened unknown-method verdict (or
/// an explicit `kind:'unsupported'` body) degrades. Everything else
/// propagates so the state layer never latches the feature off on a
/// transient failure.
void main() {
  test('parses an output answer and sends {...scope, sessionId, workId}',
      () async {
    final wire = _Wire((_) => const {
          'kind': 'output',
          'status': 'running',
          'output': 'line-1\nline-2',
        });

    final res =
        await wire.transport.backgroundBashOutput('sess-1', workId: 'work-1');

    expect(res.kind, 'output');
    expect(res.isOutput, isTrue);
    expect(res.isRunning, isTrue);
    expect(res.status, 'running');
    expect(res.output, 'line-1\nline-2');

    final args = wire.callArgs('backgroundBashOutputV4');
    expect(args, hasLength(1));
    expect(args.single, {
      'workspacePath': '/repo/app',
      'workspaceIdentity': 'app-id',
      'sessionId': 'sess-1',
      'workId': 'work-1',
    });
  });

  test('Method not found naming backgroundBashOutputV4 degrades', () async {
    final wire = _Wire(
      (_) =>
          throw ChannelRpcError('Method not found: backgroundBashOutputV4', null),
    );

    final res =
        await wire.transport.backgroundBashOutput('sess-1', workId: 'work-1');

    expect(res.isUnsupported, isTrue);
    expect(res.isOutput, isFalse);
  });

  test("a kind:'unsupported' body degrades", () async {
    final wire = _Wire((_) => const {
          'kind': 'unsupported',
          'workId': 'work-1',
        });

    final res =
        await wire.transport.backgroundBashOutput('sess-1', workId: 'work-1');

    expect(res.isUnsupported, isTrue);
  });

  test('a bare not-found message does NOT degrade', () async {
    final wire = _Wire(
      (_) => throw ChannelRpcError('not found', null),
    );

    await expectLater(
      wire.transport.backgroundBashOutput('sess-1', workId: 'work-1'),
      throwsA(isA<ChannelRpcError>()),
    );
  });

  test('transient RPC errors propagate unchanged', () async {
    final wire = _Wire(
      (_) => throw ChannelRpcError('relay link closed', null),
    );

    await expectLater(
      wire.transport.backgroundBashOutput('sess-1', workId: 'work-1'),
      throwsA(
        isA<ChannelRpcError>().having(
          (e) => e.message,
          'message',
          contains('relay link closed'),
        ),
      ),
    );
  });
}

/// Capturing harness: a [ConversationTransport] over a fake bridge whose
/// channel client answers every RPC from [respond], recording the calls.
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

/// Bridge stand-in for transport-level RPC tests: only [channels],
/// [recovered], [degraded] and [waitHealthy] are real.
class _FakeBridgeSession implements BridgeSession {
  _FakeBridgeSession(this.channels);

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
