import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/connection_params.dart';

import '../helpers/fake_device_session.dart';

/// State-layer workflow controls (task 11-24-alignment-workflow-controls
/// Wave 1): three INDEPENDENT capability latches, each flipped only by a
/// `fault.command.capabilityUnsupported` ack; business rejections keep the
/// capability on; a latched-off command short-circuits with zero wire.
/// Fallback reads degrade to empty lists.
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

  const refusal = {
    'status': 'rejected',
    'reasonCode': 'fault.command.capabilityUnsupported',
  };

  group('cancel', () {
    test('sends the workId and keeps the capability on an accepted ack',
        () async {
      final session = newSession();
      expect(session.workflowCancelSupported, isTrue);

      final ack =
          await session.cancelWorkflowRun('sess-1', workId: 'run-1');

      expect(ack['status'], 'accepted');
      expect(session.workflowCancelSupported, isTrue);
      expect(session.conversationCalls.single.$1, 'cancelBackgroundWork');
      expect(session.conversationCalls.single.$2, ['sess-1', 'run-1']);
    });

    test('capabilityUnsupported latches off and the next call sends zero '
        'wire', () async {
      final session = newSession();
      var notified = 0;
      session.addListener(() => notified++);
      session.cancelBackgroundWorkResults.add(refusal);

      final ack = await session.cancelWorkflowRun('sess-1', workId: 'run-1');

      expect(ack, refusal);
      expect(session.workflowCancelSupported, isFalse);
      expect(notified, 1);
      expect(session.conversationCalls, hasLength(1));

      final second = await session.cancelWorkflowRun('sess-1', workId: 'run-2');

      expect(second, refusal);
      expect(session.conversationCalls, hasLength(1));
      expect(notified, 1);
    });

    test('a business rejection does not disable the capability', () async {
      final session = newSession();
      session.cancelBackgroundWorkResults.add(const {
        'status': 'rejected',
        'reasonCode': 'fault.command.backgroundWorkCancelRejected.not_running',
      });

      final ack = await session.cancelWorkflowRun('sess-1', workId: 'run-1');

      expect(ack['status'], 'rejected');
      expect(session.workflowCancelSupported, isTrue);
    });
  });

  group('resume', () {
    test('sends {workId, name} to resumeWorkflowRun', () async {
      final session = newSession();

      final ack = await session.resumeWorkflowRun(
        'sess-1',
        workId: 'run-1',
        name: '继续重构',
      );

      expect(ack['status'], 'accepted');
      expect(session.workflowResumeSupported, isTrue);
      expect(session.conversationCalls.single.$1, 'resumeWorkflowRun');
      expect(session.conversationCalls.single.$2, ['sess-1', 'run-1', '继续重构']);
    });

    test('omits an absent name', () async {
      final session = newSession();

      await session.resumeWorkflowRun('sess-1', workId: 'run-1');

      expect(session.conversationCalls.single.$2, ['sess-1', 'run-1', null]);
    });

    test('capabilityUnsupported latches resume only', () async {
      final session = newSession();
      var notified = 0;
      session.addListener(() => notified++);
      session.resumeWorkflowRunResults.add(refusal);

      final ack =
          await session.resumeWorkflowRun('sess-1', workId: 'run-1');

      expect(ack, refusal);
      expect(session.workflowResumeSupported, isFalse);
      expect(notified, 1);
      expect(session.workflowCancelSupported, isTrue);
      expect(session.workflowAmendSettingsSupported, isTrue);

      final second =
          await session.resumeWorkflowRun('sess-1', workId: 'run-2');

      expect(second, refusal);
      expect(session.conversationCalls, hasLength(1));
      expect(notified, 1);
    });

    test('a business rejection (not_resumable) keeps the capability', () async {
      final session = newSession();
      session.resumeWorkflowRunResults.add(const {
        'status': 'rejected',
        'reasonCode': 'fault.command.workflowRunResumeRejected.not_resumable',
      });

      await session.resumeWorkflowRun('sess-1', workId: 'run-1');

      expect(session.workflowResumeSupported, isTrue);
    });
  });

  group('amend settings', () {
    test('sends both supplied fields', () async {
      final session = newSession();

      final ack = await session.amendWorkflowRunSettings(
        'sess-1',
        workId: 'run-1',
        subagentModel: 'glm-5',
        maxConcurrency: 2,
      );

      expect(ack['status'], 'accepted');
      expect(session.workflowAmendSettingsSupported, isTrue);
      expect(session.conversationCalls.single.$1, 'amendWorkflowRunSettings');
      expect(
        session.conversationCalls.single.$2,
        ['sess-1', 'run-1', 'glm-5', 2, false],
      );
    });

    test('forwards useSessionModel unchanged', () async {
      final session = newSession();

      await session.amendWorkflowRunSettings(
        'sess-1',
        workId: 'run-1',
        useSessionModel: true,
      );

      expect(session.conversationCalls.single.$1, 'amendWorkflowRunSettings');
      expect(
        session.conversationCalls.single.$2,
        ['sess-1', 'run-1', null, null, true],
      );
    });

    test('capabilityUnsupported latches amend only', () async {
      final session = newSession();
      var notified = 0;
      session.addListener(() => notified++);
      session.amendWorkflowRunSettingsResults.add(refusal);

      final ack = await session.amendWorkflowRunSettings(
        'sess-1',
        workId: 'run-1',
        maxConcurrency: 1,
      );

      expect(ack, refusal);
      expect(session.workflowAmendSettingsSupported, isFalse);
      expect(notified, 1);
      expect(session.workflowCancelSupported, isTrue);
      expect(session.workflowResumeSupported, isTrue);

      await session.amendWorkflowRunSettings('sess-1', workId: 'run-2');

      expect(session.conversationCalls, hasLength(1));
      expect(notified, 1);
    });

    test('unchanged / not_configurable rejections keep the capability',
        () async {
      final session = newSession();
      session.amendWorkflowRunSettingsResults.add(const {
        'status': 'rejected',
        'reasonCode': 'fault.command.workflowRunSettingsRejected.unchanged',
      });

      await session.amendWorkflowRunSettings(
        'sess-1',
        workId: 'run-1',
        maxConcurrency: 2,
      );

      expect(session.workflowAmendSettingsSupported, isTrue);
    });
  });

  group('disposed guard', () {
    test('control commands throw and reads answer empty after dispose',
        () async {
      final session = newSession();
      await session.dispose();
      expect(session.debugDisposed, isTrue);

      await expectLater(
        session.cancelWorkflowRun('sess-1', workId: 'run-1'),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        session.resumeWorkflowRun('sess-1', workId: 'run-1'),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        session.amendWorkflowRunSettings('sess-1', workId: 'run-1'),
        throwsA(isA<StateError>()),
      );

      expect(await session.fetchWorkflowRuns('sess-1'), isEmpty);
      expect(
        await session.fetchWorkflowRunArtifacts('sess-1', runId: 'run-1'),
        isEmpty,
      );
      expect(session.conversationCalls, isEmpty);
    });
  });

  group('fallback reads', () {
    test('fetchWorkflowRuns forwards the limit', () async {
      final session = newSession();
      session.workflowRunsResults.add([
        {'runId': 'run-1', 'status': 'running'},
        {'runId': 'run-2', 'status': 'stopped'},
      ]);

      final runs = await session.fetchWorkflowRuns('sess-1', limit: 32);

      expect(runs, hasLength(2));
      expect(runs.last['status'], 'stopped');
      expect(session.conversationCalls.single.$1, 'conversationWorkflowRunsV4');
      expect(session.conversationCalls.single.$2, ['sess-1', 32]);
    });

    test('fetchWorkflowRuns degrades to [] when the read throws', () async {
      final session = newSession();
      session.workflowRunsResults.add(
        StateError('not connected'),
      );

      expect(await session.fetchWorkflowRuns('sess-1'), isEmpty);
    });

    test('fetchWorkflowRunArtifacts forwards the runId', () async {
      final session = newSession();
      session.workflowRunArtifactsResults.add([
        {
          'id': 'art-1',
          'kind': 'file',
          'versions': [
            {'version': 1, 'bytes': 42},
          ],
        },
      ]);

      final artifacts =
          await session.fetchWorkflowRunArtifacts('sess-1', runId: 'run-1');

      expect(artifacts.single['id'], 'art-1');
      expect(
        session.conversationCalls.single.$1,
        'conversationWorkflowRunArtifactsV4',
      );
      expect(session.conversationCalls.single.$2, ['sess-1', 'run-1']);
    });

    test('fetchWorkflowRunArtifacts degrades to [] when the read throws',
        () async {
      final session = newSession();
      session.workflowRunArtifactsResults.add(
        StateError('not connected'),
      );

      expect(
        await session.fetchWorkflowRunArtifacts('sess-1', runId: 'run-1'),
        isEmpty,
      );
    });
  });
}
