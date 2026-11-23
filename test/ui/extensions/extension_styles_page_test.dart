import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/ui/extensions/extension_page_shell.dart';
import 'package:zgo/ui/extensions/extension_styles_page.dart';
import 'package:zgo/ui/theme.dart';

import 'extension_page_fakes.dart';

List<Map<String, dynamic>> _styles() => [
      {
        'id': 'default',
        'name': 'Default',
        'description': '高效完成编码任务，回答简洁',
        'enabled': true,
      },
      {
        'id': 'explanatory',
        'name': 'Explanatory',
        'description': '解释实现选择和代码结构',
        'enabled': false,
      },
      {
        'id': 'learning',
        'name': 'Learning',
        'description': '',
        'isBuiltIn': true,
        'enabled': false,
      },
    ];

Map<String, dynamic> _catalog() => {'styles': _styles()};

void _install(
  FakeDesktop desktop, {
  dynamic Function(String styleId)? onWrite,
}) {
  var styles = _styles();
  desktop.handlers[Channels.outputStyle] = (method, args) {
    if (method == 'listStyles') return {'styles': styles};
    if (method == 'setActiveStyle') {
      final payload = Map<String, dynamic>.from(args.single as Map);
      final styleId = payload['styleId'] as String;
      if (onWrite != null) return onWrite(styleId);
      styles = [
        for (final style in styles)
          {
            ...style,
            'enabled': style['id'] == styleId,
          },
      ];
      return null;
    }
    throw StateError('unexpected $method');
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('renders the current selection and the fallback subtitle',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();

    expect(find.text('输出风格'), findsOneWidget);
    expect(find.text('该桌面的用户级配置'), findsOneWidget);
    expect(find.text('3 个 · 当前 Default'), findsOneWidget);
    expect(find.text('可选风格'), findsOneWidget);
    expect(find.text('Default'), findsOneWidget);
    expect(find.text('Learning'), findsOneWidget);
    expect(find.text('内置'), findsOneWidget);
    expect(find.byIcon(ZSymbols.check), findsOneWidget);
    expect(desktop.countOf(Channels.outputStyle), 1);
  });

  testWidgets('selecting a non-current style writes its id and follows it',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Explanatory'));
    await tester.pumpAndSettle();

    final writes = desktop
        .callsOf(Channels.outputStyle)
        .where((call) => call.$2 == 'setActiveStyle')
        .toList();
    expect(writes, hasLength(1));
    final payload = writes.single.$3.single as Map;
    expect(payload, {'styleId': 'explanatory'});

    final row = find.ancestor(
      of: find.text('Explanatory'),
      matching: find.byType(ExtensionRow),
    );
    expect(
      find.descendant(of: row, matching: find.byIcon(ZSymbols.check)),
      findsOneWidget,
    );
    expect(find.text('3 个 · 当前 Explanatory'), findsOneWidget);
    expect(desktop.countOf(Channels.outputStyle), 3,
        reason: 'write then re-read');
  });

  testWidgets('tapping the current style sends no write', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Default'));
    await tester.pumpAndSettle();

    expect(desktop.countOf(Channels.outputStyle), 1);
  });

  testWidgets('pending disables the whole group and a double tap writes once',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final write = Completer<dynamic>();
    var styles = _styles();
    desktop.handlers[Channels.outputStyle] = (method, args) {
      if (method == 'listStyles') return {'styles': styles};
      final styleId = (args.single as Map)['styleId'] as String;
      styles = [
        for (final style in styles)
          {
            ...style,
            'enabled': style['id'] == styleId,
          },
      ];
      return write.future;
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Explanatory'));
    await tester.pump();
    await tester.tap(find.text('Learning'));
    await tester.pump();

    expect(
      desktop
          .callsOf(Channels.outputStyle)
          .where((call) => call.$2 == 'setActiveStyle')
          .length,
      1,
      reason: 'the second tap is ignored while the group is pending',
    );

    write.complete(null);
    await tester.pumpAndSettle();
    final row = find.ancestor(
      of: find.text('Explanatory'),
      matching: find.byType(ExtensionRow),
    );
    expect(
      find.descendant(of: row, matching: find.byIcon(ZSymbols.check)),
      findsOneWidget,
    );
  });

  testWidgets('a failed write keeps the old selection and reports it',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop, onWrite: (styleId) {
      throw ChannelRpcError('write failed', null);
    });
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Explanatory'));
    await tester.pumpAndSettle();

    expect(find.text('切换 Explanatory 失败'), findsOneWidget);
    expect(find.text('3 个 · 当前 Default'), findsOneWidget);
    final row = find.ancestor(
      of: find.text('Default'),
      matching: find.byType(ExtensionRow),
    );
    expect(
      find.descendant(of: row, matching: find.byIcon(ZSymbols.check)),
      findsOneWidget,
    );
  });

  testWidgets('shows the loading state before the list arrives',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final pending = Completer<dynamic>();
    desktop.handlers[Channels.outputStyle] = (method, args) => pending.future;
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    pending.complete(_catalog());
    await tester.pumpAndSettle();
    expect(find.text('Default'), findsOneWidget);
  });

  testWidgets('retries after a failed load', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    var attempts = 0;
    desktop.handlers[Channels.outputStyle] = (method, args) {
      attempts++;
      if (attempts == 1) {
        throw ChannelRpcError('timeout', null);
      }
      return _catalog();
    };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();
    expect(find.text('无法读取'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(attempts, 2);
    expect(find.text('Default'), findsOneWidget);
  });

  testWidgets('shows unsupported without a retry action', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    desktop.handlers[Channels.outputStyle] = (method, args) =>
        throw ChannelRpcError('Method not found: listStyles', null);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();

    expect(find.text('当前桌面不支持此扩展分类'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
  });

  testWidgets('shows the empty state for an empty list', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    desktop.handlers[Channels.outputStyle] = (method, args) => {
          'styles': <Object>[],
        };
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();

    expect(find.text('暂无数据'), findsOneWidget);
    expect(find.byIcon(ZSymbols.check), findsNothing);
  });

  testWidgets('disconnect clears the rows and reconnect reloads',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(wrap(ExtensionStylesPage(host: host)));
    await tester.pumpAndSettle();
    expect(find.text('Default'), findsOneWidget);

    host.setReady(false);
    await tester.pumpAndSettle();
    expect(find.text('设备未连接'), findsOneWidget);
    expect(find.text('Default'), findsNothing);
    expect(desktop.countOf(Channels.outputStyle), 1);

    host.setReady(true);
    await tester.pumpAndSettle();
    expect(find.text('Default'), findsOneWidget);
    expect(desktop.countOf(Channels.outputStyle), 2);
  });

  testWidgets('renders the English copy', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _install(desktop);
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      wrap(ExtensionStylesPage(host: host), locale: 'en-US'),
    );
    await tester.pumpAndSettle();

    expect(find.text('Output styles'), findsOneWidget);
    expect(find.text('Available styles'), findsOneWidget);
    expect(find.text('3 · current Default'), findsOneWidget);
    expect(find.text('Built-in'), findsOneWidget);
    expect(find.textContaining('desktop user configuration'), findsOneWidget);
  });
}
