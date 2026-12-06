import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/conversation_state.dart';
import 'package:zgo/ui/chat/activity_summary.dart';

ConversationState _stateWith(Map<String, dynamic> extra) {
  final state = ConversationState();
  _push(state, extra);
  return state;
}

void _push(ConversationState state, Map<String, dynamic> extra) {
  state.applyFrame({
    'toSeq': state.seq + 1,
    'payload': {
      'kind': 'snapshot',
      'snapshot': {
        'sessionId': 's1',
        'logEpoch': 'e1',
        'revision': state.seq + 1,
        ...extra,
      },
    },
  }, onGap: () {});
}

Map<String, dynamic> _work(
  String workId,
  String status, {
  String kind = 'bash',
  String title = 'flutter test',
}) => {
  'workId': workId,
  'kind': kind,
  'title': title,
  'status': status,
  'startedAt': 1789279676224,
};

Map<String, dynamic> _baseline({
  Object? at = 1000,
  List<Object?> workIds = const [],
  List<Object?> subagentIds = const [],
  List<Object?> workflowRunIds = const [],
}) => {
  'at': at,
  'workIds': workIds,
  'subagentIds': subagentIds,
  'workflowRunIds': workflowRunIds,
};

Map<String, dynamic> _run(
  String runId,
  String status, {
  List<Map<String, dynamic>> actors = const [],
}) => {
  'runId': runId,
  'status': status,
  'actors': actors,
};

Map<String, dynamic> _endedAgent(
  String childSessionId,
  String status, {
  Object? endedAt = 500,
}) => {
  'childSessionId': childSessionId,
  'status': status,
  'endedAt': endedAt,
};

EndedActivitySummary _summary(
  ConversationState state, {
  Set<String> seenKeys = const {},
}) =>
    endedUnseenActivities(state, seenKeys: seenKeys);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('endedUnseenActivities (design §9.1)', () {
    // Official O: kind===`bash` && status!==`running`
    // && !activitySummaryDismissed.workIds.includes(workId).
    test('§9-1 O: kind===bash && status!==running && not in workIds — a '
        'failed terminal task is unseen', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      final summary = _summary(state);
      expect(summary.failed, 1);
      expect(summary.stopped, 0);
      expect(summary.keys, contains('bash:bash_1'));
    });

    test('§9-2 a cancelled terminal task counts as stopped', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'cancelled')],
      });
      final summary = _summary(state);
      expect(summary.failed, 0);
      expect(summary.stopped, 1);
      expect(summary.keys, contains('bash:bash_1'));
    });

    test('§9-3 a workId inside workIds is neither counted nor keyed', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(workIds: ['bash_1']),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      final summary = _summary(state);
      expect(summary.failed, 0);
      expect(summary.stopped, 0);
      expect(summary.keys, isEmpty);
    });

    test('§9-4 kind!==bash is never counted, even with status failed', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [
          _work('work_1', 'failed', kind: 'workflow'),
          _work('work_2', 'cancelled', kind: 'subagent'),
        ],
      });
      final summary = _summary(state);
      expect(summary.failed, 0);
      expect(summary.stopped, 0);
      expect(summary.keys, isEmpty);
    });

    test('§9-5 status!==running excludes only the terminal states this task '
        'covers: running and resultPending are skipped', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [
          _work('bash_1', 'running'),
          _work('bash_2', 'resultPending'),
        ],
      });
      final summary = _summary(state);
      expect(summary.failed, 0);
      expect(summary.stopped, 0);
      expect(summary.keys, isEmpty);
    });

    // Official D: status!==`pending` && status!==`running`
    // && !activitySummaryDismissed.workflowRunIds.includes(runId).
    test('§9-6 D: status!==pending && status!==running && not in '
        'workflowRunIds — errored counts failed, stopped counts stopped', () {
      final state = _stateWith({
        'activitySummaryDismissed':
            _baseline(workflowRunIds: ['dwfrun-seen']),
        'workflowRuns': {
          'revision': 1,
          'runs': [
            _run('dwfrun-1', 'errored'),
            _run('dwfrun-2', 'stopped'),
            _run('dwfrun-seen', 'errored'),
          ],
        },
      });
      final summary = _summary(state);
      expect(summary.failed, 1);
      expect(summary.stopped, 1);
      expect(summary.keys, {'workflow:dwfrun-1', 'workflow:dwfrun-2'});
    });

    // Official E: !workflowActor(childSessionId)
    // && (!subagentIds.includes(childSessionId) || (endedAt ?? 0) > at).
    test('§9-7 E: not in subagentIds — an ended failed subagent is unseen; '
        'one inside subagentIds is not', () {
      final state = _stateWith({
        'activitySummaryDismissed':
            _baseline(subagentIds: ['c-seen'], at: 1000),
        'subagents': {
          'ended': [
            _endedAgent('c-1', 'failed'),
            _endedAgent('c-seen', 'cancelled', endedAt: 900),
          ],
        },
      });
      final summary = _summary(state);
      expect(summary.failed, 1);
      expect(summary.stopped, 0);
      expect(summary.keys, contains('agent:c-1'));
      expect(summary.keys, isNot(contains('agent:c-seen')));
    });

    test('§9-8 E: (endedAt ?? 0) > at — an id inside subagentIds but ended '
        'after the baseline is unseen again', () {
      final state = _stateWith({
        'activitySummaryDismissed':
            _baseline(subagentIds: ['c-1'], at: 1000),
        'subagents': {
          'ended': [_endedAgent('c-1', 'failed', endedAt: 1200)],
        },
      });
      final summary = _summary(state);
      expect(summary.failed, 1);
      expect(summary.keys, contains('agent:c-1'));
    });

    test('§9-9 E: !workflowActor(childSessionId) — a workflow actor session '
        'never counts', () {
      final state = _stateWith({
        'activitySummaryDismissed':
            _baseline(subagentIds: const [], at: 1000),
        'workflowRuns': {
          'revision': 1,
          'runs': [
            _run(
              'dwfrun-1',
              'completed',
              actors: [
                {'sessionId': 'c-actor', 'status': 'completed'},
              ],
            ),
          ],
        },
        'subagents': {
          'ended': [_endedAgent('c-actor', 'failed', endedAt: 1200)],
        },
      });
      final summary = _summary(state);
      expect(summary.failed, 0);
      expect(summary.stopped, 0);
      expect(summary.keys, isEmpty);
    });

    test('§9-10 a seen key is not counted but stays in keys', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      final summary = _summary(state, seenKeys: {'bash:bash_1'});
      expect(summary.failed, 0);
      expect(summary.stopped, 0);
      expect(summary.keys, {'bash:bash_1'});
    });

    test('§9-11 without activitySummaryDismissed every count is 0 and keys '
        'is empty, even with a failed work in the snapshot', () {
      final state = _stateWith({
        'backgroundWorks': [_work('bash_1', 'failed')],
        'workflowRuns': {
          'revision': 1,
          'runs': [_run('dwfrun-1', 'errored')],
        },
        'subagents': {
          'ended': [_endedAgent('c-1', 'failed')],
        },
      });
      final summary = _summary(state);
      expect(summary.failed, 0);
      expect(summary.stopped, 0);
      expect(summary.keys, isEmpty);
    });

    test('§9-12 failed and stopped are the sum of all three kinds', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [
          _work('bash_1', 'failed'),
          _work('bash_2', 'cancelled'),
        ],
        'workflowRuns': {
          'revision': 1,
          'runs': [
            _run('dwfrun-1', 'errored'),
            _run('dwfrun-2', 'stopped'),
          ],
        },
        'subagents': {
          'ended': [
            _endedAgent('c-1', 'failed'),
            _endedAgent('c-2', 'cancelled'),
          ],
        },
      });
      final summary = _summary(state);
      expect(summary.failed, 3);
      expect(summary.stopped, 3);
      expect(summary.keys, {
        'bash:bash_1',
        'bash:bash_2',
        'workflow:dwfrun-1',
        'workflow:dwfrun-2',
        'agent:c-1',
        'agent:c-2',
      });
    });

    test('§9-13 endedFailedBashWorks returns failed and stopped works outside '
        'the baseline in snapshot order', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(workIds: ['bash_seen']),
        'backgroundWorks': [
          _work('bash_1', 'failed', title: 'first'),
          _work('bash_seen', 'failed', title: 'seen'),
          _work('bash_2', 'cancelled', title: 'second'),
          _work('bash_3', 'running', title: 'live'),
        ],
      });
      final works = endedFailedBashWorks(state);
      expect([for (final w in works) w['title']], ['first', 'second']);
      expect([for (final w in works) w['workId']], ['bash_1', 'bash_2']);
      expect(
        endedFailedBashWorks(_stateWith({
          'backgroundWorks': [_work('bash_1', 'failed')],
        })),
        isEmpty,
      );
    });

    test('§9-14 markSeen makes unread zero', () {
      final memory = EndedActivityMemory();
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'failed')],
        'subagents': {
          'ended': [_endedAgent('c-1', 'cancelled')],
        },
      });
      final before = memory.unread(state);
      expect(before.failed, 1);
      expect(before.stopped, 1);

      memory.markSeen(state);
      final after = memory.unread(state);
      expect(after.failed, 0);
      expect(after.stopped, 0);
    });

    test('§9-15 a new baseline at clears the local record and the count '
        'comes back', () {
      final memory = EndedActivityMemory();
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      expect(memory.unread(state).failed, 1);
      memory.markSeen(state);
      expect(memory.unread(state).failed, 0);

      _push(state, {
        'activitySummaryDismissed': _baseline(at: 2000),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      expect(memory.unread(state).failed, 1);
    });

    test('§9-16 a work back to running is pruned from the record; ending '
        'again prompts anew', () {
      final memory = EndedActivityMemory();
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      expect(memory.unread(state).failed, 1);
      memory.markSeen(state);
      expect(memory.unread(state).failed, 0);

      // Back to running: the key leaves the ended set, so the record is
      // pruned.
      _push(state, {
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'running')],
      });
      expect(memory.unread(state).failed, 0);

      // Ends again under the same baseline: it prompts again.
      _push(state, {
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      expect(memory.unread(state).failed, 1);
    });

    test('§9-17 the baseline disappearing clears the record: count 0', () {
      final memory = EndedActivityMemory();
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      expect(memory.unread(state).failed, 1);
      memory.markSeen(state);
      expect(memory.unread(state).failed, 0);

      _push(state, {
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      final unread = memory.unread(state);
      expect(unread.failed, 0);
      expect(unread.stopped, 0);
    });

    test('§9-18 blank workId, runId and childSessionId are skipped and '
        'produce no keys', () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(),
        'backgroundWorks': [
          _work('   ', 'failed'),
          {'kind': 'bash', 'status': 'cancelled'},
        ],
        'workflowRuns': {
          'revision': 1,
          'runs': [
            _run(' ', 'errored'),
            {'status': 'stopped'},
          ],
        },
        'subagents': {
          'ended': [
            _endedAgent('  ', 'failed'),
            {'status': 'cancelled', 'endedAt': 1200},
          ],
        },
      });
      final summary = _summary(state);
      expect(summary.failed, 0);
      expect(summary.stopped, 0);
      expect(summary.keys, isEmpty);
    });

    test('§9-补充-1 non-list workIds, workflowRunIds and subagentIds read as '
        'empty lists: their items still count', () {
      final state = _stateWith({
        'activitySummaryDismissed': {
          'at': 1000,
          'workIds': 'bash_1',
          'workflowRunIds': 42,
          'subagentIds': 'c-1',
        },
        'backgroundWorks': [_work('bash_1', 'failed')],
        'workflowRuns': {
          'revision': 1,
          'runs': [_run('dwfrun-1', 'errored')],
        },
        'subagents': {
          'ended': [_endedAgent('c-1', 'failed')],
        },
      });
      final summary = _summary(state);
      expect(summary.failed, 3);
      expect(summary.stopped, 0);
      expect(summary.keys, {
        'bash:bash_1',
        'workflow:dwfrun-1',
        'agent:c-1',
      });
    });

    test('§9-补充-2 baseline ids are trimmed before matching: '
        "[' bash_1 '] excludes bash_1", () {
      final state = _stateWith({
        'activitySummaryDismissed': _baseline(workIds: [' bash_1 ']),
        'backgroundWorks': [_work('bash_1', 'failed')],
      });
      final summary = _summary(state);
      expect(summary.failed, 0);
      expect(summary.stopped, 0);
      expect(summary.keys, isEmpty);
    });

    test('§9-补充-3 a missing endedAt or baseline at reads as not later: '
        'the subagent stays dismissed', () {
      void expectDismissed(
        Map<String, dynamic> dismissed,
        Map<String, dynamic> entry,
      ) {
        final summary = _summary(_stateWith({
          'activitySummaryDismissed': dismissed,
          'subagents': {
            'ended': [entry],
          },
        }));
        expect(summary.failed, 0);
        expect(summary.stopped, 0);
        expect(summary.keys, isEmpty);
      }

      // endedAt present, baseline at missing.
      expectDismissed(
        {'subagentIds': ['c-1']},
        {'childSessionId': 'c-1', 'status': 'failed', 'endedAt': 1200},
      );
      // Baseline at present, endedAt missing.
      expectDismissed(
        _baseline(subagentIds: ['c-1'], at: 1000),
        {'childSessionId': 'c-1', 'status': 'failed'},
      );
      // Neither side present.
      expectDismissed(
        {'subagentIds': ['c-1']},
        {'childSessionId': 'c-1', 'status': 'failed'},
      );
    });
  });
}
