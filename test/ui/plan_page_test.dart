import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:zgo/plan/plan_account.dart';
import 'package:zgo/plan/plan_api.dart';
import 'package:zgo/plan/plan_local_memo.dart';
import 'package:zgo/ui/plan_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import 'bundled_fonts.dart';

class _Store implements PlanTokenStore {
  @override
  Future<String?> readToken() async => 'stored-token';

  @override
  Future<void> writeToken(String token) async {}

  @override
  Future<void> clearToken() async {}

  @override
  Future<String> deviceMid() async => 'mid-test';
}

class _Memo implements PlanLocalMemo {
  _Memo(this.expiry);

  DateTime? expiry;

  @override
  Future<DateTime?> readPlanExpiry() async => expiry;

  @override
  Future<void> writePlanExpiry(DateTime d) async {
    expiry = d;
  }

  @override
  Future<void> clearPlanExpiry() async {
    expiry = null;
  }
}

/// Wire epochs are seconds.
int _secs(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

Map<String, Object?> _planRow({
  String status = 'active',
  DateTime? effectiveAt,
  DateTime? endsAt,
  int grantUnits = 300000000,
}) =>
    {
      'plan_id': 'weekend-build',
      'name': 'Weekend Build',
      'status': status,
      if (endsAt != null) 'ends_at': _secs(endsAt),
      'entitlements': [
        {
          'entitlement_id': 'ent-1',
          'show_name': 'GLM-5.3-Flash',
          'grant_units': grantUnits,
          'capabilities': ['model:glm-5.3-flash'],
          if (effectiveAt != null) 'effective_at': _secs(effectiveAt),
        },
      ],
    };

Map<String, Object?> _data({
  List<Object?> plans = const [],
  List<Object?> balances = const [],
}) =>
    {
      'plans': plans,
      'balances': balances,
    };

/// Pre-loads the controller so the page renders a settled snapshot (no
/// spinner left for `pumpAndSettle` to chase).
Future<PlanController> _loaded(
  Map<String, Object?> data, {
  DateTime? memoExpiry,
}) async {
  final controller = PlanController(
    store: _Store(),
    api: PlanApi(
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({'code': 0, 'msg': '', 'data': data}),
          200,
          headers: {'content-type': 'application/json'},
        ),
      ),
    ),
    memo: _Memo(memoExpiry),
  );
  await controller.ensureLoaded();
  addTearDown(controller.dispose);
  return controller;
}

/// Pre-loads a controller whose API answers from [respond]; the caller can
/// flip the answer between calls to model a cached refresh failure or a
/// retry that recovers.
Future<PlanController> _controllerWith(
  Future<http.Response> Function() respond, {
  DateTime? memoExpiry,
}) async {
  final controller = PlanController(
    store: _Store(),
    api: PlanApi(client: MockClient((_) => respond())),
    memo: _Memo(memoExpiry),
  );
  await controller.ensureLoaded();
  addTearDown(controller.dispose);
  return controller;
}

http.Response _ok(Map<String, Object?> data) => http.Response(
      jsonEncode({'code': 0, 'msg': '', 'data': data}),
      200,
      headers: {'content-type': 'application/json'},
    );

http.Response _fail() => http.Response('boom', 500);

Future<void> _pump(
  WidgetTester tester,
  PlanController controller, {
  Size size = const Size(800, 1200),
  double textScale = 1.0,
  String locale = 'zh',
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: buildDarkTheme(),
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
    home: PlanPage(controller: controller),
  ));
  await tester.pumpAndSettle();
}

String _date(DateTime t) => t.toLocal().toString().substring(0, 10);

String _dateTime(DateTime t) => t.toLocal().toString().substring(0, 16);

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
      'active plan + empty balances + future effective_at: active card with '
      'the pending activation note', (tester) async {
    final effectiveAt = DateTime.now().add(const Duration(hours: 3));
    final endsAt = DateTime.now().add(const Duration(days: 20));
    final controller = await _loaded(_data(plans: [
      _planRow(effectiveAt: effectiveAt, endsAt: endsAt),
    ]));

    await _pump(tester, controller);

    expect(find.text('Weekend Build'), findsOneWidget);
    expect(find.text('GLM-5.3-Flash'), findsOneWidget);
    expect(find.text('授予 300,000,000'), findsOneWidget);
    expect(find.text('将于 ${_dateTime(effectiveAt)} 生效'), findsOneWidget);
    expect(find.text('到期 ${_date(endsAt)}'), findsOneWidget);
    expect(find.text('暂无套餐数据'), findsNothing);
    expect(find.textContaining('套餐已于'), findsNothing);
    // No bar: neither state has used/remaining facts to draw.
    expect(find.byType(FractionallySizedBox), findsNothing);
  });

  testWidgets(
      'active plan + empty balances + past effective_at: the quota-missing '
      'note instead of the empty state', (tester) async {
    final effectiveAt = DateTime.now().subtract(const Duration(hours: 1));
    final controller = await _loaded(_data(plans: [
      _planRow(effectiveAt: effectiveAt),
    ]));

    await _pump(tester, controller);

    expect(find.text('余量暂未生成，下拉刷新后显示'), findsOneWidget);
    expect(find.textContaining('将于'), findsNothing);
    expect(find.text('暂无套餐数据'), findsNothing);
    expect(find.text('授予 300,000,000'), findsOneWidget);
    expect(find.byType(FractionallySizedBox), findsNothing);
  });

  testWidgets(
      'active plan + empty balances + past memo: the active card outranks '
      'the memo-derived expired copy', (tester) async {
    final memo = DateTime.now().subtract(const Duration(days: 2));
    final effectiveAt = DateTime.now().subtract(const Duration(hours: 1));
    final controller = await _loaded(
      _data(plans: [_planRow(effectiveAt: effectiveAt)]),
      memoExpiry: memo,
    );
    // The controller still classifies the empty snapshot (semantics
    // unchanged); the page's branch order is what suppresses the copy.
    expect(controller.expiredOn, isNotNull);

    await _pump(tester, controller);

    expect(find.text('Weekend Build'), findsOneWidget);
    expect(find.text('余量暂未生成，下拉刷新后显示'), findsOneWidget);
    expect(find.textContaining('套餐已于'), findsNothing);
    expect(find.text('暂无套餐数据'), findsNothing);
  });

  testWidgets(
      'no active plan + empty balances: the plain empty state is unchanged',
      (tester) async {
    final controller = await _loaded(_data(plans: [
      _planRow(status: 'expired'),
    ]));

    await _pump(tester, controller);

    expect(find.text('暂无套餐数据'), findsOneWidget);
    expect(find.text('Weekend Build'), findsNothing);
    expect(find.textContaining('余量暂未生成'), findsNothing);
  });

  testWidgets(
      'non-active plan + empty balances + past memo: the expired copy is '
      'unchanged', (tester) async {
    final memo = DateTime.now().subtract(const Duration(days: 2));
    final controller = await _loaded(
      _data(plans: [_planRow(status: 'expired')]),
      memoExpiry: memo,
    );

    await _pump(tester, controller);

    expect(find.text('套餐已于 ${_date(memo)} 过期'), findsOneWidget);
    expect(find.text('暂无套餐数据'), findsNothing);
    expect(find.text('Weekend Build'), findsNothing);
  });

  testWidgets(
      'bucket snapshots keep the bucket card and never render plan cards',
      (tester) async {
    final expires = DateTime.now().add(const Duration(days: 10));
    final controller = await _loaded({
      'plans': [
        _planRow(effectiveAt: DateTime.now().subtract(const Duration(hours: 1))),
      ],
      'balances': [
        {
          'entitlement_id': 'ent-1',
          'show_name': 'GLM-5.3-Flash',
          'capabilities': ['model:glm-5.3-flash'],
          'total_units': 300000000,
          'used_units': 85095369,
          'remaining_units': 214904631,
          'expires_at': _secs(expires),
        },
      ],
    });

    await _pump(tester, controller);

    expect(find.text('GLM-5.3-Flash'), findsOneWidget);
    expect(find.text('剩余'), findsOneWidget);
    expect(find.text('214,904,631'), findsOneWidget);
    expect(find.text('85,095,369'), findsOneWidget);
    expect(find.text('300,000,000'), findsOneWidget);
    expect(find.text('到期 ${_date(expires)}'), findsOneWidget);
    expect(find.byType(FractionallySizedBox), findsOneWidget);
    // Plan cards exist only as the empty-bucket fallback.
    expect(find.text('Weekend Build'), findsNothing);
    expect(find.textContaining('余量暂未生成'), findsNothing);
  });

  // Third wave A: account card, top-level 16 gap, cached failure bar and
  // no-snapshot error, plus the 360x800 / text-scale matrix.
  testWidgets(
      '第三波 A 段: signed-in account card keeps the caption label and '
      'bodyStrong value with the sign-out button', (tester) async {
    final controller = await _loaded(_data());

    await _pump(tester, controller);

    expect(find.byType(ZSettingsCard), findsOneWidget);
    expect(find.text('退出登录'), findsOneWidget);
    final texts = tester
        .widgetList<Text>(find.descendant(
          of: find.byType(ZSettingsCard),
          matching: find.byType(Text),
        ))
        .toList();
    expect(texts.any((t) => t.style?.fontSize == 11), isTrue,
        reason: 'caption label keeps the 11sp tier');
    expect(
        texts.any((t) =>
            t.style?.fontSize == 15 && t.style?.fontWeight == FontWeight.w600),
        isTrue,
        reason: 'account value keeps the 15sp w600 tier');
  });

  testWidgets('第三波 A 段: adjacent top-level cards sit 16dp apart',
      (tester) async {
    final expires = DateTime.now().add(const Duration(days: 10));
    Map<String, Object?> bucket(int id, int remaining) => {
          'entitlement_id': 'ent-$id',
          'show_name': 'GLM-5.3-Flash',
          'capabilities': ['model:glm-5.3-flash'],
          'total_units': 300000000,
          'used_units': 300000000 - remaining,
          'remaining_units': remaining,
          'expires_at': _secs(expires),
        };
    final controller = await _loaded(_data(balances: [
      bucket(1, 214904631),
      bucket(2, 120000000),
    ]));

    await _pump(tester, controller);

    final cards = find.byType(Card);
    expect(cards, findsNWidgets(3), reason: 'account card + two buckets');
    for (var i = 0; i < 2; i++) {
      final gap = tester.getTopLeft(cards.at(i + 1)).dy -
          tester.getBottomLeft(cards.at(i)).dy;
      expect(gap, closeTo(16, 0.01),
          reason: 'top-level cards must keep the 16dp card gap');
    }
  });

  testWidgets(
      '第三波 A 段: cached refresh failure keeps balances, adds the stale '
      'bar and no retry button', (tester) async {
    final expires = DateTime.now().add(const Duration(days: 10));
    var fail = false;
    final controller = await _controllerWith(() async {
      if (fail) return _fail();
      return _ok(_data(balances: [
        {
          'entitlement_id': 'ent-1',
          'show_name': 'GLM-5.3-Flash',
          'capabilities': ['model:glm-5.3-flash'],
          'total_units': 300000000,
          'used_units': 85095369,
          'remaining_units': 214904631,
          'expires_at': _secs(expires),
        },
      ]));
    });
    fail = true;
    await controller.refresh();
    expect(controller.error, isNotNull);

    await _pump(tester, controller);

    expect(find.text('214,904,631'), findsOneWidget);
    expect(find.textContaining('刷新失败'), findsOneWidget);
    expect(find.textContaining('数据时间'), findsOneWidget);
    expect(find.text('重试'), findsNothing,
        reason: 'pull-to-refresh is the retry entry; the bar adds no button');
    expect(find.text('暂无套餐数据'), findsNothing);
  });

  testWidgets(
      '第三波 A 段: no snapshot failure is a full-page error and retry '
      'recovers', (tester) async {
    var calls = 0;
    var fail = true;
    final controller = await _controllerWith(() async {
      calls++;
      return fail ? _fail() : _ok(_data(plans: [_planRow()]));
    });
    expect(calls, 1, reason: 'ensureLoaded performed the failing first fetch');
    fail = false;

    await _pump(tester, controller);

    expect(find.textContaining('刷新失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('Weekend Build'), findsNothing);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(calls, 2);
    expect(find.text('Weekend Build'), findsOneWidget);
    expect(find.textContaining('刷新失败'), findsNothing);
  });

  // Third wave A: the page's three-state rules — epoch 0 is the only "no
  // data yet" state, so with a snapshot an in-flight refresh keeps the
  // content, and a cold failure keeps the account card (design 4.10).
  testWidgets('in-flight refresh keeps the cached balances', (tester) async {
    final expires = DateTime.now().add(const Duration(days: 10));
    final gate = Completer<http.Response>();
    var calls = 0;
    final controller = await _controllerWith(() {
      calls++;
      if (calls == 1) {
        return Future.value(_ok(_data(balances: [
          {
            'entitlement_id': 'ent-1',
            'show_name': 'GLM-5.3-Flash',
            'capabilities': ['model:glm-5.3-flash'],
            'total_units': 300000000,
            'used_units': 85095369,
            'remaining_units': 214904631,
            'expires_at': _secs(expires),
          },
        ])));
      }
      return gate.future;
    });
    await _pump(tester, controller);

    final inflight = controller.refresh();
    await tester.pump();

    expect(find.text('214,904,631'), findsOneWidget,
        reason: 'a snapshot must survive an in-flight refresh');
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'the loading branch requires no snapshot');

    gate.complete(_fail());
    await inflight;
    await tester.pumpAndSettle();
    expect(find.textContaining('数据时间'), findsOneWidget);
  });

  testWidgets(
      'in-flight refresh over an empty fetched snapshot keeps the empty copy',
      (tester) async {
    final gate = Completer<http.Response>();
    var calls = 0;
    final controller = await _controllerWith(() {
      calls++;
      if (calls == 1) return Future.value(_ok(_data()));
      return gate.future;
    });
    await _pump(tester, controller);
    expect(find.text('暂无套餐数据'), findsOneWidget);

    final inflight = controller.refresh();
    await tester.pump();

    expect(find.text('暂无套餐数据'), findsOneWidget,
        reason: 'a fetched epoch is a real snapshot even with empty data');
    expect(find.byType(CircularProgressIndicator), findsNothing);

    gate.complete(_ok(_data()));
    await inflight;
    await tester.pumpAndSettle();
  });

  testWidgets('no-snapshot error keeps the account card and sign-out',
      (tester) async {
    final controller = await _controllerWith(() async => _fail());
    await _pump(tester, controller);

    expect(find.textContaining('刷新失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('退出登录'), findsOneWidget,
        reason: 'offline must not hide the sign-out entry');
  });

  testWidgets('第三波 A 段: zh-CN 360x800 has no overflow', (tester) async {
    final expires = DateTime.now().add(const Duration(days: 10));
    final controller = await _loaded(_data(balances: [
      {
        'entitlement_id': 'ent-1',
        'show_name': 'GLM-5.3-Flash',
        'capabilities': ['model:glm-5.3-flash'],
        'total_units': 300000000,
        'used_units': 85095369,
        'remaining_units': 214904631,
        'expires_at': _secs(expires),
      },
    ]));

    await _pump(tester, controller, size: const Size(360, 800));

    expect(tester.takeException(), isNull);
    expect(find.text('214,904,631'), findsOneWidget);
  });

  for (final scale in [1.3, 1.5]) {
    testWidgets('第三波 A 段: zh-CN 360x800 x$scale has no overflow',
        (tester) async {
      final expires = DateTime.now().add(const Duration(days: 10));
      final controller = await _loaded(_data(balances: [
        {
          'entitlement_id': 'ent-1',
          'show_name': 'GLM-5.3-Flash',
          'capabilities': ['model:glm-5.3-flash'],
          'total_units': 300000000,
          'used_units': 85095369,
          'remaining_units': 214904631,
          'expires_at': _secs(expires),
        },
      ]));

      await _pump(tester, controller,
          size: const Size(360, 800), textScale: scale);

      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('第三波 A 段: en-US 360x800 x1.5 has no overflow',
      (tester) async {
    final expires = DateTime.now().add(const Duration(days: 10));
    final controller = await _loaded(_data(balances: [
      {
        'entitlement_id': 'ent-1',
        'show_name': 'GLM-5.3-Flash',
        'capabilities': ['model:glm-5.3-flash'],
        'total_units': 300000000,
        'used_units': 85095369,
        'remaining_units': 214904631,
        'expires_at': _secs(expires),
      },
    ]));

    await _pump(tester, controller,
        size: const Size(360, 800), textScale: 1.5, locale: 'en');

    expect(tester.takeException(), isNull);
  });
}
