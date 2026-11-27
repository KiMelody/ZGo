// Protocol-level attachment upload tests (design 3.2 / 3.3): the in-flight
// table, abort-before-rethrow, the abort payload carrying the begin scope,
// and the 1 MiB frame-size invariant. The fake channel follows
// conversation_test.dart's per-method responder style, but answers
// asynchronously so tests can interleave an abort with an upload in flight.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/remote_client.dart';

void main() {
  late _RecordingChannels channels;
  late ConversationTransport transport;
  late List<(String, List<Object?>)> calls;

  setUp(() {
    channels = _RecordingChannels();
    transport = ConversationTransport(
      session: _FakeBridgeSession(channels),
      scope: {'workspacePath': '/repo'},
    );
    calls = channels.calls;
  });

  Map<String, dynamic> singleArgsOf(String method) => calls
      .firstWhere((c) => c.$1 == method)
      .$2
      .single as Map<String, dynamic>;

  /// Drains microtasks until [condition] holds (fakes answer with immediate
  /// futures; no fake_async in protocol tests).
  Future<void> waitFor(bool Function() condition) async {
    for (var i = 0; i < 500 && !condition(); i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(condition(), isTrue, reason: 'condition never became true');
  }

  Map<String, dynamic> beginStaging(String uploadId) => {
        'uploadId': uploadId,
        'state': 'staging',
        'nextChunkIndex': 0,
      };

  test('begin/chunk/commit happy path: onBegin reports the wire upload id '
      'and the entry leaves the table after commit', () async {
    channels.routes['attachmentBeginV4'] =
        (args) async => beginStaging((args.single as Map)['uploadId'] as String);
    channels.routes['attachmentChunkV4'] = (args) async => {
          'uploadId': (args.single as Map)['uploadId'],
          'nextChunkIndex': ((args.single as Map)['chunkIndex'] as int) + 1,
        };
    channels.routes['attachmentCommitV4'] = (args) async => {'ref': 'ref-1'};

    String? begun;
    final descriptor = await transport.attachmentPut(
      's1',
      fileName: 'a.txt',
      mime: 'text/plain',
      bytes: Uint8List.fromList([1, 2, 3]),
      onBegin: (uploadId) => begun = uploadId,
    );

    expect(descriptor['ref'], 'ref-1');
    final beginArgs = singleArgsOf('attachmentBeginV4') as Map;
    expect(begun, beginArgs['uploadId']);
    expect(
      calls.map((c) => c.$1).toList(),
      [
        'helloConversationV4',
        'initializeConversationV4',
        'attachmentBeginV4',
        'attachmentChunkV4',
        'attachmentCommitV4',
      ],
    );

    // Commit success removed the entry: nothing is in flight to abort.
    await transport.attachmentAbortInFlight('s1');
    expect(calls.where((c) => c.$1 == 'attachmentAbortV4'), isEmpty);
  });

  test('a dedupe hit (state: committed) leaves nothing to abort', () async {
    channels.routes['attachmentBeginV4'] = (args) async => {
          'uploadId': (args.single as Map)['uploadId'],
          'state': 'committed',
          'ref': 'ref-dedupe',
        };

    final descriptor = await transport.attachmentPut(
      's1',
      fileName: 'a.txt',
      mime: 'text/plain',
      bytes: Uint8List.fromList([1, 2, 3]),
    );
    expect(descriptor['ref'], 'ref-dedupe');
    expect(calls.where((c) => c.$1 == 'attachmentCommitV4'), isEmpty);

    // The dedupe hit has no staged upload server-side: a sweep sends no RPC.
    await transport.attachmentAbortInFlight('s1');
    expect(calls.where((c) => c.$1 == 'attachmentAbortV4'), isEmpty);
  });

  test('registration happens only after begin succeeds: a failed begin '
      'leaves nothing to abort', () async {
    channels.routes['attachmentBeginV4'] =
        (args) async => throw Exception('begin boom');

    await expectLater(
      transport.attachmentPut(
        's1',
        fileName: 'a.txt',
        mime: 'text/plain',
        bytes: Uint8List.fromList([1, 2, 3]),
      ),
      throwsA(predicate((e) => '$e'.contains('begin boom'))),
    );

    await transport.attachmentAbortInFlight('s1');
    expect(calls.where((c) => c.$1 == 'attachmentAbortV4'), isEmpty);
  });

  test('a chunk failure aborts the staged upload before rethrowing, with '
      'the begin scope in the abort payload', () async {
    channels.routes['attachmentBeginV4'] =
        (args) async => beginStaging((args.single as Map)['uploadId'] as String);
    channels.routes['attachmentChunkV4'] = (args) async {
      final chunkIndex = ((args.single as Map)['chunkIndex'] as int);
      if (chunkIndex == 1) throw Exception('chunk boom');
      return {'uploadId': (args.single as Map)['uploadId'], 'nextChunkIndex': 1};
    };

    // Two chunks: chunk 0 succeeds, chunk 1 throws.
    await expectLater(
      transport.attachmentPut(
        's1',
        fileName: 'a.bin',
        mime: 'application/octet-stream',
        bytes: Uint8List(ConversationTransport.attachmentChunkBytes + 1),
      ),
      throwsA(predicate((e) => '$e'.contains('chunk boom'))),
    );

    expect(
      calls.where((c) => c.$1.startsWith('attachment')).map((c) => c.$1),
      [
        'attachmentBeginV4',
        'attachmentChunkV4',
        'attachmentChunkV4',
        'attachmentAbortV4',
      ],
    );

    final beginArgs = singleArgsOf('attachmentBeginV4') as Map;
    final abortArgs = singleArgsOf('attachmentAbortV4') as Map;
    // Workspace fields + the three base keys, like begin/chunk/commit; the
    // connection id is the one the upload began with.
    expect(abortArgs.keys.toSet(), {
      'workspacePath',
      'connectionId',
      'uploadId',
      'sessionId',
    });
    expect(abortArgs['workspacePath'], beginArgs['workspacePath']);
    expect(abortArgs['connectionId'], beginArgs['connectionId']);
    expect(abortArgs['uploadId'], beginArgs['uploadId']);
    expect(abortArgs['sessionId'], 's1');

    // The abort removed the entry: a second sweep sends nothing.
    await transport.attachmentAbortInFlight('s1');
    expect(
      calls.where((c) => c.$1 == 'attachmentAbortV4').length,
      1,
    );
  });

  test('a missing abort method is swallowed: the original failure still '
      'propagates', () async {
    channels.routes['attachmentBeginV4'] =
        (args) async => beginStaging((args.single as Map)['uploadId'] as String);
    channels.routes['attachmentChunkV4'] =
        (args) async => throw Exception('chunk boom');
    channels.routes['attachmentAbortV4'] = (args) async => throw ChannelRpcError(
          'Method not found: attachmentAbortV4',
          const {'message': 'Method not found: attachmentAbortV4'},
        );

    await expectLater(
      transport.attachmentPut(
        's1',
        fileName: 'a.txt',
        mime: 'text/plain',
        bytes: Uint8List.fromList([1, 2, 3]),
      ),
      throwsA(predicate((e) => '$e'.contains('chunk boom'))),
    );
    expect(calls.where((c) => c.$1 == 'attachmentAbortV4'), hasLength(1));
  });

  test('a direct abort of an in-flight upload sends one payload with the '
      'begin workspace (the removal path)', () async {
    final chunkGate = Completer<void>();
    channels.routes['attachmentBeginV4'] = (args) async =>
        beginStaging((args.single as Map)['uploadId'] as String);
    channels.routes['attachmentChunkV4'] = (args) async {
      await chunkGate.future;
      throw Exception('aborted');
    };

    String? uploadId;
    final put = transport.attachmentPut(
      's1',
      fileName: 'a.txt',
      mime: 'text/plain',
      bytes: Uint8List.fromList([1]),
      onBegin: (id) => uploadId = id,
    );
    await waitFor(() => calls.any((c) => c.$1 == 'attachmentChunkV4'));

    await transport.attachmentAbort('s1', uploadId!);
    expect(calls.where((c) => c.$1 == 'attachmentAbortV4'), hasLength(1));
    final abortArgs = singleArgsOf('attachmentAbortV4');
    expect(abortArgs.keys.toSet(), {
      'workspacePath',
      'connectionId',
      'uploadId',
      'sessionId',
    });
    final beginArgs = singleArgsOf('attachmentBeginV4');
    expect(abortArgs['workspacePath'], beginArgs['workspacePath']);
    expect(abortArgs['uploadId'], uploadId);
    expect(abortArgs['sessionId'], 's1');

    chunkGate.complete();
    await expectLater(
      put,
      throwsA(predicate((e) => '$e'.contains('aborted'))),
    );
    // The upload's own catch found the entry already gone: no second RPC.
    expect(calls.where((c) => c.$1 == 'attachmentAbortV4'), hasLength(1));
  });

  test('attachmentAbortInFlight aborts every in-flight upload of the '
      'session', () async {
    final chunkGate = Completer<void>();
    var uploads = 0;
    channels.routes['attachmentBeginV4'] = (args) async {
      uploads++;
      return beginStaging((args.single as Map)['uploadId'] as String);
    };
    channels.routes['attachmentChunkV4'] = (args) async {
      await chunkGate.future;
      return {
        'uploadId': (args.single as Map)['uploadId'],
        'nextChunkIndex': ((args.single as Map)['chunkIndex'] as int) + 1,
      };
    };
    channels.routes['attachmentCommitV4'] = (args) async => {'ref': 'ref-1'};

    final first = transport.attachmentPut(
      's1',
      fileName: 'a.txt',
      mime: 'text/plain',
      bytes: Uint8List.fromList([1]),
    );
    final second = transport.attachmentPut(
      's1',
      fileName: 'b.txt',
      mime: 'text/plain',
      bytes: Uint8List.fromList([2]),
    );

    await waitFor(
      () => calls.where((c) => c.$1 == 'attachmentChunkV4').length == 2,
    );
    expect(uploads, 2);

    await transport.attachmentAbortInFlight('s1');

    final aborts = calls
        .where((c) => c.$1 == 'attachmentAbortV4')
        .map((c) => c.$2.single)
        .toList();
    expect(aborts, hasLength(2));
    expect(
      aborts.map((a) => (a as Map)['uploadId']).toSet(),
      {
        for (final c in calls.where((c) => c.$1 == 'attachmentBeginV4'))
          (c.$2.single as Map)['uploadId'],
      },
    );
    expect(aborts.every((a) => (a as Map)['sessionId'] == 's1'), isTrue);

    // Let both uploads finish: the aborted entries are gone, so completion
    // adds no further aborts.
    chunkGate.complete();
    await first;
    await second;
    expect(calls.where((c) => c.$1 == 'attachmentAbortV4'), hasLength(2));
  });

  test('frame-size invariant: the largest chunk, encoded as an official '
      'wire frame, stays below the desktop 1 MiB cap', () async {
    channels.routes['attachmentBeginV4'] =
        (args) async => beginStaging((args.single as Map)['uploadId'] as String);
    channels.routes['attachmentChunkV4'] = (args) async => {
          'uploadId': (args.single as Map)['uploadId'],
          'nextChunkIndex': ((args.single as Map)['chunkIndex'] as int) + 1,
        };
    channels.routes['attachmentCommitV4'] = (args) async => {'ref': 'ref-1'};

    // One byte over a chunk: the first chunk is exactly attachmentChunkBytes.
    await transport.attachmentPut(
      's1',
      fileName: 'a.bin',
      mime: 'application/octet-stream',
      bytes: Uint8List(ConversationTransport.attachmentChunkBytes + 1),
    );

    expect(
      ConversationTransport.attachmentChunkBytes,
      lessThanOrEqualTo(512 * 1024),
    );
    final chunkArgs = singleArgsOf('attachmentChunkV4') as Map;
    expect(
      base64.decode(chunkArgs['dataBase64'] as String).length,
      ConversationTransport.attachmentChunkBytes,
    );
    // The official precheck encodes {id, method, params} (fixed 32-char id,
    // kI in the desktop bundle); mirror that shape for the frame size.
    final frame = jsonEncode({
      'id': '9' * 32,
      'method': 'attachmentChunkV4',
      'params': chunkArgs,
    });
    expect(utf8.encode(frame).length, lessThan(1024 * 1024));
  });
}

/// Answers hello/initialize itself and routes every other method through
/// [routes], recording (method, args) in call order *before* the handler
/// runs (so a blocked handler still shows up in the sequence).
class _RecordingChannels extends ChannelClient {
  _RecordingChannels()
      : super(sendBody: _discardBody);

  static void _discardBody(Uint8List body) {}

  final List<(String, List<Object?>)> calls = [];
  final Map<String, Future<dynamic> Function(List<Object?> args)> routes = {};

  @override
  Future<dynamic> call(
    String channel,
    String method,
    List<Object?> args, {
    Duration timeout = const Duration(seconds: 30),
  }) {
    calls.add((method, args));
    if (method == 'helloConversationV4') {
      return Future.value(const {'connectionId': 'conn-1'});
    }
    final route = routes[method];
    if (route != null) return route(args);
    return Future.value(const {'status': 'accepted'});
  }
}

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
