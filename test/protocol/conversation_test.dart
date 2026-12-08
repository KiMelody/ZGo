// Newer style lints are suppressed so these assertions keep their
// readable, self-contained shape.
// ignore_for_file: use_null_aware_elements, prefer_initializing_formals
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/ipc_codec.dart';
import 'package:zgo/protocol/remote_client.dart';

import 'workflow_fixtures.dart';

void main() {
  group('ConversationState delta application', () {
    late ConversationState state;

    setUp(() {
      state = ConversationState();
    });

    test('snapshot clears and replaces state', () {
      state.applyFrame({
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'logEpoch': 'epoch-1',
            'revision': 5,
            'rows': {
              'window': [
                {'rowId': 1, 'kind': 'user', 'text': 'hello'},
                {'rowId': 2, 'kind': 'assistant', 'text': 'hi'},
              ],
              'totalCount': 2,
              'firstRowId': 1,
            },
          },
        },
        'toSeq': 10,
      }, onGap: () => fail('should not gap on snapshot'));

      expect(state.rows, hasLength(2));
      expect(state.rows[0]['text'], 'hello');
      expect(state.seq, 10);
      expect(state.logEpoch, 'epoch-1');
      expect(state.revision, 5);
      expect(state.firstRowId, 1);
      expect(state.totalCount, 2);
      expect(state.ready, isTrue);
    });

    test('bridge-crash resubscribe snapshot keeps the prepended history '
        'page across log epochs', () {
      // The desktop bridge crash-loop re-subscribes every ~10s and re-sends
      // the full snapshot; replacing rows wholesale dropped every loaded
      // older page and clamped the viewport to the (collapsed) bottom
      // (2026-09-22 device report). Round 23 removed the same-epoch gate:
      // a STREAMING desktop advances the log epoch on every ~10s snapshot
      // too, and each such refresh then threw the older pages away — the
      // viewport clamped ("jumping"), the paging cursor rewound to the
      // window head so the next load re-fetched the same page ("the top
      // timestamp never changes"), and the fetch race then died silently
      // to the epoch check ("stuck loading"). The held rows are immutable
      // log entries; an epoch drift does not invalidate them.
      Map<String, dynamic> snapFrame(
        String epoch,
        List<int> rowIds,
        int toSeq,
      ) =>
          {
            'payload': {
              'kind': 'snapshot',
              'snapshot': {
                'logEpoch': epoch,
                'rows': {
                  'window': [
                    for (final id in rowIds)
                      {'rowId': id, 'kind': 'user', 'text': 'r$id'},
                  ],
                  'totalCount': rowIds.length,
                  // No explicit firstRowId: the merged head then becomes the
                  // cursor (an explicit declaration would still win).
                },
              },
            },
            'toSeq': toSeq,
          };

      state.applyFrame(snapFrame('epoch-1', [50, 51], 1), onGap: () {});
      state.prependOlderRows([
        {'rowId': 40, 'kind': 'user', 'text': 'r40'},
        {'rowId': 41, 'kind': 'user', 'text': 'r41'},
      ]);
      // Resubscribe: fresh tail window (50..52), same epoch.
      state.applyFrame(snapFrame('epoch-1', [50, 51, 52], 5), onGap: () {});

      expect(
        [for (final r in state.rows) r['rowId']],
        [40, 41, 50, 51, 52],
        reason: 'held older rows survive the resubscribe',
      );
      expect(state.firstRowId, 40);

      // An epoch move (streaming log advance / rewrite) keeps them too:
      // every row OLDER than the fresh window head survives — both the
      // prepended pages and the previous window's rows (now history) —
      // and the cursor must not rewind past what the reader already
      // paged through.
      state.applyFrame(snapFrame('epoch-2', [60, 61], 9), onGap: () {});
      expect([for (final r in state.rows) r['rowId']],
          [40, 41, 50, 51, 52, 60, 61]);
      expect(state.firstRowId, 40,
          reason: 'cursor stays at the oldest held row');
    });

    test('row.appended adds to end', () {
      _injectSnapshot(state, seq: 1);
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'row.appended', 'row': {'rowId': 99, 'kind': 'user', 'text': 'new'}},
          ],
        },
        'fromSeq': 1,
        'toSeq': 2,
      }, onGap: () => fail('should not gap'));

      expect(state.rows, hasLength(1));
      expect(state.rows[0]['rowId'], 99);
      expect(state.seq, 2);
      expect(state.totalCount, 1);
    });

    test('row.upserted replaces existing row', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'user', 'text': 'old'},
      ]);

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'row.upserted', 'row': {'rowId': 1, 'kind': 'user', 'text': 'updated'}},
          ],
        },
        'fromSeq': 5,
        'toSeq': 6,
      }, onGap: () => fail('should not gap'));

      expect(state.rows, hasLength(1));
      expect(state.rows[0]['text'], 'updated');
    });

    test('row.removed removes from rowId upward', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'user', 'text': 'a'},
        {'rowId': 2, 'kind': 'assistant', 'text': 'b'},
        {'rowId': 3, 'kind': 'user', 'text': 'c'},
      ], totalCount: 3);

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'row.removed', 'fromRowId': 2},
          ],
        },
        'fromSeq': 5,
        'toSeq': 6,
      }, onGap: () => fail('should not gap'));

      expect(state.rows, hasLength(1));
      expect(state.rows[0]['rowId'], 1);
      // totalCount was 3, 2 rows removed (rowId>=2), so remaining = 1
      // clamp: (3-2).clamp(0, 1<<31) = 1
      expect(state.totalCount, 1);
    });

    test('row.delta appends text', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'assistantText', 'text': 'Hello'},
      ]);

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'row.delta', 'rowId': 1, 'path': 'text', 'append': ' World'},
          ],
        },
        'fromSeq': 5,
        'toSeq': 6,
      }, onGap: () => fail('should not gap'));

      expect(state.rows[0]['text'], 'Hello World');
    });

    test('row.delta on toolCall inputText', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'toolCall', 'inputText': 'ls'},
      ]);

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'row.delta', 'rowId': 1, 'path': 'inputText', 'append': ' -la'},
          ],
        },
        'fromSeq': 5,
        'toSeq': 6,
      }, onGap: () => fail('should not gap'));

      expect(state.rows[0]['inputText'], 'ls -la');
    });

    test('row.delta on toolCall output.text merges into nested map', () {
      _injectSnapshot(state, rows: [
        {
          'rowId': 1,
          'kind': 'toolCall',
          'output': {'text': 'file1'},
        },
      ]);

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'row.delta', 'rowId': 1, 'path': 'output.text', 'append': '\nfile2'},
          ],
        },
        'fromSeq': 5,
        'toSeq': 6,
      }, onGap: () => fail('should not gap'));

      final output = state.rows[0]['output'] as Map;
      expect(output['text'], 'file1\nfile2');
    });

    test('state.updated merges into snapshot', () {
      _injectSnapshot(state, revision: 5, snapshot: {
        'control': {'phase': 'idle', 'canStop': false},
      });

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'state.updated', 'patch': {'revision': 6}},
          ],
        },
        'fromSeq': 5,
        'toSeq': 6,
      }, onGap: () => fail('should not gap'));

      expect(state.revision, 6);
      expect(state.phase, 'idle'); // phase lives under control, not top-level
    });

    test('state.updated before snapshot is buffered', () {
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'state.updated', 'patch': {'revision': 3}},
          ],
        },
        'fromSeq': 0,
        'toSeq': 1,
      }, onGap: () => fail('should not gap'));

      // Still pending, snapshot not yet arrived
      expect(state.revision, 0);

      // Snapshot arrives — buffered patch merges
      _injectSnapshot(state, revision: 1, seq: 2);
      expect(state.revision, 3);
    });

    test('fromSeq mismatch triggers onGap', () {
      _injectSnapshot(state, seq: 10);

      var gapCalled = false;
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [],
        },
        'fromSeq': 5, // mismatch — current seq is 10
        'toSeq': 11,
      }, onGap: () => gapCalled = true);

      expect(gapCalled, isTrue);
      expect(state.seq, 10); // unchanged
    });

    test('optimisticRowUpdate mutates in place', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'assistant', 'feedback': null},
      ]);

      state.optimisticRowUpdate(1, {'feedback': 'like'});
      expect(state.rows[0]['feedback'], 'like');
    });

    test('optimisticRemoveQueueItem removes from queue items', () {
      _injectSnapshot(state, snapshot: {
        'revision': 1,
        'rows': {'window': [], 'totalCount': 0},
        'queue': {
          'items': [
            {'queueItemId': 'q1', 'text': 'a'},
            {'queueItemId': 'q2', 'text': 'b'},
          ],
        },
      });

      state.optimisticRemoveQueueItem('q1');
      final q = state.queue;
      final items = q?['items'] as List;
      expect(items, hasLength(1));
      expect(items[0]['queueItemId'], 'q2');
    });

    test('restoreQueueItem re-inserts the rejected row at its old index',
        () {
      _injectSnapshot(state, snapshot: {
        'revision': 1,
        'rows': {'window': [], 'totalCount': 0},
        'queue': {
          'items': [
            {'queueItemId': 'q1', 'text': 'a'},
            {'queueItemId': 'q2', 'text': 'b'},
            {'queueItemId': 'q3', 'text': 'c'},
          ],
        },
      });

      state.optimisticRemoveQueueItem('q2');
      state.restoreQueueItem({'queueItemId': 'q2', 'text': 'b'}, index: 1);

      final ids = state.queueItems.map((i) => '${i['queueItemId']}').toList();
      expect(ids, ['q1', 'q2', 'q3']);
    });

    test('restoreQueueItem is a no-op when a snapshot already brought the row '
        'back, and clamps an out-of-range index', () {
      _injectSnapshot(state, snapshot: {
        'revision': 1,
        'rows': {'window': [], 'totalCount': 0},
        'queue': {
          'items': [
            {'queueItemId': 'q1', 'text': 'a'},
          ],
        },
      });

      state.restoreQueueItem({'queueItemId': 'q1', 'text': 'a'}, index: 0);
      expect(state.queueItems, hasLength(1));

      state.restoreQueueItem({'queueItemId': 'q9', 'text': 'z'}, index: 42);
      final ids = state.queueItems.map((i) => '${i['queueItemId']}').toList();
      expect(ids, ['q1', 'q9']);
    });

    test('canLoadOlder is true when more rows exist', () {
      _injectSnapshot(state, rows: [
        {'rowId': 10, 'kind': 'user', 'text': 'latest'},
      ], totalCount: 100, firstRowId: 10);

      expect(state.canLoadOlder, isTrue);
    });

    test('canLoadOlder is false when all rows loaded', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'user', 'text': 'first'},
      ], totalCount: 1, firstRowId: 1);

      expect(state.canLoadOlder, isFalse);
    });

    test('prependOlderRows inserts before existing', () {
      _injectSnapshot(state, rows: [
        {'rowId': 3, 'kind': 'assistant', 'text': 'c'},
      ], totalCount: 3, firstRowId: 3);

      state.prependOlderRows([
        {'rowId': 1, 'kind': 'user', 'text': 'a'},
        {'rowId': 2, 'kind': 'assistant', 'text': 'b'},
      ]);

      expect(state.rows, hasLength(3));
      expect(state.rows[0]['rowId'], 1);
      expect(state.rows[1]['rowId'], 2);
      expect(state.rows[2]['rowId'], 3);
      expect(state.firstRowId, 1);
    });

    test('prependOlderRows deduplicates by rowId', () {
      _injectSnapshot(state, rows: [
        {'rowId': 2, 'kind': 'assistant', 'text': 'existing'},
      ]);

      state.prependOlderRows([
        {'rowId': 1, 'kind': 'user', 'text': 'old'},
        {'rowId': 2, 'kind': 'user', 'text': 'dup'},
      ]);

      expect(state.rows, hasLength(2));
      expect(state.rows[0]['text'], 'old');
      expect(state.rows[1]['text'], 'existing');
    });

    test('prependOlderRows reports zero inserted for a full duplicate page',
        () {
      _injectSnapshot(state, rows: [
        {'rowId': 2, 'kind': 'assistant', 'text': 'existing'},
      ]);

      final inserted = state.prependOlderRows([
        {'rowId': 2, 'kind': 'user', 'text': 'dup'},
      ]);

      // The caller anchors off this count: a no-op prepend must read as
      // "nothing shifted" or the UI pre-jumps a full page out and the
      // landing drags it back (09-22 round 14 device log).
      expect(inserted, 0);
      expect(state.rows, hasLength(1));
      expect(state.rows[0]['text'], 'existing');
    });

    test('computed properties from snapshot', () {
      _injectSnapshot(state, snapshot: {
        'revision': 5,
        'control': {'phase': 'running', 'canStop': true},
        'config': {'model': 'GLM-5.2', 'thought': 'max', 'mode': 'build'},
        'usage': {'contextWindow': {'usedTokens': 100, 'maxTokens': 200000}},
      });

      expect(state.isRunning, isTrue);
      expect(state.canStop, isTrue);
      expect(state.currentModel, 'GLM-5.2');
      expect(state.currentThought, 'max');
      expect(state.currentMode, 'build');
      expect(state.usage, isNotNull);
    });

    test('subagentsInfo exposes running entries from the snapshot', () {
      _injectSnapshot(state, snapshot: {
        'subagents': {
          'revision': 2,
          'childSessionIds': [
            'sess_subagent_agent_a',
            'sess_subagent_agent_b',
          ],
          'running': [
            {
              'childSessionId': 'sess_subagent_agent_a',
              'agentId': 'agent_1',
              'toolCallId': 'call_1',
              'subagentType': 'general-purpose',
              'title': '实现通道失败隔离加固',
              'status': 'running',
              'startedAt': 1789279676224,
            },
          ],
          'endedTotal': 2,
        },
      });

      final sub = state.subagentsInfo;
      expect(sub, isNotNull);
      expect(sub!['revision'], 2);
      expect(sub['endedTotal'], 2);
      expect((sub['childSessionIds'] as List), hasLength(2));
      final running = sub['running'] as List;
      expect(running, hasLength(1));
      expect(running[0]['childSessionId'], 'sess_subagent_agent_a');
      expect(running[0]['subagentType'], 'general-purpose');
    });

    test('subagentsInfo is null without the subagents field', () {
      _injectSnapshot(state, snapshot: {'revision': 1});

      expect(state.subagentsInfo, isNull);
    });

    test('draft phase is not running', () {
      _injectSnapshot(state, snapshot: {
        'revision': 1,
        'control': {'phase': 'draft'},
        'rows': {'window': [], 'totalCount': 0},
      });

      expect(state.isRunning, isFalse);
      expect(state.canStop, isFalse);
    });

    // Row-level command availability (task 11-11-command-availability-pilot,
    // design §2): `sawRowActions` is the session-wide capability gate the
    // timeline's three-state `rowActionAllowed` reads. Sticky by contract —
    // the desktop's capability does not change mid-session, so neither a
    // later actionless snapshot nor an actionless upsert may retract it.
    group('sawRowActions capability gate', () {
      test('stays false for rows without actions (old desktop)', () {
        _injectSnapshot(state, rows: [
          {'rowId': 1, 'kind': 'userInput', 'text': 'hi'},
          {'rowId': 2, 'kind': 'turnHeader', 'state': 'completedSuccess'},
        ]);

        expect(state.sawRowActions, isFalse);
      });

      test('a snapshot row carrying actions arms the gate', () {
        _injectSnapshot(state, rows: [
          {'rowId': 1, 'kind': 'userInput', 'text': 'hi', 'actions': {
            'canEdit': true,
          }},
          {'rowId': 2, 'kind': 'assistantText', 'text': 'done'},
        ]);

        expect(state.sawRowActions, isTrue);
      });

      test('a row.upserted patch carrying actions arms the gate', () {
        _injectSnapshot(state, seq: 1, rows: [
          {'rowId': 1, 'kind': 'assistantText', 'text': 'done'},
        ]);
        expect(state.sawRowActions, isFalse);

        state.applyFrame({
          'payload': {
            'kind': 'deltas',
            'deltas': [
              {
                'op': 'row.upserted',
                'row': {
                  'rowId': 1,
                  'kind': 'assistantText',
                  'text': 'done',
                  'actions': {'canFork': true},
                },
              },
            ],
          },
          'fromSeq': 1,
          'toSeq': 2,
        }, onGap: () => fail('unexpected gap'));

        expect(state.sawRowActions, isTrue);
      });

      test('sticky: later actionless snapshots and upserts keep the gate', () {
        _injectSnapshot(state, seq: 1, rows: [
          {'rowId': 1, 'kind': 'assistantText', 'text': 'done', 'actions': {
            'canFork': true,
          }},
        ]);
        expect(state.sawRowActions, isTrue);

        // The desktop removed the actions member from the row (its
        // unavailable shape) — an upsert must not clear the gate.
        state.applyFrame({
          'payload': {
            'kind': 'deltas',
            'deltas': [
              {
                'op': 'row.upserted',
                'row': {'rowId': 1, 'kind': 'assistantText', 'text': 'done'},
              },
            ],
          },
          'fromSeq': 1,
          'toSeq': 2,
        }, onGap: () => fail('unexpected gap'));
        expect(state.sawRowActions, isTrue);

        // A wholesale resync with no actions anywhere does not either.
        _injectSnapshot(state, seq: 3, rows: [
          {'rowId': 1, 'kind': 'assistantText', 'text': 'done'},
        ]);
        expect(state.sawRowActions, isTrue);
      });
    });
  });

  group('optimistic config trace & revert detection (design 09-25 D3; '
      'trace armed on the lost-ack path only — 10-02 Step 3)', () {
    late ConversationState state;

    setUp(() {
      state = ConversationState();
    });

    Map<String, dynamic> config(String model) => {
      'provider': 'builtin',
      'model': model,
      'thought': 'enabled',
    };

    test('an accepted switch never flags on old-config snapshots — the '
        'desktop keeps the old value until the next message (AC8)', () {
      _injectSnapshot(state, snapshot: {'config': config('A')});
      // The sheet's accepted path: clear (no-op when nothing is armed)
      // then land the patch. optimisticPatch itself must NOT arm.
      state.clearConfigRevertTrace();
      state.optimisticPatch({'config': config('B')});
      expect(state.currentModel, 'B');

      // Authoritative snapshot replaying the desktop's old config — the
      // pending semantics, not evidence of a lost command.
      _injectSnapshot(state, snapshot: {'config': config('A')});
      expect(state.consumeConfigReverted(), isFalse,
          reason: 'accepted switches are never suspect');
    });

    test('a lost-ack arm + an old-config snapshot fires the one-shot flag; '
        'the state.updated merge path never does', () {
      _injectSnapshot(state, snapshot: {'config': config('A')});
      // The sheet's onTimeoutOptimistic path: land the patch AND arm.
      state.optimisticPatch({'config': config('B')});
      state.armConfigRevertTrace({'config': config('B')});

      // Incremental confirmation (the normal accepted path): merging a
      // patch — even with a different config — must not count as a revert.
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'state.updated', 'patch': {'config': config('A')}},
          ],
        },
        'fromSeq': 5,
        'toSeq': 6,
      }, onGap: () => fail('unexpected gap'));
      expect(state.consumeConfigReverted(), isFalse);

      // Whole-snapshot replacement with the desktop's old config: the
      // switch command was lost — one flag, consumed on read.
      _injectSnapshot(state, seq: 7, snapshot: {'config': config('A')});
      expect(state.consumeConfigReverted(), isTrue);
      expect(state.consumeConfigReverted(), isFalse,
          reason: 'one-shot: consumed on read');
    });

    test('a late accepted clears the armed trace: slow is not lost', () {
      _injectSnapshot(state, snapshot: {'config': config('A')});
      state.armConfigRevertTrace({'config': config('B')});
      // The response finally arrived — the sheet's accepted path clears
      // the arm before any verdict snapshot shows up.
      state.clearConfigRevertTrace();

      _injectSnapshot(state, snapshot: {'config': config('A')});
      expect(state.consumeConfigReverted(), isFalse,
          reason: 'a cleared trace is never compared');
    });

    test('a differing snapshot past the 60s window raises no flag', () {
      var now = DateTime(2026, 9, 25, 12);
      withClock(Clock(() => now), () {
        state.armConfigRevertTrace({'config': config('B')});

        now = now.add(const Duration(seconds: 61));
        _injectSnapshot(state, snapshot: {'config': config('A')});
        expect(state.consumeConfigReverted(), isFalse,
            reason: 'stale optimism is not worth mentioning');
      });
    });

    test('a second arm re-bases the trace on the newest value', () {
      state.armConfigRevertTrace({'config': config('B')});
      state.armConfigRevertTrace({'config': config('C')});

      // A snapshot with B differs from the LATEST armed value (C) —
      // the verdict must be computed against the new trace.
      _injectSnapshot(state, snapshot: {'config': config('B')});
      expect(state.consumeConfigReverted(), isTrue);
    });

    test('armConfigRevertTrace ignores a patch without a config member', () {
      // Negative payload lock: arming is config-shaped only; a stray
      // patch must not leave a trace behind.
      state.armConfigRevertTrace({'mode': 'yolo'});
      _injectSnapshot(state, snapshot: {'config': config('A')});
      expect(state.consumeConfigReverted(), isFalse);
    });
  });

  group('stop state parity (canStop authority + optimistic projection, '
      '10-11)', () {
    late ConversationState state;

    setUp(() {
      state = ConversationState();
    });

    /// Applies a `state.updated` patch on top of the current seq.
    void applyPatch(Map<String, dynamic> patch) {
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'state.updated', 'patch': patch},
          ],
        },
        'fromSeq': state.seq,
        'toSeq': state.seq + 1,
      }, onGap: () => fail('unexpected gap'));
    }

    test('effectiveCanStop reads the authoritative canStop over the phase',
        () {
      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running', 'canStop': true},
      });
      expect(state.effectiveCanStop, isTrue);

      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running', 'canStop': false},
      });
      expect(state.effectiveCanStop, isFalse);
    });

    test('canStop key missing (pre-3.15 desktop) falls back to isRunning',
        () {
      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running'},
      });
      expect(state.effectiveCanStop, isTrue);

      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'draft'},
      });
      expect(state.effectiveCanStop, isFalse);
    });

    test('no control at all is not stoppable', () {
      _injectSnapshot(state);
      expect(state.effectiveCanStop, isFalse);
    });

    test('stopState reads the wire value; missing key → empty string', () {
      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running', 'stopState': 'stopping'},
      });
      expect(state.stopState, 'stopping');

      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running'},
      });
      expect(state.stopState, '');
    });

    test('optimistic projection flips effectiveCanStop off at once; only '
        'an authoritative control write recalibrates it', () {
      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running', 'canStop': true},
      });
      state.optimisticStop();
      expect(state.stopProjected, isTrue);
      expect(state.effectiveCanStop, isFalse);

      // A patch WITHOUT a control member says nothing about stop — the
      // projection stays alive (queue/config traffic must not resurrect
      // the button).
      applyPatch({'revision': 9, 'config': {'model': 'm'}});
      expect(state.stopProjected, isTrue);
      expect(state.effectiveCanStop, isFalse);

      // Authority with canStop=false (stop accepted): projection cleared,
      // still not stoppable.
      applyPatch({
        'control': {'phase': 'running', 'canStop': false},
      });
      expect(state.stopProjected, isFalse);
      expect(state.effectiveCanStop, isFalse);
    });

    test('optimistic false-kill converges: authority canStop=true restores '
        'the button (A2)', () {
      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running', 'canStop': true},
      });
      state.optimisticStop();
      expect(state.effectiveCanStop, isFalse);

      applyPatch({
        'control': {'phase': 'running', 'canStop': true},
      });
      expect(state.stopProjected, isFalse);
      expect(state.effectiveCanStop, isTrue);
    });

    test('a fresh snapshot also clears the projection', () {
      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running', 'canStop': true},
      });
      state.optimisticStop();
      expect(state.effectiveCanStop, isFalse);

      _injectSnapshot(state, seq: 6, snapshot: {
        'control': {'phase': 'running', 'canStop': true},
      });
      expect(state.stopProjected, isFalse);
      expect(state.effectiveCanStop, isTrue);
    });

    test('optimisticStop is idempotent: one projection, one notification',
        () {
      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running', 'canStop': true},
      });
      var notifications = 0;
      state.addListener(() => notifications++);
      state.optimisticStop();
      state.optimisticStop();
      expect(notifications, 1);
    });
  });

  group('foregroundExecutionId stop target (11-24 R2)', () {
    test('takes the first non-empty activeWorks entry', () {
      final state = ConversationState();
      _injectSnapshot(state, snapshot: {
        'control': {
          'phase': 'running',
          'activeWorks': [
            {'workspacePath': '/a'},
            {'foregroundExecutionId': ''},
            {'foregroundExecutionId': 'exec-2'},
            {'foregroundExecutionId': 'exec-3'},
          ],
        },
      });
      expect(state.foregroundExecutionId, 'exec-2');
    });

    test('all values empty → null', () {
      final state = ConversationState();
      _injectSnapshot(state, snapshot: {
        'control': {
          'activeWorks': [
            {'foregroundExecutionId': ''},
            {'foregroundExecutionId': null},
          ],
        },
      });
      expect(state.foregroundExecutionId, isNull);
    });

    test('no activeWorks → null', () {
      final state = ConversationState();
      _injectSnapshot(state, snapshot: {
        'control': {'phase': 'running'},
      });
      expect(state.foregroundExecutionId, isNull);
    });

    test('isStopTargetChangedAck: rejected + guard.stopTargetChanged', () {
      expect(
        isStopTargetChangedAck(const {
          'commandId': 'c1',
          'status': 'rejected',
          'reasonCode': 'guard.stopTargetChanged',
          'revisionAtDecision': 3,
        }),
        isTrue,
      );
    });

    test('isStopTargetChangedAck: rejected with another reason code', () {
      expect(
        isStopTargetChangedAck(const {
          'status': 'rejected',
          'reasonCode': 'proto.sessionNotFound',
        }),
        isFalse,
      );
      expect(isStopTargetChangedAck(const {'status': 'rejected'}), isFalse);
    });

    test('isStopTargetChangedAck: non-rejected status', () {
      expect(
        isStopTargetChangedAck(const {
          'status': 'accepted',
          'reasonCode': 'guard.stopTargetChanged',
        }),
        isFalse,
      );
      expect(isStopTargetChangedAck(null), isFalse);
    });
  });

  group('workspaceHookAdmission (11-24 R4)', () {
    test('full object parses', () {
      final state = ConversationState();
      _injectSnapshot(state, snapshot: {
        'workspaceHookAdmission': {
          'pendingCount': 2,
          'bundleDigest': 'digest-1',
          'workspaceIdentity': 'wid-1',
        },
      });
      final admission = state.workspaceHookAdmission;
      expect(admission, isNotNull);
      expect(admission!.pendingCount, 2);
      expect(admission.bundleDigest, 'digest-1');
      expect(admission.workspaceIdentity, 'wid-1');
    });

    test('missing field → null', () {
      final state = ConversationState();
      _injectSnapshot(state, snapshot: {
        'workspaceHookAdmission': {
          'pendingCount': 2,
          'bundleDigest': 'digest-1',
        },
      });
      expect(state.workspaceHookAdmission, isNull);
    });

    test('type mismatch → null', () {
      final state = ConversationState();
      _injectSnapshot(state, snapshot: {
        'workspaceHookAdmission': {
          'pendingCount': '2',
          'bundleDigest': 'digest-1',
          'workspaceIdentity': 'wid-1',
        },
      });
      expect(state.workspaceHookAdmission, isNull);
    });

    test('absent from the snapshot → null', () {
      final state = ConversationState();
      _injectSnapshot(state, seq: 1);
      expect(state.workspaceHookAdmission, isNull);
    });
  });

  group('pendingInteractions wire forms', () {
    late ConversationState state;

    setUp(() {
      state = ConversationState();
    });

    /// A pending AskUserQuestion tool call row exactly as the desktop pushes
    /// it (`onPermissionRequested`): status + the resolveInteraction id, the
    /// tool input carrying the questions.
    Map<String, dynamic> pendingAskRow({
      String interactionId = 'perm-call_7',
      bool pending = true,
      List<Object?>? questions,
    }) => {
      'rowId': 12,
      'kind': 'toolCall',
      'toolCallId': 'call_7',
      'toolName': 'AskUserQuestion',
      'status': pending ? 'pendingApproval' : 'success',
      if (pending) 'approvalInteractionId': interactionId,
      'input': {
        'questions': questions ??
            [
              {
                'question': '选择环境',
                'header': '环境',
                'options': [
                  {'value': 'dev', 'label': '开发'},
                  {'value': 'prod', 'label': '生产'},
                ],
              },
            ],
      },
    };

    test('full list form is returned as-is (online delta form)', () {
      final interaction = {
        'interactionId': 'i1',
        'kind': 'permission',
        'payload': {
          'kind': 'permission',
          'toolName': 'Bash',
          'summary': 'rm -rf',
          'options': [
            {'optionId': 'o1', 'kind': 'allowOnce'},
          ],
        },
      };
      _injectSnapshot(state, snapshot: {
        'pendingInteractions': [interaction],
      });

      expect(state.pendingInteractions, [interaction]);
    });

    test(
      'summary count object is never parsed as a list — cards rebuild from rows',
      () {
        // 3.12.3 snapshot assembly: the relay snapshot projects the summary
        // into `pendingInteractions` (session overlay), never a list.
        _injectSnapshot(state, rows: [pendingAskRow()], snapshot: {
          'pendingInteractions': {'permissionCount': 0, 'userInputCount': 1},
        });

        final interactions = state.pendingInteractions;
        expect(interactions, hasLength(1));
        final interaction = interactions.single;
        expect(interaction['interactionId'], 'perm-call_7');
        expect(interaction['kind'], 'userInput');
        expect(interaction['anchorRowId'], 12);
        final payload = interaction['payload'] as Map;
        expect(payload['kind'], 'userInput');
        expect(payload['toolCallId'], 'call_7');
        expect(payload['toolName'], 'AskUserQuestion');
        final questions = payload['questions'] as List;
        expect(questions.single['question'], '选择环境');
        expect((questions.single['options'] as List).first['value'], 'dev');
      },
    );

    test('summary form without pending rows yields no interactions', () {
      _injectSnapshot(state, snapshot: {
        'pendingInteractions': {'permissionCount': 1, 'userInputCount': 0},
      });

      expect(state.pendingInteractions, isEmpty);
    });

    test('rebuild skips settled rows, other tools and plain rows', () {
      _injectSnapshot(state, rows: [
        pendingAskRow(pending: false), // resolved: id cleared server-side
        {
          ...pendingAskRow(interactionId: 'perm-call_8'),
          'rowId': 13,
          'toolCallId': 'call_8',
          'toolName': 'Bash', // permission-kind: not rebuildable from rows
        },
        {'rowId': 14, 'kind': 'userInput', 'text': 'hi'},
      ]);

      expect(state.pendingInteractions, isEmpty);
    });

    test('question normalization mirrors the agent core oIs', () {
      _injectSnapshot(
        state,
        rows: [
          pendingAskRow(questions: [
            // valid: header falls back to nothing present → question text
            {
              'question': 'q1',
              'options': [
                {'label': '仅标签'},
                {'value': 'v2'},
                {'label': 'l3', 'value': 'v3', 'description': '描述'},
                {}, // dropped: no value/label
              ],
            },
            // dropped: no question text
            {
              'header': 'h',
              'options': [
                {'value': 'x'},
              ],
            },
            // dropped: no options
            {'question': 'q3', 'options': []},
          ]),
        ],
      );

      final questions =
          (state.pendingInteractions.single['payload'] as Map)['questions']
              as List;
      expect(questions, hasLength(1));
      final q1 = questions.single;
      expect(q1['question'], 'q1');
      expect(q1['header'], 'q1');
      expect(q1['multiSelect'], isNull);
      expect(q1['options'], [
        {'value': '仅标签', 'label': '仅标签'},
        {'value': 'v2', 'label': 'v2'},
        {'value': 'v3', 'label': 'l3', 'description': '描述'},
      ]);
    });

    test('resolve clears the rebuilt card through the row update', () {
      _injectSnapshot(state, rows: [pendingAskRow()]);
      expect(state.pendingInteractions, hasLength(1));

      // settlePermission: the row upsert arrives with the id deleted.
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'row.upserted',
              'row': pendingAskRow(pending: false),
            },
          ],
        },
        'fromSeq': 5,
        'toSeq': 6,
      }, onGap: () => fail('should not gap'));

      expect(state.pendingInteractions, isEmpty);
    });
  });

  group('usage_update events & contextUsage', () {
    late ConversationState state;

    setUp(() {
      state = ConversationState();
    });

    Map<String, dynamic> usageEvent({
      Object? size = 200000,
      Object? used = 50000,
      Object? cost,
      Object? hitRate,
      Object? breakdown,
    }) =>
        {
          'type': 'usage_update',
          'taskId': 'sess-1',
          if (size != null) 'size': size,
          if (used != null) 'used': used,
          if (cost != null) 'cost': cost,
          if (hitRate != null) 'cache': {'hitRate': hitRate},
          if (breakdown != null) 'breakdown': breakdown,
        };

    test('parses a full event and normalizes the projection', () {
      state.applyUsageUpdate(usageEvent(
        cost: 0.42,
        hitRate: 0.91,
        breakdown: [
          {'chars': 12000, 'source': 'messages'},
          {'chars': 8000, 'source': 'system_prompt'},
        ],
      ));

      final view = state.contextUsage;
      expect(view.used, 50000);
      expect(view.max, 200000);
      expect(view.hasData, isTrue);
      expect(view.ratio, closeTo(0.25, 1e-9));
      expect(view.hitRate, 0.91);
      expect(view.breakdown, hasLength(2));
      expect(view.breakdown[0].source, 'messages');
      expect(view.breakdown[0].chars, 12000);
      expect(view.breakdown[0].percent, closeTo(0.6, 1e-9));
      expect(view.breakdown[1].source, 'system_prompt');
      // cost is parsed into the merged usage (PRD: never rendered).
      expect(state.usage?['cost'], 0.42);
    });

    test('event fields win over the snapshot, snapshot fills the gaps', () {
      _injectSnapshot(state, snapshot: {
        'usage': {
          'contextWindow': {'usedTokens': 100, 'maxTokens': 200000},
          'cumulative': {'inputTokens': 7},
        },
      });

      state.applyUsageUpdate(usageEvent(used: 50000));

      // event `used` overrides the snapshot usedTokens; `max` falls back.
      final view = state.contextUsage;
      expect(view.used, 50000);
      expect(view.max, 200000);
      // the untouched snapshot schema (cumulative) stays visible.
      expect(state.usage?['cumulative'], isNotNull);
    });

    test('deactivateState is a lazy shutdown: listeners detach and reads work',
        () {
      // Modal routes (usage sheet) can outlive the subscription; detaching
      // their listeners and reading fields after shutdown must not throw,
      // and notifications must fall silent instead of firing post-dispose
      // asserts (crash seen: 'A ConversationState was used after being
      // disposed' + '_dependents.isEmpty').
      var notified = 0;
      void listener() => notified++;
      state.addListener(listener);
      state.notifyListeners();
      expect(notified, 1);

      state.deactivateState();

      // detaching a listener after shutdown must not assert.
      state.removeListener(listener);
      // reads keep working for routes still showing the last data.
      expect(state.contextUsage.hasData, isFalse);
      // notifications fall silent.
      state.notifyListeners();
      state.applyUsageUpdate(usageEvent());
      expect(notified, 1);
    });

    test('missing / mistyped fields degrade without throwing', () {
      _injectSnapshot(state, snapshot: {
        'usage': {
          'contextWindow': {'usedTokens': 100, 'maxTokens': 200000},
        },
      });

      // empty event: nothing whitelisted — state untouched.
      state.applyUsageUpdate({'type': 'usage_update'});
      expect(state.contextUsage.used, 100);
      expect(state.contextUsage.max, 200000);

      state.applyUsageUpdate(usageEvent(
        size: 'oops',
        used: null,
        hitRate: 'nope',
        breakdown: [
          'garbage',
          {'chars': 'x', 'source': 'messages'},
          {'chars': 50}, // no source
        ],
      ));
      final view = state.contextUsage;
      expect(view.used, 100); // snapshot fallback
      expect(view.max, 200000);
      expect(view.hitRate, isNull);
      expect(view.breakdown, isEmpty);
    });

    test('an event without a usable used keeps the current usage intact',
        () {
      state.applyUsageUpdate(usageEvent(used: 50000, hitRate: 0.5));
      state.applyUsageUpdate(usageEvent(used: 0, hitRate: 0.99));

      // invalid incoming used never clobbers valid usage.
      final view = state.contextUsage;
      expect(view.used, 50000);
      expect(view.hitRate, 0.5);
    });

    test('a breakdown-less event keeps the previous breakdown', () {
      final withBreakdown = usageEvent(
        breakdown: [
          {'chars': 900, 'source': 'skills'},
        ],
      );
      state.applyUsageUpdate(withBreakdown);
      state.applyUsageUpdate(usageEvent()); // same used/size, no breakdown

      expect(state.contextUsage.breakdown.single.source, 'skills');

      // changed used/size → the stale breakdown is dropped.
      state.applyUsageUpdate(usageEvent(used: 60000));
      expect(state.contextUsage.breakdown, isEmpty);
    });

    test('breakdown aggregation: sum, drop <=0, sort desc with weight',
        () {
      state.applyUsageUpdate(usageEvent(breakdown: [
        {'chars': 100, 'source': 'mcp_tool_schemas'},
        {'chars': 50, 'source': 'mcp_tool_schemas'}, // summed → 150
        {'chars': 300, 'source': 'messages'},
        {'chars': 300, 'source': 'system_prompt'}, // tie → weight wins
        {'chars': 0, 'source': 'skills'}, // <=0 dropped
        {'chars': -5, 'source': 'tool_prompt'}, // <=0 dropped
        {'chars': 25, 'source': 'custom_thing'}, // unknown source trails
      ]));

      final view = state.contextUsage;
      expect(view.breakdown.map((e) => e.source).toList(), [
        'messages',
        'system_prompt',
        'mcp_tool_schemas',
        'custom_thing',
      ]);
      expect(view.breakdown[0].percent, closeTo(300 / 775, 1e-9));
      expect(view.breakdown[2].chars, 150);
      expect(view.breakdown[3].chars, 25);
    });

    test('negative hitRate clamps to 0 (official Math.max)', () {
      state.applyUsageUpdate(usageEvent(hitRate: -0.2));
      expect(state.contextUsage.hitRate, 0);
    });

    test('snapshot contextWindow carries cache+breakdown (3.11.2 shape)',
        () {
      // Live-probed: 3.11.2 desktops never emit the task-stream broadcast;
      // usage rides state.updated patches into the snapshot's
      // contextWindow, cache/breakdown included.
      _injectSnapshot(state, snapshot: {
        'usage': {
          'contextWindow': {
            'usedTokens': 53684,
            'maxTokens': 300000,
            'cache': {'hitRate': 0.95, 'latestHitRate': 0.99},
            'breakdown': [
              {'chars': 85522, 'source': 'system_tool_schemas'},
              {'chars': 12000, 'source': 'messages'},
              {'chars': 10597, 'source': 'system_prompt'},
            ],
          },
          'cumulative': {'inputTokens': 1088590, 'outputTokens': 14603},
        },
      });

      final view = state.contextUsage;
      expect(view.used, 53684);
      expect(view.max, 300000);
      expect(view.hitRate, 0.95);
      expect(view.breakdown, hasLength(3));
      // chars-descending: the big system_tool_schemas block ranks first.
      expect(view.breakdown.first.source, 'system_tool_schemas');
      expect(state.usage?['cumulative'], isNotNull);
    });

    test('event cache shadows the snapshot; gaps fall back to it', () {
      _injectSnapshot(state, snapshot: {
        'usage': {
          'contextWindow': {
            'usedTokens': 100,
            'maxTokens': 200000,
            'cache': {'hitRate': 0.95},
            'breakdown': [
              {'chars': 100, 'source': 'messages'},
            ],
          },
        },
      });

      state.applyUsageUpdate(usageEvent(hitRate: 0.99));

      final view = state.contextUsage;
      expect(view.hitRate, 0.99); // event wins
      expect(view.used, 50000); // event used
      // the event carried no breakdown → snapshot breakdown fills in.
      expect(view.breakdown, hasLength(1));
      expect(view.breakdown.single.source, 'messages');
    });

    test('a fresh snapshot re-apply clears the merged event', () {
      state.applyUsageUpdate(usageEvent(used: 50000));
      expect(state.contextUsage.used, 50000);

      _injectSnapshot(state, snapshot: {
        'usage': {
          'contextWindow': {'usedTokens': 100, 'maxTokens': 200000},
        },
      });
      expect(state.contextUsage.used, 100);
    });

    test('usage stays null with neither snapshot nor event data', () {
      _injectSnapshot(state);
      expect(state.usage, isNull);
      expect(state.contextUsage.hasData, isFalse);
      expect(state.contextUsage.ratio, isNull);
    });
  });

  group('SessionsIndexState delta application', () {
    late SessionsIndexState state;
    late int gapCount;

    void onGap() => gapCount++;

    setUp(() {
      state = SessionsIndexState();
      gapCount = 0;
    });

    test('snapshot loads sessions', () {
      state.applyFrame({
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'workspaceId': 'ws-1',
            'logEpoch': 'epoch-1',
            'sessions': [
              {
                'sessionId': 's1',
                'title': 'Task A',
                'phase': 'running',
                'lastActivityAt': 1000,
                'createdAt': 900,
              },
              {
                'sessionId': 's2',
                'title': 'Task B',
                'phase': 'completed',
                'lastActivityAt': 2000,
                'createdAt': 800,
              },
            ],
          },
        },
        'toSeq': 5,
      }, onGap: onGap);

      expect(state.sessions, hasLength(2));
      expect(state.ready, isTrue);
      expect(state.workspaceId, 'ws-1');
      expect(gapCount, 0);
    });

    test('list is sorted by lastActivityAt descending', () {
      state.applyFrame({
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'sessions': [
              {'sessionId': 'older', 'lastActivityAt': 100, 'createdAt': 50, 'phase': 'draft', 'title': 'Old'},
              {'sessionId': 'newer', 'lastActivityAt': 200, 'createdAt': 50, 'phase': 'draft', 'title': 'New'},
            ],
          },
        },
        'toSeq': 1,
      }, onGap: onGap);

      final list = state.list;
      expect(list[0].sessionId, 'newer');
      expect(list[1].sessionId, 'older');
    });

    test('session.upserted delta', () {
      _injectSessionsSnapshot(state);
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'session.upserted',
              'session': {
                'sessionId': 'new-task',
                'title': 'Fresh',
                'phase': 'draft',
                'lastActivityAt': 500,
                'createdAt': 400,
              },
            },
          ],
        },
        'fromSeq': 1,
        'toSeq': 2,
      }, onGap: onGap);

      expect(state.sessions, hasLength(1));
      expect(state.sessions['new-task']!.title, 'Fresh');
    });

    test('session.removed delta', () {
      _injectSessionsSnapshot(state, sessions: [
        {'sessionId': 's1', 'title': 'T1', 'phase': 'draft', 'lastActivityAt': 0, 'createdAt': 0},
        {'sessionId': 's2', 'title': 'T2', 'phase': 'draft', 'lastActivityAt': 0, 'createdAt': 0},
      ]);

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'session.removed', 'sessionId': 's1'},
          ],
        },
        'fromSeq': 1,
        'toSeq': 2,
      }, onGap: onGap);

      expect(state.sessions, hasLength(1));
      expect(state.sessions.containsKey('s1'), isFalse);
      expect(state.sessions.containsKey('s2'), isTrue);
    });

    test('session entry parses parentSessionId (side chat marker)', () {
      state.applyFrame({
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'sessions': [
              {
                'sessionId': 'side-1',
                'parentSessionId': 'main-1',
                'title': 'Side chat',
                'phase': 'running',
                'lastActivityAt': 100,
                'createdAt': 90,
              },
              {
                'sessionId': 'main-1',
                'title': 'Main task',
                'phase': 'draft',
                'lastActivityAt': 200,
                'createdAt': 50,
              },
            ],
          },
        },
        'toSeq': 1,
      }, onGap: onGap);

      expect(state.sessions['side-1']!.parentSessionId, 'main-1');
      expect(state.sessions['main-1']!.parentSessionId, isNull);
    });
  });

  group('readWorkspacePresentation', () {
    test('HIT answers the presentation map via the agent channel', () async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = _presentationTransport((channel, method, args) {
        calls.add((channel, method, args));
        return {
          'workspace': {'workspacePath': '/repo'},
          'mode': 'build',
          'slashCommands': [
            {'name': 'compact', 'description': 'Compress context', 'source': 'builtin'},
            {'name': 'project:continue', 'description': 'd', 'source': 'custom'},
          ],
        };
      });

      final res = await transport.readWorkspacePresentation();

      expect(calls, hasLength(1));
      expect(calls.single.$1, Channels.zcodeAgent);
      expect(calls.single.$2, 'readWorkspacePresentation');
      expect(calls.single.$3, [
        {'workspacePath': '/repo'}
      ]);
      expect(res, isNotNull);
      expect(res!['mode'], 'build');
      expect(res['slashCommands'], hasLength(2));
    });

    test('non-Map answer is a miss (null)', () async {
      final transport =
          _presentationTransport((channel, method, args) => 'nope');
      expect(transport.readWorkspacePresentation(), completion(isNull));
    });

    test('channel rejection is a miss (null), never throws', () async {
      final transport = _presentationTransport((channel, method, args) {
        throw ChannelRpcError('method not found', null);
      });
      expect(transport.readWorkspacePresentation(), completion(isNull));
    });
  });

  group('clientHello capabilities', () {
    Future<List<(String, String, List<Object?>)>> handshakeCalls(
      bool gate, {
      List<String>? logs,
    }) async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            return method == 'helloConversationV4'
                ? {'connectionId': 'c1'}
                : const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: gate,
        onLog: logs?.add,
      );
      await transport.handshake();
      return calls;
    }

    Map<Object?, Object?> helloOf(List<(String, String, List<Object?>)> calls) =>
        calls
            .firstWhere((c) => c.$2 == 'initializeConversationV4')
            .$3
            .single as Map<Object?, Object?>;

    test('gate on: capabilities declares both official keys', () async {
      final hello = helloOf(await handshakeCalls(true));
      expect(hello['kind'], 'clientHello');
      expect(hello['protocolVersion'], 3);
      expect(hello['clientKind'], 'mobileApp');
      // Renderer @270331886: the strict schema accepts workspaceHookReviewUi
      // + workflowRunDeltas — the old "exactly one key" note was obsolete.
      expect(hello['capabilities'], {
        'workspaceHookReviewUi': true,
        'workflowRunDeltas': true,
      });
    });

    test('gate off (<3.12.3): no capabilities key at all', () async {
      final hello = helloOf(await handshakeCalls(false));
      expect(hello.containsKey('capabilities'), isFalse);
    });

    test('hello rejection drops workflowRunDeltas and retries once',
        () async {
      final calls = <(String, String, List<Object?>)>[];
      final logs = <String>[];
      final hellos = <Map>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            if (method == 'helloConversationV4') {
              return {'connectionId': 'c1'};
            }
            if (method == 'initializeConversationV4') {
              final body = args.single as Map;
              hellos.add(body);
              final caps = body['capabilities'];
              if (caps is Map && caps['workflowRunDeltas'] == true) {
                throw ChannelRpcError('invalid clientHello', null);
              }
              return const {};
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
        onLog: logs.add,
      );

      await transport.handshake();

      expect(hellos, hasLength(2), reason: 'one downgrade retry');
      expect((hellos[0]['capabilities'] as Map)['workflowRunDeltas'], isTrue);
      expect(hellos[1]['capabilities'], {'workspaceHookReviewUi': true});
      expect(logs.join('\n'), contains('retrying without workflowRunDeltas'));
      // Sticky latch: the capability is off for this transport.
      expect(transport.workflowRunDeltas, isFalse);
    });

    test('bridge recovery re-arms the cap: next hello carries the key again',
        () async {
      // First bridge's desktop rejects workflowRunDeltas (transient).
      var rejectDeltas = true;
      final hellos = <Map>[];
      final session = _FakeBridgeSession(
        _respondingChannelClient((channel, method, args) {
          if (method == 'helloConversationV4') return {'connectionId': 'c1'};
          if (method == 'initializeConversationV4') {
            final body = args.single as Map;
            hellos.add(body);
            final caps = body['capabilities'];
            if (rejectDeltas &&
                caps is Map &&
                caps['workflowRunDeltas'] == true) {
              throw ChannelRpcError('invalid clientHello', null);
            }
            return const {};
          }
          return const {};
        }),
      );
      final transport = ConversationTransport(
        session: session,
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
      );

      await transport.handshake();
      expect(transport.workflowRunDeltas, isFalse);
      expect(
        (hellos.last['capabilities'] as Map).containsKey('workflowRunDeltas'),
        isFalse,
      );

      // The rebuilt bridge's desktop accepts the capability: the recovery
      // resets the latch so the next hello re-negotiates it.
      rejectDeltas = false;
      session.recovered.value++;

      await transport.handshake();
      expect(transport.workflowRunDeltas, isTrue);
      expect((hellos.last['capabilities'] as Map)['workflowRunDeltas'], isTrue);
    });

    test('a stalled hello times out and the next send retries the handshake '
        '(2026-10-27 draft-send stall)', () async {
      // First hello's reply dies with a degraded bridge — the channel never
      // answers. The injected short call timeout must surface a
      // TimeoutException and clear the cached handshake future, so the NEXT
      // command re-handshakes on the (now live) channel instead of parking
      // every send behind the dead future.
      var helloCalls = 0;
      late final ChannelClient client;
      client = ChannelClient(sendBody: (body) {
        final reader = ValueReader(body);
        final header = decodeValue(reader) as List;
        final id = header[1] as int;
        final method = '${header[3]}';
        if (method == 'helloConversationV4') {
          helloCalls++;
          if (helloCalls == 1) return; // dead bridge: no answer at all
        }
        final payload =
            method == 'helloConversationV4' ? {'connectionId': 'c1'} : const {};
        final w = ValueWriter();
        encodeValue(w, [ChannelClient.resPromiseSuccess, id]);
        encodeValue(w, payload);
        client.handleMessage(w.toBytes());
      });
      final init = ValueWriter();
      encodeValue(init, [ChannelClient.resInitialize, 0]);
      client.handleMessage(init.toBytes());
      final session = _FakeBridgeSession(client);
      final transport = ConversationTransport(
        session: session,
        scope: {'workspacePath': '/repo'},
        handshakeCallTimeout: const Duration(milliseconds: 50),
      );

      await expectLater(
        transport.sendCommand(null, 'createSession', const {}),
        throwsA(isA<TimeoutException>()),
      );
      expect(helloCalls, 1);

      final res = await transport.sendCommand(null, 'createSession', const {});
      expect(res, const {});
      expect(helloCalls, 2,
          reason: 'the cleared handshake future lets the next send '
              're-handshake on the live channel');
    });

    test('dial rejects twice: the retry failure propagates', () async {
      var attempts = 0;
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            if (method == 'helloConversationV4') return {'connectionId': 'c1'};
            if (method == 'initializeConversationV4') {
              attempts++;
              throw ChannelRpcError('nope', null);
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
      );
      await expectLater(transport.handshake(), throwsA(isA<ChannelRpcError>()));
      expect(attempts, 2);
    });
  });

  group('clientHello historyFirst (task 11-24 R2)', () {
    Map<Object?, Object?> helloBody(
      List<(String, String, List<Object?>)> calls,
    ) =>
        calls
            .firstWhere((c) => c.$2 == 'initializeConversationV4')
            .$3
            .single as Map<Object?, Object?>;

    test('hello broadcast true: clientHello declares historyFirst, getter '
        'reads true', () async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            if (method == 'helloConversationV4') {
              return {
                'connectionId': 'c1',
                'capabilities': {'historyFirst': true},
              };
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
      );

      await transport.handshake();

      expect(transport.serverHistoryFirst, isTrue);
      expect(
        (helloBody(calls)['capabilities'] as Map)['historyFirst'],
        isTrue,
      );
    });

    test('no broadcast (older desktop): the key is never declared', () async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            if (method == 'helloConversationV4') {
              return {'connectionId': 'c1'};
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
      );

      await transport.handshake();

      expect(transport.serverHistoryFirst, isFalse);
      expect(
        (helloBody(calls)['capabilities'] as Map).containsKey('historyFirst'),
        isFalse,
      );
    });

    test('a non-boolean broadcast value does not arm the declaration',
        () async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            if (method == 'helloConversationV4') {
              return {
                'connectionId': 'c1',
                'capabilities': {'historyFirst': 'yes'},
              };
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
      );

      await transport.handshake();

      expect(transport.serverHistoryFirst, isFalse);
      expect(
        (helloBody(calls)['capabilities'] as Map).containsKey('historyFirst'),
        isFalse,
      );
    });

    test('rejected hello strips historyFirst and retries once', () async {
      final hellos = <Map>[];
      final logs = <String>[];
      var attempts = 0;
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            if (method == 'helloConversationV4') {
              return {
                'connectionId': 'c1',
                'capabilities': {'historyFirst': true},
              };
            }
            if (method == 'initializeConversationV4') {
              attempts++;
              final body = args.single as Map;
              hellos.add(body);
              final caps = body['capabilities'];
              if (caps is Map && caps['historyFirst'] == true) {
                throw ChannelRpcError('invalid clientHello', null);
              }
              return const {};
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
        onLog: logs.add,
      );

      await transport.handshake();

      expect(attempts, 2, reason: 'one single-key downgrade retry');
      expect((hellos[0]['capabilities'] as Map)['historyFirst'], isTrue);
      expect(
        (hellos[1]['capabilities'] as Map).containsKey('historyFirst'),
        isFalse,
      );
      expect(logs.join('\n'), contains('retrying without historyFirst'));
      // The latch: this handshake's historyFirst is gone for good.
      expect(transport.serverHistoryFirst, isFalse);
    });

    test('a second rejection (both keys stripped) propagates', () async {
      final hellos = <Map>[];
      var attempts = 0;
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            if (method == 'helloConversationV4') {
              return {
                'connectionId': 'c1',
                'capabilities': {'historyFirst': true},
              };
            }
            if (method == 'initializeConversationV4') {
              attempts++;
              hellos.add(args.single as Map);
              throw ChannelRpcError('nope', null);
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
      );

      await expectLater(
        transport.handshake(),
        throwsA(isA<ChannelRpcError>()),
      );
      // historyFirst downgrade, then workflowRunDeltas downgrade, then the
      // bare hello propagates — the original retry count is preserved.
      expect(attempts, 3);
      expect(hellos, hasLength(3));
      expect(
        (hellos[2]['capabilities'] as Map).containsKey('historyFirst'),
        isFalse,
      );
      expect(
        (hellos[2]['capabilities'] as Map).containsKey('workflowRunDeltas'),
        isFalse,
      );
    });

    test('bridge recovery re-arms the declaration from the fresh hello',
        () async {
      var broadcast = true;
      final hellos = <Map>[];
      final session = _FakeBridgeSession(
        _respondingChannelClient((channel, method, args) {
          if (method == 'helloConversationV4') {
            return {
              'connectionId': 'c1',
              if (broadcast) 'capabilities': {'historyFirst': true},
            };
          }
          if (method == 'initializeConversationV4') {
            hellos.add(args.single as Map);
            return const {};
          }
          return const {};
        }),
      );
      final transport = ConversationTransport(
        session: session,
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
      );

      await transport.handshake();
      expect(transport.serverHistoryFirst, isTrue);

      // The rebuilt bridge's desktop no longer broadcasts it: the next
      // handshake starts from false.
      broadcast = false;
      session.recovered.value++;
      await transport.handshake();
      expect(transport.serverHistoryFirst, isFalse);
      expect(
        (hellos.last['capabilities'] as Map).containsKey('historyFirst'),
        isFalse,
      );
    });
  });

  group('conversationSubscribe historyFirst body (task 11-24 R2)', () {
    Future<Map<Object?, Object?>> subscribeWith({
      bool broadcast = true,
      String? retryInitialization,
    }) async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            if (method == 'helloConversationV4') {
              return {
                'connectionId': 'c1',
                if (broadcast) 'capabilities': {'historyFirst': true},
              };
            }
            if (method == 'subscribeConversationV4') {
              return {
                'ack': {'subscriptionId': 'sub-1'},
              };
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
      );
      final sub = await transport.subscribe(
        's1',
        retryInitialization: retryInitialization,
      );
      await sub.dispose();
      return calls
          .firstWhere((c) => c.$2 == 'subscribeConversationV4')
          .$3
          .single as Map<Object?, Object?>;
    }

    test('retryInitialization rides the body verbatim when historyFirst was '
        'broadcast', () async {
      final body = await subscribeWith(retryInitialization: 'attempt-1');

      expect(body['retryInitialization'], 'attempt-1');
      // The subscribe body never carries historyFirst — the host injects it.
      expect(body.containsKey('historyFirst'), isFalse);
    });

    test('no retryInitialization: the key is absent', () async {
      final body = await subscribeWith();
      expect(body.containsKey('retryInitialization'), isFalse);
    });

    test('historyFirst not broadcast: retryInitialization is dropped',
        () async {
      final body = await subscribeWith(
        broadcast: false,
        retryInitialization: 'attempt-1',
      );
      expect(body.containsKey('retryInitialization'), isFalse);
    });

    test('empty retryInitialization: the key is absent', () async {
      final body = await subscribeWith(retryInitialization: '');
      expect(body.containsKey('retryInitialization'), isFalse);
    });

    test('bridge recovery after ack does not resend stale retryInitialization',
        () async {
      final subscribeBodies = <Map<Object?, Object?>>[];
      final session = _FakeBridgeSession(
        _respondingChannelClient((channel, method, args) {
          if (method == 'helloConversationV4') {
            return {
              'connectionId': 'c1',
              'capabilities': {'historyFirst': true},
            };
          }
          if (method == 'subscribeConversationV4') {
            subscribeBodies.add(args.single as Map<Object?, Object?>);
            return {
              'ack': {'subscriptionId': 'sub-${subscribeBodies.length}'},
            };
          }
          return const {};
        }),
      );
      final transport = ConversationTransport(
        session: session,
        scope: {'workspacePath': '/repo'},
      );
      final sub = await transport.subscribe(
        's1',
        retryInitialization: 'attempt-1',
      );
      expect(subscribeBodies, hasLength(1));
      expect(subscribeBodies.first['retryInitialization'], 'attempt-1');

      // Reconnect on the same subscription: the retry was already consumed on
      // the first ack, so recovery resubscribes without the stale attemptId.
      session.recovered.value++;
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(subscribeBodies, hasLength(2));
      expect(
        subscribeBodies.last.containsKey('retryInitialization'),
        isFalse,
      );
      await sub.dispose();
    });
  });

  group('subscribe ack openTiming (task 11-24 R2)', () {
    test('an openTiming map is written to the diagnostics log', () async {
      final logs = <String>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            if (method == 'helloConversationV4') {
              return {'connectionId': 'c1'};
            }
            if (method == 'subscribeConversationV4') {
              return {
                'ack': {
                  'subscriptionId': 'sub-1',
                  'openTiming': {
                    'version': 1,
                    'sessionRuntimeState': 'cold',
                    'historyReadyMs': 2317,
                    'snapshotRowCount': 42,
                  },
                },
              };
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        onLog: logs.add,
      );

      final sub = await transport.subscribe('s1');
      await sub.dispose();

      final timing = logs.where((l) => l.contains('openTiming'));
      expect(timing, hasLength(1));
      expect(timing.single, contains('historyReadyMs'));
      expect(timing.single, contains('2317'));
    });

    test('an ack without openTiming logs no timing line', () async {
      final logs = <String>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            if (method == 'helloConversationV4') {
              return {'connectionId': 'c1'};
            }
            if (method == 'subscribeConversationV4') {
              return {
                'ack': {'subscriptionId': 'sub-1'},
              };
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        onLog: logs.add,
      );

      final sub = await transport.subscribe('s1');
      await sub.dispose();

      expect(logs.where((l) => l.contains('openTiming')), isEmpty);
    });

    test('a non-map openTiming is ignored', () async {
      final logs = <String>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            if (method == 'helloConversationV4') {
              return {'connectionId': 'c1'};
            }
            if (method == 'subscribeConversationV4') {
              return {
                'ack': {'subscriptionId': 'sub-1', 'openTiming': 'fast'},
              };
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        onLog: logs.add,
      );

      final sub = await transport.subscribe('s1');
      await sub.dispose();

      expect(logs.where((l) => l.contains('openTiming')), isEmpty);
    });
  });

  group('conversationSubscribe workflowRunDeltas body', () {
    Future<Map<Object?, Object?>> subscribeBody({
      required bool gate,
      List<(String, String, List<Object?>)>? calls,
    }) async {
      calls ??= [];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls!.add((channel, method, args));
            if (method == 'helloConversationV4') {
              return {'connectionId': 'c1'};
            }
            if (method == 'subscribeConversationV4') {
              return {
                'ack': {'subscriptionId': 'sub-1'},
              };
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: gate,
      );
      final sub = await transport.subscribe('s1');
      await sub.dispose();
      return calls
          .firstWhere((c) => c.$2 == 'subscribeConversationV4')
          .$3
          .single as Map<Object?, Object?>;
    }

    test('gate on: subscribe body carries the key (official @270820092)',
        () async {
      final body = await subscribeBody(gate: true);
      expect(body['sessionId'], 's1');
      expect(body['workflowRunDeltas'], isTrue);
    });

    test('gate off: subscribe body omits the key', () async {
      final body = await subscribeBody(gate: false);
      expect(body.containsKey('workflowRunDeltas'), isFalse);
    });

    test('after a hello downgrade the subscribe body also drops it', () async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            if (method == 'helloConversationV4') {
              return {'connectionId': 'c1'};
            }
            if (method == 'initializeConversationV4') {
              final body = args.single as Map;
              final caps = body['capabilities'];
              if (caps is Map && caps['workflowRunDeltas'] == true) {
                throw ChannelRpcError('invalid clientHello', null);
              }
              return const {};
            }
            if (method == 'subscribeConversationV4') {
              return {
                'ack': {'subscriptionId': 'sub-1'},
              };
            }
            return const {};
          }),
        ),
        scope: {'workspacePath': '/repo'},
        workspaceHookReviewUi: true,
      );
      final sub = await transport.subscribe('s1');
      await sub.dispose();
      final body = calls
          .firstWhere((c) => c.$2 == 'subscribeConversationV4')
          .$3
          .single as Map<Object?, Object?>;
      expect(body.containsKey('workflowRunDeltas'), isFalse);
    });
  });

  group('workflowRuns snapshot and delta merge', () {
    Map<String, dynamic> header() => {
      'runId': 'r1',
      'status': 'running',
      'usage': {'spentTokens': 0},
      'lastEventSequence': 1,
    };

    test('snapshot parses {revision, runs[]} into the typed mirror', () {
      final state = ConversationState();
      _injectSnapshot(state, snapshot: {
        'workflowRuns': {
          'revision': 7,
          'runs': [
            {...header(), 'actors': [], 'nodes': []},
          ],
        },
      });
      expect(state.workflowRuns.revision, 7);
      expect(state.workflowRuns.runs, hasLength(1));
      final run = state.workflowRuns.views.single;
      expect(run.runId, 'r1');
      expect(run.status, 'running');
      expect(run.nodesTotal, 0);
    });

    test('snapshot without workflowRuns resets to empty', () {
      final state = ConversationState();
      _injectSnapshot(state, snapshot: {
        'workflowRuns': {
          'revision': 7,
          'runs': [header()],
        },
      });
      _injectSnapshot(state, seq: 6);
      expect(state.workflowRuns.isEmpty, isTrue);
      expect(state.workflowRuns.revision, 0);
    });

    test('typed view: actors count + settled nodes', () {
      final view = WorkflowRun({
        ...header(),
        'actors': [
          {'siteId': 'a', 'ordinal': 0},
          {'siteId': 'b', 'ordinal': 0},
        ],
        'nodes': [
          {'siteId': 'a', 'ordinal': 0, 'phase': 'settled'},
          {'siteId': 'a', 'ordinal': 1, 'outcome': 'ok'},
          {'siteId': 'a', 'ordinal': 2, 'phase': 'executing'},
        ],
      });
      expect(view.actorsCount, 2);
      expect(view.nodesTotal, 3);
      // Official `Ye` projection: only `phase == 'settled'` counts. The
      // `outcome == 'ok'` node without a settled phase is still running and
      // must not inflate progress.
      expect(view.nodesSettled, 1);
    });

    test('projection: real fixture adds the evicted-node counters', () {
      final run = WorkflowRun(workflowRunFixture());
      final settledNodes =
          run.nodes.where((n) => n['phase'] == 'settled').length;

      expect(run.nodes, hasLength(4));
      expect(run.nodesUnlisted, 2);
      expect(run.nodesTotal, run.nodes.length + run.nodesUnlisted);
      expect(run.nodesTotal, 6);
      expect(run.nodesUnlistedSettled, 1);
      expect(run.nodesSettled, settledNodes + run.nodesUnlistedSettled);
      expect(run.nodesSettled, 2);
    });

    test('projection: absent or empty usage means no unlisted nodes', () {
      final withoutUsage = WorkflowRun({
        'runId': 'r1',
        'status': 'running',
        'nodes': [
          {'siteId': 'a', 'ordinal': 0, 'phase': 'settled'},
        ],
        'lastEventSequence': 1,
      });
      expect(withoutUsage.usage, isEmpty);
      expect(withoutUsage.nodesUnlisted, 0);
      expect(withoutUsage.nodesUnlistedSettled, 0);
      expect(withoutUsage.nodesTotal, 1);
      expect(withoutUsage.nodesSettled, 1);

      final emptyUsage = WorkflowRun({
        'runId': 'r1',
        'status': 'running',
        'usage': <String, Object?>{},
        'nodes': <Object?>[],
        'lastEventSequence': 1,
      });
      expect(emptyUsage.nodesTotal, 0);
      expect(emptyUsage.nodesSettled, 0);
    });

    test('projection: malformed nodes/usage read as empty instead of throwing',
        () {
      final badNodes = WorkflowRun({
        'runId': 'r1',
        'status': 'running',
        'usage': {'spentTokens': 1},
        'nodes': 'not-a-list',
        'lastEventSequence': 1,
      });
      expect(badNodes.nodes, isEmpty);
      expect(badNodes.nodesTotal, 0);
      expect(badNodes.nodesSettled, 0);

      final badUsage = WorkflowRun({
        'runId': 'r1',
        'status': 'running',
        'usage': 'not-a-map',
        'nodes': [
          'not-a-map',
          {'siteId': 'a', 'ordinal': 0, 'phase': 'settled'},
        ],
        'lastEventSequence': 1,
      });
      expect(badUsage.usage, isEmpty);
      expect(badUsage.nodes, hasLength(1));
      expect(badUsage.nodesTotal, 1);
      expect(badUsage.nodesSettled, 1);
    });

    test('typed views: real fixture exposes the run members', () {
      final run = WorkflowRun(workflowRunFixture());

      expect(run.runId, 'dwfrun-714b4217-a5d7-4f02-89b2-b5eed096edf1');
      expect(run.status, 'running');
      expect(run.stopReason, isNull);
      expect(run.toolCallId, 'call_6314e8f0988a403ba9f39e53');
      expect(run.spentTokens, 38994588);
      expect(run.nodesUsed, 6);
      expect(run.agentsRunning, 1);
      expect(run.actors, hasLength(2));
      expect(run.actors.first.name, '设计架构师');
      expect(run.actors.last.model, 'provider/model-x');
      expect(run.nodesView, hasLength(4));
      expect(run.nodesView.first.kind, 'ask');
      expect(run.nodesView.first.lastToolName, 'Read');
      expect(run.nodesView.first.lastToolTarget, 'MainActivity.kt');
      expect(run.nodesView[2].cached, isTrue);
      expect(run.phases.map((p) => p.name), ['勘察现有界面', '落地品牌']);
      expect(run.phases.last.rounds, 2);
      expect(run.phaseNames, ['勘察现有界面', '落地品牌']);
      expect(run.currentPhase, '落地品牌');
      expect(run.pendingQuestions.single.qid, 'q1');
      expect(run.pendingQuestions.single.question, '主色使用哪一版？');
      expect(run.artifacts.single.title, '改造进度');
      expect(run.artifacts.single.primary, isTrue);
      expect(run.reports.single.artifactId, 'progress');
      expect(run.unlistedByPhase.single.phaseName, '落地品牌');
      expect(run.unlistedByPhase.single.settled, 1);
      expect(run.subagentModel, 'provider/model-x');
      expect(run.lastEventSequence, 42);
      expect(run.truncated, isFalse);
    });

    test('typed views: malformed nested members read as empty', () {
      final run = WorkflowRun({
        'runId': 'r1',
        'status': 'running',
        'usage': {'spentTokens': 0},
        'actors': 'nope',
        'phases': [1, 'x'],
        'pendingQuestions': {'qid': 'q1'},
        'artifacts': [null],
        'reports': 'nope',
        'phaseNames': 'nope',
        'lastEventSequence': 1,
      });
      expect(run.actors, isEmpty);
      expect(run.phases, isEmpty);
      expect(run.phaseNames, isEmpty);
      expect(run.pendingQuestions, isEmpty);
      expect(run.artifacts, isEmpty);
      expect(run.reports, isEmpty);
      expect(run.agentsRunning, 0);
    });

    test('updated: run patch merge + cleared', () {
      var s = WorkflowRuns(revision: 3, runs: <Map<String, dynamic>>[
        {...header(), 'nodes': <Object?>[]},
      ]);
      s = applyWorkflowRunDelta(s, {
        'op': 'workflowRun.updated',
        'runId': 'r1',
        'revision': 4,
        'run': {'status': 'completed'},
        'cleared': ['lastEventSequence'],
      });
      expect(s.revision, 4);
      expect(s.runs.single['status'], 'completed');
      expect(s.runs.single.containsKey('lastEventSequence'), isFalse);
    });

    test('updated: actors/nodes upsert by siteId\\0ordinal, tail-append', () {
      var s = WorkflowRuns(revision: 1, runs: <Map<String, dynamic>>[
        {
          ...header(),
          'actors': [
            {'siteId': 'a', 'ordinal': 0, 'status': 'running'},
          ],
          'nodes': <Object?>[],
        },
      ]);
      s = applyWorkflowRunDelta(s, {
        'op': 'workflowRun.updated',
        'runId': 'r1',
        'revision': 2,
        'actors': [
          {'siteId': 'a', 'ordinal': 0, 'status': 'completed'},
          {'siteId': 'b', 'ordinal': 0, 'status': 'running'},
        ],
      });
      final actors = s.runs.single['actors'] as List;
      expect(actors, hasLength(2));
      expect(actors[0]['status'], 'completed', reason: 'same key overwritten');
      expect(actors[1]['siteId'], 'b', reason: 'new key appended');
    });

    test('updated: removedActors filter before upsert', () {
      var s = WorkflowRuns(revision: 1, runs: <Map<String, dynamic>>[
        {
          ...header(),
          'actors': [
            {'siteId': 'a', 'ordinal': 0},
            {'siteId': 'b', 'ordinal': 0},
          ],
          'nodes': <Object?>[],
        },
      ]);
      s = applyWorkflowRunDelta(s, {
        'op': 'workflowRun.updated',
        'runId': 'r1',
        'revision': 2,
        'removedActors': [
          {'siteId': 'b', 'ordinal': 0},
        ],
      });
      final actors = s.runs.single['actors'] as List;
      expect(actors, hasLength(1));
      expect(actors.single['siteId'], 'a');
    });

    test('updated: a new run only inserts on a complete header', () {
      final incomplete = applyWorkflowRunDelta(
        const WorkflowRuns(revision: 1),
        {
          'op': 'workflowRun.updated',
          'runId': 'r2',
          'revision': 2,
          'run': {'runId': 'r2'},
        },
      );
      expect(incomplete.runs, isEmpty);
      expect(incomplete.revision, 2, reason: 'revision still advances');

      final complete = applyWorkflowRunDelta(
        incomplete,
        {
          'op': 'workflowRun.updated',
          'runId': 'r2',
          'revision': 3,
          'run': {
            'runId': 'r2',
            'status': 'pending',
            'usage': <String, Object?>{},
            'lastEventSequence': 0,
          },
        },
      );
      expect(complete.runs, hasLength(1));
      expect(complete.runs.single['runId'], 'r2');
      expect(complete.runs.single['actors'], isEmpty);
      expect(complete.runs.single['nodes'], isEmpty);
    });

    test('updated: a lagging revision is dropped (identity preserved)', () {
      final state = WorkflowRuns(revision: 5, runs: <Map<String, dynamic>>[
        header(),
      ]);
      final result = applyWorkflowRunDelta(state, {
        'op': 'workflowRun.updated',
        'runId': 'r1',
        'revision': 4,
        'run': {'status': 'errored'},
      });
      expect(identical(result, state), isTrue);
      expect(result.runs.single['status'], 'running');
    });

    test('removed: filters the run by runId; absent is a no-op', () {
      final state = WorkflowRuns(revision: 1, runs: <Map<String, dynamic>>[
        header(),
      ]);
      final removed = applyWorkflowRunDelta(state, {
        'op': 'workflowRun.removed',
        'runId': 'r1',
        'revision': 2,
      });
      expect(removed.runs, isEmpty);
      expect(removed.revision, 2);
      final again = applyWorkflowRunDelta(removed, {
        'op': 'workflowRun.removed',
        'runId': 'r1',
        'revision': 3,
      });
      expect(again.revision, 3);
      expect(again.runs, isEmpty);
    });

    test('coalesce: same-runId updates fold into one', () {
      final out = coalesceWorkflowRunDeltas([
        {
          'op': 'workflowRun.updated',
          'runId': 'r1',
          'revision': 1,
          'run': {'status': 'running'},
        },
        {
          'op': 'workflowRun.updated',
          'runId': 'r1',
          'revision': 2,
          'run': {'status': 'completed'},
        },
        {
          'op': 'workflowRun.updated',
          'runId': 'r2',
          'revision': 2,
          'run': {'status': 'running'},
        },
      ]);
      expect(out, hasLength(2));
      final r1 = out.firstWhere((d) => d['runId'] == 'r1');
      expect((r1['run'] as Map)['status'], 'completed');
      expect(r1['revision'], 2);
      expect(out.last['runId'], 'r2');
    });

    test('coalesce: removed swallows earlier same-runId updates', () {
      final out = coalesceWorkflowRunDeltas([
        {
          'op': 'workflowRun.updated',
          'runId': 'r1',
          'revision': 1,
          'run': {'status': 'running'},
        },
        {
          'op': 'workflowRun.removed',
          'runId': 'r1',
          'revision': 2,
        },
      ]);
      expect(out, hasLength(1));
      expect(out.single['op'], 'workflowRun.removed');
    });

    test('coalesce: a workflowRuns state.updated is a barrier', () {
      final out = coalesceWorkflowRunDeltas([
        {
          'op': 'workflowRun.updated',
          'runId': 'r1',
          'revision': 1,
          'run': {'status': 'running'},
        },
        {
          'op': 'state.updated',
          'patch': {'workflowRuns': {'revision': 5, 'runs': <Object?>[]}},
        },
        {
          'op': 'workflowRun.updated',
          'runId': 'r1',
          'revision': 6,
          'run': {'status': 'completed'},
        },
      ]);
      expect(out.where((d) => d['op'] == 'workflowRun.updated'), hasLength(2),
          reason: 'the barrier blocks folding across itself');
    });

    test('applyFrame: deltas mutate the mirror after a snapshot', () {
      final state = ConversationState();
      _injectSnapshot(state, seq: 1, snapshot: {
        'workflowRuns': {
          'revision': 1,
          'runs': [
            {...header(), 'nodes': <Object?>[]},
          ],
        },
      });
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'workflowRun.updated',
              'runId': 'r1',
              'revision': 2,
              'run': {'status': 'completed'},
            },
          ],
        },
        'fromSeq': 1,
        'toSeq': 2,
      }, onGap: () => fail('unexpected gap'));
      expect(state.workflowRuns.runs.single['status'], 'completed');
      expect(state.workflowRuns.revision, 2);

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'workflowRun.removed',
              'runId': 'r1',
              'revision': 3,
            },
          ],
        },
        'fromSeq': 2,
        'toSeq': 3,
      }, onGap: () => fail('unexpected gap'));
      expect(state.workflowRuns.isEmpty, isTrue);
    });

    test('applyFrame: state.updated patch replaces the whole family', () {
      final state = ConversationState();
      _injectSnapshot(state, seq: 1, snapshot: {
        'workflowRuns': {
          'revision': 1,
          'runs': [header()],
        },
      });
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'state.updated',
              'patch': {
                'workflowRuns': {
                  'revision': 9,
                  'runs': [
                    {
                      'runId': 'r9',
                      'status': 'running',
                      'usage': <String, Object?>{},
                      'lastEventSequence': 9,
                      'actors': <Object?>[],
                      'nodes': <Object?>[],
                    },
                  ],
                },
              },
            },
          ],
        },
        'fromSeq': 1,
        'toSeq': 2,
      }, onGap: () => fail('unexpected gap'));
      expect(state.workflowRuns.revision, 9);
      expect(state.workflowRuns.runs.single['runId'], 'r9');
    });
  });

  group('respondWorkspaceHookReview', () {
    Future<Map<Object?, Object?>> sendEnvelope(Map<String, dynamic> frame,
        List<String> reviewItemIds) async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            return const {'status': 'accepted'};
          }),
        ),
        scope: {'workspacePath': '/repo'},
      );
      await transport.respondWorkspaceHookReview('s1', frame, reviewItemIds);
      final arg = calls
          .firstWhere((c) => c.$2 == 'sendConversationCommandV4')
          .$3
          .single;
      return (arg as Map)['envelope'] as Map;
    }

    test('strict payload: identity fields verbatim + trust_selected', () async {
      final envelope = await sendEnvelope(const {
        'kind': 'workspaceHookReview',
        'sessionId': 's1',
        'taskId': 't1',
        'runId': 'r1',
        'remoteSessionId': 'rs9',
        'workspaceIdentity': 'wid',
        'bundleDigest':
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'reviewFlowId': 'rf1',
        'generation': 2,
        'interactionId': 'i1',
        'workspaceLabel': 'repo',
      }, ['item1', 'item2']);

      expect(envelope['sessionId'], 's1');
      expect(envelope['type'], 'respondWorkspaceHookReview');
      // .strict() schema — exact field set, no extras.
      expect(envelope['payload'], {
        'sessionId': 's1',
        'taskId': 't1',
        'runId': 'r1',
        'remoteSessionId': 'rs9',
        'workspaceIdentity': 'wid',
        'bundleDigest':
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'reviewFlowId': 'rf1',
        'generation': 2,
        'interactionId': 'i1',
        'decision': {
          'action': 'trust_selected',
          'reviewItemIds': ['item1', 'item2'],
        },
      });
    });

    test('remoteSessionId omitted when absent; ids deduped in order',
        () async {
      final envelope = await sendEnvelope(const {
        'kind': 'workspaceHookReview',
        'sessionId': 's1',
        'taskId': 't1',
        'runId': 'r1',
        'workspaceIdentity': 'wid',
        'bundleDigest': 'digest',
        'reviewFlowId': 'rf1',
        'generation': 1,
        'interactionId': 'i1',
      }, ['a', 'a', 'b']);

      final payload = envelope['payload'] as Map;
      expect(payload.containsKey('remoteSessionId'), isFalse);
      expect(payload['decision'], {
        'action': 'trust_selected',
        'reviewItemIds': ['a', 'b'],
      });
    });
  });

  group('requestWorkspaceHookReview payload (11-24 R4)', () {
    Future<Map<Object?, Object?>> sendEnvelope() async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            return const {'status': 'accepted'};
          }),
        ),
        scope: {'workspacePath': '/repo'},
      );
      await transport.requestWorkspaceHookReview(
        's1',
        workspaceIdentity: 'wid',
        bundleDigest: 'digest-1',
      );
      final arg = calls
          .firstWhere((c) => c.$2 == 'sendConversationCommandV4')
          .$3
          .single;
      return (arg as Map)['envelope'] as Map;
    }

    test('strict payload: exactly the three fields', () async {
      final envelope = await sendEnvelope();
      expect(envelope['type'], 'requestWorkspaceHookReview');
      expect(envelope['payload'], {
        'sessionId': 's1',
        'workspaceIdentity': 'wid',
        'bundleDigest': 'digest-1',
      });
    });
  });

  group('stop payload (11-24 R2)', () {
    Future<Map<Object?, Object?>> sendStop({String? expected}) async {
      final calls = <(String, String, List<Object?>)>[];
      final transport = ConversationTransport(
        session: _FakeBridgeSession(
          _respondingChannelClient((channel, method, args) {
            calls.add((channel, method, args));
            return const {'status': 'accepted'};
          }),
        ),
        scope: {'workspacePath': '/repo'},
      );
      await transport.stop('s1', expectedForegroundExecutionId: expected);
      final arg = calls
          .firstWhere((c) => c.$2 == 'sendConversationCommandV4')
          .$3
          .single;
      return (arg as Map)['envelope'] as Map;
    }

    test('known id: payload is exactly the one field', () async {
      final envelope = await sendStop(expected: 'exec-1');
      expect(envelope['type'], 'stop');
      expect(envelope['payload'], {
        'expectedForegroundExecutionId': 'exec-1',
      });
    });

    test('no id: empty payload', () async {
      final envelope = await sendStop();
      expect(envelope['type'], 'stop');
      expect(envelope['payload'], const <String, dynamic>{});
    });

    test('empty string is not sent (desktop schema min(1))', () async {
      final envelope = await sendStop(expected: '');
      expect(envelope['payload'], const <String, dynamic>{});
    });
  });

  group('contentChangeSeq: wire-content change detection (11-04 R2)', () {
    late ConversationState state;

    setUp(() {
      state = ConversationState();
    });

    void applyDeltas(List<Map<String, dynamic>> deltas) {
      state.applyFrame({
        'payload': {'kind': 'deltas', 'deltas': deltas},
        'fromSeq': state.seq,
        'toSeq': state.seq + 1,
      }, onGap: () => fail('unexpected gap'));
    }

    test('every snapshot counts: the resync silence window is reset by the '
        'snapshot it returns', () {
      expect(state.contentChangeSeq, 0);
      _injectSnapshot(state, seq: 1);
      expect(state.contentChangeSeq, 1);
      // Identical content, new authoritative frame: still a content signal
      // (design §3.1 "_applySnapshot 恒计").
      _injectSnapshot(state, seq: 2);
      expect(state.contentChangeSeq, 2);
    });

    test('row.upserted with a fresh instance but identical content (new '
        'updatedAt only) does not count; the new face passes through', () {
      final progress = {
        'fraction': 0.25,
        'total': 8,
        'message': 'Reading files',
        'updatedAt': 1000,
      };
      final preview = {
        'text': 'line 1\nline 2',
        'fullText': 'full output',
        'totalLines': 42,
        'totalBytes': 4096,
        'linesEstimated': false,
      };
      _injectSnapshot(state, rows: [
        {
          'rowId': 1,
          'kind': 'toolCall',
          'status': 'running',
          'progress': progress,
          'outputPreview': preview,
        },
      ]);
      final baseline = state.contentChangeSeq;

      applyDeltas([
        {
          'op': 'row.upserted',
          'row': {
            'rowId': 1,
            'kind': 'toolCall',
            'status': 'running',
            'progress': {...progress, 'updatedAt': 2000},
            'outputPreview': {...preview},
          },
        },
      ]);

      expect(state.contentChangeSeq, baseline,
          reason: 'field fingerprint: updatedAt is excluded, so a decoded '
              'fresh instance with the same content is a no-op');
      // Protocol stays a pure data projection: both maps land verbatim.
      expect(state.rows.single['progress'], {...progress, 'updatedAt': 2000});
      expect(state.rows.single['outputPreview'], preview);
    });

    test('every fingerprinted field counts when it moves', () {
      Map<String, dynamic> base() => {
        'rowId': 1,
        'kind': 'toolCall',
        'status': 'running',
        'state': 'streaming',
        'text': 'text',
        'inputText': 'input',
        'output': {'text': 'out'},
        'summaryText': 'summary',
        'error': {'message': 'boom'},
        'progress': {'fraction': 0.1, 'total': 5, 'message': 'm'},
        'outputPreview': {'text': 'p', 'totalLines': 3, 'totalBytes': 30},
      };
      final variants = <(String, Map<String, dynamic> Function())>[
        ('status', () => {...base(), 'status': 'success'}),
        ('state', () => {...base(), 'state': 'settled'}),
        ('text', () => {...base(), 'text': 'text changed'}),
        ('inputText', () => {...base(), 'inputText': 'input changed'}),
        (
          'output.text',
          () => {
            ...base(),
            'output': {'text': 'out changed'},
          },
        ),
        ('summaryText', () => {...base(), 'summaryText': 's2'}),
        (
          'error.message',
          () => {
            ...base(),
            'error': {'message': 'other'},
          },
        ),
        (
          'progress.fraction',
          () => {
            ...base(),
            'progress': {'fraction': 0.9, 'total': 5, 'message': 'm'},
          },
        ),
        (
          'progress.total',
          () => {
            ...base(),
            'progress': {'fraction': 0.1, 'total': 6, 'message': 'm'},
          },
        ),
        (
          'progress.message',
          () => {
            ...base(),
            'progress': {'fraction': 0.1, 'total': 5, 'message': 'n'},
          },
        ),
        (
          'outputPreview.text',
          () => {
            ...base(),
            'outputPreview': {'text': 'q', 'totalLines': 3, 'totalBytes': 30},
          },
        ),
        (
          'outputPreview.totalLines',
          () => {
            ...base(),
            'outputPreview': {'text': 'p', 'totalLines': 4, 'totalBytes': 30},
          },
        ),
        (
          'outputPreview.totalBytes',
          () => {
            ...base(),
            'outputPreview': {'text': 'p', 'totalLines': 3, 'totalBytes': 31},
          },
        ),
      ];
      for (final (field, build) in variants) {
        final fresh = ConversationState();
        _injectSnapshot(fresh, rows: [base()]);
        final before = fresh.contentChangeSeq;
        fresh.applyFrame({
          'payload': {
            'kind': 'deltas',
            'deltas': [
              {'op': 'row.upserted', 'row': build()},
            ],
          },
          'fromSeq': fresh.seq,
          'toSeq': fresh.seq + 1,
        }, onGap: () => fail('unexpected gap'));
        expect(fresh.contentChangeSeq, before + 1,
            reason: '$field change must count as wire content');
      }
    });

    test('message-only progress is a legal wire form: it counts and is '
        'stored exactly as sent (no cascade fallback)', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'toolCall', 'status': 'running'},
      ]);
      final baseline = state.contentChangeSeq;

      applyDeltas([
        {
          'op': 'row.upserted',
          'row': {
            'rowId': 1,
            'kind': 'toolCall',
            'status': 'running',
            'progress': {'message': 'Waiting for approval'},
          },
        },
      ]);

      expect(state.contentChangeSeq, baseline + 1);
      expect(state.rows.single['progress'], {'message': 'Waiting for approval'},
          reason: 'no default fraction/bytes is synthesized at this layer');
    });

    test('row.upserted for a row outside the window (index -1) does not '
        'count', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'user', 'text': 'held'},
      ]);
      final baseline = state.contentChangeSeq;
      applyDeltas([
        {
          'op': 'row.upserted',
          'row': {'rowId': 99, 'kind': 'user', 'text': 'elsewhere'},
        },
      ]);
      expect(state.contentChangeSeq, baseline,
          reason: 'the window was not extended, nothing to render');
      expect(state.rows, hasLength(1));
    });

    test('row.delta real append counts; a no-op (unknown path / kind '
        'mismatch) does not and registers the word', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'assistantText', 'text': 'Hello'},
      ]);
      var baseline = state.contentChangeSeq;

      applyDeltas([
        {'op': 'row.delta', 'rowId': 1, 'path': 'text', 'append': ' world'},
      ]);
      expect(state.contentChangeSeq, baseline + 1);
      baseline = state.contentChangeSeq;

      // Unknown path: _appendToRow returns the same instance.
      applyDeltas([
        {'op': 'row.delta', 'rowId': 1, 'path': 'futureField', 'append': 'x'},
      ]);
      expect(state.contentChangeSeq, baseline,
          reason: 'a no-op delta must not look like wire content');
      expect(state.unknownDeltaPaths, {'futureField'});
      expect(state.seq, 7, reason: 'seq advancement is untouched');

      // Kind mismatch: the path exists but this row kind cannot carry it.
      applyDeltas([
        {'op': 'row.delta', 'rowId': 1, 'path': 'inputText', 'append': 'x'},
      ]);
      expect(state.contentChangeSeq, baseline);
      expect(state.unknownDeltaPaths, {'futureField', 'inputText'});
    });

    test('row.appended / row.removed / state.updated (non-empty patch) count '
        'on occurrence; an empty patch does not', () {
      _injectSnapshot(state, rows: [
        {'rowId': 1, 'kind': 'user', 'text': 'a'},
        {'rowId': 2, 'kind': 'assistantText', 'text': 'b'},
      ]);
      var baseline = state.contentChangeSeq;

      applyDeltas([
        {
          'op': 'row.appended',
          'row': {'rowId': 3, 'kind': 'user', 'text': 'c'},
        },
      ]);
      expect(state.contentChangeSeq, baseline + 1);

      baseline = state.contentChangeSeq;
      applyDeltas([
        {'op': 'row.removed', 'fromRowId': 3},
      ]);
      expect(state.contentChangeSeq, baseline + 1);

      baseline = state.contentChangeSeq;
      applyDeltas([
        {
          'op': 'state.updated',
          'patch': {'control': {'phase': 'idle'}},
        },
      ]);
      expect(state.contentChangeSeq, baseline + 1);

      baseline = state.contentChangeSeq;
      applyDeltas([
        {'op': 'state.updated', 'patch': <String, dynamic>{}},
      ]);
      expect(state.contentChangeSeq, baseline,
          reason: 'an empty patch carries no content');
    });

    test('an unknown op never crashes, advances seq, registers the word and '
        'does not count', () {
      _injectSnapshot(state, seq: 2);
      final baseline = state.contentChangeSeq;

      applyDeltas([
        {'op': 'row.futureSurface', 'row': {'rowId': 5}},
      ]);

      expect(state.contentChangeSeq, baseline);
      expect(state.unknownDeltaOps, {'row.futureSurface'});
      expect(state.seq, 3);
      expect(state.rows, isEmpty);
    });

    test('workflowRun deltas count on occurrence', () {
      _injectSnapshot(state, snapshot: {
        'workflowRuns': {'revision': 1, 'runs': []},
      });
      final baseline = state.contentChangeSeq;
      applyDeltas([
        {
          'op': 'workflowRun.updated',
          'runId': 'r1',
          'revision': 2,
          'run': {'runId': 'r1', 'status': 'running', 'usage': {}, 'lastEventSequence': 1},
        },
      ]);
      expect(state.contentChangeSeq, baseline + 1);
    });

    test('local sources never count: they are not wire content', () {
      _injectSnapshot(
        state,
        rows: [
          {'rowId': 1, 'kind': 'assistantText', 'text': 'a'},
        ],
        snapshot: {
          'queue': {
            'items': [
              {'queueItemId': 'q1', 'text': 'parked'},
            ],
            'autoDrain': true,
          },
        },
      );
      final baseline = state.contentChangeSeq;

      state.optimisticPatch({'mode': 'yolo'});
      state.optimisticRowUpdate(1, {'text': 'locally edited'});
      state.optimisticRemoveQueueItem('q1');
      state.prependOlderRows([
        {'rowId': 0, 'kind': 'user', 'text': 'older page'},
      ]);
      state.applyUsageUpdate({'size': 100, 'used': 10});

      expect(state.contentChangeSeq, baseline,
          reason: 'optimistic projections / paging / usage are local, not '
              'wire content — counting them would mask a real silence');
      // The local effects themselves still landed.
      expect(state.rows.first['rowId'], 0);
      expect(state.queueItems, isEmpty);
      expect(state.contextUsage.used, 10);
    });
  });

  group('subscribe stall defenses', () {
    /// Per-test fixture (R4): every test builds its own channels, log list
    /// and transport, so a subscription left running by a failed test can
    /// never write into the next test's log assertions.
    ({
      _ManualChannels channels,
      List<String> logs,
      ConversationTransport transport,
    }) stalledTransport({required Duration ackTimeout}) {
      final channels = _ManualChannels();
      final logs = <String>[];
      return (
        channels: channels,
        logs: logs,
        transport: ConversationTransport(
          session: _FakeBridgeSession(channels.client),
          scope: {'workspacePath': '/repo'},
          // Shrunk watchdog bound: protocol tests drive real timers, no
          // fake_async (see spec/protocol/protocol-guidelines.md §7).
          subscribeAckTimeout: ackTimeout,
          onLog: logs.add,
        ),
      );
    }

    void answerSubscribe(
      _ManualChannels channels,
      String subscriptionId,
      String logEpoch, {
      int at = 0,
    }) =>
        channels.answer(
          'subscribeConversationV4',
          {
            'ack': {'subscriptionId': subscriptionId, 'logEpoch': logEpoch},
          },
          at: at,
        );

    /// Polls [test] until it holds; [what] names the awaited product event.
    /// Only scheduler stalls consume the deadline — on an idle machine these
    /// events follow each other within a few ticks. Every deadline passed
    /// here is 20x the injected watchdog bound (see spec §7): generous for
    /// the timer-bound events, and for events the test itself triggers it
    /// only bounds a dead fixture.
    Future<void> pumpUntil(
      bool Function() test, {
      required String what,
      required Duration timeout,
      required List<String> logs,
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (!test()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('$what was not observed within $timeout\n'
              'logs:\n${logs.join('\n')}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    /// Registers the per-test release; runs even when the test body throws.
    /// [abortPending] answers any subscribe call still parked on the wire.
    /// A reply resolves through microtasks only (ChannelClient completes the
    /// call synchronously in handleMessage), so `done` then completes in the
    /// same event-loop turn and the subscription is disposed instead of
    /// leaving its ack watchdog retrying after the test.
    void releaseAtTestEnd(
      Future<ConversationSubscription> done, {
      void Function()? abortPending,
    }) {
      // A failing initial subscribe is reported by the body's own awaits;
      // no unhandled async error may escape from the teardown of a test
      // that failed earlier.
      done.ignore();
      addTearDown(() async {
        abortPending?.call();
        try {
          final sub = await done.timeout(const Duration(seconds: 5));
          await sub.dispose();
        } on Object {
          // Either `done` never completed — nothing is left retrying, the
          // channel's own 60s timeout reclaims the call — or the initial
          // subscribe failed and the transport already disposed it.
        }
      });
    }

    test('watchdog resubscribes a stalled ack; its late ack never wins',
        () async {
      // Enlarged bound: the pre-threshold check waits a 1/20 slice of it,
      // so a scheduler stall would have to inflate that slice 20x to reach
      // the watchdog (see spec/protocol/protocol-guidelines.md §7).
      const ackTimeout = Duration(milliseconds: 200);
      final (channels: channels, logs: logs, transport: transport) =
          stalledTransport(ackTimeout: ackTimeout);
      final done = transport.subscribe('s1');
      releaseAtTestEnd(done, abortPending: () {
        while (channels.parked.any((p) => p.$1 == 'subscribeConversationV4')) {
          answerSubscribe(channels, 'sub-teardown', 'epoch-teardown');
        }
      });
      await pumpUntil(
        () => channels.count('subscribeConversationV4') == 1,
        what: 'the first subscribe call',
        timeout: ackTimeout * 20,
        logs: logs,
      );

      // Before the bound: no watchdog fire, no second subscribe. The wait
      // is 1/20 of the bound (R1); only a 20x scheduler stall could cross
      // it and trip this negative assertion.
      await Future<void>.delayed(ackTimeout * 0.05);
      expect(channels.count('subscribeConversationV4'), 1,
          reason: 'no resubscribe before the ${ackTimeout.inMilliseconds}ms '
              'ack watchdog fires');

      // Past the bound: the stalled attempt is abandoned and resubscribed.
      // Wait for the event instead of a fixed instant.
      await pumpUntil(
        () => channels.count('subscribeConversationV4') == 2,
        what: 'the watchdog resubscribe',
        timeout: ackTimeout * 20,
        logs: logs,
      );
      expect(logs.join('\n'), contains('subscribe ack stalled'));

      // The new attempt acks and adopts the subscription…
      answerSubscribe(channels, 'sub-2', 'epoch-fresh', at: 1);
      await pumpUntil(
        () => logs.any((l) => l.contains('subscribed conversation/s1 id=sub-2')),
        what: 'the fresh ack being adopted',
        timeout: ackTimeout * 20,
        logs: logs,
      );

      // …then the abandoned attempt acks late — dropped, no takeover.
      answerSubscribe(channels, 'sub-1', 'epoch-stale', at: 0);
      await pumpUntil(
        () => logs.any((l) => l.contains('dropped late subscribe ack')),
        what: 'the late ack being dropped',
        timeout: ackTimeout * 20,
        logs: logs,
      );

      final sub = await done;
      expect(sub.subscriptionId, 'sub-2');
      expect(sub.state.logEpoch, 'epoch-fresh');
      expect(logs.join('\n'), contains('dropped late subscribe ack'));
      // No extra resubscribe was triggered by the dropped ack. This check
      // must CROSS the bound (2x): only then could a watchdog that survived
      // the adopted ack have fired, and a shorter wait would let that
      // regression through. The wait is not racing a live timer — the
      // product cancels it on the ack.
      await Future<void>.delayed(ackTimeout * 2);
      expect(channels.count('subscribeConversationV4'), 2);
    });

    test('bridge recovery racing an in-flight subscribe keeps the newer attempt',
        () async {
      // Same bound as the other two tests. No conclusion here depends on
      // it: the recovery resubscribe and both acks are driven by the test
      // and settle through microtasks — only pumpUntil's 5ms polls sit in
      // between, each due long before the ack watchdog of the attempt it
      // waits on.
      const ackTimeout = Duration(milliseconds: 200);
      final (channels: channels, logs: logs, transport: transport) =
          stalledTransport(ackTimeout: ackTimeout);
      final done = transport.subscribe('s1');
      releaseAtTestEnd(done, abortPending: () {
        while (channels.parked.any((p) => p.$1 == 'subscribeConversationV4')) {
          answerSubscribe(channels, 'sub-teardown', 'epoch-teardown');
        }
      });
      await pumpUntil(
        () => channels.count('subscribeConversationV4') == 1,
        what: 'the first subscribe call',
        timeout: ackTimeout * 20,
        logs: logs,
      );

      // The bridge rebuilds before the first ack: the recovery resubscribe
      // races the still-pending attempt (generation guard's live race).
      // `_resubscribe` awaits the handshake, so the second call appears
      // once the recovery callback's microtask chain completes.
      transport.session.recovered.value++;
      await pumpUntil(
        () => logs.any((l) => l.contains('bridge recovered, resubscribing')),
        what: 'the bridge-recovery resubscribe log',
        timeout: ackTimeout * 20,
        logs: logs,
      );
      await pumpUntil(
        () => channels.count('subscribeConversationV4') == 2,
        what: 'the bridge-recovery resubscribe',
        timeout: ackTimeout * 20,
        logs: logs,
      );
      // The second attempt must come from the recovery wave, not from the
      // ack watchdog. Counting subscribes alone cannot tell the two apart —
      // the watchdog delivers a second subscribe at its bound as well — so
      // the recovery's own log line above is the evidence, and a watchdog
      // that fired as well shows up here.
      expect(logs.join('\n'), isNot(contains('subscribe ack stalled')));

      // New attempt acks first; the abandoned attempt's ack lands after.
      answerSubscribe(channels, 'sub-2', 'epoch-fresh', at: 1);
      await pumpUntil(
        () => logs.any((l) => l.contains('subscribed conversation/s1 id=sub-2')),
        what: 'the fresh ack being adopted',
        timeout: ackTimeout * 20,
        logs: logs,
      );
      answerSubscribe(channels, 'sub-1', 'epoch-stale', at: 0);
      await pumpUntil(
        () => logs.any((l) => l.contains('dropped late subscribe ack')),
        what: 'the late ack being dropped',
        timeout: ackTimeout * 20,
        logs: logs,
      );

      final sub = await done;
      expect(sub.subscriptionId, 'sub-2');
      expect(sub.state.logEpoch, 'epoch-fresh');
      expect(logs.join('\n'), contains('dropped late subscribe ack'));
    });

    test('fast ack: single subscribe, id adopted, no watchdog noise', () async {
      // Synchronously-answering fixture: the ack resolves inside the very
      // sendBody call that carried the subscribe, so the ack can never
      // race the ack watchdog. The asynchronous-ack path is covered by the
      // two stall tests above.
      const ackTimeout = Duration(milliseconds: 200);
      var subscribes = 0;
      final logs = <String>[];
      final client = _respondingChannelClient((channel, method, args) {
        switch (method) {
          case 'helloConversationV4':
            return {'connectionId': 'conn-test'};
          case 'subscribeConversationV4':
            subscribes++;
            return {
              'ack': {'subscriptionId': 'sub-1', 'logEpoch': 'epoch-1'},
            };
          default:
            return const {'status': 'accepted'};
        }
      });
      final transport = ConversationTransport(
        session: _FakeBridgeSession(client),
        scope: {'workspacePath': '/repo'},
        subscribeAckTimeout: ackTimeout,
        onLog: logs.add,
      );
      final sub = await transport.subscribe('s1');
      addTearDown(sub.dispose);

      expect(sub.subscriptionId, 'sub-1');
      expect(logs.join('\n'), contains('subscribed conversation/s1 id=sub-1'));
      // Well past the watchdog bound (2x): the ack cancelled the timer, so
      // nothing resubscribed and nothing was logged. The wait crosses the
      // bound on purpose — a watchdog that survived the ack would fire
      // here, and a shorter wait would miss it.
      await Future<void>.delayed(ackTimeout * 2);
      expect(subscribes, 1,
          reason: 'an adopted ack must cancel the ${ackTimeout.inMilliseconds}ms '
              'watchdog');
      final joined = logs.join('\n');
      expect(joined, isNot(contains('subscribe ack stalled')));
      expect(joined, isNot(contains('dropped late subscribe ack')));
      expect(joined, isNot(contains('resubscribe failed')));
    });
  });

  group('command timeout vs pendulum degradation', () {
    // The desktop 45.3s pendulum: bridge-degraded kills in-flight RPCs and
    // the bridge recovers within 1-2s — by the time a long-flying command
    // times out, `degraded` is null again. These tests drive that window
    // with real timers: the first send parks, degrades + recovers
    // mid-flight, and the timeout fires against an already-recovered bridge.
    late _RetryChannels channels;
    late _FakeBridgeSession session;
    late ConversationTransport transport;

    setUp(() {
      channels = _RetryChannels();
      session = _FakeBridgeSession(channels.client);
      transport = ConversationTransport(
        session: session,
        scope: {'workspacePath': '/repo'},
      );
    });

    /// Deadline-bounded wait for [test] to hold (the parked channel drives
    /// everything else deterministically).
    Future<void> pumpUntil(
      bool Function() test, {
      Duration timeout = const Duration(seconds: 5),
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (!test()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('pumpUntil: condition not met within $timeout');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    /// Answers the [at]-th parked command once it appears. Register before
    /// awaiting the command future: the retry only parks after the first
    /// call's timeout fires.
    Future<void> answerWhenParked(int at, Object? payload) async {
      await pumpUntil(() => channels.envelopes.length > at);
      channels.answer(at, payload);
    }

    test('degraded mid-flight, recovered at catch: createSession retries '
        'with the same commandId and succeeds', () async {
      final done = transport.createSession(
        'ws1',
        firstText: 'hi',
        timeout: const Duration(milliseconds: 80),
      );
      await pumpUntil(() => channels.envelopes.isNotEmpty);
      // Pendulum: degrade, then recover long before the 80ms timeout fires.
      session.markDegraded('rpc-transport-fault');
      session.degraded.value = null;

      final answering = answerWhenParked(
        1,
        {
          'status': 'accepted',
          'result': {'sessionId': 's-new'},
        },
      );
      expect(await done, 's-new');
      await answering;
      expect(channels.envelopes, hasLength(2));
      // Session creation is idempotent server-side (retryAck dedupes by
      // commandId): the replay keeps the original commandId so a timed-out
      // command that did reach the server cannot create a second session.
      expect(channels.envelopes[1]['commandId'],
          channels.envelopes[0]['commandId']);
      expect('${channels.envelopes[1]['type']}', 'createSession');
      // Idempotent replay pairs stay outside the reconciliation ledger.
      expect(transport.ledger.entries, isEmpty);
      expect(channels.queries, isEmpty);
    });

    test('no degradation during flight: timeout rethrows, no retry',
        () async {
      final done = transport.createSession(
        'ws1',
        firstText: 'hi',
        timeout: const Duration(milliseconds: 80),
      );
      await pumpUntil(() => channels.envelopes.isNotEmpty);
      await expectLater(done, throwsA(isA<TimeoutException>()));
      expect(channels.envelopes, hasLength(1));
    });

    test('retry answered duplicate: createSession takes sessionId from the '
        'carried original result', () async {
      final done = transport.createSession(
        'ws1',
        firstText: 'hi',
        timeout: const Duration(milliseconds: 80),
      );
      await pumpUntil(() => channels.envelopes.isNotEmpty);
      session.markDegraded('rpc-transport-fault');
      session.degraded.value = null;

      final answering = answerWhenParked(
        1,
        {
          'status': 'duplicate',
          'result': {'sessionId': 's-orig'},
        },
      );
      expect(await done, 's-orig');
      await answering;
      expect(channels.envelopes[1]['commandId'],
          channels.envelopes[0]['commandId']);
    });

    test('createSelectionSideSession retries with the same commandId too',
        () async {
      final done = transport.createSelectionSideSession(
        'parent-1',
        timeout: const Duration(milliseconds: 80),
      );
      await pumpUntil(() => channels.envelopes.isNotEmpty);
      session.markDegraded('rpc-transport-fault');
      session.degraded.value = null;

      final answering = answerWhenParked(
        1,
        {
          'status': 'accepted',
          'result': {'sessionId': 's-side'},
        },
      );
      expect(await done, 's-side');
      await answering;
      expect(channels.envelopes[1]['commandId'],
          channels.envelopes[0]['commandId']);
    });

    test('sendText regression: pendulum timeout suspends for reconciliation, '
        'no blind resend', () async {
      final done = transport.sendCommand(
        's1',
        'sendText',
        {'text': 'hi'},
        timeout: const Duration(milliseconds: 80),
      );
      await pumpUntil(() => channels.envelopes.isNotEmpty);
      session.markDegraded('rpc-transport-fault');
      session.degraded.value = null;

      final commandId = '${channels.envelopes[0]['commandId']}';
      await expectLater(
        done,
        throwsA(
          isA<CommandSuspendedException>()
              .having((e) => e.commandId, 'commandId', commandId),
        ),
      );
      // The degraded-window timeout is handed to the ledger: no fresh-id
      // blind replay is issued and the entry stays suspended until the
      // query settles it.
      expect(channels.envelopes, hasLength(1));
      expect(
        transport.ledger.entry(commandId)?.state,
        CommandLedgerState.suspended,
      );

      // The fire-and-forget first reconcile round runs against the ledger's
      // single-leg address. Answer it as delivered so the TTL cannot fire
      // after the test.
      await pumpUntil(() => channels.queries.isNotEmpty);
      final address = channels.queries.single.single;
      expect(address['sessionId'], 's1');
      expect(address['commandId'], commandId);
      channels.answerQuery(0, {
        'results': [
          {
            'key': {'sessionId': 's1', 'commandId': commandId},
            'result': {'commandId': commandId, 'status': 'accepted'},
          },
        ],
      });
      await pumpUntil(() => transport.ledger.entry(commandId) == null);
    });

    test('a suspended command reports no channel-level failure', () async {
      final failures = <Object>[];
      transport = ConversationTransport(
        session: session,
        scope: {'workspacePath': '/repo'},
        onLinkLevelFailure: (_, error) => failures.add(error),
      );
      final done = transport.sendCommand(
        's1',
        'sendText',
        {'text': 'hi'},
        timeout: const Duration(milliseconds: 80),
      );
      await pumpUntil(() => channels.envelopes.isNotEmpty);
      session.markDegraded('rpc-transport-fault');
      session.degraded.value = null;

      final commandId = '${channels.envelopes[0]['commandId']}';
      await expectLater(done, throwsA(isA<CommandSuspendedException>()));
      // Suspension is not a link failure: the sentinel must be exempted
      // from the ledger that feeds the link supervisor (three strikes would
      // otherwise rebuild the whole link).
      expect(failures, isEmpty);

      await pumpUntil(() => channels.queries.isNotEmpty);
      channels.answerQuery(0, {
        'results': [
          {
            'key': {'sessionId': 's1', 'commandId': commandId},
            'result': {'commandId': commandId, 'status': 'accepted'},
          },
        ],
      });
      await pumpUntil(() => transport.ledger.entry(commandId) == null);
    });

    test('sendText with a degradation predating the send: timeout rethrows, '
        'no retry', () async {
      session.lastDegradedAt =
          DateTime.now().subtract(const Duration(hours: 1));
      final done = transport.sendCommand(
        's1',
        'sendText',
        {'text': 'hi'},
        timeout: const Duration(milliseconds: 80),
      );
      await pumpUntil(() => channels.envelopes.isNotEmpty);
      await expectLater(done, throwsA(isA<TimeoutException>()));
      expect(channels.envelopes, hasLength(1));
      // Non-degraded timeout: the tracked item is cleared before rethrow
      // (TTL only scans suspended entries, so no inflight leftovers).
      expect(transport.ledger.entries, isEmpty);
      expect(channels.queries, isEmpty);
    });
  });

  group('activity summary members (R4, 11-24-alignment-core-gaps)', () {
    late ConversationState state;

    setUp(() {
      state = ConversationState();
    });

    test('snapshot parses completedActivityCount and activitySummaryDismissed',
        () {
      _injectSnapshot(state, snapshot: {
        'completedActivityCount': 3,
        'activitySummaryDismissed': {
          'at': '2026-12-02T10:00:00Z',
          'workIds': ['w1'],
          'subagentIds': <Object?>[],
          'workflowRunIds': <Object?>[],
        },
      });

      expect(state.completedActivityCount, 3);
      expect(state.activitySummaryDismissed, {
        'at': '2026-12-02T10:00:00Z',
        'workIds': ['w1'],
        'subagentIds': <Object?>[],
        'workflowRunIds': <Object?>[],
      });
    });

    test('snapshot null/bad values normalize to zero and clear the map', () {
      _injectSnapshot(state, snapshot: {
        'completedActivityCount': 2,
        'activitySummaryDismissed': {'at': 'old'},
      });

      _injectSnapshot(state, seq: 6, snapshot: {
        'completedActivityCount': null,
        'activitySummaryDismissed': null,
      });

      expect(state.completedActivityCount, 0);
      expect(state.activitySummaryDismissed, isNull);

      _injectSnapshot(state, seq: 7, snapshot: {
        'completedActivityCount': -4,
        'activitySummaryDismissed': 'bad-shape',
      });
      expect(state.completedActivityCount, 0);
      expect(state.activitySummaryDismissed, isNull);
    });

    test('state.updated patch updates both members', () {
      _injectSnapshot(state, seq: 1, snapshot: {
        'completedActivityCount': 1,
        'activitySummaryDismissed': {
          'at': 'a',
          'workIds': <Object?>[],
        },
      });

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'state.updated',
              'patch': {
                'completedActivityCount': 4,
                'activitySummaryDismissed': {
                  'at': 'b',
                  'workIds': ['w2'],
                },
              },
            },
          ],
        },
        'fromSeq': 1,
        'toSeq': 2,
      }, onGap: () => fail('should not gap'));

      expect(state.completedActivityCount, 4);
      expect(state.activitySummaryDismissed?['at'], 'b');
      expect(state.activitySummaryDismissed?['workIds'], ['w2']);
    });

    test('state.updated explicit null clears the dismissal and count', () {
      _injectSnapshot(state, seq: 1, snapshot: {
        'completedActivityCount': 2,
        'activitySummaryDismissed': {'at': 'a'},
      });

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'state.updated',
              'patch': {
                'completedActivityCount': null,
                'activitySummaryDismissed': null,
              },
            },
          ],
        },
        'fromSeq': 1,
        'toSeq': 2,
      }, onGap: () => fail('should not gap'));

      expect(state.completedActivityCount, 0);
      expect(state.activitySummaryDismissed, isNull);
    });

    test('state.updated without the members leaves them untouched', () {
      _injectSnapshot(state, seq: 1, snapshot: {
        'completedActivityCount': 2,
        'activitySummaryDismissed': {'at': 'a'},
      });

      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {'op': 'state.updated', 'patch': {'revision': 2}},
          ],
        },
        'fromSeq': 1,
        'toSeq': 2,
      }, onGap: () => fail('should not gap'));

      expect(state.completedActivityCount, 2);
      expect(state.activitySummaryDismissed?['at'], 'a');
    });

    test('a patch before the snapshot survives the snapshot merge', () {
      state.applyFrame({
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'state.updated',
              'patch': {
                'completedActivityCount': 5,
                'activitySummaryDismissed': {'at': 'pre-snapshot'},
              },
            },
          ],
        },
        'fromSeq': 0,
        'toSeq': 1,
      }, onGap: () => fail('should not gap'));

      _injectSnapshot(state, seq: 2);

      expect(state.completedActivityCount, 5);
      expect(state.activitySummaryDismissed?['at'], 'pre-snapshot');
    });
  });
}

/// Channel client with test-driven responses: handshake (and unsubscribe)
/// calls answer immediately; every other call parks as (method, id) until
/// [answer] completes the [at]-th (0-based from oldest) parked call of that
/// method — how subscribe-stall races are driven.
class _ManualChannels {
  final parked = <(String, int)>[];

  /// Every call handed to [ChannelClient] (parked or auto-answered) —
  /// [count] reads this so answered calls still count.
  final sent = <String>[];

  /// Event listeners by event name (reqEventListen requests), so tests can
  /// fire dynamic frames at a subscription ([fire]).
  final listeners = <String, int>{};

  /// Every call's `(method, args)` (event listens excluded).
  final sentArgs = <(String, Object?)>[];
  late final ChannelClient client;

  _ManualChannels() {
    late final ChannelClient c;
    c = ChannelClient(sendBody: (body) {
      final reader = ValueReader(body);
      final header = decodeValue(reader) as List;
      final method = '${header[3]}';
      final id = header[1] as int;
      if ((header[0] as num).toInt() == ChannelClient.reqEventListen) {
        listeners[method] = id;
        return;
      }
      sent.add(method);
      sentArgs.add((method, decodeValue(reader)));
      switch (method) {
        case 'helloConversationV4':
          _reply(c, id, {'connectionId': 'conn-test'});
        case 'initializeConversationV4':
        case 'unsubscribeConversationV4':
          _reply(c, id, const {'status': 'accepted'});
        default:
          parked.add((method, id));
      }
    });
    final init = ValueWriter();
    encodeValue(init, [ChannelClient.resInitialize, 0]);
    c.handleMessage(init.toBytes());
    client = c;
  }

  void _reply(ChannelClient c, int id, Object? payload) {
    final w = ValueWriter();
    encodeValue(w, [ChannelClient.resPromiseSuccess, id]);
    encodeValue(w, payload);
    c.handleMessage(w.toBytes());
  }

  void answer(String method, Object? payload, {int at = 0}) {
    var seen = 0;
    for (var i = 0; i < parked.length; i++) {
      if (parked[i].$1 != method) continue;
      if (seen++ != at) continue;
      final (_, id) = parked.removeAt(i);
      _reply(client, id, payload);
      return;
    }
    fail('no parked call #$at for $method');
  }

  int count(String method) => sent.where((m) => m == method).length;

  /// Fires a dynamic-frame event at the [event] listener — the wire path
  /// `onDynamic*Frame` payloads ride.
  void fire(String event, Object? data) {
    final id = listeners[event];
    if (id == null) fail('no event listener registered for $event');
    final w = ValueWriter();
    encodeValue(w, [ChannelClient.resEventFire, id]);
    encodeValue(w, data);
    client.handleMessage(w.toBytes());
  }
}

/// Parked-command channel for retry-timing tests: handshake answers
/// immediately; every `sendConversationCommandV4` and
/// `queryConversationCommandsV4` parks (payload recorded) until [answer] /
/// [answerQuery] completes the [at]-th parked call.
class _RetryChannels {
  /// Envelope of every parked `sendConversationCommandV4`, in call order.
  final List<Map> envelopes = [];

  /// Address list of every parked `queryConversationCommandsV4`, in order.
  final List<List<Map>> queries = [];
  final _parkedIds = <int>[];
  final _parkedQueryIds = <int>[];
  late final ChannelClient client;

  _RetryChannels() {
    late final ChannelClient c;
    c = ChannelClient(sendBody: (body) {
      final reader = ValueReader(body);
      final header = decodeValue(reader) as List;
      final method = '${header[3]}';
      final id = header[1] as int;
      switch (method) {
        case 'helloConversationV4':
          _reply(c, id, {'connectionId': 'conn-test'});
        case 'initializeConversationV4':
          _reply(c, id, const {'status': 'accepted'});
        case 'sendConversationCommandV4':
          final arg = decodeValue(reader);
          final request = (arg is List ? arg : <Object?>[arg]).single as Map;
          envelopes.add((request['envelope'] ?? const {}) as Map);
          _parkedIds.add(id);
        case 'queryConversationCommandsV4':
          final arg = decodeValue(reader);
          final request = (arg is List ? arg : <Object?>[arg]).single as Map;
          queries.add([
            for (final raw in (request['commands'] as List? ?? const []))
              (raw as Map).cast<String, dynamic>(),
          ]);
          _parkedQueryIds.add(id);
      }
    });
    final init = ValueWriter();
    encodeValue(init, [ChannelClient.resInitialize, 0]);
    c.handleMessage(init.toBytes());
    client = c;
  }

  void answer(int at, Object? payload) {
    final id = _parkedIds.removeAt(at);
    _reply(client, id, payload);
  }

  void answerQuery(int at, Object? payload) {
    final id = _parkedQueryIds.removeAt(at);
    _reply(client, id, payload);
  }

  void _reply(ChannelClient c, int id, Object? payload) {
    final w = ValueWriter();
    encodeValue(w, [ChannelClient.resPromiseSuccess, id]);
    encodeValue(w, payload);
    c.handleMessage(w.toBytes());
  }
}

/// Builds a [ConversationTransport] over a hand-rolled bridge whose channel
/// client answers each RPC from [respond]; a throw from [respond] becomes a
/// resPromiseError frame (channel rejection).
ConversationTransport _presentationTransport(
  Object? Function(String channel, String method, List<Object?> args) respond,
) {
  return ConversationTransport(
    session: _FakeBridgeSession(_respondingChannelClient(respond)),
    scope: {'workspacePath': '/repo'},
  );
}

/// Channel client that resolves every `call` synchronously out of [respond].
ChannelClient _respondingChannelClient(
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
/// [recovered], [degraded] and [waitHealthy] (used by the transport's
/// constructor and send gate) are real; anything else fails loud via
/// noSuchMethod.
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

void _injectSnapshot(
  ConversationState state, {
  int seq = 5,
  int revision = 1,
  List<Map<String, dynamic>>? rows,
  int totalCount = 0,
  int? firstRowId,
  Map<String, dynamic>? snapshot,
}) {
  final snap = {
    'revision': revision,
    'rows': {
      'window': rows ?? [],
      'totalCount': totalCount,
      if (firstRowId != null) 'firstRowId': firstRowId,
    },
    ...?snapshot,
  };
  state.applyFrame({
    'payload': {'kind': 'snapshot', 'snapshot': snap},
    'toSeq': seq,
  }, onGap: () => fail('unexpected gap'));
}

void _injectSessionsSnapshot(
  SessionsIndexState state, {
  List<Map<String, dynamic>>? sessions,
}) {
  final list = sessions ?? [];
  state.applyFrame({
    'payload': {
      'kind': 'snapshot',
      'snapshot': {'sessions': list},
    },
    'toSeq': 1,
  }, onGap: () => fail('unexpected gap'));
}
