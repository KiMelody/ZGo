import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/state/entitlement_poller.dart';
import 'package:zgo/state/quota_reset.dart';

import '../helpers/fake_device_session.dart';

/// Fixtures use only the research whitelist structure:
/// pool entries carry `expireAt`.
void main() {
  RemoteConnectionParams paramsOf() => RemoteConnectionParams.parse(
        'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=123&mid=m&name=test',
      )!;

  // ------------------------------------------------------------- parsing

  group('parseQuotaResetPools', () {
    final now = DateTime(2026, 9, 14, 12);

    test('projects counts and the earliest expiry, excluding expired', () {
      final pools = parseQuotaResetPools(
        {
          'availableFiveHourResets': [
            {'expireAt': now.millisecondsSinceEpoch + 3600000},
            {'expireAt': now.millisecondsSinceEpoch + 60000},
            {'expireAt': now.millisecondsSinceEpoch - 60000}, // expired
            {'expireAt': 'oops'}, // mistyped entry skipped
            'garbage', // non-map entry skipped
          ],
          'availableWeekResets': [
            {'expireAt': now.millisecondsSinceEpoch + 7 * 24 * 3600000},
          ],
        },
        now: now,
      );
      expect(pools.hasData, isTrue);
      expect(pools.fiveHour.count, 2);
      expect(
        pools.fiveHour.earliestExpireAt,
        now.millisecondsSinceEpoch + 60000,
      );
      expect(pools.week.count, 1);
      expect(pools.hasAnyOpportunity, isTrue);
    });

    test('missing / mistyped fields degrade to count=0 without throwing',
        () {
      expect(parseQuotaResetPools(null, now: now).hasData, isFalse);
      expect(parseQuotaResetPools({}, now: now).hasData, isFalse);
      final broken = parseQuotaResetPools(
        {
          'availableFiveHourResets': 'not-a-list',
          'availableWeekResets': [
            {'noExpireAt': true},
          ],
        },
        now: now,
      );
      expect(broken.hasData, isTrue); // week field was a List
      expect(broken.fiveHour.count, 0);
      expect(broken.week.count, 0);
      expect(broken.week.earliestExpireAt, isNull);
      expect(broken.hasAnyOpportunity, isFalse);
    });

    test('lastUsedAt reads the pool histories with null tolerance', () {
      final pools = parseQuotaResetPools(
        {
          'availableFiveHourResets': [
            {'expireAt': now.millisecondsSinceEpoch + 60000},
          ],
          'availableWeekResets': [
            {'expireAt': now.millisecondsSinceEpoch + 60000},
          ],
          'latestFiveHourResetHistory': {'usedAt': 1789500000000},
          'latestWeekResetHistory': {'usedAt': 'oops'}, // mistyped → null
        },
        now: now,
      );
      expect(pools.fiveHour.lastUsedAt, 1789500000000);
      expect(pools.week.lastUsedAt, isNull);
      // withProcessing keeps the value transparently (optimistic flow).
      final processing = pools.withProcessing({quotaResetTypeFiveHour});
      expect(processing.fiveHour.lastUsedAt, 1789500000000);
      expect(processing.fiveHour.processing, isTrue);
    });

    test('missing / null histories leave lastUsedAt null without throwing',
        () {
      final pools = parseQuotaResetPools(
        {
          'availableWeekResets': [],
          'latestWeekResetHistory': null,
          // five-hour side fully absent
        },
        now: now,
      );
      expect(pools.fiveHour.lastUsedAt, isNull);
      expect(pools.week.lastUsedAt, isNull);
      expect(pools.week.count, 0);
    });
  });

  // ---------------------------------------------------- visibility predicate

  /// One entitlement `quota.limits` row (probe shape, live fixtures).
  Map<String, dynamic> limitRow({
    String type = 'TOKENS_LIMIT',
    Object? unit = 3,
    Object? number = 5,
    Object? percentage = 40,
  }) => {
        'type': type,
        'unit': unit,
        if (number != null) 'number': number,
        if (percentage != null) 'percentage': percentage,
      };

  /// 5-hour window row + weekly window row (a plan with both tiers).
  List<Map<String, dynamic>> bothRows({Object? fiveHourPercentage = 40}) => [
        limitRow(percentage: fiveHourPercentage),
        limitRow(unit: 6, number: null, percentage: 20),
      ];

  group('poolVisible', () {
    test('V1 plan (no weekly row) hides the weekly pool it still holds a '
        'coupon for', () {
      final limits = [limitRow()]; // 5h only, no TOKENS_LIMIT unit 6
      expect(
        poolVisible(
          limits: limits,
          poolType: quotaResetTypeWeek,
          count: 1, // the weekly coupon the account does hold
          processing: false,
        ),
        isFalse,
      );
      expect(
        poolVisible(
          limits: limits,
          poolType: quotaResetTypeFiveHour,
          count: 1,
          processing: false,
        ),
        isTrue,
      );
    });

    test('a missing pool row hides that pool; the weekly row needs no '
        'number', () {
      expect(
        poolVisible(
          limits: bothRows(),
          poolType: quotaResetTypeFiveHour,
          count: 2,
          processing: false,
        ),
        isTrue,
      );
      expect(
        poolVisible(
          limits: bothRows(),
          poolType: quotaResetTypeWeek,
          count: 2,
          processing: false,
        ),
        isTrue,
      );
      // A weekly row with an unrelated `number` still matches (the match
      // constrains unit only).
      expect(
        poolVisible(
          limits: [limitRow(unit: 6, number: 99)],
          poolType: quotaResetTypeWeek,
          count: 1,
          processing: false,
        ),
        isTrue,
      );
      // Right unit, wrong type → no row.
      expect(
        poolVisible(
          limits: [limitRow(type: 'TIME_LIMIT')],
          poolType: quotaResetTypeFiveHour,
          count: 1,
          processing: false,
        ),
        isFalse,
      );
      expect(
        poolVisible(
          limits: [limitRow(number: 1)],
          poolType: quotaResetTypeFiveHour,
          count: 1,
          processing: false,
        ),
        isFalse,
      );
    });

    test('CREDIT_LIMIT counts as a token-class row (official alias set)', () {
      expect(
        poolVisible(
          limits: [limitRow(type: 'CREDIT_LIMIT')],
          poolType: quotaResetTypeFiveHour,
          count: 1,
          processing: false,
        ),
        isTrue,
      );
    });

    test('an empty pool never shows, even with a matching row', () {
      expect(
        poolVisible(
          limits: bothRows(),
          poolType: quotaResetTypeFiveHour,
          count: 0,
          processing: false,
        ),
        isFalse,
      );
    });

    test('an exhausted window stays resettable; an untouched one (0% used, '
        'official FF "quotaFull") hides', () {
      expect(
        poolVisible(
          limits: [limitRow(percentage: 100)],
          poolType: quotaResetTypeFiveHour,
          count: 1,
          processing: false,
        ),
        isTrue,
      );
      expect(
        poolVisible(
          limits: [limitRow(percentage: 0)],
          poolType: quotaResetTypeFiveHour,
          count: 1,
          processing: false,
        ),
        isFalse,
      );
    });

    test('missing / mistyped percentage is "not full" and never throws', () {
      for (final percentage in <Object?>[null, 'oops', double.nan]) {
        expect(
          poolVisible(
            limits: [limitRow(percentage: percentage)],
            poolType: quotaResetTypeFiveHour,
            count: 1,
            processing: false,
          ),
          isTrue,
          reason: 'percentage=$percentage',
        );
      }
    });

    test('processing pools survive missing rows, empty counts and null '
        'limits', () {
      for (final limits in <List?>[null, const [], [limitRow(percentage: 0)]]) {
        expect(
          poolVisible(
            limits: limits,
            poolType: quotaResetTypeWeek,
            count: 0,
            processing: true,
          ),
          isTrue,
          reason: 'limits=$limits',
        );
      }
    });

    test('unknown pool types and garbage rows degrade to invisible', () {
      expect(
        poolVisible(
          limits: bothRows(),
          poolType: 'NOPE',
          count: 3,
          processing: false,
        ),
        isFalse,
      );
      expect(
        poolVisible(
          limits: <Object?>['garbage', 42, limitRow()],
          poolType: quotaResetTypeFiveHour,
          count: 1,
          processing: false,
        ),
        isTrue, // the mistyped entries are skipped, the real row matches
      );
      expect(
        poolVisible(
          limits: null,
          poolType: quotaResetTypeFiveHour,
          count: 1,
          processing: false,
        ),
        isFalse,
      );
    });
  });

  // ---------------------------------------------------------- controller

  /// Session with programmable status / use / opportunity answers routed
  /// through the real QuotaResetGateway forwarding; every call is recorded
  /// in [FakeDeviceSession.channelCalls]. [params] picks the wire version
  /// (default: the legacy link, where `_scopePlan` alone gates the probe).
  ({
    FakeDeviceSession session,
    QuotaResetController controller,
    void Function(Object? answer) setStatusAnswer,
    void Function(Object? error) setUseError,
    void Function(Object? answer) setOpportunityAnswer,
    void Function(Completer<void>? gate) setOpportunityGate,
    void Function(Completer<void>? gate) setUseGate,
    List<int> statusCalls,
    List<Map<String, dynamic>> opportunityBodies,
  }) build({RemoteConnectionParams? params}) {
    Object? statusAnswer;
    Object? useError;
    Object? opportunityAnswer = const {'granted': false};
    Completer<void>? useGate;
    Completer<void>? opportunityGate;
    final statusCalls = <int>[];
    final opportunityBodies = <Map<String, dynamic>>[];
    final session = FakeDeviceSession(
      deviceId: 'd1',
      params: params ?? paramsOf(),
      channelHandler: (channel, method, args) async {
        switch (method) {
          case 'getCodingPlanResetStatus':
            statusCalls.add(statusCalls.length);
            if (statusAnswer is Exception) throw statusAnswer!;
            return statusAnswer;
          case 'requestCodingPlanResetOpportunity':
            opportunityBodies.add(
              Map<String, dynamic>.from(args.single as Map),
            );
            final gate = opportunityGate;
            if (gate != null) await gate.future;
            if (opportunityAnswer is Exception) throw opportunityAnswer!;
            return opportunityAnswer;
          case 'useCodingPlanReset':
            final gate = useGate;
            if (gate != null) await gate.future;
            if (useError != null) throw useError!;
            return {'ok': true};
          case 'getEntitlementSnapshot':
            return {
              'authenticated': true,
              'provider': {'id': 'prov-1', 'name': 'BigModel'},
              'remaining': {'count': 12, 'percentage': 40, 'isShow': true},
            };
        }
        return null;
      },
    );
    final controller = session.quotaResetController;
    return (
      session: session,
      controller: controller,
      setStatusAnswer: (a) => statusAnswer = a,
      setUseError: (e) => useError = e,
      setOpportunityAnswer: (a) => opportunityAnswer = a,
      setOpportunityGate: (g) => opportunityGate = g,
      setUseGate: (g) => useGate = g,
      statusCalls: statusCalls,
      opportunityBodies: opportunityBodies,
    );
  }

  /// 3.12.3+ routed wire (`quotaWire` true): the session forwards the plan
  /// pair's `accountAccess` alongside the scope id.
  RemoteConnectionParams versionedParams() => RemoteConnectionParams.parse(
        'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=123&mid=m&name=test'
        '&app_version=3.16.2',
      )!;

  /// The scope pair [DeviceSession._resetScopePlan] forwards on the routed
  /// wire (shape from `device_session.dart`'s 10-25 pairing).
  Map<String, dynamic> planOf(String providerId) => {
        'providerId': providerId,
        'accountAccess': {
          'type': 'zhipu-account',
          'family': 'zai',
          'planKind': 'individual-coding-plan',
        },
      };

  /// Shared probe wait point: a finished probe is already applied, so
  /// awaiting "whatever is running" is safe in both orderings.
  Future<void> settleOpportunity(QuotaResetController controller) async {
    final pending = controller.opportunityInFlight;
    if (pending != null) await pending;
  }

  /// Status fixture anchored to [at] so mocked clocks keep it unexpired.
  Map<String, dynamic> fixtureAt(DateTime at) => {
        'availableFiveHourResets': [
          {'expireAt': at.millisecondsSinceEpoch + 3600000},
        ],
        'availableWeekResets': <Object?>[],
      };

  Map<String, dynamic> statusFixture() => {
        'availableFiveHourResets': [
          // Relative to the active clock (mocked or real): the fixture must
          // stay unexpired forever, unlike a hardcoded 2026-09-14 timestamp.
          {'expireAt': clock.now().millisecondsSinceEpoch + 3600000},
        ],
        'availableWeekResets': [],
      };

  testWidgets('refresh parses the snapshot; scope missing disables it', (
    tester,
  ) async {
    final env = build();
    addTearDown(env.session.dispose);
    env.setStatusAnswer(statusFixture());

    // No scope injected yet: no request is issued, pools stay null.
    await env.controller.refresh();
    expect(env.statusCalls, isEmpty);
    expect(env.controller.pools, isNull);
    expect(env.session.channelCalls, isEmpty);

    env.controller.updateScope('prov-1');
    await tester.pumpAndSettle();
    await env.controller.refresh();

    expect(env.statusCalls.length, 1);
    expect(env.controller.pools?.fiveHour.count, 1);
    expect(env.controller.pools?.week.count, 0);
    expect(env.controller.scopeProviderId, 'prov-1');
    // The scope rides the forwarded RPC args.
    expect(env.session.channelCalls.first.$1, 'usage-stats');
    expect(env.session.channelCalls.first.$2, 'getCodingPlanResetStatus');
    expect(
      env.session.channelCalls.first.$3.single,
      {'preferredProviderId': 'prov-1'},
    );
  });

  testWidgets('refresh caches within the staleness window; force bypasses',
      (tester) async {
    var now = DateTime(2026, 9, 14, 12);
    final env = build();
    addTearDown(env.session.dispose);
    env.setStatusAnswer(statusFixture());
    env.controller.updateScope('prov-1');
    await tester.pumpAndSettle();

    await withClock(Clock(() => now), () async {
      await env.controller.refresh();
      await env.controller.refresh(); // within 10s → cached
      expect(env.statusCalls.length, 1);

      now = now.add(const Duration(seconds: 11));
      await env.controller.refresh(); // stale → re-fetch
      expect(env.statusCalls.length, 2);

      await env.controller.refresh(force: true); // force → re-fetch
      expect(env.statusCalls.length, 3);
    });
  });

  testWidgets('status failure keeps previous pools, clears the cache, and '
      'is retried on the next plain refresh', (tester) async {
    var now = DateTime(2026, 9, 14, 12);
    final env = build();
    addTearDown(env.session.dispose);
    env.setStatusAnswer(statusFixture());
    env.controller.updateScope('prov-1');
    await tester.pumpAndSettle();

    await withClock(Clock(() => now), () async {
      await env.controller.refresh();
      expect(env.controller.pools?.fiveHour.count, 1);

      // Past the staleness window the failing fetch actually runs.
      now = now.add(const Duration(seconds: 11));
      env.setStatusAnswer(Exception('no_bigmodel_api_key'));
      await env.controller.refresh();
      expect(env.controller.error, contains('no_bigmodel_api_key'));
      expect(env.controller.pools?.fiveHour.count, 1); // previous kept

      env.setStatusAnswer({'availableFiveHourResets': []});
      await env.controller.refresh(); // failure was not cached
      expect(env.statusCalls.length, 3);
      expect(env.controller.error, isNull);
    });
  });

  // Plain test (not testWidgets): a real Duration.timeout needs real time,
  // which the FakeAsync test clock never advances without pumps.
  test('a stalled status fetch times out and frees the slot (09-21)',
      () async {
    var stall = false;
    final gateway = _StallingGateway(() {
      if (stall) return Completer<Object?>().future;
      return Future.value({
        'availableFiveHourResets': <Object?>[
          {'expireAt': clock.now().millisecondsSinceEpoch + 3600000},
        ],
        'availableWeekResets': <Object?>[],
      });
    });
    final controller = QuotaResetController(
      gateway: gateway,
      timeout: const Duration(milliseconds: 20),
    );
    controller.updateScope('prov-1');

    await controller.refresh();
    expect(controller.pools?.fiveHour.count, 1);
    expect(controller.error, isNull);

    // A bridge rebuild mid-RPC never answers: the timeout must settle the
    // dead fetch as an error (previous pools kept) and release the slot.
    stall = true;
    await controller.refresh(force: true);
    expect(controller.error, contains('TimeoutException'));
    expect(controller.pools?.fiveHour.count, 1);

    // The next refresh starts a NEW fetch instead of sharing the dead one.
    stall = false;
    await controller.refresh(force: true);
    expect(gateway.calls, 3);
    expect(controller.error, isNull);
  });

  testWidgets('use success chain: optimistic processing, idempotency key, '
      'force status re-fetch and forced entitlement refresh', (tester) async {
    final env = build();
    addTearDown(env.session.dispose);
    env.setStatusAnswer(statusFixture());
    env.controller.updateScope('prov-1');
    await tester.pumpAndSettle();
    await env.controller.refresh();

    var notifyCount = 0;
    env.controller.addListener(() => notifyCount++);

    final done = env.controller.use(quotaResetTypeFiveHour);
    // Optimistic: processing flag flips before the RPC resolves.
    expect(env.controller.pools?.fiveHour.processing, isTrue);
    expect(await done, isTrue);

    expect(env.controller.pools?.fiveHour.processing, isFalse);
    expect(env.controller.error, isNull);
    expect(notifyCount, greaterThan(0));

    final useCall =
        env.session.channelCalls.firstWhere((c) => c.$2 == 'useCodingPlanReset');
    expect(useCall.$1, 'usage-stats');
    final body = useCall.$3.single as Map;
    expect(body['preferredProviderId'], 'prov-1');
    expect(body['resetType'], 'FIVE_HOUR');
    // UUID v4 — the cloud rejects other shapes
    // (3001), and the client-side check is merely non-empty ≤64.
    expect(
      body['idempotencyKey'],
      matches(RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')),
    );

    // Status confirmed with a force re-fetch after the reset.
    expect(env.statusCalls.length, 2);
    // Entitlement force-refreshed so the pill/banner flip immediately.
    final entitlementSnapshots = env.session.channelCalls
        .where((c) => c.$2 == 'getEntitlementSnapshot')
        .length;
    expect(entitlementSnapshots, 1);
  });

  testWidgets('use failure rolls processing back and reports the error',
      (tester) async {
    final env = build();
    addTearDown(env.session.dispose);
    env.setStatusAnswer(statusFixture());
    env.controller.updateScope('prov-1');
    await tester.pumpAndSettle();
    await env.controller.refresh();

    env.setUseError(Exception('boom'));
    expect(await env.controller.use(quotaResetTypeFiveHour), isFalse);

    expect(env.controller.pools?.fiveHour.processing, isFalse); // rolled back
    expect(env.controller.pools?.fiveHour.count, 1); // snapshot untouched
    expect(env.controller.error, contains('boom'));
    // No confirmation refresh after a failed use.
    expect(env.statusCalls.length, 1);
  });

  testWidgets('use is refused without scope, opportunities or an unknown '
      'pool', (tester) async {
    final env = build();
    addTearDown(env.session.dispose);
    env.setStatusAnswer(statusFixture());

    // No scope → refused, no RPC at all.
    expect(await env.controller.use(quotaResetTypeFiveHour), isFalse);
    expect(env.session.channelCalls, isEmpty);

    env.controller.updateScope('prov-1');
    await tester.pumpAndSettle();
    await env.controller.refresh();

    // Unknown pool type → refused.
    expect(await env.controller.use('NOPE'), isFalse);
    expect(
      env.session.channelCalls.where((c) => c.$2 == 'useCodingPlanReset'),
      isEmpty,
    );

    // Empty week pool → refused.
    expect(await env.controller.use(quotaResetTypeWeek), isFalse);
  });

  // ------------------------------------- automatic opportunity probe (12-01)

  group('opportunity probe', () {
    testWidgets('a successful refresh probes; legacy payload carries the '
        'scope id and a non-empty idempotency key', (tester) async {
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(statusFixture());
      // The legacy link has no plan pair of its own: only the injected
      // `_scopePlan` enables the probe (and that is what the controller
      // gates on). A bare provider id must NOT probe.
      env.controller.updateScope('prov-1');
      await tester.pumpAndSettle();
      await env.controller.refresh();
      expect(env.opportunityBodies, isEmpty);

      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();
      await env.controller.refresh(force: true);
      await settleOpportunity(env.controller);

      expect(env.opportunityBodies, hasLength(1));
      final body = env.opportunityBodies.single;
      expect(body['preferredProviderId'], 'prov-1');
      expect(body['idempotencyKey'], isA<String>());
      expect((body['idempotencyKey'] as String), isNotEmpty);
      expect(body.containsKey('accountAccess'), isFalse);
    });

    testWidgets('the routed wire forwards the same-source accountAccess pair',
        (tester) async {
      final env = build(params: versionedParams());
      addTearDown(env.session.dispose);
      env.setStatusAnswer(statusFixture());
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();
      await env.controller.refresh();
      await settleOpportunity(env.controller);

      final body = env.opportunityBodies.single;
      expect(body['preferredProviderId'], 'prov-1');
      expect(body['accountAccess'], planOf('prov-1')['accountAccess']);
      expect(body['idempotencyKey'], isNotEmpty);
    });

    testWidgets('a granted probe forces a status re-fetch (no optimistic '
        'card update)', (tester) async {
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(statusFixture());
      env.setOpportunityAnswer(const {'granted': true});
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();
      await env.controller.refresh();
      expect(env.controller.pools?.fiveHour.count, 1);

      env.setStatusAnswer({
        'availableFiveHourResets': [
          {'expireAt': clock.now().millisecondsSinceEpoch + 3600000},
          {'expireAt': clock.now().millisecondsSinceEpoch + 7200000},
        ],
        'availableWeekResets': <Object?>[],
      });
      await settleOpportunity(env.controller);

      expect(env.statusCalls.length, 2);
      expect(env.controller.pools?.fiveHour.count, 2);
      // The confirmation refresh never probes again.
      expect(env.opportunityBodies, hasLength(1));
    });

    testWidgets('no probe after a successful use, nor while a use is in '
        'flight', (tester) async {
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(statusFixture());
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();
      await env.controller.refresh();
      await settleOpportunity(env.controller);
      expect(env.opportunityBodies, hasLength(1)); // first refresh probed

      // A use in flight keeps the probe off even on a forced refresh.
      final gate = Completer<void>();
      env.setUseGate(gate);
      final done = env.controller.use(quotaResetTypeFiveHour);
      await env.controller.refresh(force: true);
      expect(env.opportunityBodies, hasLength(1));
      gate.complete();
      expect(await done, isTrue);
      env.setUseGate(null);
      await settleOpportunity(env.controller);

      // The use's own confirmation refresh never probes either.
      expect(env.opportunityBodies, hasLength(1));
      expect(env.controller.error, isNull);
    });

    testWidgets('a bare scope id (no plan pair) never probes', (tester) async {
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(statusFixture());
      env.controller.updateScope('prov-1');
      await tester.pumpAndSettle();
      await env.controller.refresh();
      await settleOpportunity(env.controller);
      expect(env.opportunityBodies, isEmpty);
    });

    testWidgets('a failed status fetch never probes', (tester) async {
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(Exception('no_bigmodel_api_key'));
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();
      await env.controller.refresh();
      await settleOpportunity(env.controller);
      expect(env.opportunityBodies, isEmpty);
    });

    testWidgets('concurrent refreshes share one probe', (tester) async {
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(statusFixture());
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await Future.wait([
        env.controller.refresh(),
        env.controller.refresh(),
      ]);
      await settleOpportunity(env.controller);
      expect(env.opportunityBodies, hasLength(1));
      expect(env.statusCalls.length, 1);
    });

    testWidgets('the cooldown blocks probes until it expires', (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 9));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1)); // still cooling down

        now = now.add(const Duration(minutes: 2));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
      });
    });

    testWidgets('a completed edge in the snapshot skips that refresh; the '
        'next unchanged fetch probes again', (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      Map<String, dynamic> fixture(int usedAt) => {
            ...fixtureAt(now),
            'latestFiveHourResetHistory': {'usedAt': usedAt},
          };

      await withClock(Clock(() => now), () async {
        // Baseline only: this fetch must not probe, and neither may the
        // next one (nothing changed yet — the probe is simply gated off
        // here to isolate the baseline).
        env.setStatusAnswer(fixture(1000));
        await env.controller.refresh(requestOpportunity: false);
        expect(env.opportunityBodies, isEmpty);

        // An external use bumped usedAt: completed edge → no probe.
        env.setStatusAnswer(fixture(2000));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, isEmpty);

        // Unchanged snapshot clears the flag: the probe is allowed again.
        now = now.add(const Duration(minutes: 11));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));
      });
    });

    testWidgets('granted: 10 minutes, fresh key, forced re-fetch',
        (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(const {'granted': true});
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));
        final firstKey = env.opportunityBodies[0]['idempotencyKey'];

        now = now.add(const Duration(minutes: 9));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 2));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['idempotencyKey'], isNot(firstKey));
      });
    });

    testWidgets('not granted with a server time: max(nextTryAt, now + 5m)',
        (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        // 3 minutes out is below the 5-minute floor.
        env.setOpportunityAnswer({
          'granted': false,
          'nextTryAt': now.add(const Duration(minutes: 3)).millisecondsSinceEpoch,
        });
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 4));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1)); // floor still holding

        now = now.add(const Duration(minutes: 2));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
      });
    });

    testWidgets('not granted with a far server time: that time wins',
        (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer({
        'granted': false,
        'nextTryAt': now.add(const Duration(minutes: 30)).millisecondsSinceEpoch,
      });
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 11));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1)); // 10m default would have fired

        now = now.add(const Duration(minutes: 20));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
      });
    });

    testWidgets('not granted with no usable time: 10 minutes, fresh key',
        (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(const {'granted': false});
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        final firstKey = env.opportunityBodies[0]['idempotencyKey'];

        now = now.add(const Duration(minutes: 9));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 2));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['idempotencyKey'], isNot(firstKey));
      });
    });

    testWidgets('throttled: 10 minutes, fresh key, silent', (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(
        ChannelRpcError('coding_plan_reset_opportunity_throttled', null),
      );
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        final firstKey = env.opportunityBodies[0]['idempotencyKey'];
        expect(env.controller.error, isNull);

        now = now.add(const Duration(minutes: 9));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 2));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['idempotencyKey'], isNot(firstKey));
        expect(env.controller.error, isNull);
      });
    });

    testWidgets('timeout: 5 minutes and the same idempotency key',
        (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(TimeoutException('no answer'));
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        final firstKey = env.opportunityBodies[0]['idempotencyKey'];
        expect(env.controller.error, isNull);

        now = now.add(const Duration(minutes: 4));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 2));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['idempotencyKey'], firstKey);
      });
    });

    testWidgets('business code 2007: 5 minutes and the same key',
        (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(ChannelRpcError(
        'coding_plan_reset_api_error:2007 (x-request-id: abc)',
        null,
      ));
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        final firstKey = env.opportunityBodies[0]['idempotencyKey'];
        expect(env.controller.error, isNull);

        now = now.add(const Duration(minutes: 4));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 2));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['idempotencyKey'], firstKey);
      });
    });

    testWidgets('any other error or a malformed answer: 10 minutes, fresh '
        'key, silent', (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(StateError('boom'));
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        final firstKey = env.opportunityBodies[0]['idempotencyKey'];
        expect(env.controller.error, isNull);

        now = now.add(const Duration(minutes: 9));
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(1));

        now = now.add(const Duration(minutes: 2));
        env.setOpportunityAnswer('not-a-map'); // shape mismatch
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['idempotencyKey'], isNot(firstKey));
        expect(env.controller.error, isNull);
      });
    });

    testWidgets('a scope switch clears the cooldown and the reusable key',
        (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(ChannelRpcError(
        'coding_plan_reset_api_error:2007',
        null,
      ));
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        final firstKey = env.opportunityBodies[0]['idempotencyKey'];

        env.controller.updateScope('prov-2', plan: planOf('prov-2'));
        await tester.pumpAndSettle();
        env.setOpportunityAnswer(const {'granted': false});
        await env.controller.refresh();
        await settleOpportunity(env.controller);

        // No cooldown carried over (immediate probe) and a fresh key.
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['preferredProviderId'], 'prov-2');
        expect(env.opportunityBodies[1]['idempotencyKey'], isNot(firstKey));
      });
    });

    testWidgets('a scope switch mid-probe discards the outcome', (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(const {'granted': true});
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        final gate = Completer<void>();
        env.setOpportunityGate(gate);
        await env.controller.refresh();
        expect(env.opportunityBodies, hasLength(1));

        // Switch scope while the probe is still awaiting its answer.
        env.controller.updateScope('prov-2', plan: planOf('prov-2'));
        await tester.pumpAndSettle();
        gate.complete();
        env.setOpportunityGate(null);
        await settleOpportunity(env.controller);

        // Granted but discarded: no forced re-fetch of the new scope.
        expect(env.statusCalls.length, 1);

        // And no cooldown/key leaked: an immediate refresh probes again.
        env.setOpportunityAnswer(const {'granted': false});
        await env.controller.refresh(force: true);
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['preferredProviderId'], 'prov-2');
      });
    });

    testWidgets('a scope switch mid-probe keeps no cooldown or key',
        (tester) async {
      var now = DateTime(2026, 12, 1, 12);
      final env = build();
      addTearDown(env.session.dispose);
      env.setStatusAnswer(fixtureAt(now));
      env.setOpportunityAnswer(ChannelRpcError(
        'coding_plan_reset_api_error:2007',
        null,
      ));
      env.controller.updateScope('prov-1', plan: planOf('prov-1'));
      await tester.pumpAndSettle();

      await withClock(Clock(() => now), () async {
        final gate = Completer<void>();
        env.setOpportunityGate(gate);
        await env.controller.refresh();
        final firstKey = env.opportunityBodies[0]['idempotencyKey'];

        env.controller.updateScope('prov-2', plan: planOf('prov-2'));
        await tester.pumpAndSettle();
        gate.complete();
        env.setOpportunityGate(null);
        await settleOpportunity(env.controller);

        env.setOpportunityAnswer(const {'granted': false});
        await env.controller.refresh();
        await settleOpportunity(env.controller);
        expect(env.opportunityBodies, hasLength(2));
        expect(env.opportunityBodies[1]['idempotencyKey'], isNot(firstKey));
      });
    });
  });
}

/// Minimal gateway whose status call can be stalled forever — simulates a
/// relay-bridge rebuild losing the RPC response (09-21 diagnosis).
class _StallingGateway implements QuotaResetGateway {
  _StallingGateway(this._status);

  final Future<Object?> Function() _status;
  var calls = 0;

  @override
  Future<Object?> quotaResetStatus({bool force = false}) {
    calls++;
    return _status();
  }

  @override
  Future<void> useQuotaReset(
    String resetType,
    String idempotencyKey, {
    String? preferredProviderId,
  }) async {}

  @override
  Future<Object?> requestResetOpportunity(
    String idempotencyKey, {
    String? preferredProviderId,
  }) async =>
      const {'granted': false};

  @override
  Future<EntitlementView> entitlementSnapshot({bool force = false}) async =>
      const EntitlementView(phase: EntitlementPhase.loading);
}
