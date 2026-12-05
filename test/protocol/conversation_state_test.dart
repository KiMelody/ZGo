import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/conversation.dart';

void main() {
  group('ConfigOptionValue modelProviderId (wire fixture, design 10-24 §2)',
      () {
    WorkspacePrep prepWith(List<Map<String, dynamic>> options) =>
        WorkspacePrep.fromMap({
          'configOptions': [
            {
              'id': 'model',
              'name': 'Model',
              'currentValue': 'account:zai-start-plan/GLM-5.3',
              'options': options,
            },
          ],
          'slashCommands': <Map<String, dynamic>>[],
        });

    test('parses modelProviderId and modelProviderName off the wire', () {
      final options = prepWith([
        {
          'value': 'account:zai-start-plan/GLM-5.3',
          'name': 'GLM-5.3',
          'description': 'Start plan tier',
          'modelProviderId': 'account:zai-start-plan',
          'modelProviderName': 'Start Plan',
        },
      ]).option('model')!.options;

      expect(options.single.modelProviderId, 'account:zai-start-plan');
      expect(options.single.modelProviderName, 'Start Plan');
    });

    test('a projection without modelProviderId degrades to null', () {
      final options = prepWith([
        {'value': 'builtin/glm-5.2', 'name': 'GLM-5.2'},
      ]).option('model')!.options;

      expect(options.single.modelProviderId, isNull);
      expect(options.single.modelProviderName, isNull);
    });

    test('a non-string modelProviderId degrades to null, not a stringified '
        'value', () {
      final options = prepWith([
        {'value': 'x/y', 'name': 'Y', 'modelProviderId': 42},
      ]).option('model')!.options;

      expect(options.single.modelProviderId, isNull);
    });

    test('the public constructor carries the synthesized provider id', () {
      final value = ConfigOptionValue(
        value: 'personal-huancheng/deepseek-v4-flash',
        name: 'deepseek-v4-flash',
        modelProviderId: 'personal-huancheng',
        modelProviderName: '幻城',
      );

      expect(value.modelProviderId, 'personal-huancheng');
      expect(value.modelProviderName, '幻城');
    });
  });

  /// Per-model thought table (design 11-09 §1): the desktop builder emits
  /// `modelThoughtLevels` / `modelDefaultThoughtLevel` only when the model
  /// has reasoning levels, so every shape other than a non-empty string
  /// array must read as "no table" (null) — the callers keep their fallback
  /// chains for those models.
  group('ConfigOptionValue modelThoughtLevels (wire fixture, design 11-09)',
      () {
    WorkspacePrep prepWith(Map<String, dynamic> option) =>
        WorkspacePrep.fromMap({
          'configOptions': [
            {
              'id': 'model',
              'name': 'Model',
              'currentValue': 'builtin/glm-5.2',
              'options': [
                {'value': 'builtin/glm-5.2', 'name': 'GLM-5.2', ...option},
              ],
            },
          ],
          'slashCommands': <Map<String, dynamic>>[],
        });

    test('parses both fields off the wire when present', () {
      final value = prepWith({
        'modelThoughtLevels': ['low', 'high', 'max'],
        'modelDefaultThoughtLevel': 'max',
      }).option('model')!.options.single;

      expect(value.modelThoughtLevels, ['low', 'high', 'max']);
      expect(value.modelDefaultThoughtLevel, 'max');
    });

    test('an absent key degrades to null (the conditional-spread form)', () {
      final value = prepWith(const {}).option('model')!.options.single;

      expect(value.modelThoughtLevels, isNull);
      expect(value.modelDefaultThoughtLevel, isNull);
    });

    test('an empty array is the same "no table" answer as an absent key', () {
      final value = prepWith(const {
        'modelThoughtLevels': <String>[],
      }).option('model')!.options.single;

      expect(value.modelThoughtLevels, isNull);
    });

    test('a wrong-typed value degrades to null instead of throwing', () {
      final value = prepWith(const {
        'modelThoughtLevels': 'low,high',
        'modelDefaultThoughtLevel': 42,
      }).option('model')!.options.single;

      expect(value.modelThoughtLevels, isNull);
      expect(value.modelDefaultThoughtLevel, isNull);
    });

    test('the public constructor carries synthesized levels (spec rather '
        'than wire drift)', () {
      final value = ConfigOptionValue(
        value: 'builtin/glm-5.2',
        name: 'GLM-5.2',
        modelThoughtLevels: const ['low', 'max'],
        modelDefaultThoughtLevel: 'low',
      );

      expect(value.modelThoughtLevels, ['low', 'max']);
      expect(value.modelDefaultThoughtLevel, 'low');
    });
  });

  /// Task-row `lastError` getters (task 11-08-error-detail): the chat error
  /// preview / detail sheet read message / code / traceId / attribution off
  /// the same raw meta the Copy-TraceID surface already used. Every getter
  /// is a defensive read: absent, wrong-typed and blank values all answer
  /// null so callers can gate on "null means don't render".
  group('SessionEntry.lastError* (task-row error meta)', () {
    SessionEntry entryWith(Object? lastError) => SessionEntry({
          'sessionId': 's1',
          'lastError': lastError,
        });

    test('a complete meta answers every field verbatim', () {
      final entry = entryWith({
        'message': '429 Rate limit exceeded',
        'code': '429',
        'traceId': 'trc_9f2k',
        'attribution': 'provider',
        'taskId': 't1',
      });

      expect(entry.lastErrorMessage, '429 Rate limit exceeded');
      expect(entry.lastErrorCode, '429');
      expect(entry.lastErrorTraceId, 'trc_9f2k');
      expect(entry.lastErrorAttribution, 'provider');
    });

    test('message-only meta: message answers, the rest stay null', () {
      final entry = entryWith({'message': 'boom'});

      expect(entry.lastErrorMessage, 'boom');
      expect(entry.lastErrorCode, isNull);
      expect(entry.lastErrorTraceId, isNull);
      expect(entry.lastErrorAttribution, isNull);
    });

    test('absent / non-map / null meta answers null everywhere', () {
      for (final raw in [null, 'not-a-map', 42, const <String, dynamic>{}]) {
        final entry = entryWith(raw);
        expect(entry.lastErrorMessage, isNull, reason: 'raw=$raw');
        expect(entry.lastErrorCode, isNull, reason: 'raw=$raw');
        expect(entry.lastErrorTraceId, isNull, reason: 'raw=$raw');
        expect(entry.lastErrorAttribution, isNull, reason: 'raw=$raw');
      }
    });

    test('blank and wrong-typed fields degrade to null (never "null")', () {
      final entry = entryWith({
        'message': '   ',
        'code': 429,
        'traceId': '',
        'attribution': <String>[],
      });

      expect(entry.lastErrorMessage, isNull,
          reason: 'a whitespace-only message has nothing to preview');
      expect(entry.lastErrorCode, isNull);
      expect(entry.lastErrorTraceId, isNull);
      expect(entry.lastErrorAttribution, isNull);
    });

    test('message keeps internal whitespace and trailing text as-is', () {
      // Only TRIM decides emptiness — the rendered copy is the wire string
      // (the preview ellipsizes, the sheet shows it verbatim).
      final entry = entryWith({'message': 'line one\n  line two  '});
      expect(entry.lastErrorMessage, 'line one\n  line two  ');
    });

    test('getters survive the relay-task factory whitelist rebuild', () {
      final entry = SessionEntry.fromRelayTask({
        'taskId': 't1',
        'title': 'relay',
        'displayStatus': 'error',
        'lastError': {
          'message': 'createSession rejected',
          'code': 'no_model',
          'traceId': 'tr-9',
          'attribution': 'relay',
        },
      });

      expect(entry.lastErrorMessage, 'createSession rejected');
      expect(entry.lastErrorCode, 'no_model');
      expect(entry.lastErrorTraceId, 'tr-9');
      expect(entry.lastErrorAttribution, 'relay');
    });
  });

  group('runtimeInitialization accessors (task 11-24 R3)', () {
    ConversationState snapshotWith(Map<String, dynamic> extra) {
      final state = ConversationState();
      state.applyFrame({
        'toSeq': 1,
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'sessionId': 's1',
            'logEpoch': 'e1',
            'revision': 1,
            'rows': {'window': const [], 'totalCount': 0},
            ...extra,
          },
        },
      }, onGap: () => fail('unexpected gap'));
      return state;
    }

    test('absent member: status reads ready, everything else null', () {
      final state = snapshotWith(const {});
      expect(state.runtimeInitialization, isNull);
      expect(state.runtimeInitStatus, 'ready');
      expect(state.runtimeInitErrorMessage, isNull);
      expect(state.runtimeInitAttemptId, isNull);
    });

    test('initializing: status and attemptId', () {
      final state = snapshotWith(const {
        'runtimeInitialization': {
          'status': 'initializing',
          'attemptId': 'attempt-1',
        },
      });
      expect(state.runtimeInitStatus, 'initializing');
      expect(state.runtimeInitAttemptId, 'attempt-1');
      expect(state.runtimeInitErrorMessage, isNull);
    });

    test('ready: status ready, attemptId still readable', () {
      final state = snapshotWith(const {
        'runtimeInitialization': {
          'status': 'ready',
          'attemptId': 'attempt-2',
        },
      });
      expect(state.runtimeInitStatus, 'ready');
      expect(state.runtimeInitAttemptId, 'attempt-2');
      expect(state.runtimeInitErrorMessage, isNull);
    });

    test('failed: message wins over reasonCode', () {
      final state = snapshotWith(const {
        'runtimeInitialization': {
          'status': 'failed',
          'attemptId': 'attempt-3',
          'reasonCode': 'fault.subscribe.resumeFailed',
          'message': 'CLI 进程启动失败',
        },
      });
      expect(state.runtimeInitStatus, 'failed');
      expect(state.runtimeInitAttemptId, 'attempt-3');
      expect(state.runtimeInitErrorMessage, 'CLI 进程启动失败');
    });

    test('failed without message: reasonCode is the banner text', () {
      final state = snapshotWith(const {
        'runtimeInitialization': {
          'status': 'failed',
          'attemptId': 'attempt-4',
          'reasonCode': 'fault.subscribe.resumeFailed',
        },
      });
      expect(state.runtimeInitErrorMessage, 'fault.subscribe.resumeFailed');
    });

    test('a state.updated patch moves the status', () {
      final state = snapshotWith(const {
        'runtimeInitialization': {
          'status': 'initializing',
          'attemptId': 'attempt-1',
        },
      });
      state.applyFrame({
        'fromSeq': 1,
        'toSeq': 2,
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'state.updated',
              'patch': {
                'runtimeInitialization': {
                  'status': 'failed',
                  'attemptId': 'attempt-1',
                  'reasonCode': 'fault.subscribe.resumeFailed',
                  'message': 'resume failed',
                },
              },
            },
          ],
        },
      }, onGap: () => fail('unexpected gap'));
      expect(state.runtimeInitStatus, 'failed');
      expect(state.runtimeInitErrorMessage, 'resume failed');
      expect(state.runtimeInitAttemptId, 'attempt-1');
    });

    test('an unrecognized status word reads ready (default)', () {
      final state = snapshotWith(const {
        'runtimeInitialization': {'status': 'warming', 'attemptId': 'a'},
      });
      expect(state.runtimeInitStatus, 'ready');
    });
  });

  group('availability accessors (task 11-24 R3)', () {
    final nineKeys = [
      'fork',
      'compact',
      'switchModelConfig',
      'setFollowupMode',
      'queueEdit',
      'sendQueuedNow',
      'pauseGoal',
      'resumeGoal',
      'rewindFiles',
    ];

    ConversationState snapshotWith(Map<String, dynamic>? availability) {
      final state = ConversationState();
      state.applyFrame({
        'toSeq': 1,
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'sessionId': 's1',
            'logEpoch': 'e1',
            'revision': 1,
            'rows': {'window': const [], 'totalCount': 0},
            if (availability != null) 'availability': availability,
          },
        },
      }, onGap: () => fail('unexpected gap'));
      return state;
    }

    test('the official 9 keys parse allowed/denied with reasonCode', () {
      final state = snapshotWith({
        for (final key in nineKeys)
          key: key == 'compact'
              ? const {'allowed': false, 'reasonCode': 'idleCannotCompact'}
              : const {'allowed': true},
      });

      expect(state.availability, isNotNull);
      expect(state.availability!.keys.toSet(), nineKeys.toSet());
      expect(state.isActionAllowed('compact'), isFalse);
      for (final key in nineKeys.where((k) => k != 'compact')) {
        expect(state.isActionAllowed(key), isTrue, reason: key);
      }
      expect(
        (state.availability!['compact'] as Map)['reasonCode'],
        'idleCannotCompact',
      );
    });

    test('absent availability: everything is allowed', () {
      final state = snapshotWith(null);
      expect(state.availability, isNull);
      for (final key in nineKeys) {
        expect(state.isActionAllowed(key), isTrue, reason: key);
      }
    });

    test('unknown key or non-map entry defaults to allowed', () {
      final state = snapshotWith(const {
        'fork': {'allowed': false, 'reasonCode': 'forkTargetNotStable'},
        'compact': 'bad-shape',
      });
      expect(state.isActionAllowed('fork'), isFalse);
      expect(state.isActionAllowed('compact'), isTrue,
          reason: 'non-map entries carry no verdict — default allowed');
      expect(state.isActionAllowed('rewindFiles'), isTrue,
          reason: 'absent key defaults to allowed');
    });

    test('a state.updated patch replaces the member authoritatively', () {
      final state = snapshotWith(const {
        'sendQueuedNow': {'allowed': false, 'reasonCode': 'x'},
      });
      state.applyFrame({
        'fromSeq': 1,
        'toSeq': 2,
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'state.updated',
              'patch': {
                'availability': {
                  'sendQueuedNow': {'allowed': true},
                },
              },
            },
          ],
        },
      }, onGap: () => fail('unexpected gap'));
      expect(state.isActionAllowed('sendQueuedNow'), isTrue);
    });
  });

  // S0 (task 12-04 §3): the two rows of a workflow control turn survive the
  // transport untouched — the state keeps the wire maps verbatim (no field
  // whitelist on either row path). Actual desktop frames are cross-checked
  // on-device (implement.md S5); this pins the copy semantics.
  group('workflow control turn rows keep their wire fields', () {
    final launch = <String, dynamic>{
      'runId': 'dwfrun-successor-1',
      'toolCallId': 'call-launch-1',
      'name': '十二城市英文短文',
      'amend': {
        'predecessorRunId': 'dwfrun-original',
        'subagentModel': {'from': '', 'to': 'provider/model-a'},
        'maxConcurrency': {'from': 2, 'to': 4},
        'ceiling': 8,
      },
    };
    final headerRow = <String, dynamic>{
      'rowId': 42,
      'kind': 'turnHeader',
      'origin': 'workflowLaunch',
      'executionKind': 'controlOnly',
      'state': 'running',
      'startedAt': 1793700000000,
      'workflowLaunch': launch,
    };
    final promptRow = <String, dynamic>{
      'rowId': 43,
      'kind': 'userInput',
      'origin': 'workflowLaunch',
      'text': 'Changed the settings of workflow run dwfrun-original …',
      'workflowLaunch': launch,
    };

    void expectRows(ConversationState state) {
      expect(state.rows, hasLength(2));
      final header = state.rows[0];
      final kept = header['workflowLaunch'] as Map;
      expect(kept['runId'], 'dwfrun-successor-1');
      expect(kept['toolCallId'], 'call-launch-1');
      expect(kept['name'], '十二城市英文短文');
      expect(kept['amend'], isA<Map>());
      expect((kept['amend'] as Map)['predecessorRunId'], 'dwfrun-original');
      expect((kept['amend'] as Map)['subagentModel'],
          {'from': '', 'to': 'provider/model-a'});
      expect((kept['amend'] as Map)['maxConcurrency'], {'from': 2, 'to': 4});
      expect(kept['amend'].toString(), contains('ceiling'));
      expect(header['executionKind'], 'controlOnly');
      expect(state.rows[1]['kind'], 'userInput');
      expect(state.rows[1]['origin'], 'workflowLaunch');
    }

    test('snapshot window carries the full control-turn rows', () {
      final state = ConversationState();
      state.applyFrame({
        'toSeq': 1,
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'sessionId': 's1',
            'logEpoch': 'e1',
            'revision': 1,
            'rows': {
              'window': [headerRow, promptRow],
              'totalCount': 2,
            },
          },
        },
      }, onGap: () => fail('unexpected gap'));
      expectRows(state);
    });

    test('row.appended keeps the full control-turn rows', () {
      final state = ConversationState();
      state.applyFrame({
        'toSeq': 1,
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'sessionId': 's1',
            'logEpoch': 'e1',
            'revision': 1,
            'rows': {'window': const [], 'totalCount': 0},
          },
        },
      }, onGap: () => fail('unexpected gap'));
      state.applyFrame({
        'fromSeq': 1,
        'toSeq': 2,
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'row.appended', 'row': headerRow},
            {'op': 'row.appended', 'row': promptRow},
          ],
        },
      }, onGap: () => fail('unexpected gap'));
      expectRows(state);
    });
  });
}
