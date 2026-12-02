import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/window_controller.dart';

void main() {
  const previewAnswer = {
    'sessionId': 'a1',
    'revision': 'rev-7',
    'sessionIds': ['a1', 'a1-fork', 'a1-fork-2'],
    'forks': [
      {'sessionId': 'a1-fork', 'title': 'fork'},
    ],
    'retainedArtifacts': [
      {
        'sessionId': 'a1-fork',
        'artifactId': 'file-1',
        'fileName': 'notes.md',
        'referrers': <Object?>[],
      },
    ],
    'deletedFiles': 4,
    'blockedReason': 'running',
    'incomplete': true,
    'completed': false,
  };

  test('preview: parses the official answer; forks and retained artifacts are '
      'parsed (title/referrers kept for the keep-section copy), deletedFiles '
      'is kept for the deleteItem copy', () async {
    final calls = <(String, String, List<Object?>)>[];
    final port = WindowControllerPort(
      (channel, method, args) async {
        calls.add((channel, method, args));
        return previewAnswer;
      },
      scope: (_) => {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
    );

    final preview = await port.previewArchivedDeletion('a1');
    expect(calls.single.$1, 'window-controller');
    expect(calls.single.$2, 'previewArchivedTaskDeletion');
    expect(preview.revision, 'rev-7');
    expect(preview.sessionIds, ['a1', 'a1-fork', 'a1-fork-2']);
    expect(preview.blockedReason, 'running');
    expect(preview.incomplete, isTrue);
    expect(preview.deletedFiles, 4);
    expect(preview.forks, hasLength(1));
    expect(preview.forks.single.sessionId, 'a1-fork');
    expect(preview.forks.single.title, 'fork');
    expect(preview.retainedArtifacts, hasLength(1));
    final artifact = preview.retainedArtifacts.single;
    expect(artifact.sessionId, 'a1-fork');
    expect(artifact.artifactId, 'file-1');
    expect(artifact.fileName, 'notes.md');
    expect(artifact.referrers, isEmpty, reason: 'no referrers in the answer');
  });

  test('preview: strict address payload is exactly address{workspacePath, '
      'workspaceIdentity, taskId} — extra keys are rejected desktop-side, '
      'so the port must never send them', () async {
    final calls = <(String, List<Object?>)>[];
    final port = WindowControllerPort(
      (channel, method, args) async {
        calls.add((method, args));
        return previewAnswer;
      },
      scope: (_) => {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
    );

    await port.previewArchivedDeletion('a1');
    final payload = (calls.single.$2.single as Map).cast<String, Object?>();
    expect(payload.keys.toSet(), {'address'});
    final address = (payload['address'] as Map).cast<String, Object?>();
    expect(address, {
      'workspacePath': '/repo/app',
      'workspaceIdentity': 'app-id',
      'taskId': 'a1',
    });
    expect(address.keys.toSet(), {'workspacePath', 'workspaceIdentity', 'taskId'});
    for (final forbidden in const [
      'sourceServerId',
      'remoteSessionId',
      'sessionId',
      'taskIds',
    ]) {
      expect(address.containsKey(forbidden), isFalse,
          reason: 'strict address rejects $forbidden');
    }
  });

  test('preview: scope identity is omitted (not null-filled) when the '
      'owning workspace has none', () async {
    Map? seen;
    final port = WindowControllerPort(
      (channel, method, args) async {
        seen = (args.single as Map).cast<String, Object?>();
        return previewAnswer;
      },
      scope: (_) => {'workspacePath': '/repo/app', 'workspaceIdentity': null},
    );
    await port.previewArchivedDeletion('a1');
    expect((seen!['address'] as Map).cast<String, Object?>(), {
      'workspacePath': '/repo/app',
      'taskId': 'a1',
    });
  });

  test('preview: tolerant parse — missing deletedFiles defaults to 0 and '
      'unknown fields do not throw', () async {
    final port = WindowControllerPort(
      (channel, method, args) async => const {
        'revision': 'rev-1',
        'sessionIds': ['a1'],
        'incomplete': false,
        'completed': true,
        'someFutureField': {'nested': true},
      },
    );
    final preview = await port.previewArchivedDeletion('a1');
    expect(preview.deletedFiles, 0);
    expect(preview.blockedReason, isNull);
    expect(preview.sessionIds, ['a1']);
    expect(preview.forks, isEmpty, reason: 'absent forks[]');
    expect(preview.retainedArtifacts, isEmpty, reason: 'absent artifacts[]');
  });

  test('preview: field type mismatches degrade to empty lists / zero — no '
      'throw, no partial garbage', () async {
    final port = WindowControllerPort(
      (channel, method, args) async => const {
        'revision': 'rev-1',
        'sessionIds': ['a1'],
        'deletedFiles': 'four',
        'forks': 'not-a-list',
        'retainedArtifacts': [1, 'x', {'fileName': 42}],
      },
    );
    final preview = await port.previewArchivedDeletion('a1');
    expect(preview.deletedFiles, 0);
    expect(preview.forks, isEmpty);
    // Non-map entries are skipped; the map entry keeps tolerant scalar
    // stringification (42 -> '42') instead of throwing.
    expect(preview.retainedArtifacts, hasLength(1));
    expect(preview.retainedArtifacts.single.sessionId, '');
    expect(preview.retainedArtifacts.single.fileName, '42');
    expect(preview.retainedArtifacts.single.referrers, isEmpty);
  });

  test('execute: strict payload is address + revision + operationId', () async {
    final calls = <(String, List<Object?>)>[];
    final port = WindowControllerPort(
      (channel, method, args) async {
        calls.add((method, args));
        return const {
          'sessionId': 'a1',
          'status': 'deleted',
          'sessionIds': ['a1', 'a1-fork'],
          'retainedArtifacts': 0,
        };
      },
      scope: (_) => {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
    );

    final res = await port.permanentlyDeleteArchived(
      'a1',
      revision: 'rev-7',
      operationId: 'op-1',
    );
    expect(calls.single.$1, 'permanentlyDeleteArchivedTask');
    final payload = (calls.single.$2.single as Map).cast<String, Object?>();
    expect(payload.keys.toSet(), {'address', 'revision', 'operationId'});
    expect(payload['revision'], 'rev-7');
    expect(payload['operationId'], 'op-1');
    expect((payload['address'] as Map).cast<String, Object?>(), {
      'workspacePath': '/repo/app',
      'workspaceIdentity': 'app-id',
      'taskId': 'a1',
    });
    expect(res.status, 'deleted');
    expect(res.sessionIds, ['a1', 'a1-fork']);
    expect(res.reason, isNull);
    expect(res.retainedArtifacts, 0);
  });

  test('execute: retainedArtifacts is a NUMBER here (kept-attachment count, '
      'not the preview-side list); absent defaults to 0', () async {
    final kept = WindowControllerPort(
      (channel, method, args) async => const {
        'sessionId': 'a1',
        'status': 'deleted',
        'sessionIds': ['a1'],
        'retainedArtifacts': 5,
      },
    );
    final keptRes = await kept.permanentlyDeleteArchived(
      'a1',
      revision: 'r',
      operationId: 'o',
    );
    expect(keptRes.retainedArtifacts, 5);

    final absent = WindowControllerPort(
      (channel, method, args) async => const {
        'sessionId': 'a1',
        'status': 'deleted',
        'sessionIds': ['a1'],
      },
    );
    final absentRes = await absent.permanentlyDeleteArchived(
      'a1',
      revision: 'r',
      operationId: 'o',
    );
    expect(absentRes.retainedArtifacts, 0);
  });

  test('preview: retained-artifact referrers parse as {sessionId, title} refs '
      '(the keep-section joins their titles)', () {
    final preview = ArchivalDeletionPreview.fromMap({
      'revision': 'r',
      'sessionIds': ['a1'],
      'retainedArtifacts': [
        {
          'sessionId': 'a1-fork',
          'artifactId': 'f1',
          'fileName': 'shot.png',
          'referrers': [
            {'sessionId': 'r1', 'title': '会话一'},
            {'sessionId': 'r2', 'title': ''},
          ],
        },
      ],
    });
    final refs = preview.retainedArtifacts.single.referrers;
    expect(refs.map((r) => r.title), ['会话一', '']);
    expect(refs.map((r) => r.sessionId), ['r1', 'r2']);
  });

  test('execute: blocked / incomplete answers parse with their free-form '
      'reason; a missing reason stays null', () async {
    final blocked = WindowControllerPort(
      (channel, method, args) async => const {
        'sessionId': 'a1',
        'status': 'blocked',
        'sessionIds': ['a1'],
        'retainedArtifacts': 0,
        'reason': 'not-archived',
      },
    );
    final blockedRes = await blocked.permanentlyDeleteArchived(
      'a1',
      revision: 'r',
      operationId: 'o',
    );
    expect(blockedRes.status, 'blocked');
    expect(blockedRes.reason, 'not-archived');
    expect(blockedRes.sessionIds, ['a1']);

    final incomplete = WindowControllerPort(
      (channel, method, args) async => const {
        'sessionId': 'a1',
        'status': 'incomplete',
        'sessionIds': <String>[],
        'retainedArtifacts': 1,
        'reason': 'disk busy',
      },
    );
    final incompleteRes = await incomplete.permanentlyDeleteArchived(
      'a1',
      revision: 'r',
      operationId: 'o',
    );
    expect(incompleteRes.status, 'incomplete');
    expect(incompleteRes.reason, 'disk busy');

    expect(
      ArchivalDeletionResult.fromMap(const {
        'status': 'blocked',
        'sessionIds': <String>[],
      }).reason,
      isNull,
    );
  });

  test('unknown method → ArchivalPreviewUnavailable on BOTH calls; the '
      'tightened verdict requires the exact desktop wording', () async {
    final failing = WindowControllerPort(
      (channel, method, args) async =>
          throw ChannelRpcError('Method not found: $method', null),
    );
    await expectLater(
      failing.previewArchivedDeletion('a1'),
      throwsA(isA<ArchivalPreviewUnavailable>()),
    );
    await expectLater(
      failing.permanentlyDeleteArchived('a1', revision: 'r', operationId: 'o'),
      throwsA(isA<ArchivalPreviewUnavailable>()),
    );

    bool missing(String message) => isArchivalDeletionMethodMissing(
        ChannelRpcError(message, null),
      );
    expect(missing('Method not found: previewArchivedTaskDeletion'), isTrue);
    expect(missing('Method not found: permanentlyDeleteArchivedTask'), isTrue);
    // relay/wrapper prefixes are tolerated
    expect(missing('Error invoking remote method: Method not found: '
        'previewArchivedTaskDeletion'), isTrue);
    // The PLURAL batch method name contains the singular one: a batch miss
    // must never be read as "no permanent delete on this desktop".
    expect(missing('Method not found: previewArchivedTaskDeletions'), isFalse);
    expect(
      missing('Method not found: previewArchivedTaskDeletions(foo)'),
      isFalse,
    );
    // A longer identifier that merely starts with our name is a different
    // method, not ours.
    expect(missing('Method not found: previewArchivedTaskDeletionV2'), isFalse);
    expect(
      missing('Method not found: permanentlyDeleteArchivedTaskBatch'),
      isFalse,
    );

    bool batchMissing(String message) => isArchivalBatchPreviewMethodMissing(
        ChannelRpcError(message, null),
      );
    expect(
      batchMissing('Method not found: previewArchivedTaskDeletions'),
      isTrue,
    );
    expect(
      batchMissing('Error invoking remote method: Method not found: '
          'previewArchivedTaskDeletions'),
      isTrue,
    );
    expect(
      batchMissing('Method not found: previewArchivedTaskDeletion'),
      isFalse,
      reason: 'the singular method is a different wire method',
    );
    expect(
      batchMissing('Method not found: previewArchivedTaskDeletionsV2'),
      isFalse,
    );
    // Neither verdict may ride the generic probe vocabulary.
    expect(
      missing('not found: previewArchivedTaskDeletion'),
      isFalse,
    );
    expect(
      batchMissing('unknown method: previewArchivedTaskDeletions'),
      isFalse,
    );
  });

  test('batch preview: one wire call, positional parse of preview / error code '
      '/ missing-result, exact address shape', () async {
    final calls = <(String, String, List<Object?>)>[];
    final port = WindowControllerPort(
      (channel, method, args) async {
        calls.add((channel, method, args));
        return {
          'results': [
            {'preview': previewAnswer},
            {
              'error': {'code': 'session-data.unavailable'},
            },
            {'error': <String, Object?>{}},
            {'neither': 'shape'},
            {
              'error': {'code': ''},
            },
          ],
        };
      },
      scope: (taskId) => {
        'workspacePath': '/repo/$taskId',
        if (taskId != 'c3') 'workspaceIdentity': 'id-$taskId',
      },
    );

    final results = await port
        .previewArchivedDeletions(['a1', 'b2', 'c3', 'd4', 'e5']);
    expect(calls.single.$1, 'window-controller');
    expect(calls.single.$2, 'previewArchivedTaskDeletions');
    // Negative shape assertion: one args object, `addresses` only.
    expect(calls.single.$3, hasLength(1));
    final payload = calls.single.$3.single as Map<String, dynamic>;
    expect(payload.keys, ['addresses']);
    final addresses = payload['addresses'] as List;
    expect(addresses, hasLength(5));
    expect(addresses[0], {
      'workspacePath': '/repo/a1',
      'workspaceIdentity': 'id-a1',
      'taskId': 'a1',
    });
    expect(addresses[1], {
      'workspacePath': '/repo/b2',
      'workspaceIdentity': 'id-b2',
      'taskId': 'b2',
    });
    // Identity-less scope omits the key entirely (strict desktop schema).
    expect(addresses[2], {'workspacePath': '/repo/c3', 'taskId': 'c3'});
    expect(addresses[3], {
      'workspacePath': '/repo/d4',
      'workspaceIdentity': 'id-d4',
      'taskId': 'd4',
    });
    expect(addresses[4], {
      'workspacePath': '/repo/e5',
      'workspaceIdentity': 'id-e5',
      'taskId': 'e5',
    });

    expect(results, hasLength(5));
    expect(results[0].preview?.revision, 'rev-7');
    expect(results[1].preview, isNull);
    expect(results[1].errorCode, 'session-data.unavailable');
    expect(results[2].preview, isNull);
    expect(
      results[2].errorCode,
      'session-data.unavailable',
      reason: 'empty error.code falls back to the official default',
    );
    expect(
      results[3].errorCode,
      'missing-result',
      reason: 'neither {preview} nor {error} is the official fallback code',
    );
    expect(
      results[4].errorCode,
      'session-data.unavailable',
      reason: 'an EMPTY code string also falls back (XD: message || fallback)',
    );
  });

  test('batch preview: an answer whose results do not line up with the input '
      'is a StateError, never a silent shift', () async {
    final answers = <Map<String, Object?>, int>{
      // Too few results for 2 ids.
      {
        'results': [
          {'preview': previewAnswer},
        ],
      }: 2,
      // Too many results for 1 id.
      {
        'results': [
          {'preview': previewAnswer},
          {
            'error': {'code': 'x'},
          },
        ],
      }: 1,
      // Empty results for 1 id.
      {'results': <Object?>[]}: 1,
      // No `results` at all.
      <String, Object?>{}: 1,
    };
    for (final MapEntry(key: answer, value: idCount) in answers.entries) {
      final port = WindowControllerPort(
        (channel, method, args) async => answer,
      );
      final ids = [for (var i = 0; i < idCount; i++) 't$i'];
      await expectLater(
        port.previewArchivedDeletions(ids),
        throwsA(isA<StateError>()),
        reason: 'results=${answer['results'] ?? 'absent'} vs ids=$ids',
      );
    }
  });

  test('batch preview: unknown-method reply for the plural method throws '
      'ArchivalBatchPreviewUnavailable; any other error rethrows as itself', () async {
    final missing = WindowControllerPort(
      (channel, method, args) async =>
          throw ChannelRpcError('Method not found: $method', null),
    );
    await expectLater(
      missing.previewArchivedDeletions(['a1', 'b2']),
      throwsA(isA<ArchivalBatchPreviewUnavailable>()),
    );
    // A singular-method miss is a different wire method — not the batch
    // verdict.
    final missingSingular = WindowControllerPort(
      (channel, method, args) async =>
          throw ChannelRpcError('Method not found: previewArchivedTaskDeletion', null),
    );
    await expectLater(
      missingSingular.previewArchivedDeletions(['a1']),
      throwsA(isA<ChannelRpcError>()),
    );

    final unavailable = WindowControllerPort(
      (channel, method, args) async =>
          throw ChannelRpcError('session-data.unavailable', null),
    );
    await expectLater(
      unavailable.previewArchivedDeletions(['a1']),
      throwsA(
        isA<ChannelRpcError>().having(
          (e) => e.message,
          'message',
          'session-data.unavailable',
        ),
      ),
    );
    // Probe caches the winner: second batch call goes straight to it.
    final ok = WindowControllerPort(
      (channel, method, args) async => {
        'results': [
          {'preview': previewAnswer},
        ],
      },
    );
    await ok.previewArchivedDeletions(['a1']);
    await ok.previewArchivedDeletions(['a1']);
  });

  test('bare "not found" / validation / session-data.unavailable do NOT '
      'degrade — they surface as their own errors', () async {
    final bareNotFound = WindowControllerPort(
      (channel, method, args) async =>
          throw ChannelRpcError('not found: previewArchivedTaskDeletion', null),
    );
    await expectLater(
      bareNotFound.previewArchivedDeletion('a1'),
      throwsA(isA<ChannelRpcError>()),
    );

    final unavailable = WindowControllerPort(
      (channel, method, args) async =>
          throw ChannelRpcError('session-data.unavailable', null),
    );
    await expectLater(
      unavailable.previewArchivedDeletion('a1'),
      throwsA(isA<ChannelRpcError>()),
    );
    await expectLater(
      unavailable.permanentlyDeleteArchived('a1', revision: 'r',
          operationId: 'o'),
      throwsA(isA<ChannelRpcError>()),
    );
    expect(
      isArchiveDeletionUnavailableError(
        ChannelRpcError('session-data.unavailable', null),
      ),
      isTrue,
    );
  });
}