// S1 桌面设置读写面 widget 测试（task 11-06-product-scope-decisions）。
//
// setting 通道 `get`/`update` 的三项最小面一起锁：
//   ① 渲染：zcodeInteractionBehavior=guide 单选选中 / 自动归档开 + 14 天 chip
//      选中 / 显示思考过程=off（mock get 显式返回三字段）。
//   ② 写：切控件 → `setting.update` 收到 `[{<key>: <value>}]` 单字段补丁
//      （逐项抽验三项）。
//   ③ 失败：update 抛错 → SnackBar 出现（deskSet.saveFailed）。
//
// 三张组卡（task 11-23-ui-subpage-composition 第二波 B 段）：交互行为（带
// 标签，两行 Radio 各自提示）、自动归档（开关行 + 开启时保留期控件行）、
// 推理显示（开关行）。`find.widgetWithText(Card, …)` 在 ZSettingsGroup 的
// 组卡下仍然成立。
//
// 反自证：删掉 `_showReasoningCard`（第三张组卡）→ 渲染/写/失败三处断言全红。

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/ui/desktop_settings_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import '../helpers/fake_device_session.dart';
import 'bundled_fonts.dart';

/// Desktop answer for `setting.get` — the three mobile-meaningful keys.
Map<String, dynamic> _settingsPayload() => {
      'zcodeInteractionBehavior': 'guide',
      'taskAutoArchiveEnabled': true,
      'taskAutoArchiveOlderThanDays': 14,
      'messageStreamShowReasoning': false,
    };

Widget _wrap(Widget child, {String locale = 'zh-CN', double textScale = 1.0}) =>
    MaterialApp(
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => CardTheme(
        // The app's builder does the same (main.dart): cards carry no
        // default margin, so the page geometry matches production.
        data: zCardTheme(Theme.of(context).brightness),
        child: MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: UiSettingsProvider(
            settings: UiSettings()..locale = locale,
            child: child!,
          ),
        ),
      ),
      home: child,
    );

RemoteConnectionParams _params() => RemoteConnectionParams.parse(
      'https://zcode.zai/remote/v4?sid=s&hash=h&t=123&mid=m&name=test',
    )!;

/// Fake session whose `setting` channel answers [get] and records every
/// `update` patch. [failUpdates] flips the update path to the production
/// rejection shape so the page's SnackBar branch runs.
FakeDeviceSession _session(
  Map<String, dynamic> get, {
  bool failUpdates = false,
}) {
  final session = FakeDeviceSession(
    deviceId: 'd1',
    params: _params(),
    channelHandler: (channel, method, args) async {
      if (channel != Channels.setting) {
        throw StateError('unexpected channel $channel.$method');
      }
      if (method == 'get') return get;
      if (method == 'update') {
        if (failUpdates) throw ChannelRpcError('probe failure: update', null);
        return null;
      }
      throw StateError('unexpected $channel.$method');
    },
  );
  addTearDown(session.dispose);
  return session;
}

/// Fake session whose first `setting.get` throws and whose later calls answer
/// [get] — the retry path's flaky-first-load shape.
FakeDeviceSession _flakyGetSession(Map<String, dynamic> get) {
  var gets = 0;
  final session = FakeDeviceSession(
    deviceId: 'd1',
    params: _params(),
    channelHandler: (channel, method, args) async {
      if (channel != Channels.setting) {
        throw StateError('unexpected channel $channel.$method');
      }
      if (method == 'get') {
        gets++;
        if (gets == 1) throw ChannelRpcError('probe failure: get', null);
        return get;
      }
      throw StateError('unexpected $channel.$method');
    },
  );
  addTearDown(session.dispose);
  return session;
}

/// The `update` payloads the page sent, in order (args[0] is the patch map).
List<Map<String, dynamic>> _updatesOf(FakeDeviceSession session) => [
      for (final (channel, method, args) in session.channelCalls)
        if (channel == Channels.setting && method == 'update')
          (args.first as Map).cast<String, dynamic>(),
    ];

Future<FakeDeviceSession> _pump(
  WidgetTester tester, {
  Map<String, dynamic>? get,
  bool failUpdates = false,
  String locale = 'zh-CN',
  double textScale = 1.0,
  Size size = const Size(420, 1200),
}) async {
  // Tall surface: three cards plus the archive chips column.
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final session = _session(get ?? _settingsPayload(), failUpdates: failUpdates);
  await tester.pumpWidget(
    _wrap(DesktopSettingsPage(session: session),
        locale: locale, textScale: textScale),
  );
  await tester.pumpAndSettle();
  return session;
}

Finder _reasoningSwitch([String title = '显示思考过程']) => find.descendant(
      of: find.widgetWithText(Card, title),
      matching: find.byType(Switch),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(loadBundledFonts);

  group('S1 desktop settings rendering', () {
    testWidgets('get payload drives all three cards', (tester) async {
      await _pump(tester);

      // ① 交互行为：guide 选中（RadioGroup 的 groupValue 是渲染真值）。
      final group = tester.widget<RadioGroup<String>>(
        find.byType(RadioGroup<String>),
      );
      expect(group.groupValue, 'guide');
      expect(find.text('引导'), findsOneWidget);

      // ② 自动归档：开关 on + 14 天 chip 选中。
      final archiveSwitch = tester.widget<Switch>(find.descendant(
        of: find.widgetWithText(Card, '自动归档旧任务'),
        matching: find.byType(Switch),
      ));
      expect(archiveSwitch.value, isTrue);
      expect(
        tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '14 天')).selected,
        isTrue,
      );

      // ③ 显示思考过程：wire false → 开关 off。
      expect(tester.widget<Switch>(_reasoningSwitch()).value, isFalse);
      expect(find.text('在消息流中显示模型的推理过程'), findsOneWidget);
    });

    testWidgets('missing reasoning key renders on (desktop default true)',
        (tester) async {
      await _pump(tester, get: {'zcodeInteractionBehavior': 'queue'});

      expect(tester.widget<Switch>(_reasoningSwitch()).value, isTrue,
          reason: 'schema default(true): a missing key means on');
    });

    testWidgets('en locale renders the finished copy (i18n §2.10)',
        (tester) async {
      await _pump(tester, locale: 'en-US');

      expect(find.text('Show reasoning'), findsOneWidget);
      expect(
        find.text("Show the model's reasoning in the message stream"),
        findsOneWidget,
      );
      expect(find.text('Show reasoning'), isNot(equals('deskSet.showReasoning')),
          reason: 'a missing en value would render the raw key');
    });
  });

  group('S1 desktop settings writes', () {
    testWidgets('toggling reasoning sends the single-key patch',
        (tester) async {
      final session = await _pump(tester);

      await tester.tap(_reasoningSwitch());
      await tester.pumpAndSettle();

      expect(_updatesOf(session), [
        {'messageStreamShowReasoning': true},
      ]);
      expect(
        tester.widget<Switch>(_reasoningSwitch()).value,
        isTrue,
        reason: '乐观合并：补丁落地后立即回显',
      );
    });

    testWidgets('picking guide sends the interaction patch', (tester) async {
      final session = await _pump(
        tester,
        get: {
          'zcodeInteractionBehavior': 'queue',
          'messageStreamShowReasoning': true,
        },
      );

      await tester.tap(find.text('引导'));
      await tester.pumpAndSettle();

      expect(_updatesOf(session), [
        {'zcodeInteractionBehavior': 'guide'},
      ]);
    });

    testWidgets('switching auto-archive off sends the enabled patch',
        (tester) async {
      final session = await _pump(tester);

      await tester.tap(find.descendant(
        of: find.widgetWithText(Card, '自动归档旧任务'),
        matching: find.byType(Switch),
      ));
      await tester.pumpAndSettle();

      expect(_updatesOf(session), [
        {'taskAutoArchiveEnabled': false},
      ]);
      expect(find.widgetWithText(ChoiceChip, '14 天'), findsNothing,
          reason: '关掉归档后保留期 chips 收起');
    });
  });

  group('S1 desktop settings failure path', () {
    testWidgets('failed update surfaces the save-failed SnackBar',
        (tester) async {
      final session = await _pump(tester, failUpdates: true);

      await tester.tap(_reasoningSwitch());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(_updatesOf(session), [
        {'messageStreamShowReasoning': true},
      ]);
      final snack = find.byType(SnackBar);
      expect(snack, findsOneWidget);
      final copy = (tester.widget<SnackBar>(snack).content as Text).data ?? '';
      expect(copy, contains('保存失败'));
      expect(
        tester.widget<Switch>(_reasoningSwitch()).value,
        isFalse,
        reason: '失败不落投影：开关回落到 get 的旧值',
      );
    });
  });

  group('第二波 B 段：组卡形态', () {
    testWidgets('refresh action carries the common.refresh tooltip',
        (tester) async {
      await _pump(tester);

      expect(find.byTooltip('刷新'), findsOneWidget);
    });

    testWidgets('interaction group renders two radio rows with own hints',
        (tester) async {
      await _pump(tester);

      expect(find.byType(ZSettingsRadioRow<String>), findsNWidgets(2));
      expect(find.text('排队'), findsOneWidget);
      expect(find.text('引导'), findsOneWidget);
      expect(find.text('自动排队，当前回合结束后依次发送'), findsOneWidget);
      expect(find.text('引导当前任务转向新目标'), findsOneWidget);
      expect(find.text('任务运行中发送后续消息的默认行为'), findsNothing,
          reason: '组级共享提示不再渲染');
    });

    testWidgets('failed load shows the full-page error and retry recovers',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final session = _flakyGetSession(_settingsPayload());
      await tester.pumpWidget(_wrap(DesktopSettingsPage(session: session)));
      await tester.pumpAndSettle();

      expect(find.textContaining('读取失败'), findsOneWidget);
      expect(find.byType(ZSettingsGroup), findsNothing);
      expect(find.text('重试'), findsOneWidget);

      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(find.textContaining('读取失败'), findsNothing);
      expect(find.byType(ZSettingsGroup), findsNWidgets(3));
      expect(
        session.channelCalls
            .where((c) => c.$1 == Channels.setting && c.$2 == 'get')
            .length,
        2,
        reason: '重试重新 get',
      );
    });

    for (final locale in const ['zh-CN', 'en-US']) {
      testWidgets('$locale renders without overflow at 360x800',
          (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        final session = _session(_settingsPayload());
        await tester.pumpWidget(
          _wrap(DesktopSettingsPage(session: session), locale: locale),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }

    // Design 6.2: 1.3 / 1.5 exceed the control row's 16px wrap threshold, so
    // the retention chips must move below the title line.
    for (final locale in const ['zh-CN', 'en-US']) {
      for (final scale in const [1.3, 1.5]) {
        testWidgets(
            '$locale at 360x800 x$scale: no overflow, retention row wraps',
            (tester) async {
          await _pump(
            tester,
            locale: locale,
            textScale: scale,
            size: const Size(360, 800),
          );

          expect(tester.takeException(), isNull,
              reason: '$locale at text scale $scale overflows');

          final title = tester
              .getRect(find.text(locale == 'zh-CN' ? '保留期' : 'Retention'));
          final chip = tester.getRect(find.byType(ChoiceChip).first);
          expect(chip.top, greaterThanOrEqualTo(title.bottom),
              reason: 'chips should wrap below the title at x$scale');
        });
      }
    }

    // C-02 / design 6.2: the retention row always wraps, so the title must
    // stay whole and every chip sit below it from phone widths through the
    // 848 content cap.
    for (final width in const [417.0, 430.0, 500.0, 848.0]) {
      for (final scale in const [1.0, 1.1]) {
        testWidgets(
            'en-US ${width.toInt()}dp x$scale: retention title whole, chips below',
            (tester) async {
          await _pump(
            tester,
            locale: 'en-US',
            textScale: scale,
            size: Size(width, 1200),
          );

          expect(tester.takeException(), isNull,
              reason: 'overflow at ${width}dp x$scale');

          final titleParagraph = tester.renderObject<RenderParagraph>(
            find.text('Retention'),
          );
          expect(titleParagraph.didExceedMaxLines, isFalse,
              reason: 'Retention ellipsized at ${width}dp x$scale');

          final title = tester.getRect(find.text('Retention'));
          expect(find.byType(ChoiceChip), findsNWidgets(4));
          for (var i = 0; i < 4; i++) {
            final chip = tester.getRect(find.byType(ChoiceChip).at(i));
            expect(chip.top, greaterThanOrEqualTo(title.bottom),
                reason: 'chip $i should sit below the title');
          }
        });
      }
    }

    // C-02 / design 4.8: each chip is its own screen-reader node; they must
    // not be absorbed by the switch row's MergeSemantics node.
    testWidgets('archive chips keep four independent semantics nodes',
        (tester) async {
      final semantics = tester.ensureSemantics();
      await _pump(tester);

      final switchNode = tester.getSemantics(find.text('自动归档旧任务'));
      final nodeIds = <int>{};
      for (final d in const [3, 7, 14, 30]) {
        final node = tester.getSemantics(
          find.widgetWithText(ChoiceChip, '$d 天'),
        );
        final data = node.getSemanticsData();
        expect(node.isMergedIntoParent, isFalse, reason: 'chip $d merged');
        expect(data.hasAction(SemanticsAction.tap), isTrue,
            reason: 'chip $d has no tap action');
        expect(
          data.flagsCollection.isSelected,
          d == 14 ? Tristate.isTrue : Tristate.isFalse,
          reason: 'chip $d selected state',
        );
        nodeIds.add(node.id);
      }
      expect(nodeIds.length, 4);
      expect(nodeIds.contains(switchNode.id), isFalse,
          reason: 'a chip was merged into the switch row node');
      semantics.dispose();
    });
  });
}
