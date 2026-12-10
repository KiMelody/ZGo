// 个性化子页 widget 测试（task 11-24-alignment-settings-behavior）。
//
// 锁定 design §3（decision Q1=B）：
//   ① 加载 `setting.getUserInstructions`（map content）→ 编辑器 + UTF-8 字节
//      计数 + 未保存标记 + 保存按钮。
//   ② 保存 `setting.saveUserInstructions`（纯文本参数）；成功刷新基线，失败
//      保留草稿并提示；102400 字节可存，102401 禁存并警示。
//   ③ missingMethod → 仅本地提示（无编辑器、无保存请求）；其他错误 →
//      loadFailed + 重试；断连 → ZEmptyState。
//   ④ en-US 成品串；360dp 与 textScale 无溢出。
//
// 反自证：把 `_overLimit` 改成 `>=` 或删掉 missingMethod 分支 → 边界 / 探针
// 断言红。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/connection_params.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/ui/settings_personalization_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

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

class _Server {
  _Server({
    this.content = '',
    this.missingMethod = false,
    this.failFirstLoad = false,
    this.failSave = false,
  });

  final String content;
  final bool missingMethod;
  final bool failFirstLoad;
  final bool failSave;
  int loads = 0;

  Future<dynamic> answer(
      String channel, String method, List<Object?> args) async {
    if (channel != Channels.setting) {
      throw StateError('unexpected channel $channel.$method');
    }
    if (method == 'getUserInstructions') {
      loads++;
      if (missingMethod) {
        throw ChannelRpcError(
            'Method not found: setting.getUserInstructions', null);
      }
      if (failFirstLoad && loads == 1) {
        throw ChannelRpcError('probe failure: get', null);
      }
      return {'content': content, 'filePath': '/home/u/.zcode/AGENTS.md'};
    }
    if (method == 'saveUserInstructions') {
      if (failSave) throw ChannelRpcError('probe failure: save', null);
      return {'filePath': '/home/u/.zcode/AGENTS.md'};
    }
    throw StateError('unexpected $channel.$method');
  }
}

List<String> _savedTexts(FakeDeviceSession session) => [
      for (final (channel, method, args) in session.channelCalls)
        if (channel == Channels.setting && method == 'saveUserInstructions')
          args.first as String,
    ];

Future<(FakeDeviceSession, _Server)> _pump(
  WidgetTester tester, {
  String content = '',
  bool missingMethod = false,
  bool failFirstLoad = false,
  bool failSave = false,
  String locale = 'zh-CN',
  double textScale = 1.0,
  Size size = const Size(420, 1000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final server = _Server(
    content: content,
    missingMethod: missingMethod,
    failFirstLoad: failFirstLoad,
    failSave: failSave,
  );
  final session = FakeDeviceSession(
    deviceId: 'd1',
    params: _params(),
    channelHandler: server.answer,
  );
  addTearDown(session.dispose);
  await tester.pumpWidget(
    _wrap(SettingsPersonalizationPage(session: session),
        locale: locale, textScale: textScale),
  );
  await tester.pumpAndSettle();
  return (session, server);
}

Finder get _editor => find.byType(TextField);

FilledButton _saveButton(WidgetTester tester) => tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '保存'),
    );

/// Exact UTF-8 byte payload: '中' is 3 bytes, padding with ASCII bytes.
String _bytesPayload(int bytes) {
  final wide = bytes ~/ 3;
  return '中' * wide + 'a' * (bytes % 3);
}

Future<void> _pumpSnack(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(loadBundledFonts);

  group('load and editing', () {
    testWidgets('loaded content fills the editor with a byte counter',
        (tester) async {
      await _pump(tester, content: 'A' * 512);

      expect(find.text('A' * 512), findsOneWidget);
      expect(find.text('0.5 KB / 100 KB'), findsOneWidget);
      expect(find.text('有未保存的修改'), findsNothing,
          reason: 'draft equals the loaded baseline');
      expect(_saveButton(tester).onPressed, isNull,
          reason: 'no changes yet');
      await tester.enterText(_editor, '新指令');
      await tester.pump();

      expect(find.text('有未保存的修改'), findsOneWidget);
      expect(_saveButton(tester).onPressed, isNotNull);
      expect(find.text('0.0 KB / 100 KB'), findsOneWidget,
          reason: '9 UTF-8 bytes round to 0.0 KB; the editor shows it');
    });
  });

  group('save', () {
    testWidgets('save sends the plain-text payload and refreshes the baseline',
        (tester) async {
      final (session, _) = await _pump(tester, content: '旧指令');

      await tester.enterText(_editor, '新指令');
      await tester.pump();
      expect(find.text('有未保存的修改'), findsOneWidget);

      await tester.tap(find.text('保存'));
      await _pumpSnack(tester);

      expect(_savedTexts(session), ['新指令'],
          reason: 'saveUserInstructions takes the raw text as its only arg');
      expect(find.text('已保存，新会话生效'), findsOneWidget);
      expect(find.text('有未保存的修改'), findsNothing,
          reason: '保存成功后刷新基线，未保存标记消失');
      expect(find.text('0.0 KB / 100 KB'), findsOneWidget);
    });

    testWidgets('failed save keeps the draft and shows the failure copy',
        (tester) async {
      final (session, _) =
          await _pump(tester, content: '旧指令', failSave: true);

      await tester.enterText(_editor, '新指令');
      await tester.pump();
      await tester.tap(find.text('保存'));
      await _pumpSnack(tester);

      expect(_savedTexts(session), ['新指令']);
      expect(find.text('保存失败，请查看日志'), findsOneWidget);
      expect(find.text('新指令'), findsOneWidget,
          reason: '失败保留编辑内容');
      expect(find.text('有未保存的修改'), findsOneWidget,
          reason: '失败后基线未刷新，草稿仍未保存');
      expect(_saveButton(tester).onPressed, isNotNull,
          reason: '失败后可再次保存');
    });
  });

  group('size limit', () {
    testWidgets('102399 UTF-8 bytes can be saved', (tester) async {
      final (session, _) = await _pump(tester);
      final payload = _bytesPayload(102399);

      await tester.enterText(_editor, payload);
      await tester.pump();

      expect(find.text('内容超出 Agent 读取上限 100 KB，超出部分不会生效；请精简后再保存。'),
          findsNothing);
      expect(_saveButton(tester).onPressed, isNotNull);

      await tester.ensureVisible(find.text('保存'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await _pumpSnack(tester);

      expect(utf8.encode(_savedTexts(session).single).length, 102399);
      expect(_savedTexts(session).single, payload);
    });

    testWidgets('102400 UTF-8 bytes can be saved (exact limit)',
        (tester) async {
      final (session, _) = await _pump(tester);
      final payload = _bytesPayload(102400);

      await tester.enterText(_editor, payload);
      await tester.pump();

      expect(find.text('内容超出 Agent 读取上限 100 KB，超出部分不会生效；请精简后再保存。'),
          findsNothing);
      expect(_saveButton(tester).onPressed, isNotNull);

      await tester.ensureVisible(find.text('保存'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await _pumpSnack(tester);

      expect(_savedTexts(session), [payload]);
    });

    testWidgets('102401 UTF-8 bytes is blocked with the over-limit warning',
        (tester) async {
      final (session, _) = await _pump(tester);
      final payload = _bytesPayload(102401);

      await tester.enterText(_editor, payload);
      await tester.pump();

      expect(find.text('内容超出 Agent 读取上限 100 KB，超出部分不会生效；请精简后再保存。'),
          findsOneWidget);
      expect(find.text('100.0 KB / 100 KB'), findsOneWidget);
      expect(_saveButton(tester).onPressed, isNull);

      await tester.tap(find.text('保存'), warnIfMissed: false);
      await tester.pump();
      expect(_savedTexts(session), isEmpty,
          reason: '超限保存按钮禁用，不发起写请求');
    });
  });

  group('probe and failure paths', () {
    testWidgets('missing getUserInstructions degrades to the local-only notice',
        (tester) async {
      final (session, _) = await _pump(tester, missingMethod: true);

      expect(
        find.text('个性化指令仅支持在本地桌面端设置，请前往本地桌面端的「个性化」设置。'),
        findsOneWidget,
      );
      expect(_editor, findsNothing, reason: 'A 分支不渲染编辑器');
      expect(find.text('保存'), findsNothing);
      expect(_savedTexts(session), isEmpty,
          reason: 'A 分支不发起保存请求');
    });

    testWidgets('other load errors show loadFailed and retry recovers',
        (tester) async {
      final (session, server) = await _pump(tester, failFirstLoad: true);

      expect(find.text('读取个性化指令失败，请查看日志'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(_editor, findsNothing);

      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(find.text('读取个性化指令失败，请查看日志'), findsNothing);
      expect(_editor, findsOneWidget);
      expect(server.loads, 2);
    });

    testWidgets('disconnected session renders the empty state without reads',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final session = FakeDeviceSession(
        deviceId: 'd1',
        params: _params(),
        channelHandler: (channel, method, args) async =>
            throw StateError('no channel calls expected'),
      )..status = DeviceStatus.disconnected;
      addTearDown(session.dispose);
      await tester.pumpWidget(
        _wrap(SettingsPersonalizationPage(session: session)),
      );
      await tester.pumpAndSettle();

      expect(find.text('未连接桌面'), findsOneWidget);
      expect(find.text('连接桌面后可在这里查看和修改设置'), findsOneWidget);
      expect(session.channelCalls, isEmpty);
    });

    testWidgets('reconnect loads once and never overwrites the current draft',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final server = _Server(content: '旧指令');
      final session = FakeDeviceSession(
        deviceId: 'd1',
        params: _params(),
        channelHandler: server.answer,
      )..status = DeviceStatus.disconnected;
      addTearDown(session.dispose);
      await tester.pumpWidget(
        _wrap(SettingsPersonalizationPage(session: session)),
      );
      await tester.pumpAndSettle();

      expect(find.text('未连接桌面'), findsOneWidget);
      expect(session.channelCalls, isEmpty);

      session.status = DeviceStatus.connected;
      await session.openWorkspace({'workspacePath': '/w'});
      await tester.pumpAndSettle();

      expect(_editor, findsOneWidget);
      expect(find.text('旧指令'), findsOneWidget);
      expect(server.loads, 1, reason: '重连后自动加载一次');

      await tester.enterText(_editor, '新草稿');
      await tester.pump();
      await session.openWorkspace({'workspacePath': '/w2'});
      await tester.pumpAndSettle();

      expect(find.text('新草稿'), findsOneWidget,
          reason: '已加载后的 session 通知不重新拉取，避免覆盖草稿');
      expect(server.loads, 1);
    });
  });

  group('i18n and layout', () {
    testWidgets('en locale renders the finished copy (i18n §2.10)',
        (tester) async {
      await _pump(tester, locale: 'en-US');

      expect(find.text('Add custom instructions...'), findsOneWidget);
      expect(find.text('Save'), findsOneWidget);
      await tester.enterText(_editor, 'Be concise');
      await tester.pump();

      expect(find.text('Unsaved changes'), findsOneWidget);
      expect(find.text('deskSet.personalizationSave'), findsNothing,
          reason: 'a missing en value would render the raw key');
    });

    for (final locale in const ['zh-CN', 'en-US']) {
      for (final scale in const [1.0, 1.3]) {
        testWidgets('$locale at 360x800 x$scale does not overflow',
            (tester) async {
          await _pump(
            tester,
            content: 'X' * 200,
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
