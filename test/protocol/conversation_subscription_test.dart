// Subscription-level tests for conversation_subscription.dart — the
// resubscribe failure paths (10-11): the sessionNotFound terminal failure
// and the exponential retry backoff. Transport-level wire tests stay in
// conversation_test.dart (barrel-named); this file mirrors the lib file
// that owns the subscription lifecycle.
//
// Real timers, no fake_async (spec/protocol/protocol-guidelines.md §7):
// the backoff is shrunk through the transport's injectable
// [ConversationTransport.resubscribeBackoff] (same seam as
// subscribeAckTimeout), so every wait here is milliseconds.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/ipc_codec.dart';
import 'package:zgo/protocol/remote_client.dart';

void main() {
  group('resubscribeBackoff schedule', () {
    test('stock transport: 3s → 6s → 12s, capped at 12s (10-11 R2)', () {
      final transport = ConversationTransport(
        session: _FakeBridgeSession(_autoChannels()),
        scope: {'workspacePath': '/repo'},
      );
      expect(transport.resubscribeBackoff(0), const Duration(seconds: 3));
      expect(transport.resubscribeBackoff(1), const Duration(seconds: 6));
      expect(transport.resubscribeBackoff(2), const Duration(seconds: 12));
      // Third failure onwards stays at the cap.
      expect(transport.resubscribeBackoff(3), const Duration(seconds: 12));
      expect(transport.resubscribeBackoff(99), const Duration(seconds: 12));
    });
  });

  group('contentSilenceBackoff schedule (11-04 §3.2)', () {
    test('stock transport: 20s → 40s → 80s, capped at 120s', () {
      final transport = ConversationTransport(
        session: _FakeBridgeSession(_autoChannels()),
        scope: {'workspacePath': '/repo'},
      );
      expect(transport.contentSilenceThreshold, const Duration(seconds: 20));
      expect(transport.watchdogTickInterval, const Duration(seconds: 10));
      expect(transport.contentSilenceBackoff(0), const Duration(seconds: 20));
      expect(transport.contentSilenceBackoff(1), const Duration(seconds: 40));
      expect(transport.contentSilenceBackoff(2), const Duration(seconds: 80));
      expect(transport.contentSilenceBackoff(3), const Duration(seconds: 120));
      expect(transport.contentSilenceBackoff(99), const Duration(seconds: 120));
    });
  });

  group('subscription watchdog: silence criteria (11-04 R2)', () {
    // Real millisecond timers, no fake_async (spec §7): the watchdog cadence
    // and both quiet windows shrink through the transport's injectable
    // watchdogTickInterval / contentSilenceThreshold.
    const tick = Duration(milliseconds: 5);
    const quiet = Duration(milliseconds: 40);

    late _ManualChannels channels;
    late List<String> logs;
    late Stopwatch clock;
    late _FakeBridgeSession session;

    /// Every `no content for` trigger: its instant, sampled SYNCHRONOUSLY
    /// inside the log callback — the trigger's own snapshot; polling for the
    /// line afterwards would add the poll's lateness to the measurement (R1)
    /// — plus the window the watchdog requested for it, so each trigger can
    /// be paired with the tier that armed it. Own list per test, like [logs].
    late List<(Duration, Duration)> noContentSamples;

    setUp(() {
      logs = [];
      channels = _ManualChannels();
      noContentSamples = [];
    });

    _FastBackoffTransport makeTransport({Duration? base}) {
      clock = Stopwatch()..start();
      session = _FakeBridgeSession(channels.client);
      late final _FastBackoffTransport t;
      t = _FastBackoffTransport(
        session: session,
        scope: {'workspacePath': '/repo'},
        watchdogTickInterval: tick,
        contentSilenceThreshold: base ?? quiet,
        onLog: (line) {
          logs.add(line);
          if (line.contains('no content for')) {
            noContentSamples.add((clock.elapsed, t.silenceWindows.last));
          }
        },
      );
      return t;
    }

    Future<void> pumpUntil(
      bool Function() test, {
      Duration timeout = const Duration(seconds: 10),
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (!test()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('pumpUntil: condition not met within $timeout\n'
              'logs:\n${logs.join('\n')}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
    }

    /// Subscribes and acks with sub-1; the ack carries no snapshot — tests
    /// drive the frame stream themselves.
    Future<ConversationSubscription> open(ConversationTransport transport) async {
      final done = transport.subscribe('s1');
      await pumpUntil(() => channels.count('subscribeConversationV4') == 1);
      channels.answer('subscribeConversationV4', {
        'ack': {'subscriptionId': 'sub-1', 'logEpoch': 'e1'},
      });
      return done;
    }

    /// A `deltas` logical frame bound to sub-1.
    Map<String, dynamic> frameFor(
      ConversationSubscription sub,
      List<Map<String, dynamic>> deltas,
    ) =>
        {
          'wireVersion': 3,
          'kind': 'complete',
          'topic': 'conversation/s1',
          'logicalFrameId': 'lf-${sub.state.seq + 1}',
          'frame': {
            'subscriptionId': 'sub-1',
            'payload': {'kind': 'deltas', 'deltas': deltas},
            'fromSeq': sub.state.seq,
            'toSeq': sub.state.seq + 1,
          },
        };

    /// Fires a frame that advances the wire seq but carries no content
    /// (unknown row.delta path → a no-op) — "frames arrive, content does
    /// not move".
    void fireNoop(ConversationSubscription sub) => channels.fire(
      'onDynamicConversationFrame',
      frameFor(sub, [
        {'op': 'row.delta', 'rowId': 1, 'path': 'futureField', 'append': 'x'},
      ]),
    );

    void snapRunning(ConversationSubscription sub) => channels.fire(
      'onDynamicConversationFrame',
      {
        'wireVersion': 3,
        'kind': 'complete',
        'topic': 'conversation/s1',
        'logicalFrameId': 'snap-1',
        'frame': {
          'subscriptionId': 'sub-1',
          'payload': {
            'kind': 'snapshot',
            'snapshot': {
              'logEpoch': 'e1',
              'rows': {'window': [], 'totalCount': 0},
              'control': {'phase': 'running'},
            },
          },
          'toSeq': sub.state.seq + 1,
        },
      },
    );

    List<String> reasons(String phrase) =>
        [for (final l in logs) if (l.contains(phrase)) l];

    test('frames keep arriving but content never changes: no-content fires '
        'while no-frames stays silent', () async {
      final transport = makeTransport();
      final sub = await open(transport);
      snapRunning(sub);
      await pumpUntil(() => sub.state.ready);
      // Frames at ~2x the tick: the frame-silence criterion never sees a
      // quiet window long enough to matter.
      final feeder = Timer.periodic(
        tick,
        (_) => fireNoop(sub),
      );
      await pumpUntil(() => reasons('no content for').isNotEmpty);
      feeder.cancel();

      expect(reasons('no content for'), isNotEmpty);
      expect(reasons('no frames for'), isEmpty,
          reason: 'the wire was never silent — line-frame silence is blind '
              'to a content freeze');
      await sub.dispose();
    });

    test('content that advances every frame never triggers', () async {
      final transport = makeTransport();
      final sub = await open(transport);
      channels.fire('onDynamicConversationFrame', {
        'wireVersion': 3,
        'kind': 'complete',
        'topic': 'conversation/s1',
        'logicalFrameId': 'snap-1',
        'frame': {
          'subscriptionId': 'sub-1',
          'payload': {
            'kind': 'snapshot',
            'snapshot': {
              'logEpoch': 'e1',
              'rows': {
                'window': [
                  {'rowId': 1, 'kind': 'assistantText', 'text': 'a'},
                ],
                'totalCount': 1,
              },
              'control': {'phase': 'running'},
            },
          },
          'toSeq': sub.state.seq + 1,
        },
      });
      await pumpUntil(() => sub.state.ready);
      final feeder = Timer.periodic(tick, (_) {
        channels.fire(
          'onDynamicConversationFrame',
          frameFor(sub, [
            {'op': 'row.delta', 'rowId': 1, 'path': 'text', 'append': 'x'},
          ]),
        );
      });
      await Future<void>.delayed(quiet * 3);
      feeder.cancel();

      expect(reasons('no content for'), isEmpty,
          reason: 'content kept moving — nothing to self-heal');
      expect(reasons('no frames for'), isEmpty);
      await sub.dispose();
    });

    test('a parked queue alone is not an active turn: no resync', () async {
      final transport = makeTransport();
      final sub = await open(transport);
      channels.fire('onDynamicConversationFrame', {
        'wireVersion': 3,
        'kind': 'complete',
        'topic': 'conversation/s1',
        'logicalFrameId': 'snap-1',
        'frame': {
          'subscriptionId': 'sub-1',
          'payload': {
            'kind': 'snapshot',
            'snapshot': {
              'logEpoch': 'e1',
              'rows': {
                'window': [
                  {'rowId': 1, 'kind': 'user', 'text': 'hi'},
                ],
                'totalCount': 1,
              },
              // Idle session, queue still holding a parked message.
              'control': {'phase': 'idle', 'canStop': false},
              'queue': {
                'items': [
                  {'queueItemId': 'q1', 'text': 'parked'},
                ],
                'autoDrain': true,
              },
            },
          },
          'toSeq': sub.state.seq + 1,
        },
      });
      await pumpUntil(() => sub.state.ready);
      final feeder = Timer.periodic(tick, (_) => fireNoop(sub));
      await Future<void>.delayed(quiet * 3);
      feeder.cancel();

      expect(reasons('no content for'), isEmpty,
          reason: 'a held queue must never keep the no-content watchdog '
              'resyncing an idle session');
      expect(reasons('no frames for'), isEmpty);
      await sub.dispose();
    });

    test('line-frame silence on an active turn still reports no-frames', () async {
      final transport = makeTransport();
      final sub = await open(transport);
      snapRunning(sub);
      await pumpUntil(() => sub.state.ready);
      // No further frames at all.
      await pumpUntil(() => reasons('no frames for').isNotEmpty);

      expect(reasons('no frames for'), isNotEmpty);
      expect(reasons('no content for'), isEmpty,
          reason: 'no-frames wins the reason once the wire itself is quiet');
      await sub.dispose();
    });

    test('never-ready is preserved: an acked subscribe without any snapshot '
        'still resyncs', () async {
      final transport = makeTransport();
      final sub = await open(transport);
      await pumpUntil(() => reasons('no snapshot').isNotEmpty);
      expect(reasons('no snapshot'), isNotEmpty);
      await sub.dispose();
    });

    test('consecutive triggers escalate the silence window (base → 2x → 4x, '
        'capped at 120s on the stock schedule) and any content change resets '
        'it', () async {
      // Enlarged base (10x the group default): the real-gap lower bounds
      // below keep half of each nominal gap as margin for a late watchdog
      // tick — 200ms and 400ms at this base (see spec §7).
      const base = Duration(milliseconds: 400);
      final transport = makeTransport(base: base);
      final sub = await open(transport);
      addTearDown(sub.dispose);
      snapRunning(sub);
      await pumpUntil(() => sub.state.ready);
      final feeder = Timer.periodic(tick, (_) => fireNoop(sub));
      addTearDown(feeder.cancel);

      // PRIMARY evidence (R1): the window tier requested at each trigger.
      // Trigger i's own log line fires right after the watchdog asked for
      // window i, so the last request at that instant is the window that
      // armed it. This does not depend on any real gap. The upper bound is
      // 20x base (8s): 5.2s over the nominal 7x-base chain (2.8s), so only a
      // multi-second stall reaches it. Taken literally, 20x the LARGEST
      // window would be 32s — past the test framework's 30s default
      // timeout, so that bound would not be honoured.
      await pumpUntil(
        () => noContentSamples.length >= 3,
        timeout: base * 20,
      );
      final armedBy = [for (final (_, window) in noContentSamples) window];
      expect(armedBy.take(3).toList(), [base, base * 2, base * 4],
          reason: 'the no-content window must escalate 1x → 2x → 4x of the '
              'injected base');

      // AUXILIARY evidence: the real trigger spacing, as two LOWER bounds.
      // It guards the failure the tier record cannot see: the window is
      // reported as escalated but the criterion keeps comparing against the
      // base window — then every tick triggers and both gaps collapse to
      // one tick. Nominal gaps are 1x and 2x base; each bound sits at half
      // its nominal gap, so it is only broken by the tick of the EARLIER
      // trigger running more than half a gap late (timers never fire
      // early). A ratio or an upper bound would instead go red on any late
      // tick. Instants come from the log callback, not from a poll.
      final times = [for (final (at, _) in noContentSamples) at];
      final gap1 = times[1] - times[0];
      final gap2 = times[2] - times[1];
      expect(gap1, greaterThan(base * 0.5),
          reason: 'trigger 2 must ride the 1x-base window after trigger 1: '
              'the gap may shrink to 1/2 base, not below '
              '(${gap1.inMilliseconds}ms)');
      expect(gap2, greaterThan(base),
          reason: 'trigger 3 must ride the 2x-base window after trigger 2: '
              'the gap may shrink to 1 base, not below '
              '(${gap2.inMilliseconds}ms)');

      // Content finally moves: the episode resets to the base window. The
      // window requested at the next trigger is the PRIMARY reset evidence
      // (it must be 1x, not the 8x the accumulated streak would ask for).
      // The upper bound is 20x the base window it must wait out.
      final before = reasons('no content for').length;
      channels.fire(
        'onDynamicConversationFrame',
        frameFor(sub, [
          {'op': 'row.appended', 'row': {'rowId': 9, 'kind': 'user', 'text': 'x'}},
        ]),
      );
      await pumpUntil(
        () => reasons('no content for').length > before,
        timeout: base * 20,
      );
      expect(noContentSamples.last.$2, base,
          reason: 'after any content change the trigger rides the BASE '
              'window again, not the escalated tier the old streak would '
              'keep asking for');
    });

    test('a bridge flap mid-silence must not reset the content window: the '
        'no-content criterion still fires (11-05 live gap)', () async {
      // Live finding (2026-11-05 probe run): the desktop bridge degraded and
      // reopened every 30–120s, and each recovery resubscribed the
      // conversation. `_onStarted` reset _lastContentChangeAt on every
      // resubscribe, so a 45s legal-silent Bash never accumulated the 20s
      // window — the criterion was silently unreachable in that
      // environment. The frame clock may restart per subscription (the old
      // subscription id is dead), but the CONTENT clock must not: content
      // is a property of the conversation, not of the wire generation.
      final transport = makeTransport();
      final sub = await open(transport);
      snapRunning(sub);
      await pumpUntil(() => sub.state.ready);
      final feeder = Timer.periodic(tick, (_) => fireNoop(sub));

      // Flap the bridge repeatedly, faster than the quiet window, the way
      // the desktop did. Each flap resubscribes (new ack, new sub id).
      var flaps = 0;
      final flapper = Timer.periodic(
        Duration(milliseconds: quiet.inMilliseconds ~/ 2),
        (_) {
          flaps++;
          // The real signal is the bridge session's `recovered` notifier
          // (conversation_subscription.dart:114), not a channel event.
          session.recovered.value++;
        },
      );

      // Re-ack every resubscribe attempt so `start()` completes again.
      final acker = Timer.periodic(
        Duration(milliseconds: (tick.inMilliseconds ~/ 2).clamp(1, 5)),
        (_) {
          while (channels.parked.any((p) => p.$1 == 'subscribeConversationV4')) {
            channels.answer('subscribeConversationV4', {
              'ack': {'subscriptionId': 'sub-re', 'logEpoch': 'e1'},
            });
          }
        },
      );

      await pumpUntil(() => reasons('no content for').isNotEmpty);
      feeder.cancel();
      flapper.cancel();
      acker.cancel();

      expect(reasons('no content for'), isNotEmpty,
          reason: 'the bridge kept flapping but no content ever arrived — '
              'the watchdog must still self-heal (resubscribe resets the '
              'frame window, never the content window); flaps=$flaps');
      await sub.dispose();
    });

    test('unknown delta ops / row.delta paths are logged once per word per '
        'subscription lifetime', () async {
      final transport = makeTransport();
      final sub = await open(transport);
      channels.fire('onDynamicConversationFrame', {
        'wireVersion': 3,
        'kind': 'complete',
        'topic': 'conversation/s1',
        // The row must be IN the window: an out-of-window row.delta is
        // dropped before path routing, so it can register nothing.
        'logicalFrameId': 'snap-1',
        'frame': {
          'subscriptionId': 'sub-1',
          'payload': {
            'kind': 'snapshot',
            'snapshot': {
              'logEpoch': 'e1',
              'rows': {
                'window': [
                  {'rowId': 1, 'kind': 'assistantText', 'text': 'a'},
                ],
                'totalCount': 1,
              },
            },
          },
          'toSeq': sub.state.seq + 1,
        },
      });
      await pumpUntil(() => sub.state.ready);

      channels.fire(
        'onDynamicConversationFrame',
        frameFor(sub, [
          {'op': 'row.futureSurface', 'row': {'rowId': 5}},
          {'op': 'row.delta', 'rowId': 1, 'path': 'futureField', 'append': 'x'},
        ]),
      );
      await pumpUntil(
        () => logs.any((l) => l.contains('unknown row.delta path')),
      );

      expect(logs, contains('[v4] unknown delta op: row.futureSurface'));
      expect(logs, contains('[v4] unknown row.delta path: futureField'));

      // Same words again: never re-logged (one line per word per lifetime).
      final seqBefore = sub.state.seq;
      channels.fire(
        'onDynamicConversationFrame',
        frameFor(sub, [
          {'op': 'row.futureSurface', 'row': {'rowId': 6}},
          {'op': 'row.delta', 'rowId': 1, 'path': 'futureField', 'append': 'y'},
        ]),
      );
      await pumpUntil(() => sub.state.seq > seqBefore);
      expect(
        logs.where((l) => l.contains('unknown delta op: row.futureSurface')),
        hasLength(1),
      );
      expect(
        logs.where((l) => l.contains('unknown row.delta path: futureField')),
        hasLength(1),
      );
      await sub.dispose();
    });
  });

  group('resubscribe failure handling (10-11)', () {
    late _ManualChannels channels;
    late List<String> logs;
    late _FastBackoffTransport transport;

    setUp(() {
      logs = [];
      channels = _ManualChannels();
      transport = _FastBackoffTransport(
        session: _FakeBridgeSession(channels.client),
        scope: {'workspacePath': '/repo'},
        onLog: logs.add,
      );
    });

    /// Deadline-bounded wait (the parked channel drives everything else
    /// deterministically; timers never fire early so the lower bounds hold).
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

    void answerSubscribe(String subscriptionId) => channels.answer(
          'subscribeConversationV4',
          {
            'ack': {'subscriptionId': subscriptionId, 'logEpoch': 'e1'},
          },
        );

    test('sessionNotFound refusal: retry queue stops, terminal failure '
        'surfaces to the upper layer', () async {
      final terminal = <Object?>[];
      final done = transport.subscribe('s1');
      await pumpUntil(() => channels.count('subscribeConversationV4') == 1);
      answerSubscribe('sub-1');
      final sub = await done;
      final errors = sub.terminalFailures.listen(terminal.add);

      // Bridge swing → resubscribe → the desktop authoritatively refuses.
      transport.session.recovered.value++;
      await pumpUntil(() => channels.count('subscribeConversationV4') == 2);
      channels.fail(
        'subscribeConversationV4',
        'Session is not active and not persisted: s1 '
        '(fault.subscribe.sessionNotFound)',
      );

      // The refusal is classified as terminal and surfaces upstream.
      await pumpUntil(() => terminal.isNotEmpty);
      final refusal = terminal.single as ChannelRpcError;
      expect(
        refusal.message,
        contains('Session is not active and not persisted'),
      );
      expect(
        logs.join('\n'),
        contains('subscribe refused (session not found)'),
      );

      // Well past where a retry timer WOULD have fired (base 40ms): no
      // new subscribe — the deterministic error must not churn retries.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(channels.count('subscribeConversationV4'), 2);

      await errors.cancel();
      await sub.dispose();
    });

    test('refused INITIAL subscribe: error classifies as-is and the failed '
        'subscription is disposed (no recovery-wave resurrection)', () async {
      final done = transport.subscribe('s1');
      await pumpUntil(() => channels.count('subscribeConversationV4') == 1);
      channels.fail(
        'subscribeConversationV4',
        'Session is not active and not persisted: s1 '
            '(fault.subscribe.sessionNotFound)',
      );
      Object? caught;
      try {
        await done;
      } catch (e) {
        caught = e;
      }
      // The refusal surfaces to the caller unchanged — DeviceSession's
      // initial-open record rides this same predicate.
      expect(caught, isA<ChannelRpcError>());
      expect(isSessionNotFoundError(caught!), isTrue);

      // The failed initial subscription must be disposed by the transport:
      // a leaked (undisposed) one would still sit on the bridge-recovery
      // hook (armed by its constructor) and fire one more subscribe on
      // the next wave — plus its 30s fragment-cleanup timer, forever.
      transport.session.recovered.value++;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(channels.count('subscribeConversationV4'), 1);
    });

    test('terminal failure is NOT resurrected by a bridge recovery wave',
        () async {
      final done = transport.subscribe('s1');
      await pumpUntil(() => channels.count('subscribeConversationV4') == 1);
      answerSubscribe('sub-1');
      final sub = await done;

      transport.session.recovered.value++;
      await pumpUntil(() => channels.count('subscribeConversationV4') == 2);
      channels.fail(
        'subscribeConversationV4',
        'Session is not active and not persisted: s1 '
        '(fault.subscribe.sessionNotFound)',
      );
      await pumpUntil(
        () => logs.any((l) => l.contains('session not found')),
      );

      // Another bridge rebuild after the terminal failure: the refusal is
      // a fact about the SESSION, not the link — recovery must not sweep
      // it back into the retry loop.
      transport.session.recovered.value++;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(channels.count('subscribeConversationV4'), 2);

      await sub.dispose();
    });

    test('other errors: intervals grow 1x→2x→4x the injected base; a success '
        'resets the counter to the base delay', () async {
      // Enlarged schedule for this test only: 1x/2x/4x of a 200ms base
      // (the group default stays 40ms). Each pre-threshold check waits a
      // 1/20 slice of the pending backoff (10/20/40ms), so a scheduler
      // stall would have to inflate that slice 20x to reach the retry;
      // each positive wait allows 20x the backoff it waits out.
      const base = Duration(milliseconds: 200);
      Duration scheduled(int failedAttempts) =>
          base * (1 << failedAttempts.clamp(0, 2));
      transport = _FastBackoffTransport(
        session: _FakeBridgeSession(channels.client),
        scope: {'workspacePath': '/repo'},
        onLog: logs.add,
        backoffBase: base,
      );

      final done = transport.subscribe('s1');
      await pumpUntil(() => channels.count('subscribeConversationV4') == 1);
      answerSubscribe('sub-1');
      final sub = await done;
      addTearDown(sub.dispose);

      // Failure episode, round 1 (attempt 0 → 1x base backoff).
      transport.session.recovered.value++;
      await pumpUntil(() => channels.count('subscribeConversationV4') == 2);
      channels.fail('subscribeConversationV4', 'bridge blip');
      await Future<void>.delayed(scheduled(0) * 0.05);
      expect(channels.count('subscribeConversationV4'), 2,
          reason: 'before the ${scheduled(0).inMilliseconds}ms backoff '
              '(1/20 slice) no retry may fire');
      await pumpUntil(
        () => channels.count('subscribeConversationV4') == 3,
        timeout: scheduled(0) * 20,
      );

      // Round 2 (attempt 1 → 2x base).
      channels.fail('subscribeConversationV4', 'bridge blip');
      await Future<void>.delayed(scheduled(1) * 0.05);
      expect(channels.count('subscribeConversationV4'), 3,
          reason: 'before the ${scheduled(1).inMilliseconds}ms backoff '
              '(1/20 slice) no retry may fire');
      await pumpUntil(
        () => channels.count('subscribeConversationV4') == 4,
        timeout: scheduled(1) * 20,
      );

      // Round 3 (attempt 2 → 4x base), then the retry ACKS — the episode
      // ends and the counter resets.
      channels.fail('subscribeConversationV4', 'bridge blip');
      await Future<void>.delayed(scheduled(2) * 0.05);
      expect(channels.count('subscribeConversationV4'), 4,
          reason: 'before the ${scheduled(2).inMilliseconds}ms backoff '
              '(1/20 slice) no retry may fire');
      await pumpUntil(
        () => channels.count('subscribeConversationV4') == 5,
        timeout: scheduled(2) * 20,
      );
      answerSubscribe('sub-5');
      await pumpUntil(() => sub.subscriptionId == 'sub-5');

      // PRIMARY evidence: the delay the product actually requested after
      // each failure — 1x, 2x, 4x of the injected base, then back to 1x
      // once a success cleared the streak. Independent of real timing.
      expect(
        [for (final (attempts, delay) in transport.backoffRequests)
          (attempts, delay)],
        [
          (0, base),
          (1, base * 2),
          (2, base * 4),
        ],
        reason: 'consecutive failures must walk the exponential schedule',
      );

      // Fresh failure after a success: back to the BASE delay, not the 4x
      // the pre-success streak had reached.
      transport.session.recovered.value++;
      await pumpUntil(() => channels.count('subscribeConversationV4') == 6);
      final beforeReset = channels.subscribeAt[5];
      channels.fail('subscribeConversationV4', 'bridge blip');
      await Future<void>.delayed(scheduled(0) * 0.05);
      expect(channels.count('subscribeConversationV4'), 6,
          reason: 'reset counter: before the ${scheduled(0).inMilliseconds}ms '
              'base backoff (1/20 slice) no retry may fire');
      await pumpUntil(
        () => channels.count('subscribeConversationV4') == 7,
        timeout: scheduled(0) * 20,
      );
      // PRIMARY reset evidence: the post-success failure asked for 1x base,
      // not the 4x (or the 2x a half-reset would leave) of the old streak.
      expect(transport.backoffRequests.last, (0, base),
          reason: 'a success must clear the failure counter');
      // AUXILIARY LOWER bound on the post-success gap (send instants, no
      // polling). The retry timer is created only after the failure, which
      // lands after subscribe #6 was sent, and timers never fire early — so
      // subscribe #7 cannot precede the requested delay, however late the
      // machine runs. It guards a retry that fires EARLIER than requested.
      // What was requested is the record assertion above; a retry later
      // than 20x base is caught by the wait bound above, and lateness in
      // between is deliberately not detected (the former upper bound went
      // red as soon as the timer ran about one base late).
      expect(channels.subscribeAt[6].difference(beforeReset),
          greaterThanOrEqualTo(base),
          reason: 'the retry must wait at least the requested base delay '
              'before the next subscribe');
    });
  });

  group('subscribe paths bypass the link ledger (ADR-0009)', () {
    test('a cold-runtime subscribe refusal reports nothing to '
        'onLinkLevelFailure / onChannelSuccess and rethrows unchanged',
        () async {
      final channels = _ManualChannels();
      final linkFailures = <String>[];
      var channelSuccesses = 0;
      final transport = _FastBackoffTransport(
        session: _FakeBridgeSession(channels.client),
        scope: {'workspacePath': '/repo'},
        onLinkLevelFailure: (channel, error) =>
            linkFailures.add('$channel:$error'),
        onChannelSuccess: (channel) => channelSuccesses++,
      );
      Future<void> pumpUntil(bool Function() test) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!test()) {
          if (DateTime.now().isAfter(deadline)) fail('condition not met');
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      final done = transport.subscribeSessionsIndex(
        scope: {'workspacePath': '/cold'},
      );
      await pumpUntil(
        () => channels.count('subscribeSessionsIndexV4') == 1,
      );
      channels.fail(
        'subscribeSessionsIndexV4',
        'ZCode Agent runtime is not running for workspace /cold',
      );
      Object? caught;
      try {
        await done;
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<ChannelRpcError>(),
          reason: 'the desktop refusal reaches the caller unchanged');
      expect(isAgentRuntimeNotRunningError(caught!), isTrue);
      expect(linkFailures, isEmpty,
          reason: 'the subscribe path bypasses callChannel/LinkSupervisor '
              'structurally — no link-level report, cold runtime or not');
      expect(channelSuccesses, 0,
          reason: 'a subscribe is not a send path and never reports success');
    });
  });
}

/// Test transport with a shrunk backoff schedule (40/80/160ms by default —
/// same injectable-seam pattern as subscribeAckTimeout shrinking; tests that
/// need wider margins inject a larger [backoffBase]). It also records the
/// window each no-content watchdog tick requested and the delay each
/// resubscribe failure requested, so escalation/reset/backoff assertions
/// read the product's own request instead of a real-time gap.
class _FastBackoffTransport extends ConversationTransport {
  _FastBackoffTransport({
    required super.session,
    required super.scope,
    super.onLog,
    super.onLinkLevelFailure,
    super.onChannelSuccess,
    super.watchdogTickInterval,
    super.contentSilenceThreshold,
    Duration backoffBase = const Duration(milliseconds: 40),
  }) : _backoffBase = backoffBase;

  /// Delay of the first retry; the schedule is 1x/2x/4x of it.
  final Duration _backoffBase;

  /// Every [contentSilenceBackoff] request's returned window, in order.
  final silenceWindows = <Duration>[];

  /// Every [resubscribeBackoff] request: the failed-attempt count it was
  /// asked about and the delay it returned, in order.
  final backoffRequests = <(int, Duration)>[];

  @override
  Duration resubscribeBackoff(int failedAttempts) {
    final step = failedAttempts.clamp(0, 2).toInt();
    final delay = _backoffBase * (1 << step);
    backoffRequests.add((failedAttempts, delay));
    return delay;
  }

  @override
  Duration contentSilenceBackoff(int consecutiveSilences) {
    final window = super.contentSilenceBackoff(consecutiveSilences);
    silenceWindows.add(window);
    return window;
  }
}

/// Channel client with test-driven responses: handshake (and unsubscribe)
/// calls answer immediately; every other call parks as (method, id) until
/// [answer] / [fail] completes the [at]-th parked call of that method.
/// Subscribe-call send timestamps land in [subscribeAt] for backoff-gap
/// assertions.
class _ManualChannels {
  final parked = <(String, int)>[];

  /// Every call handed to [ChannelClient] (parked or auto-answered).
  final sent = <String>[];

  /// Wall clock of every `subscribeConversationV4` send, in call order.
  final subscribeAt = <DateTime>[];

  /// Event listener ids by event name — [fire] fans a dynamic frame in at
  /// the registered `onDynamicConversationFrame` listener.
  final listeners = <String, int>{};

  late final ChannelClient client;

  _ManualChannels() {
    late final ChannelClient c;
    c = ChannelClient(sendBody: (body) {
      final reader = ValueReader(body);
      final header = decodeValue(reader) as List;
      final method = '${header[3]}';
      final id = header[1] as int;
      final reqType = (header[0] as num).toInt();
      if (reqType == ChannelClient.reqEventListen) {
        listeners[method] = id;
        return;
      }
      if (reqType == ChannelClient.reqEventDispose) return;
      sent.add(method);
      if (method == 'subscribeConversationV4') {
        subscribeAt.add(DateTime.now());
      }
      switch (method) {
        case 'helloConversationV4':
          _reply(c, id, {'connectionId': 'conn-test'});
        case 'initializeConversationV4':
        case 'unsubscribeConversationV4':
        case 'resyncConversationV4':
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

  /// Fires a dynamic-frame event at the registered listener.
  void fire(String event, Object? data) {
    final id = listeners[event];
    if (id == null) throw StateError('no event listener registered: $event');
    final w = ValueWriter();
    encodeValue(w, [ChannelClient.resEventFire, id]);
    encodeValue(w, data);
    client.handleMessage(w.toBytes());
  }

  void _reply(
    ChannelClient c,
    int id,
    Object? payload, {
    bool error = false,
  }) {
    final w = ValueWriter();
    encodeValue(
      w,
      [
        error ? ChannelClient.resPromiseError : ChannelClient.resPromiseSuccess,
        id,
      ],
    );
    encodeValue(w, payload);
    c.handleMessage(w.toBytes());
  }

  void answer(String method, Object? payload, {int at = 0}) =>
      _complete(method, payload, at: at);

  /// Rejects the [at]-th parked call of [method] as a channel error whose
  /// message is [message] (the desktop's PromiseError shape).
  void fail(String method, String message, {int at = 0}) =>
      _complete(method, {'message': message}, at: at, error: true);

  void _complete(
    String method,
    Object? payload, {
    int at = 0,
    bool error = false,
  }) {
    var seen = 0;
    for (var i = 0; i < parked.length; i++) {
      if (parked[i].$1 != method) continue;
      if (seen++ != at) continue;
      final (_, id) = parked.removeAt(i);
      _reply(client, id, payload, error: error);
      return;
    }
    throw StateError('no parked call #$at for $method');
  }

  int count(String method) => sent.where((m) => m == method).length;
}

/// Synchronously-answering channel client for transports that never
/// subscribe in the test body (schedule assertions only).
ChannelClient _autoChannels() {
  late final ChannelClient c;
  c = ChannelClient(sendBody: (body) {
    final reader = ValueReader(body);
    final header = decodeValue(reader) as List;
    if ((header[0] as num).toInt() == ChannelClient.reqEventListen) return;
    final w = ValueWriter();
    encodeValue(w, [ChannelClient.resPromiseSuccess, header[1] as int]);
    encodeValue(w, const {'status': 'accepted'});
    c.handleMessage(w.toBytes());
  });
  final init = ValueWriter();
  encodeValue(init, [ChannelClient.resInitialize, 0]);
  c.handleMessage(init.toBytes());
  return c;
}

/// Bridge stand-in: only [channels], [recovered], [degraded],
/// [lastDegradedAt] and [waitHealthy] are real; anything else fails loud
/// via noSuchMethod (same contract as conversation_test.dart's fake).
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
  Future<void> waitHealthy({
    Duration timeout = const Duration(seconds: 45),
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
