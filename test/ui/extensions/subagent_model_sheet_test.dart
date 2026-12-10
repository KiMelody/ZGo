import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/extension_catalog.dart';
import 'package:zgo/ui/extensions/subagent_model_sheet.dart';

import 'extension_page_fakes.dart';

WorkspacePrep _prep({List<String> levels = const []}) =>
    WorkspacePrep.fromMap({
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
              if (levels.isNotEmpty) 'modelThoughtLevels': levels,
              if (levels.isNotEmpty) 'modelDefaultThoughtLevel': levels.last,
            },
            {
              'value': 'kimi/moonshot-v2',
              'name': 'Moonshot V2',
              'modelProviderName': 'kimi_zz',
            },
          ],
        },
        if (levels.isNotEmpty)
          {
            'id': 'thought_level',
            'name': '思考等级',
            'options': [
              for (final level in levels)
                {'value': level, 'name': _levelName(level)},
            ],
          },
      ],
    });

String _levelName(String level) => switch (level) {
      'low' => '低',
      'high' => '高',
      _ => level,
    };

SubagentAgent _builtIn({
  String name = 'general-purpose',
  bool inheritParentModel = false,
  Map<String, dynamic>? modelSelectionOverride,
}) =>
    SubagentAgent.fromMap({
      'id': name,
      'name': name,
      'scope': 'built-in',
      if (inheritParentModel) 'inheritParentModel': true,
      if (modelSelectionOverride != null)
        'modelSelectionOverride': modelSelectionOverride,
    });

SubagentAgent _plugin({
  String id = 'plugin:pack/reviewer',
  String name = 'plugin-reviewer',
  Map<String, dynamic>? modelSelectionOverride,
}) =>
    SubagentAgent.fromMap({
      'id': id,
      'name': name,
      'scope': 'plugin',
      if (modelSelectionOverride != null)
        'modelSelectionOverride': modelSelectionOverride,
    });

Widget _launcher(
  FakeHost host,
  SubagentAgent agent,
  void Function(SubagentModelOverrideResult? result) onResult,
) =>
    wrap(
      Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () async {
                final result = await showSubagentModelOverrideSheet(
                  context,
                  host: host,
                  agent: agent,
                );
                onResult(result);
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

void _installWrites(
  FakeDesktop desktop,
  dynamic Function(String method, Map<String, dynamic> payload) onWrite,
) {
  desktop.handlers[Channels.subagents] = (method, args) {
    final payload =
        args.isEmpty ? <String, dynamic>{} : Map<String, dynamic>.from(
            args.single as Map);
    return onWrite(method, payload);
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('built-in follow-main saves the inherit flag with a null '
      'selection', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, (method, payload) {
      writes.add((method, payload));
      return {};
    });
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);
    SubagentModelOverrideResult? result;

    await tester.pumpWidget(
      _launcher(
        host,
        _builtIn(inheritParentModel: true),
        (value) => result = value,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('general-purpose · 模型覆盖'), findsOneWidget);
    expect(find.text('跟随主模型'), findsOneWidget);
    expect(find.text('选择模型…'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(writes, hasLength(1));
    expect(writes.single.$1, 'setBuiltInModelOverride');
    final payload = writes.single.$2;
    expect(payload, {
      'agentName': 'general-purpose',
      'modelSelection': null,
      'inheritParentModel': true,
    });
    expect(payload.keys.toSet(),
        {'agentName', 'modelSelection', 'inheritParentModel'});
    expect(payload.containsKey('agentId'), isFalse);
    expect(result?.selection, isNull);
    expect(result?.inheritParentModel, isTrue);
    expect(find.text('general-purpose · 模型覆盖'), findsNothing);
  });

  testWidgets('built-in pick sends the level inside options and hides the '
      'selection when cleared', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, (method, payload) {
      writes.add((method, payload));
      return {};
    });
    final host = FakeHost(desktop: desktop)..prep = _prep(levels: ['low', 'high']);
    addTearDown(host.dispose);
    SubagentModelOverrideResult? result;

    await tester.pumpWidget(
      _launcher(host, _builtIn(name: 'Explore'),
          (value) => result = value),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('选择模型…'));
    await tester.pumpAndSettle();
    expect(find.text('GLM-5'), findsOneWidget);
    expect(find.text('Moonshot V2'), findsOneWidget);
    expect(find.text('低'), findsNothing,
        reason: 'chips appear only once a model is picked');

    await tester.tap(find.text('GLM-5'));
    await tester.pumpAndSettle();
    expect(find.text('低'), findsOneWidget);
    expect(find.text('高'), findsOneWidget);

    await tester.tap(find.text('低'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(writes, hasLength(1));
    expect(writes.single.$1, 'setBuiltInModelOverride');
    expect(writes.single.$2, {
      'agentName': 'Explore',
      'modelSelection': {
        'providerId': 'glm',
        'modelId': 'glm-5',
        'options': {'reasoningLevel': 'low'},
      },
      'inheritParentModel': false,
    });
    expect(result?.selection?.composite, 'glm/glm-5');
    expect(result?.selection?.reasoningLevel, 'low');
    expect(result?.inheritParentModel, isFalse);
  });

  testWidgets('the inherit row clears a plugin override with an explicit '
      'null', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, (method, payload) {
      writes.add((method, payload));
      return {};
    });
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);
    SubagentModelOverrideResult? result;

    await tester.pumpWidget(
      _launcher(
        host,
        _plugin(
          modelSelectionOverride: const {
            'providerId': 'glm',
            'modelId': 'glm-5',
          },
        ),
        (value) => result = value,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    // The sheet opens in pick mode; the expanded area starts with another
    // inherit row, so the label appears twice.
    expect(find.text('继承默认'), findsNWidgets(2));
    expect(find.text('跟随主模型'), findsNothing);

    await tester.tap(find.text('继承默认').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(writes, hasLength(1));
    expect(writes.single.$1, 'setPluginAgentModelOverride');
    final payload = writes.single.$2;
    expect(payload, {'agentId': 'plugin:pack/reviewer', 'modelSelection': null});
    expect(payload.keys.toSet(), {'agentId', 'modelSelection'});
    expect(payload.containsKey('agentName'), isFalse);
    expect(payload.containsKey('inheritParentModel'), isFalse);
    expect(result?.selection, isNull);
    expect(result?.inheritParentModel, isFalse);
  });

  testWidgets('a plugin pick without levels omits the options key',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    final writes = <(String, Map<String, dynamic>)>[];
    _installWrites(desktop, (method, payload) {
      writes.add((method, payload));
      return {};
    });
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);

    await tester.pumpWidget(
      _launcher(host, _plugin(), (_) {}),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('选择模型…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Moonshot V2'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(writes, hasLength(1));
    final selection = writes.single.$2['modelSelection'] as Map;
    expect(selection, {
      'providerId': 'kimi',
      'modelId': 'moonshot-v2',
    });
    expect(selection.containsKey('options'), isFalse);
  });

  testWidgets('a failed prep degrades the model list and blocks an empty '
      'pick', (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _installWrites(desktop, (method, payload) => {});
    final host = FakeHost(desktop: desktop)
      ..prepError = ChannelRpcError('prep failed', null);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      _launcher(host, _plugin(), (_) {}),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('选择模型…'));
    await tester.pumpAndSettle();

    expect(find.text('模型列表加载失败。'), findsOneWidget);
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '保存'),
    );
    expect(save.onPressed, isNull,
        reason: 'pick mode without a selection cannot save');
  });

  testWidgets('an empty model list degrades to the unavailable copy too',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _installWrites(desktop, (method, payload) => {});
    final host = FakeHost(desktop: desktop);
    addTearDown(host.dispose);

    await tester.pumpWidget(
      _launcher(host, _plugin(), (_) {}),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('选择模型…'));
    await tester.pumpAndSettle();

    expect(find.text('模型列表加载失败。'), findsOneWidget);
  });

  testWidgets('a failed save keeps the sheet open and toasts the error',
      (tester) async {
    useTall(tester);
    final desktop = FakeDesktop();
    _installWrites(
      desktop,
      (method, payload) => throw ChannelRpcError('write failed', null),
    );
    final host = FakeHost(desktop: desktop)..prep = _prep();
    addTearDown(host.dispose);
    var opened = 0;

    await tester.pumpWidget(
      _launcher(host, _plugin(), (_) => opened++),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.text('plugin-reviewer · 模型覆盖'), findsOneWidget);
    expect(find.text('ChannelRpcError: write failed'), findsOneWidget);
    expect(opened, 0, reason: 'the sheet only pops on success');
  });
}
