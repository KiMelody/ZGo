import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/extension_catalog.dart';
import 'package:zgo/ui/extensions/subagent_form_page.dart';

import 'extension_page_fakes.dart';

const _project = {
  'workspacePath': '/repo/app',
  'workspaceIdentity': 'app-id',
  'label': 'ZLinker',
};

WorkspacePrep _prep() => WorkspacePrep.fromMap({
      'configOptions': [
        {
          'id': 'model',
          'name': '模型',
          'options': [
            {
              'value': 'glm/glm-5',
              'name': 'GLM-5',
              'modelProviderId': 'glm',
              'modelProviderName': 'BigModel',
            },
            {
              'value': 'kimi/moonshot-v2',
              'name': 'Moonshot V2',
              'modelProviderName': 'kimi_zz',
            },
          ],
        },
      ],
    });

SubagentAgent _editAgent({
  String id = 'u1',
  String name = 'code-reviewer',
  String? path = '/home/u/.zcode/agents/code-reviewer.md',
  List<String>? tools,
  String? color,
  bool? injectAgentsMd,
  Map<String, dynamic>? modelSelection,
}) =>
    SubagentAgent.fromMap({
      'id': id,
      'name': name,
      'description': '代码审查',
      'scope': 'user',
      if (path != null) 'path': path,
      'systemPrompt': 'You review code.',
      if (tools != null) 'tools': tools,
      if (color != null) 'color': color,
      if (injectAgentsMd != null) 'injectAgentsMd': injectAgentsMd,
      if (modelSelection != null) 'modelSelection': modelSelection,
    });

Widget _launcher(FakeHost host, {SubagentAgent? agent}) => wrap(
      Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<bool>(
                  builder: (_) => SubagentFormPage(
                    host: host,
                    project: _project,
                    agent: agent,
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

void _installWrites(
  FakeDesktop desktop,
  List<(String, Map<String, dynamic>)> writes, {
  bool fail = false,
}) {
  desktop.handlers[Channels.subagents] = (method, args) {
    final payload =
        args.isEmpty ? <String, dynamic>{} : Map<String, dynamic>.from(
            args.single as Map);
    writes.add((method, payload));
    if (fail) throw ChannelRpcError('write failed', null);
    return {};
  };
}

Future<void> _openForm(WidgetTester tester) async {
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

Future<void> _fill(
  WidgetTester tester, {
  String name = 'code-reviewer',
  String description = '代码审查',
  String prompt = 'You review code.',
}) async {
  await tester.enterText(find.byType(TextField).at(0), name);
  await tester.enterText(find.byType(TextField).at(1), description);
  await tester.enterText(find.byType(TextField).at(2), prompt);
}

Future<void> _tapFormSave(WidgetTester tester) async {
  await tester.tap(find.widgetWithText(FilledButton, '保存'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('create sends the confirmed default payload', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);

    await tester.pumpWidget(_launcher(host));
    await _openForm(tester);

    expect(find.text('新建子智能体'), findsOneWidget);
    expect(find.text('填写子智能体名称、工具和系统提示词，保存后返回列表。'), findsOneWidget);
    expect(find.textContaining('保存会重置桌面端的高级字段'), findsNothing);

    await _fill(
      tester,
      name: '  code-reviewer  ',
      description: '  代码审查  ',
      prompt: '  You review code.  ',
    );
    await _tapFormSave(tester);

    expect(writes, hasLength(1));
    expect(writes.single.$1, 'createAgent');
    final payload = writes.single.$2;
    expect(payload.keys.toSet(), {'config', 'scope'});
    expect(payload['scope'], 'user');
    final config = payload['config'] as Map;
    expect(config, {
      'name': 'code-reviewer',
      'description': '代码审查',
      'systemPrompt': 'You review code.',
      'tools': ['*'],
      'color': 'blue',
      'injectAgentsMd': true,
    });
    expect(config.containsKey('modelSelection'), isFalse);
    expect(config.keys.toSet(), {
      'name',
      'description',
      'systemPrompt',
      'tools',
      'color',
      'injectAgentsMd',
    });
    expect(find.byType(SubagentFormPage), findsNothing,
        reason: 'a successful save pops back');
  });

  testWidgets('create validates the four official rules without sending',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);

    await tester.pumpWidget(_launcher(host));
    await _openForm(tester);

    await _tapFormSave(tester);
    expect(find.text('长度必须在 3 到 50 个字符之间'), findsOneWidget);
    expect(find.text('描述不能为空'), findsOneWidget);
    expect(find.text('系统提示词不能为空'), findsOneWidget);

    await _fill(tester, name: 'ab');
    await _tapFormSave(tester);
    expect(find.text('长度必须在 3 到 50 个字符之间'), findsOneWidget);

    await _fill(tester, name: 'code reviewer');
    await _tapFormSave(tester);
    expect(
      find.text('不支持中文、空格、下划线等字符，只能用英文字母、数字和连字符(-)'),
      findsOneWidget,
    );

    await _fill(tester, name: 'Explore');
    await _tapFormSave(tester);
    expect(find.text('该名称是内置子智能体的保留名称'), findsOneWidget);

    expect(writes, isEmpty);
    expect(find.byType(SubagentFormPage), findsOneWidget);
  });

  testWidgets('edit re-sends the raw model when the model row is untouched',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);
    final agent = _editAgent(
      tools: const ['Read', 'Edit'],
      color: 'red',
      injectAgentsMd: false,
      modelSelection: const {
        'providerId': 'glm',
        'modelId': 'glm-5',
        'legacyFlag': true,
      },
    );

    await tester.pumpWidget(_launcher(host, agent: agent));
    await _openForm(tester);

    expect(find.text('编辑子智能体'), findsOneWidget);
    expect(find.text('修改子智能体配置，保存后返回列表。'), findsOneWidget);
    expect(find.textContaining('保存会重置桌面端的高级字段'), findsOneWidget);
    expect(find.text('glm-5'), findsOneWidget,
        reason: 'the model row starts on the explicit selection');

    await tester.enterText(find.byType(TextField).at(1), '修改后的描述');
    await _tapFormSave(tester);

    expect(writes, hasLength(1));
    expect(writes.single.$1, 'updateAgent');
    final payload = writes.single.$2;
    expect(payload.keys.toSet(), {'agentId', 'config', 'oldFilePath'});
    expect(payload['agentId'], 'u1');
    expect(payload['oldFilePath'], '/home/u/.zcode/agents/code-reviewer.md');
    final config = payload['config'] as Map;
    expect(config, {
      'name': 'code-reviewer',
      'description': '修改后的描述',
      'systemPrompt': 'You review code.',
      'tools': ['Read', 'Edit'],
      'color': 'red',
      'injectAgentsMd': false,
      'modelSelection': {
        'providerId': 'glm',
        'modelId': 'glm-5',
        'legacyFlag': true,
      },
    });
    expect(config.keys.toSet(), {
      'name',
      'description',
      'systemPrompt',
      'tools',
      'color',
      'injectAgentsMd',
      'modelSelection',
    });
    expect(find.byType(SubagentFormPage), findsNothing);
  });

  testWidgets('edit writes the form value when a new model is picked',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);
    final agent = _editAgent(
      modelSelection: const {'providerId': 'glm', 'modelId': 'glm-5'},
    );

    await tester.pumpWidget(_launcher(host, agent: agent));
    await _openForm(tester);

    await tester.tap(find.text('glm-5'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Moonshot V2'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.widgetWithText(FilledButton, '保存'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('moonshot-v2'), findsOneWidget);

    await _tapFormSave(tester);

    final config = writes.single.$2['config'] as Map;
    expect(config['modelSelection'], {
      'providerId': 'kimi',
      'modelId': 'moonshot-v2',
    });
  });

  testWidgets('edit clears the model by omitting modelSelection',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);
    final agent = _editAgent(
      tools: const ['Read', 'Edit'],
      modelSelection: const {
        'providerId': 'glm',
        'modelId': 'glm-5',
        'legacyFlag': true,
      },
    );

    await tester.pumpWidget(_launcher(host, agent: agent));
    await _openForm(tester);

    // Pick 继承默认: the form row shows the cleared state and the update
    // config omits the key (a whole-config rewrite clears the override).
    await tester.tap(find.text('glm-5'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('继承默认'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.widgetWithText(FilledButton, '保存'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('继承默认'), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);

    await _tapFormSave(tester);

    final config = writes.single.$2['config'] as Map;
    expect(config.containsKey('modelSelection'), isFalse);
    expect(config['tools'], ['Read', 'Edit']);
  });

  testWidgets('edit omits the fields the list did not report', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);

    await tester.pumpWidget(
      _launcher(host, agent: _editAgent(id: 'u2', name: 'translate')),
    );
    await _openForm(tester);

    await tester.enterText(find.byType(TextField).at(0), 'translator');
    await _tapFormSave(tester);

    final config = writes.single.$2['config'] as Map;
    expect(config.keys.toSet(), {'name', 'description', 'systemPrompt'});
    expect(config['name'], 'translator');
  });

  testWidgets('create picks a model through the sheet and ships the '
      'selection', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);

    await tester.pumpWidget(_launcher(host));
    await _openForm(tester);

    await _fill(tester);
    await tester.tap(find.text('继承默认'));
    await tester.pumpAndSettle();
    expect(find.text('GLM-5'), findsOneWidget);
    expect(find.text('Moonshot V2'), findsOneWidget);

    await tester.tap(find.text('Moonshot V2'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.widgetWithText(FilledButton, '保存'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('moonshot-v2'), findsOneWidget);

    await _tapFormSave(tester);

    final config = writes.single.$2['config'] as Map;
    expect(config['modelSelection'], {
      'providerId': 'kimi',
      'modelId': 'moonshot-v2',
    });
    expect((config['modelSelection'] as Map).containsKey('options'), isFalse);
  });

  testWidgets('a failed prep keeps the form usable without a model',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)
      ..prepError = ChannelRpcError('prep failed', null);
    addTearDown(host.dispose);

    await tester.pumpWidget(_launcher(host));
    await _openForm(tester);

    await tester.tap(find.text('继承默认'));
    await tester.pumpAndSettle();
    expect(find.text('模型列表加载失败。'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.widgetWithText(FilledButton, '保存'),
      ),
    );
    await tester.pumpAndSettle();

    await _fill(tester);
    await _tapFormSave(tester);

    expect(writes, hasLength(1));
    expect(writes.single.$1, 'createAgent');
    final config = writes.single.$2['config'] as Map;
    expect(config.containsKey('modelSelection'), isFalse);
  });

  testWidgets('a failed save keeps the form and its values', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes, fail: true);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);

    await tester.pumpWidget(_launcher(host));
    await _openForm(tester);
    await _fill(tester);
    await _tapFormSave(tester);

    expect(find.byType(SubagentFormPage), findsOneWidget);
    expect(find.text('ChannelRpcError: write failed'), findsOneWidget);
    final name = tester.widget<TextField>(find.byType(TextField).at(0));
    expect(name.controller?.text, 'code-reviewer');
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '保存'),
    );
    expect(save.onPressed, isNotNull, reason: 'the busy flag resets');
  });

  testWidgets('delete confirms, sends the id + file path and pops',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);

    await tester.pumpWidget(_launcher(host, agent: _editAgent()));
    await _openForm(tester);

    await tester.tap(find.widgetWithText(OutlinedButton, '删除子智能体'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('确定要删除子智能体「code-reviewer」吗？'),
      findsOneWidget,
    );

    await tester.tap(find.widgetWithText(FilledButton, '删除子智能体'));
    await tester.pumpAndSettle();

    expect(writes, hasLength(1));
    expect(writes.single.$1, 'deleteAgent');
    final payload = writes.single.$2;
    expect(payload, {
      'agentId': 'u1',
      'filePath': '/home/u/.zcode/agents/code-reviewer.md',
    });
    expect(payload.keys.toSet(), {'agentId', 'filePath'});
    expect(find.byType(SubagentFormPage), findsNothing);
  });

  testWidgets('delete is disabled without a file path and saves omit '
      'oldFilePath', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, writes);
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);

    await tester.pumpWidget(_launcher(host, agent: _editAgent(path: null)));
    await _openForm(tester);

    expect(find.text('当前子智能体缺少文件路径，暂不能删除'), findsOneWidget);
    final delete = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, '删除子智能体'),
    );
    expect(delete.onPressed, isNull);

    // The path is wire-optional for update: saving must still work.
    await tester.enterText(find.byType(TextField).at(1), '无路径也可保存');
    await _tapFormSave(tester);

    expect(writes, hasLength(1));
    expect(writes.single.$1, 'updateAgent');
    final payload = writes.single.$2;
    expect(payload.keys.toSet(), {'agentId', 'config'});
    expect(payload.containsKey('oldFilePath'), isFalse);
    expect((payload['config'] as Map)['description'], '无路径也可保存');
    expect(find.byType(SubagentFormPage), findsNothing);
  });
}
