// 行为与工具子页 widget 测试（task 11-24-alignment-settings-behavior）。
//
// 锁定 design §2 / §5：
//   ① 10 个可写键 + 回复语言只读行固定渲染；缺失 / null / 空串按 schema
//      默认值渲染（布尔与枚举空串按默认值；动态工作流空串三档都不选中）。
//   ② 10 个键逐一写入 `setting.update` 单键补丁，载荷类型与枚举值逐一断言。
//   ③ 回复语言行不产生写请求。
//   ④ 写失败 → SnackBar + 控件回弹；加载失败重试；断连 → ZEmptyState。
//   ⑤ en-US 成品串；360dp 与 textScale 无溢出。
//
// 反自证：删掉任一 `_update` 调用或把枚举值写错 → 对应载荷断言红。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/ui/settings_behavior_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

import '../helpers/fake_device_session.dart';
import 'bundled_fonts.dart';

Widget _wrap(Widget child, {String locale = 'zh-CN', double textScale = 1.0}) =>
    MaterialApp(
      theme: buildLightTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => CardTheme(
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
/// `update` patch; [failUpdates] flips the update path to the production
/// rejection shape so the SnackBar / rollback branch runs.
FakeDeviceSession _session(
  Map<String, dynamic> get, {
  bool failUpdates = false,
  bool failFirstGet = false,
}) {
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
        if (failFirstGet && gets == 1) {
          throw ChannelRpcError('probe failure: get', null);
        }
        return get;
      }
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

List<Map<String, dynamic>> _updatesOf(FakeDeviceSession session) => [
      for (final (channel, method, args) in session.channelCalls)
        if (channel == Channels.setting && method == 'update')
          (args.first as Map).cast<String, dynamic>(),
    ];

Future<FakeDeviceSession> _pump(
  WidgetTester tester, {
  Map<String, dynamic>? get,
  bool failUpdates = false,
  bool failFirstGet = false,
  String locale = 'zh-CN',
  double textScale = 1.0,
  Size size = const Size(420, 3000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final session = _session(
    get ?? const {},
    failUpdates: failUpdates,
    failFirstGet: failFirstGet,
  );
  await tester.pumpWidget(
    _wrap(SettingsBehaviorPage(session: session),
        locale: locale, textScale: textScale),
  );
  await tester.pumpAndSettle();
  return session;
}

Switch _switchOf(WidgetTester tester, String title) =>
    tester.widget<Switch>(find.descendant(
      of: find.widgetWithText(ZSettingsSwitchRow, title),
      matching: find.byType(Switch),
    ));

Future<void> _tapSwitch(WidgetTester tester, String title) async {
  await tester.tap(find.text(title));
  await tester.pumpAndSettle();
}

String? _radioValue(WidgetTester tester, int index) =>
    tester.widget<RadioGroup<String>>(
      find.byType(RadioGroup<String>).at(index),
    ).groupValue;

/// Option label scoped to its group (two groups share the「关闭」copy).
Finder _option(String group, String label) => find.descendant(
      of: find.widgetWithText(ZSettingsGroup, group),
      matching: find.text(label),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(loadBundledFonts);

  group('defaults', () {
    const emptyPayload = <String, dynamic>{
      'toolSearchMode': '',
      'nativeSearchEnhancementsEnabled': '',
      'totalTokensReminderEnabled': '',
      'agentAlwaysBackgroundEnabled': '',
      'askUserQuestionAutoResolutionEnabled': '',
      'messageStreamShowReasoning': '',
      'messageStreamShowTodos': '',
      'zcodeInteractionBehavior': '',
      'modelIoFullRetentionEnabled': '',
      'dynamicWorkflowMode': '',
      'replyLanguage': '',
    };
    const nullPayload = <String, dynamic>{
      'toolSearchMode': null,
      'nativeSearchEnhancementsEnabled': null,
      'totalTokensReminderEnabled': null,
      'agentAlwaysBackgroundEnabled': null,
      'askUserQuestionAutoResolutionEnabled': null,
      'messageStreamShowReasoning': null,
      'messageStreamShowTodos': null,
      'zcodeInteractionBehavior': null,
      'modelIoFullRetentionEnabled': null,
      'dynamicWorkflowMode': null,
      'replyLanguage': null,
    };

    void expectDefaults(WidgetTester tester, String reason) {
      // Tool search defaults to off; interaction to queue; the dynamic
      // workflow has no default, so none of its three modes is selected.
      expect(_radioValue(tester, 0), 'off', reason: '$reason: toolSearchMode');
      expect(_radioValue(tester, 1), isNull,
          reason: '$reason: dynamicWorkflowMode has no default');
      expect(_radioValue(tester, 2), 'queue',
          reason: '$reason: zcodeInteractionBehavior');

      expect(_switchOf(tester, '增强 Find 和 Grep').value, isTrue,
          reason: '$reason: nativeSearchEnhancementsEnabled');
      expect(_switchOf(tester, 'Token 预算提醒').value, isFalse,
          reason: '$reason: totalTokensReminderEnabled');
      expect(_switchOf(tester, '子智能体总在后台运行').value, isTrue,
          reason: '$reason: agentAlwaysBackgroundEnabled');
      expect(_switchOf(tester, '提问自动继续').value, isTrue,
          reason: '$reason: askUserQuestionAutoResolutionEnabled');
      expect(_switchOf(tester, '完整保留模型 I/O').value, isFalse,
          reason: '$reason: modelIoFullRetentionEnabled');
      expect(_switchOf(tester, '显示思考过程').value, isTrue,
          reason: '$reason: messageStreamShowReasoning');
      expect(_switchOf(tester, '显示待办').value, isFalse,
          reason: '$reason: messageStreamShowTodos');
    }

    testWidgets('missing get payload renders schema defaults',
        (tester) async {
      await _pump(tester, get: const {});

      expectDefaults(tester, 'missing');
      expect(find.byType(ZSettingsSwitchRow), findsNWidgets(7));
      expect(find.byType(ZSettingsRadioRow<String>), findsNWidgets(8));
      expect(find.text('回复语言'), findsOneWidget);
      expect(
        find.text('回复语言仅支持在本地桌面端设置，请前往本地桌面端的「行为与工具」设置。'),
        findsOneWidget,
      );
    });

    testWidgets('empty-string values render schema defaults', (tester) async {
      await _pump(tester, get: emptyPayload);

      expectDefaults(tester, 'empty string');
    });

    testWidgets('null values render schema defaults', (tester) async {
      await _pump(tester, get: nullPayload);

      expectDefaults(tester, 'null');
    });

    testWidgets('wire values drive both radio selections and switches',
        (tester) async {
      await _pump(tester, get: {
        'toolSearchMode': 'local',
        'dynamicWorkflowMode': 'onDemand',
        'zcodeInteractionBehavior': 'guide',
        'nativeSearchEnhancementsEnabled': false,
        'totalTokensReminderEnabled': true,
        'agentAlwaysBackgroundEnabled': false,
        'askUserQuestionAutoResolutionEnabled': false,
        'modelIoFullRetentionEnabled': true,
        'messageStreamShowReasoning': false,
        'messageStreamShowTodos': true,
      });

      expect(_radioValue(tester, 0), 'local');
      expect(_radioValue(tester, 1), 'onDemand');
      expect(_radioValue(tester, 2), 'guide');
      expect(_switchOf(tester, '增强 Find 和 Grep').value, isFalse);
      expect(_switchOf(tester, 'Token 预算提醒').value, isTrue);
      expect(_switchOf(tester, '子智能体总在后台运行').value, isFalse);
      expect(_switchOf(tester, '提问自动继续').value, isFalse);
      expect(_switchOf(tester, '完整保留模型 I/O').value, isTrue);
      expect(_switchOf(tester, '显示思考过程').value, isFalse);
      expect(_switchOf(tester, '显示待办').value, isTrue);
    });
  });

  group('writes', () {
    testWidgets('tool search sends all three enum values', (tester) async {
      final session = await _pump(tester);

      await tester.tap(_option('搜索与提醒', '自动'));
      await tester.pumpAndSettle();
      await tester.tap(_option('搜索与提醒', '本地'));
      await tester.pumpAndSettle();
      await tester.tap(_option('搜索与提醒', '关闭'));
      await tester.pumpAndSettle();

      expect(_updatesOf(session), [
        {'toolSearchMode': 'auto'},
        {'toolSearchMode': 'local'},
        {'toolSearchMode': 'off'},
      ]);
      expect(_radioValue(tester, 0), 'off');
    });

    testWidgets('dynamic workflow sends all three enum values',
        (tester) async {
      final session = await _pump(tester);

      await tester.tap(_option('子智能体与工作流', '通过命令启用'));
      await tester.pumpAndSettle();
      await tester.tap(_option('子智能体与工作流', '始终开启'));
      await tester.pumpAndSettle();
      await tester.tap(_option('子智能体与工作流', '关闭'));
      await tester.pumpAndSettle();

      expect(_updatesOf(session), [
        {'dynamicWorkflowMode': 'onDemand'},
        {'dynamicWorkflowMode': 'alwaysOn'},
        {'dynamicWorkflowMode': 'disabled'},
      ]);
    });

    testWidgets('interaction behavior sends both enum values',
        (tester) async {
      final session = await _pump(tester);

      await tester.tap(find.text('引导'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('排队'));
      await tester.pumpAndSettle();

      expect(_updatesOf(session), [
        {'zcodeInteractionBehavior': 'guide'},
        {'zcodeInteractionBehavior': 'queue'},
      ]);
    });

    testWidgets('each boolean switch sends its own single-key patch',
        (tester) async {
      final session = await _pump(tester);

      await _tapSwitch(tester, '增强 Find 和 Grep');
      await _tapSwitch(tester, 'Token 预算提醒');
      await _tapSwitch(tester, '子智能体总在后台运行');
      await _tapSwitch(tester, '提问自动继续');
      await _tapSwitch(tester, '完整保留模型 I/O');
      await _tapSwitch(tester, '显示思考过程');
      await _tapSwitch(tester, '显示待办');

      expect(_updatesOf(session), [
        {'nativeSearchEnhancementsEnabled': false},
        {'totalTokensReminderEnabled': true},
        {'agentAlwaysBackgroundEnabled': false},
        {'askUserQuestionAutoResolutionEnabled': false},
        {'modelIoFullRetentionEnabled': true},
        {'messageStreamShowReasoning': false},
        {'messageStreamShowTodos': true},
      ]);
      expect(_switchOf(tester, '显示待办').value, isTrue,
          reason: '补丁落地后立即回显');
    });

    testWidgets('reply language row never writes', (tester) async {
      final session = await _pump(tester);

      await tester.tap(find.text('回复语言'));
      await tester.pumpAndSettle();

      expect(_updatesOf(session), isEmpty);
      expect(_radioValue(tester, 0), 'off');
      expect(_radioValue(tester, 2), 'queue');
    });
  });

  group('failure paths', () {
    testWidgets('rejected update keeps the old value and shows the SnackBar',
        (tester) async {
      final session = await _pump(tester, failUpdates: true);

      await _tapSwitch(tester, '显示待办');

      expect(_updatesOf(session), [
        {'messageStreamShowTodos': true},
      ]);
      final snack = find.byType(SnackBar);
      expect(snack, findsOneWidget);
      final copy = (tester.widget<SnackBar>(snack).content as Text).data ?? '';
      expect(copy, contains('保存失败'));
      expect(_switchOf(tester, '显示待办').value, isFalse,
          reason: '失败不落投影：开关回落到 get 的旧值');
    });

    testWidgets('failed load renders the empty state and retry recovers',
        (tester) async {
      final session = await _pump(tester, failFirstGet: true);

      expect(find.textContaining('读取失败'), findsOneWidget);
      expect(find.byType(ZSettingsGroup), findsNothing);
      expect(find.text('重试'), findsOneWidget);

      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(find.textContaining('读取失败'), findsNothing);
      expect(find.byType(ZSettingsGroup), findsNWidgets(4));
      expect(
        session.channelCalls
            .where((c) => c.$1 == Channels.setting && c.$2 == 'get')
            .length,
        2,
        reason: '重试重新 get',
      );
    });

    testWidgets('disconnected session renders the empty state without reads',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final session = _session(const {})..status = DeviceStatus.disconnected;
      await tester.pumpWidget(
        _wrap(SettingsBehaviorPage(session: session)),
      );
      await tester.pumpAndSettle();

      expect(find.text('未连接桌面'), findsOneWidget);
      expect(find.text('连接桌面后可在这里查看和修改设置'), findsOneWidget);
      expect(find.byType(ZSettingsGroup), findsNothing);
      expect(session.channelCalls, isEmpty,
          reason: '断连不发起 setting.get');
    });

    testWidgets('reconnect after opening disconnected loads exactly once',
        (tester) async {
      tester.view.physicalSize = const Size(420, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final session = _session(const {})..status = DeviceStatus.disconnected;
      await tester.pumpWidget(
        _wrap(SettingsBehaviorPage(session: session)),
      );
      await tester.pumpAndSettle();

      expect(find.text('未连接桌面'), findsOneWidget);
      expect(session.channelCalls, isEmpty);

      session.status = DeviceStatus.connected;
      await session.openWorkspace({'workspacePath': '/w'});
      await tester.pumpAndSettle();

      expect(find.byType(ZSettingsGroup), findsNWidgets(4));
      expect(
        session.channelCalls
            .where((c) => c.$1 == Channels.setting && c.$2 == 'get')
            .length,
        1,
        reason: '重连后自动加载一次',
      );

      await session.openWorkspace({'workspacePath': '/w2'});
      await tester.pumpAndSettle();
      expect(
        session.channelCalls
            .where((c) => c.$1 == Channels.setting && c.$2 == 'get')
            .length,
        1,
        reason: '已有数据时不重复请求',
      );
    });
  });

  group('i18n and layout', () {
    testWidgets('en locale renders the finished copy (i18n §2.10)',
        (tester) async {
      await _pump(tester, locale: 'en-US');

      expect(find.text('Search and reminders'), findsOneWidget);
      expect(find.text('Tool search'), findsOneWidget);
      expect(find.text('Off'), findsNWidgets(2),
          reason: 'tool search option + dynamic workflow option');
      expect(find.text('Reply language'), findsOneWidget);
      expect(find.text('deskSet.toolSearch'), findsNothing,
          reason: 'a missing en value would render the raw key');
    });

    for (final locale in const ['zh-CN', 'en-US']) {
      for (final scale in const [1.0, 1.3]) {
        testWidgets('$locale at 360x800 x$scale does not overflow',
            (tester) async {
          await _pump(
            tester,
            locale: locale,
            textScale: scale,
            size: const Size(360, 800),
          );

          expect(tester.takeException(), isNull,
              reason: '$locale at text scale $scale overflows');
        });
      }
    }
  });
}
