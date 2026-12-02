import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/protocol/conversation.dart';

import '../helpers/fake_device_session.dart';

/// State-layer R3 latch (task 11-24-alignment-core-gaps): an unsupported
/// answer hides the "view output" entry for the session; transient
/// failures must NOT latch it off.
void main() {
  final params = RemoteConnectionParams.parse(
    'https://zcode.z.ai/remote/v4?sid=abc&hash=xyz&t=123&mid=m1'
    '&name=songsong&app_version=4.0.0',
  )!;

  FakeDeviceSession newSession() => FakeDeviceSession(
        deviceId: 'd1',
        params: params,
        workspaces: [
          {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
        ],
      );

  test('unsupported latches the verdict off and notifies once', () async {
    final session = newSession();
    var notified = 0;
    session.addListener(() => notified++);
    expect(session.backgroundBashOutputSupported, isTrue);

    session.backgroundBashOutputResults.add(
      const BackgroundBashOutput(kind: 'unsupported'),
    );

    final res = await session.readBackgroundBashOutput('sess-1', 'work-1');

    expect(res.isUnsupported, isTrue);
    expect(session.backgroundBashOutputSupported, isFalse);
    expect(notified, 1);
    expect(session.conversationCalls.single.$1, 'backgroundBashOutput');
    expect(session.conversationCalls.single.$2, ['sess-1', 'work-1']);

    // Once latched off, a subsequent read must short-circuit with zero wire.
    final second = await session.readBackgroundBashOutput('sess-1', 'work-2');
    expect(second.isUnsupported, isTrue);
    expect(session.conversationCalls, hasLength(1));
    expect(notified, 1);
  });

  test('a transient failure does not latch the verdict off', () async {
    final session = newSession();
    var notified = 0;
    session.addListener(() => notified++);

    session.backgroundBashOutputResults.add(
      TimeoutException('background output read timed out'),
    );

    await expectLater(
      session.readBackgroundBashOutput('sess-1', 'work-1'),
      throwsA(isA<TimeoutException>()),
    );
    expect(session.backgroundBashOutputSupported, isTrue);
    expect(notified, 0);

    session.backgroundBashOutputResults.add(
      const BackgroundBashOutput(
        kind: 'output',
        status: 'running',
        output: 'ok',
      ),
    );
    final res = await session.readBackgroundBashOutput('sess-1', 'work-1');
    expect(res.isRunning, isTrue);
    expect(res.output, 'ok');
    expect(session.backgroundBashOutputSupported, isTrue);
  });

  test('an output answer leaves the verdict on', () async {
    final session = newSession();
    session.backgroundBashOutputResults.add(
      const BackgroundBashOutput(kind: 'output', status: 'completed'),
    );

    final res = await session.readBackgroundBashOutput('sess-1', 'work-1');

    expect(res.isOutput, isTrue);
    expect(res.isRunning, isFalse);
    expect(session.backgroundBashOutputSupported, isTrue);
  });
}
