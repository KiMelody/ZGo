import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/ui/device_usage_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/section_status.dart';

import '../helpers/fake_device_session.dart';
import 'bundled_fonts.dart';

/// The usage page must render the entitlement status phases (design.md
/// table) instead of assuming data exists — the live probe showed the
/// desktop answering `not_configured` with everything null.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(loadBundledFonts);

  Widget wrap(
    Widget child, {
    Brightness brightness = Brightness.dark,
    String locale = 'zh',
    double textScale = 1.0,
  }) =>
      MaterialApp(
        theme: brightness == Brightness.dark
            ? buildDarkTheme()
            : buildLightTheme(),
        builder: (context, child) => CardTheme(
          data: zCardTheme(Theme.of(context).brightness),
          child: UiSettingsProvider(
            settings: UiSettings()..locale = locale,
            child: MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!,
            ),
          ),
        ),
        home: child,
      );

  RemoteConnectionParams paramsOf() => RemoteConnectionParams.parse(
        'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=123&mid=m&name=test',
      )!;

  FakeDeviceSession sessionWith(
    Future<Object?> Function() entitlementAnswer, {
    Object? Function()? resetStatusAnswer,
    void Function()? onUseReset,
  }) {
    return FakeDeviceSession(
      deviceId: 'd1',
      params: paramsOf(),
      channelHandler: (channel, method, args) async {
        if (method == 'getEntitlementSnapshot') {
          return entitlementAnswer();
        }
        if (method == 'getCodingPlanResetStatus') {
          final answer = resetStatusAnswer?.call();
          if (answer is Exception) throw answer;
          return answer;
        }
        if (method == 'useCodingPlanReset') {
          onUseReset?.call();
          return {'ok': true};
        }
        // getAppUsageSnapshot: empty by default.
        return {'dailyModelUsage': []};
      },
    );
  }

  /// Recorded `not_configured` response (probe 2026-09-13).
  Map<String, dynamic> notConfiguredPayload() => {
        'generatedAt': 1789280250549,
        'authenticated': true,
        'unavailableReason': 'not_configured',
        'context': {'scope': 'personal'},
        'provider': null,
        'remaining': null,
        'subscription': null,
        'quota': null,
      };

  Map<String, dynamic> okPayload() => {
        'authenticated': true,
        'context': {'displayName': '个人版'},
        'provider': {'name': 'BigModel'},
        'remaining': {
          'count': 12,
          'percentage': 40,
          'isShow': true,
          'nextResetTime': 1789300000000,
        },
        'quota': {
          'level': 'pro',
          'limits': [
            {'type': 'requests', 'percentage': 55, 'unit': 'req'},
          ],
        },
        'subscription': null,
      };

  testWidgets('not_configured renders the desktop-status copy with retry',
      (tester) async {
    final session = sessionWith(() async => notConfiguredPayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('桌面端未配置套餐数据'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    // No misleading data cards.
    expect(find.text('剩余额度'), findsNothing);
  });

  testWidgets('authenticated without provider/remaining renders noPlan',
      (tester) async {
    final session = sessionWith(() async => {'authenticated': true});
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('当前账号没有可用套餐'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('unauthenticated renders loginRequired', (tester) async {
    final session = sessionWith(() async => {'authenticated': false});
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('桌面端未登录'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('RPC failure renders the load-failed copy with retry',
      (tester) async {
    final session = sessionWith(() async => throw StateError('rpc down'));
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.textContaining('加载失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('retry after failure re-issues the entitlement RPC',
      (tester) async {
    var fail = true;
    final session = sessionWith(() async {
      if (fail) throw StateError('rpc down');
      return okPayload();
    });
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();
    expect(find.textContaining('加载失败'), findsOneWidget);

    fail = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    final entitlementCalls = session.channelCalls
        .where((c) => c.$2 == 'getEntitlementSnapshot')
        .length;
    expect(entitlementCalls, 2);
    expect(find.textContaining('加载失败'), findsNothing);
    expect(find.text('剩余额度'), findsOneWidget);
    expect(find.text('45%'), findsOneWidget); // 100 - 55 (requests limit)
  });

  testWidgets('ok payload renders the existing data cards', (tester) async {
    final session = sessionWith(() async => okPayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('剩余额度'), findsOneWidget);
    // A2 projection: the requests limit (55% used) drives the summary.
    expect(find.text('45%'), findsOneWidget);
    expect(find.text('其他限额'), findsOneWidget); // unknown type label
    expect(find.text('配额限制'), findsOneWidget); // quota.limits card
    expect(find.text('桌面端未配置套餐数据'), findsNothing);
  });

  testWidgets('first fetch in flight renders the loading spinner',
      (tester) async {
    final gate = Completer<Map<String, dynamic>>();
    final session = sessionWith(() => gate.future);
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    gate.complete(notConfiguredPayload());
    await tester.pumpAndSettle();
    expect(find.text('桌面端未配置套餐数据'), findsOneWidget);
  });

  // ------------------------------------------ semantic limit labels (R3)

  /// Live-probed snapshot shape: both token windows, the monthly built-in
  /// MCP quota (TIME_LIMIT) with per-tool usageDetails, and the
  /// independent server MCP aggregate.
  Map<String, dynamic> limitsPayload() => {
        ...okPayload(),
        'quota': {
          'level': 'lite',
          'limits': [
            {
              'type': 'TOKENS_LIMIT',
              'unit': 3,
              'number': 5,
              'usage': 51,
              'remaining': 49,
              'percentage': 51,
              'nextResetTime': 1789452028646,
            },
            {'type': 'TOKENS_LIMIT', 'unit': 6, 'percentage': 20},
            {
              'type': 'TIME_LIMIT',
              'unit': 5,
              'number': 1,
              'usage': 100,
              'currentValue': 101,
              'remaining': 0,
              'percentage': 100,
              'usageDetails': [
                {'modelCode': 'search-prime', 'usage': 100},
                {'modelCode': 'web-reader', 'usage': 1},
              ],
            },
          ],
        },
        'mcpQuota': {
          'aggregate': {
            'type': 'MCP_USAGE_LIMIT',
            'currentValue': 0,
            'usage': 0,
            'remaining': 1000,
            'percentage': 0,
          },
        },
      };

  testWidgets('limit rows render semantic labels and the server MCP row', (
    tester,
  ) async {
    final session = sessionWith(() async => limitsPayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('5 小时 token 窗口'), findsOneWidget); // TOKENS_LIMIT 3/5
    expect(find.text('周 token 窗口'), findsOneWidget); // TOKENS_LIMIT unit 6
    expect(find.text('月度内置工具用量'), findsOneWidget); // TIME_LIMIT
    expect(find.text('服务端 MCP 用量'), findsOneWidget); // mcpQuota.aggregate
    // usageDetails detail line survives the label change.
    expect(
      find.textContaining('search-prime: 100'),
      findsOneWidget,
    );
    // Raw enum labels are gone.
    expect(find.textContaining('TOKENS_LIMIT'), findsNothing);
    expect(find.textContaining('TIME_LIMIT'), findsNothing);
  });

  testWidgets('unknown limit types keep the raw enum label', (tester) async {
    final session = sessionWith(() async => okPayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('requests · unit req'), findsOneWidget);
  });

  // ------------------------------------ summary card A2 projection (R1)
  //
  // The selection rules (most-tense / tie / empty fallback) are asserted
  // against the projection in test/state/entitlement_projection_test.dart;
  // the widget tests below pin the surface semantics on top of it.

  testWidgets('exhausted TIME_LIMIT projects as the tool-calls card with '
      'the remaining count as the main number', (tester) async {
    final session = sessionWith(() async => limitsPayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    // TIME_LIMIT at 100% is the most-tense row → 工具调用 label, and the
    // main number is the remaining count (0), not a percentage.
    expect(find.text('工具调用'), findsOneWidget);
    expect(find.text('0 次'), findsOneWidget);
    expect(find.text('剩余额度'), findsOneWidget);
  });

  testWidgets('the mirror fallback renders when no limit row ranks',
      (tester) async {
    // Same shape as the recorded fixture, but quota.limits carries
    // no usable percentage → primaryLimit is null.
    final session = sessionWith(() async => {
          ...okPayload(),
          'quota': {
            'level': 'pro',
            'limits': [
              {'type': 'requests', 'unit': 'req'},
            ],
          },
        });
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('12'), findsOneWidget); // mirror count
    expect(find.text('剩余 60%'), findsOneWidget); // mirror caption: 100 - 40
    // The mirror bar is remaining fullness as well (40% used → 60% left).
    expect(
      tester
          .widget<LinearProgressIndicator>(
            find.byType(LinearProgressIndicator),
          )
          .value,
      closeTo(0.6, 0.001),
    );
    expect(find.text('其他限额'), findsNothing); // no projection label
    // Summary bar height is the shared 6dp usage-page token (2026-10-25).
    expect(
      tester.getSize(find.byType(LinearProgressIndicator)).height,
      6,
    );
  });

  testWidgets('light theme: the summary track is the translucent light '
      'token, dark theme keeps the dark overlay (R2)', (tester) async {
    // okPayload's requests limit (55% used) drives the projected bar.
    final light = sessionWith(() async => okPayload());
    addTearDown(light.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: light),
        brightness: Brightness.light));
    await tester.pumpAndSettle();
    final lightBar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator).first,
    );
    expect(lightBar.backgroundColor, const Color(0x0D0D0D0D)); // 5% black
    // Remaining semantics: 55% used → the bar is 45% full.
    expect(lightBar.value, closeTo(0.45, 0.001));

    final dark = sessionWith(() async => okPayload());
    addTearDown(dark.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: dark)));
    await tester.pumpAndSettle();
    final darkBar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator).first,
    );
    expect(darkBar.backgroundColor, const Color(0x1AFFFFFF)); // 10% white
  });

  // ------------------------------------------ reset opportunities (R1/R2)
  //
  // The reset-card rules (V1 weekly hiding, untouched-window hiding,
  // summary-time sourcing, scope degradation) are asserted against the
  // projection in test/state/entitlement_projection_test.dart; the smoke
  // below stays as the page-level wiring proof.

  Map<String, dynamic> okPayloadWithProviderId({
    List<Map<String, dynamic>>? limits,
  }) => {
        ...okPayload(),
        'provider': {'id': 'prov-1', 'name': 'BigModel'},
        'quota': {
          'level': 'pro',
          'limits': limits ??
              [
                {
                  'type': 'TOKENS_LIMIT',
                  'unit': 3,
                  'number': 5,
                  'percentage': 40,
                },
              ],
        },
      };

  Map<String, dynamic> resetStatusFixture({
    bool withOpportunity = true,
    Map<String, dynamic>? extra,
  }) =>
      {
        'availableFiveHourResets': [
          if (withOpportunity)
            {
              'expireAt':
                  DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
            },
        ],
        'availableWeekResets': <Map<String, dynamic>>[],
        ...?extra,
      };

  /// Reset status before / after one consumed opportunity: the five-hour
  /// pool drops from two coupons to one and gains a usage history — the
  /// refresh shape the card must render after a successful use.
  Map<String, dynamic> statusFixtureWith({required bool consumed}) => {
        'availableFiveHourResets': [
          for (var i = consumed ? 1 : 0; i < 2; i++)
            {
              'expireAt': DateTime.now()
                  .add(Duration(hours: 1 + i))
                  .millisecondsSinceEpoch,
            },
        ],
        'availableWeekResets': <Map<String, dynamic>>[],
        if (consumed) 'latestFiveHourResetHistory': {'usedAt': 1789500000000},
      };

  testWidgets('ok state with provider id renders the pool row with the '
      'header reset action', (tester) async {
    final session = sessionWith(
      () async => okPayloadWithProviderId(),
      resetStatusAnswer: () => resetStatusFixture(
        extra: {
          'latestFiveHourResetHistory': {'usedAt': 1789500000000},
        },
      ),
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('重置机会'), findsOneWidget);
    expect(find.text('5 小时池'), findsOneWidget);
    expect(find.textContaining('1 张'), findsOneWidget);
    expect(find.textContaining('上次使用重置'), findsOneWidget);
    // The weekly pool is empty → its row hides (no per-row copy anymore).
    expect(find.text('每周池'), findsNothing);
    expect(find.text('暂无可用机会'), findsNothing);
    // One opportunity pool → the header carries the single reset entry.
    expect(find.text('重置'), findsOneWidget);
  });

  testWidgets('reset action opens the shared dialog and a successful use '
      'refreshes the card', (tester) async {
    var useCalls = 0;
    var statusCalls = 0;
    var consumed = false;
    final session = sessionWith(
      () async => okPayloadWithProviderId(),
      resetStatusAnswer: () {
        statusCalls++;
        return statusFixtureWith(consumed: consumed);
      },
      onUseReset: () {
        useCalls++;
        consumed = true;
      },
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.textContaining('2 张'), findsOneWidget);
    // The pool row's detail carries the earliest expiry: fixture grants
    // coupons at +1h/+2h, so the earliest reads minutes-before-expiry
    // before the use. The bucket (minutes vs hours) can only move via
    // the expiry itself, not the count prefix.
    expect(find.textContaining('分钟后过期'), findsOneWidget);

    // The reset card sits below the fold of the scroll column.
    await tester.ensureVisible(find.text('重置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重置'));
    await tester.pumpAndSettle();

    // The shared dialog: pool row + cancel/reset actions.
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(
      find.descendant(
          of: find.byType(AlertDialog), matching: find.text('5 小时池')),
      findsOneWidget,
    );
    expect(find.text('取消'), findsOneWidget);

    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('重置')),
    );
    await tester.pumpAndSettle();

    expect(useCalls, 1);
    // The dialog's success chain force-confirms the status; the page's
    // ListenableBuilder then re-renders count / expiry / history from
    // the refresh.
    expect(statusCalls, greaterThan(1));
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('1 张'), findsOneWidget);
    expect(find.textContaining('2 张'), findsNothing);
    // The earliest expiry moved with the refresh: the surviving coupon
    // expires at +2h, past the minute bucket into the hour bucket.
    expect(find.textContaining('分钟后过期'), findsNothing);
    expect(find.textContaining('1 小时后过期'), findsOneWidget);
    expect(find.textContaining('上次使用重置'), findsOneWidget);
    // One opportunity left → the entry stays.
    expect(find.text('重置'), findsOneWidget);
  });

  testWidgets('reset action hides when the status fetch has no pools',
      (tester) async {
    final session = sessionWith(
      () async => okPayloadWithProviderId(),
      resetStatusAnswer: () => Exception('rpc down'),
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    // pools == null → the degraded copy, no action.
    expect(find.textContaining('需桌面端套餐数据可用'), findsOneWidget);
    expect(find.text('重置'), findsNothing);
  });

  testWidgets('reset action hides when no pool is resettable',
      (tester) async {
    final session = sessionWith(
      () async => okPayloadWithProviderId(),
      resetStatusAnswer: () => resetStatusFixture(withOpportunity: false),
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('暂无可用机会'), findsOneWidget);
    expect(find.text('重置'), findsNothing);
  });

  // ------------------------------------------ app usage card (R1/R2/R3)

  Map<String, dynamic> appUsagePayload() => {
        'source': 'agent-db',
        'summary': {
          'totalTokens': 1200,
          'peakDayTokens': 1200,
          'longestSessionMs': 60000,
          'currentStreakDays': 1,
          'longestStreakDays': 1,
        },
        'dailyModelUsage': [
          {
            'date': '2026-09-17',
            'models': [
              {'modelId': 'glm-5.2', 'totalTokens': 1200},
            ],
          },
        ],
        'models': [
          {'modelId': 'glm-5.2', 'totalTokens': 1200, 'share': 1.0},
        ],
      };

  /// Session rendering the full data page (entitlement ok) with a
  /// switchable `getAppUsageSnapshot` answer for the app-usage card.
  FakeDeviceSession appSession({
    required Future<Object?> Function() appUsageAnswer,
  }) {
    return FakeDeviceSession(
      deviceId: 'd1',
      params: paramsOf(),
      channelHandler: (channel, method, args) async {
        if (method == 'getEntitlementSnapshot') return okPayload();
        if (method == 'getCodingPlanResetStatus') return null;
        if (method == 'getAppUsageSnapshot') return appUsageAnswer();
        return null;
      },
    );
  }

  test('ianaEtcTimeZone maps whole-hour offsets with the POSIX inverted '
      'sign and falls back to UTC on fractional ones', () {
    expect(ianaEtcTimeZone(const Duration(hours: 8)), 'Etc/GMT-8');
    expect(ianaEtcTimeZone(const Duration(hours: -6)), 'Etc/GMT+6');
    expect(ianaEtcTimeZone(Duration.zero), 'UTC');
    expect(ianaEtcTimeZone(const Duration(hours: 5, minutes: 30)), 'UTC');
    expect(ianaEtcTimeZone(const Duration(hours: -9, minutes: -30)), 'UTC');
  });

  testWidgets('range tabs are the two official options (all/90d absent) and '
      'the request carries an IANA timeZone', (tester) async {
    final session = appSession(appUsageAnswer: () async => appUsagePayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    // 90d is not in the zod enum; `all` is filtered out of the official
    // buttons (design 取证决策 #1) — only the two localized tabs render.
    expect(find.text('90d'), findsNothing);
    expect(find.text('全部'), findsNothing);
    expect(find.text('全部时间'), findsNothing);
    expect(find.text('近 7 日'), findsOneWidget);
    expect(find.text('近 30 日'), findsOneWidget);
    final call =
        session.channelCalls.firstWhere((c) => c.$2 == 'getAppUsageSnapshot');
    final args = call.$3.first as Map;
    // Only whole-hour Etc/GMT names or the UTC fallback ever go out —
    // never the ambiguous bare abbreviation (Windows "CST").
    expect(args['timeZone'], anyOf(startsWith('Etc/GMT'), 'UTC'));
    expect(args['range'], anyOf('7d', '30d'));
    expect(args['range'], isNot(anyOf('all', '90d')));
  });

  testWidgets('switching to 近 30 日 re-requests with range 30d',
      (tester) async {
    final session = appSession(appUsageAnswer: () async => appUsagePayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('近 30 日'));
    await tester.pumpAndSettle();

    final ranges = session.channelCalls
        .where((c) => c.$2 == 'getAppUsageSnapshot')
        .map((c) => (c.$3.first as Map)['range'])
        .toList();
    expect(ranges, ['7d', '30d']);
  });

  testWidgets('app usage first-load failure renders the error state with '
      'retry instead of the empty copy', (tester) async {
    var fail = true;
    final session = appSession(appUsageAnswer: () async {
      if (fail) throw StateError('bridge rebuilding');
      return appUsagePayload();
    });
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    // Failure must not render as「暂无用量」.
    expect(find.text('应用用量加载失败'), findsOneWidget);
    expect(find.text('该时间范围内暂无用量'), findsNothing);

    fail = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('应用用量加载失败'), findsNothing);
    // The new form renders chart cards; assert one of their titles loads.
    expect(find.text('每日 Token 趋势图'), findsOneWidget);
  });

  testWidgets('app usage failure on a range switch keeps the stale chart '
      'and shows a retryable error line', (tester) async {
    var fail = false;
    final session = appSession(appUsageAnswer: () async {
      if (fail) throw StateError('bridge rebuilding');
      return appUsagePayload();
    });
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();
    expect(find.text('每日 Token 趋势图'), findsOneWidget);

    fail = true;
    await tester.tap(find.text('近 30 日'));
    await tester.pumpAndSettle();

    // Stale chart stays; the failure surfaces as an error line, not the
    // empty copy.
    expect(find.text('每日 Token 趋势图'), findsOneWidget);
    expect(find.text('应用用量加载失败'), findsOneWidget);
    expect(find.text('该时间范围内暂无用量'), findsNothing);
  });

  // PRD landscape AC#3: on a 1280-wide tablet the card list converges on
  // the shared content-column cap (zContentMaxWidth, same as the chat
  // message column) instead of stretching edge to edge.
  testWidgets('wide tablet caps the content column at 848 and centers it',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final session = appSession(appUsageAnswer: () async => appUsagePayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    final rect = tester.getRect(find.byType(Card).first);
    expect(rect.width, lessThanOrEqualTo(848));
    expect(rect.center.dx, closeTo(640, 0.5));
  });

  // ------------------------------------------ codingPlan card (D6)
  //
  // The card is presentation-only; the page owns the conditional display:
  // an `EntitlementPhase.ok` view with a coding-plan provider id gates the
  // fetch, and the two credential error shapes degrade to a hidden card
  // with no error surface (entitlement phase precedent).

  Map<String, dynamic> codingPlanEntitlement() => {
        ...okPayloadWithProviderId(),
        'provider': {
          'id': 'account:zai-individual-coding-plan',
          'name': 'BigModel',
        },
      };

  Map<String, dynamic> codingPlanPayload() => {
        'range': '7d',
        'sourceProvider': 'zai',
        'quota': {
          'level': 'pro',
          'limits': [
            {
              'type': 'TOKENS_LIMIT',
              'unit': 3,
              'number': 5,
              'percentage': 10,
              'nextResetTime': 1789452028646,
            },
            {'type': 'TOKENS_LIMIT', 'unit': 6, 'percentage': 30},
            {'type': 'TIME_LIMIT', 'unit': 5, 'number': 1, 'percentage': 100},
          ],
        },
        'activity': {
          'summary': {
            'totalTokens': 624000000,
            'peakDailyTokens': 56000000,
            'peakDailyTokensDate': '2026-10-07',
            'totalUsageDurationMs': 65200000,
            'currentStreakDays': 31,
            'longestStreakDays': 31,
            'favoriteModelName': 'GLM-5.2',
          },
        },
        'modelUsage': {
          'xTime': ['10-03', '10-04'],
          'modelDataList': [
            {'modelName': 'GLM-5.2', 'tokensUsage': [100, 200]},
          ],
        },
      };

  FakeDeviceSession codingPlanSession({
    required Future<Object?> Function() codingPlanAnswer,
  }) {
    return FakeDeviceSession(
      deviceId: 'd1',
      params: paramsOf(),
      channelHandler: (channel, method, args) async {
        if (method == 'getEntitlementSnapshot') return codingPlanEntitlement();
        if (method == 'getCodingPlanResetStatus') return null;
        if (method == 'getAppUsageSnapshot') return {'dailyModelUsage': []};
        if (method == 'getCodingPlanUsageSnapshot') return codingPlanAnswer();
        return null;
      },
    );
  }

  testWidgets('codingPlan card renders the plan form on a successful '
      'snapshot', (tester) async {
    final session =
        codingPlanSession(codingPlanAnswer: () async => codingPlanPayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('个人套餐'), findsOneWidget);
    // Remaining semantics: clamp(100 - percentage) per the entitlement
    // contract (entitlement-quota-semantics.md §1).
    expect(find.text('90%'), findsOneWidget); // 100 - 10 (5h)
    expect(find.text('70%'), findsOneWidget); // 100 - 30 (weekly)
    expect(find.text('0%'), findsOneWidget); // 100 - 100 (monthly tools)
    // Activity stats + usage-trend sections are present.
    expect(find.text('累计使用时长'), findsOneWidget);
    expect(find.text('常用模型'), findsOneWidget);
    expect(find.text('用量趋势'), findsOneWidget);
  });

  testWidgets('codingPlan credential errors hide the card without an error '
      'surface', (tester) async {
    for (final error in [
      StateError('no_bigmodel_api_key'),
      StateError('zai_coding_plan_api_key_required'),
      StateError('bigmodel_coding_plan_api_key_required'),
    ]) {
      final session =
          codingPlanSession(codingPlanAnswer: () async => throw error);
      addTearDown(session.dispose);
      await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
      await tester.pumpAndSettle();

      expect(find.text('个人套餐'), findsNothing);
      // Silent: no error card, no raw error code leaked into the UI.
      expect(find.text('应用用量加载失败'), findsNothing);
      expect(find.textContaining('no_bigmodel_api_key'), findsNothing);
      expect(find.textContaining('coding_plan_api_key_required'), findsNothing);
    }
  });

  // ------------------------------------------ dual plan groups (10-25)
  //
  // The usage page renders one card group per entitled plan family
  // (subscription + Start) from the session's per-provider pollers. The
  // semantics contracts: coding percentages are 0..100 used read directly,
  // Start percentages are 0..1 remaining normalized by the poller.

  RemoteConnectionParams versionedParams() => RemoteConnectionParams.parse(
        'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=123&mid=m&name=test'
        '&app_version=3.16.2',
      )!;

  Map<String, dynamic> providerView(Map<String, bool> entitledById) => {
        'revision': '[1,1]',
        'providerTemplates': <Object>[],
        'providerOrder': <Object>[],
        'providers': [
          for (final entry in entitledById.entries)
            {
              'providerId': entry.key,
              'providerName': entry.key,
              'enabled': true,
              'executable': true,
              'accountState': {
                'access': {'type': 'zhipu-account'},
              },
              'effectiveConfig': {
                'access': {
                  'type': 'zhipu-account',
                  'entitled': entry.value,
                },
              },
              'issues': <Object>[],
              'models': <Object>[],
            },
        ],
      };

  Map<String, dynamic> codingSnapshot() => {
        'authenticated': true,
        'context': {'displayName': '订阅方案'},
        'provider': {
          'id': 'account:zai-individual-coding-plan',
          'name': 'Z.AI Individual Coding Plan',
        },
        'remaining': {'count': 12, 'percentage': 40, 'isShow': true},
        'quota': {
          'level': 'pro',
          'limits': [
            {'type': 'TOKENS_LIMIT', 'unit': 3, 'number': 5, 'percentage': 51},
          ],
        },
        'subscription': null,
      };

  Map<String, dynamic> startSnapshot() => {
        'authenticated': true,
        // A Start snapshot's context carries only {scope:'personal'} — the
        // plan card falls back to provider.name.
        'context': {'scope': 'personal'},
        'provider': {'id': 'account:zai-start-plan', 'name': 'Start Plan'},
        'remaining': {
          'count': 300000000,
          'percentage': 0.9493,
          'isShow': true,
        },
        'quota': {
          'level': 'Start',
          'limits': [
            {'type': 'ent-zcode-v3-start-plan-1024-1', 'percentage': 0.9493},
          ],
        },
        'subscription': null,
      };

  /// Session on the 3.12.3+ routed wire: provider-settings gates the
  /// routes, each snapshot request is answered by [snapshotFor].
  FakeDeviceSession routedSession({
    required Object? Function() view,
    required Map<String, dynamic> Function(String providerId) snapshotFor,
    List<Map<String, dynamic>> relayTasks = const [],
    Map<String, dynamic>? selection,
    List<String>? snapshotLog,
  }) {
    return FakeDeviceSession(
      deviceId: 'd1',
      params: versionedParams(),
      relayTasks: relayTasks,
      channelHandler: (channel, method, args) async {
        switch (method) {
          case 'getView':
            return view();
          case 'getTaskModelSelection':
            return selection;
          case 'getEntitlementSnapshot':
            final providerId =
                '${(args.single as Map)['preferredProviderId']}';
            snapshotLog?.add(providerId);
            return snapshotFor(providerId);
          case 'getCodingPlanResetStatus':
            return null;
          case 'requestCodingPlanResetOpportunity':
            // The routed wire injects a plan pair, so the controller's
            // auto-probe fires here; answer the plain non-grant shape.
            return {'granted': false};
          case 'getAppUsageSnapshot':
            return {'dailyModelUsage': []};
          case 'getCodingPlanUsageSnapshot':
            // The normal「未配置 BigModel」shape: the card stays hidden.
            throw StateError('no_bigmodel_api_key');
        }
        return null;
      },
    );
  }

  int decoyCodingPlanCalls(FakeDeviceSession session) => session.channelCalls
      .where((c) => c.$2 == 'getCodingPlanUsageSnapshot')
      .length;

  testWidgets('dual entitlement renders both groups with their own numbers '
      '(coding direct, Start normalized)', (tester) async {
    final snapshotIds = <String>[];
    final session = routedSession(
      view: () => providerView({
        'account:zai-individual-coding-plan': true,
        'account:zai-start-plan': true,
      }),
      snapshotFor: (providerId) => providerId == 'account:zai-start-plan'
          ? startSnapshot()
          : codingSnapshot(),
      snapshotLog: snapshotIds,
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    // Two complete card groups on one page.
    expect(find.text('剩余额度'), findsNWidgets(2));
    expect(find.text('配额限制'), findsNWidgets(2));
    expect(find.text('订阅方案'), findsOneWidget); // coding group title
    expect(find.text('Start Plan'), findsOneWidget); // Start fallback title
    // Coding: 51% used read directly → 49% left (card) / 49.0% (row).
    expect(find.text('49%'), findsOneWidget);
    expect(find.text('49.0%'), findsOneWidget);
    // Start: wire 0.9493 remaining ratio → used 5.07% → 94.93% left; the
    // summary big number and the limit row both read remaining.
    expect(find.text('94.9%'), findsNWidgets(2));
    // Every bar is remaining fullness: coding group (summary + row) 49%,
    // Start group (summary + row) 94.93%.
    final bars = tester
        .widgetList<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator),
        )
        .map((bar) => bar.value!)
        .toList();
    expect(bars, hasLength(4));
    expect(bars[0], closeTo(0.49, 0.001));
    expect(bars[1], closeTo(0.49, 0.001));
    expect(bars[2], closeTo(0.9493, 0.001));
    expect(bars[3], closeTo(0.9493, 0.001));
    // One probe per route, in the official order (coding then Start).
    expect(snapshotIds, [
      'account:zai-individual-coding-plan',
      'account:zai-start-plan',
    ]);
    // The coding-plan usage card belongs to the subscription group only.
    expect(decoyCodingPlanCalls(session), 1);
  });

  testWidgets('refresh forces every group (both pollers re-fetch)',
      (tester) async {
    final snapshotIds = <String>[];
    final session = routedSession(
      view: () => providerView({
        'account:zai-individual-coding-plan': true,
        'account:zai-start-plan': true,
      }),
      snapshotFor: (providerId) => providerId == 'account:zai-start-plan'
          ? startSnapshot()
          : codingSnapshot(),
      snapshotLog: snapshotIds,
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(ZSymbols.refresh));
    await tester.pumpAndSettle();

    expect(snapshotIds, [
      'account:zai-individual-coding-plan',
      'account:zai-start-plan',
      'account:zai-individual-coding-plan',
      'account:zai-start-plan',
    ]);
  });

  testWidgets('starter-only account renders only the Start group',
      (tester) async {
    final snapshotIds = <String>[];
    final session = routedSession(
      view: () => providerView({
        'account:zai-individual-coding-plan': false,
        'account:zai-start-plan': true,
      }),
      snapshotFor: (_) => startSnapshot(),
      snapshotLog: snapshotIds,
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('剩余额度'), findsOneWidget);
    expect(find.text('Start Plan'), findsOneWidget);
    expect(find.text('订阅方案'), findsNothing);
    expect(snapshotIds, ['account:zai-start-plan']);
    // No subscription group → the coding-plan card is never fetched.
    expect(decoyCodingPlanCalls(session), 0);
  });

  testWidgets('coding-only account renders only the subscription group',
      (tester) async {
    final snapshotIds = <String>[];
    final session = routedSession(
      view: () => providerView({
        'account:zai-individual-coding-plan': true,
        'account:zai-start-plan': false,
      }),
      snapshotFor: (_) => codingSnapshot(),
      snapshotLog: snapshotIds,
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('剩余额度'), findsOneWidget);
    expect(find.text('订阅方案'), findsOneWidget);
    expect(find.text('Start Plan'), findsNothing);
    expect(snapshotIds, ['account:zai-individual-coding-plan']);
  });

  testWidgets('a failing provider-settings view falls back to the single '
      'main route', (tester) async {
    final session = routedSession(
      view: () => throw StateError('provider-settings unavailable'),
      snapshotFor: (_) => startSnapshot(),
      relayTasks: [
        {'taskId': 't1', 'workspacePath': '/repo'},
      ],
      selection: {'providerId': 'account:zai-start-plan'},
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('剩余额度'), findsOneWidget);
    expect(find.text('Start Plan'), findsOneWidget);
    // Single degraded route — no dual fan-out.
    expect(
      session.channelCalls
          .where((c) => c.$2 == 'getEntitlementSnapshot')
          .length,
      1,
    );
  });

  testWidgets('refresh action carries the common.refresh tooltip',
      (tester) async {
    final session = sessionWith(() async => okPayload());
    addTearDown(session.dispose);
    await tester.pumpWidget(wrap(DeviceUsagePage(session: session)));
    await tester.pumpAndSettle();

    expect(find.byTooltip('刷新'), findsOneWidget);
  });

  testWidgets('the four status phases render as ZEmptyState with retry',
      (tester) async {
    Future<void> expectEmptyState(
        Future<Object?> Function() answer, String copy) async {
      final session = sessionWith(answer);
      addTearDown(session.dispose);
      await tester.pumpWidget(
          wrap(DeviceUsagePage(key: UniqueKey(), session: session)));
      await tester.pumpAndSettle();

      expect(find.byType(ZEmptyState), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text(copy),
          matching: find.byType(ZEmptyState),
        ),
        findsOneWidget,
      );
      expect(find.text('重试'), findsOneWidget);
    }

    await expectEmptyState(
        () async => notConfiguredPayload(), '桌面端未配置套餐数据');
    await expectEmptyState(
        () async => {'authenticated': true}, '当前账号没有可用套餐');
    await expectEmptyState(
        () async => {'authenticated': false}, '桌面端未登录');

    final failing = sessionWith(() async => throw StateError('rpc down'));
    addTearDown(failing.dispose);
    await tester
        .pumpWidget(wrap(DeviceUsagePage(key: UniqueKey(), session: failing)));
    await tester.pumpAndSettle();
    expect(find.byType(ZEmptyState), findsOneWidget);
    expect(
      find.ancestor(
        of: find.textContaining('加载失败'),
        matching: find.byType(ZEmptyState),
      ),
      findsOneWidget,
    );
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets(
      'full data snapshot lays out at 360x800 in zh/en at 1.0/1.5 scale',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final locale in ['zh', 'en']) {
      for (final scale in [1.0, 1.5]) {
        final session =
            appSession(appUsageAnswer: () async => appUsagePayload());
        addTearDown(session.dispose);
        await tester.pumpWidget(wrap(
          DeviceUsagePage(key: UniqueKey(), session: session),
          locale: locale,
          textScale: scale,
        ));
        await tester.pumpAndSettle();

        expect(
          find.text(locale == 'zh' ? '剩余额度' : 'Remaining quota'),
          findsOneWidget,
        );
        expect(find.byType(Card), findsWidgets);
        expect(tester.takeException(), isNull,
            reason: '$locale at ${scale}x must not overflow');
      }
    }
  });
}
