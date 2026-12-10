import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation_state.dart';
import 'package:zgo/protocol/extension_catalog.dart';

/// One channel of the fake desktop: records every (channel, method, args)
/// triple and answers from a per-channel handler. Hooks, MCP, skills and
/// output-style share a channel between reads and writes, so the handler
/// dispatches on the method name.
class FakeDesktop {
  final calls = <(String, String, List<Object?>)>[];
  final Map<String, dynamic Function(String method, List<Object?> args)>
      handlers = {};

  Future<dynamic> call(String channel, String method, List<Object?> args) {
    calls.add((channel, method, args));
    final handler = handlers[channel];
    if (handler == null) throw StateError('unexpected $channel.$method');
    return Future.sync(() => handler(method, args));
  }

  List<(String, String, List<Object?>)> channelCalls(String channel) =>
      calls.where((c) => c.$1 == channel).toList();
}

ChannelRpcError missing(String method) =>
    ChannelRpcError('Method not found: $method', null);

const _scope = {'workspacePath': '/repo', 'workspaceIdentity': 'repo-id'};

McpServerStatus _mcp({
  String status = 'connected',
  String? scope,
  McpWorkspaceTrust? trust,
}) =>
    McpServerStatus(
      name: 'server',
      status: status,
      scope: scope,
      workspaceTrust: trust,
    );

McpWorkspaceTrust _trust({
  String digest = 'digest',
  List<String> sourcePaths = const ['/repo/.zcode/config.json'],
  bool configuredEnabled = true,
  bool trusted = false,
}) =>
    McpWorkspaceTrust(
      declarationDigest: digest,
      sourcePaths: sourcePaths,
      configuredEnabled: configuredEnabled,
      trusted: trusted,
    );

HookEntry _hook(Map<String, dynamic> raw) => HookEntry.fromMap(raw);

void main() {
  group('candidate tables', () {
    test(
        'read ops carry no write method name; every write op carries only '
        'its own method', () {
      const writeNames = {
        'setWorkspaceMcpTrust',
        'setPluginEnabled',
        'setEnabled',
        'saveHooks',
        'grantWorkspaceHookTrust',
        'setActiveStyle',
        'setBuiltInModelOverride',
        'setPluginAgentModelOverride',
        'createAgent',
        'updateAgent',
        'deleteAgent',
        // Historical / invented names that must never reappear.
        'setHookEnabled',
        'setStyleEnabled',
        'saveMcpToUserDirectory',
        'installPlugin',
        'describePlugin',
      };
      for (final op in ExtensionCatalogPort.readOps) {
        final candidates = ExtensionCatalogPort.opCandidates[op]!.toSet();
        expect(candidates.intersection(writeNames), isEmpty,
            reason: 'read op $op must not probe a write method');
      }
      expect(ExtensionCatalogPort.writeOps, [
        'setMcpTrust',
        'setPluginEnabled',
        'setSkillEnabled',
        'saveHooks',
        'grantHookTrust',
        'setOutputStyle',
        'setAgentEnabled',
        'setBuiltInAgentModel',
        'setPluginAgentModel',
        'createSubagent',
        'updateSubagent',
        'deleteSubagent',
      ]);
      for (final op in ExtensionCatalogPort.writeOps) {
        final candidates = ExtensionCatalogPort.opCandidates[op]!;
        expect(candidates, hasLength(1),
            reason: 'write op $op must have a single candidate');
        expect(writeNames, contains(candidates.single),
            reason: 'write op $op must probe a real write method');
      }
      // Every op maps to exactly one channel, and the read/write split covers
      // the whole table.
      expect(ExtensionCatalogPort.opChannels.keys.toSet(),
          ExtensionCatalogPort.opCandidates.keys.toSet());
      expect(
        {...ExtensionCatalogPort.readOps, ...ExtensionCatalogPort.writeOps},
        ExtensionCatalogPort.opChannels.keys.toSet(),
      );
    });

    test('op → channel mapping follows the desktop channels', () {
      expect(ExtensionCatalogPort.opChannels['mcpStatuses'], Channels.mcpSync);
      expect(ExtensionCatalogPort.opChannels['setMcpTrust'], Channels.mcpSync);
      expect(ExtensionCatalogPort.opChannels['plugins'],
          Channels.pluginManagement);
      expect(ExtensionCatalogPort.opChannels['setPluginEnabled'],
          Channels.pluginManagement);
      expect(ExtensionCatalogPort.opChannels['skills'], Channels.skills);
      expect(
          ExtensionCatalogPort.opChannels['setSkillEnabled'], Channels.skills);
      expect(ExtensionCatalogPort.opChannels['hooks'], Channels.hooks);
      expect(ExtensionCatalogPort.opChannels['saveHooks'], Channels.hooks);
      expect(ExtensionCatalogPort.opChannels['grantHookTrust'], Channels.hooks);
      expect(ExtensionCatalogPort.opChannels['outputStyles'],
          Channels.outputStyle);
      expect(ExtensionCatalogPort.opChannels['setOutputStyle'],
          Channels.outputStyle);
      for (final op in const [
        'subagents',
        'setAgentEnabled',
        'setBuiltInAgentModel',
        'setPluginAgentModel',
        'createSubagent',
        'updateSubagent',
        'deleteSubagent',
      ]) {
        expect(ExtensionCatalogPort.opChannels[op], Channels.subagents);
      }
    });

    test('the removed memory surface is not part of the port', () {
      bool isMemoryOp(String op) => op.toLowerCase().contains('memor');
      expect(ExtensionCatalogPort.opChannels.values,
          isNot(contains(Channels.memory)));
      expect(ExtensionCatalogPort.opChannels.keys.where(isMemoryOp), isEmpty);
      expect(ExtensionCatalogPort.opCandidates.keys.where(isMemoryOp), isEmpty);
      expect(ExtensionCatalogPort.readOps.where(isMemoryOp), isEmpty);
    });
  });

  group('probe discipline (spec-forced)', () {
    test(
        'every read op probes its candidate table in order, then goes '
        'straight to the resolved method', () async {
      final fake = FakeDesktop()
        ..handlers[Channels.mcpSync] = ((m, a) => {'statuses': {}})
        ..handlers[Channels.pluginManagement] =
            ((m, a) => {'plugins': [], 'diagnostics': []})
        ..handlers[Channels.skills] = ((m, a) => {'skills': <Object>[]})
        ..handlers[Channels.hooks] = ((m, a) => {'hooks': <Object>[]})
        ..handlers[Channels.outputStyle] = ((m, a) => {'styles': <Object>[]})
        ..handlers[Channels.subagents] =
            ((m, a) => {'agents': <Object>[], 'capability': <String, dynamic>{}});
      final port = ExtensionCatalogPort(fake.call);

      final runs = <String, Future<dynamic> Function()>{
        'mcpStatuses': () => port.mcpStatuses(workspace: _scope),
        'plugins': () => port.plugins(workspace: _scope),
        'skills': () => port.skills(workspace: _scope),
        'hooks': () => port.hooks(workspace: _scope),
        'outputStyles': port.outputStyles,
        'subagents': () => port.subagents(workspace: _scope),
      };
      for (final entry in runs.entries) {
        fake.calls.clear();
        await entry.value();
        await entry.value();
        final expected = ExtensionCatalogPort.opCandidates[entry.key]!;
        final methods = fake.calls.map((c) => c.$2).toList();
        expect(methods.first, expected.first,
            reason: '${entry.key} must probe the table in order');
        expect(methods.skip(1), [expected.first],
            reason: '${entry.key} must reuse the resolved method');
      }
    });

    test('every write op probes only its single candidate', () async {
      final fake = FakeDesktop()
        ..handlers[Channels.mcpSync] = ((m, a) => {'accepted': true})
        ..handlers[Channels.pluginManagement] = ((m, a) => {'enabled': true})
        ..handlers[Channels.skills] = ((m, a) => null)
        ..handlers[Channels.hooks] = ((m, a) => null)
        ..handlers[Channels.outputStyle] = ((m, a) => null)
        ..handlers[Channels.subagents] = ((m, a) => null);
      final port = ExtensionCatalogPort(fake.call);
      final snapshot = HooksSnapshot(
        hooks: [
          _hook({'id': 'h1', 'event': 'E', 'command': 'c'})
        ],
      );

      final runs = <String, Future<dynamic> Function()>{
        'setMcpTrust': () => port.setMcpTrust(
              workspace: _scope,
              serverName: 'server',
              declarationDigest: 'digest',
              trusted: true,
            ),
        'setPluginEnabled': () => port.setPluginEnabled(
              workspace: _scope,
              pluginId: 'p1',
              enabled: true,
            ),
        'setSkillEnabled': () => port.setSkillEnabled(
              projectScope: _scope,
              skillId: 's1',
              enabled: true,
              entryScope: 'user',
            ),
        'saveHooks': () => port.saveHooks(
              workspace: _scope,
              snapshot: snapshot,
              hookId: 'h1',
              enabled: false,
            ),
        'grantHookTrust': () => port.grantHookTrust(
              workspace: _scope,
              bundleDigest: 'b',
              hookDeclarationDigest: 'h',
            ),
        'setOutputStyle': () => port.setActiveStyle(styleId: 'default'),
        'setAgentEnabled': () =>
            port.setAgentEnabled(agentId: 'u1', enabled: true),
        'setBuiltInAgentModel': () => port.setBuiltInAgentModel(
              agentName: 'general-purpose',
              modelSelection: null,
            ),
        'setPluginAgentModel': () => port.setPluginAgentModel(
              agentId: 'plugin:reviewer',
              modelSelection: null,
            ),
        'createSubagent': () =>
            port.createSubagent(config: const {'name': 'code-reviewer'}),
        'updateSubagent': () => port.updateSubagent(
              agentId: 'u1',
              config: const {'name': 'code-reviewer'},
              oldFilePath: '/agents/code-reviewer.md',
            ),
        'deleteSubagent': () => port.deleteSubagent(
              agentId: 'u1',
              filePath: '/agents/code-reviewer.md',
            ),
      };
      for (final entry in runs.entries) {
        fake.calls.clear();
        await entry.value();
        await entry.value();
        final expected = ExtensionCatalogPort.opCandidates[entry.key]!;
        expect(fake.calls.map((c) => c.$2).toSet(), {expected.single},
            reason: '${entry.key} must use only its confirmed method');
      }
    });
  });

  group('mcpStatuses', () {
    test('always sends mode=status with the flat workspace scope', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {'statuses': {}};
      final port = ExtensionCatalogPort(fake.call);

      await port.mcpStatuses(workspace: _scope);

      final call = fake.calls.single;
      expect(call.$1, Channels.mcpSync);
      expect(call.$2, 'listWorkspaceMcpServerStatuses');
      final payload = call.$3.single as Map;
      expect(payload, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
        'mode': 'status',
      });
      expect(payload.containsKey('workspace'), isFalse,
          reason: 'the nested workspace ref is the desktop-internal schema');
    });

    test('parses workspaceTrust, sourcePaths, optional scope and bad values',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {
            'statuses': {
              'gate0-probe-mcp': {
                'status': 'disabled',
                'workspaceTrust': {
                  'declarationDigest': 'digest',
                  'sourcePaths': [
                    '/repo/.zcode/config.json',
                    '',
                    7,
                  ],
                  'display': 'cmd',
                  'trusted': false,
                  'configuredEnabled': false,
                  'transport': 'stdio',
                },
                'transport': 'stdio',
                'toolCount': 0,
                'updatedAt': 'u',
              },
              'user-level': {
                'status': 'connected',
                'transport': 'http',
              },
              'bad-trust': {
                'status': 'connected',
                'workspaceTrust': 'not-a-map',
              },
              'legacy': {
                'status': 'untrusted',
                'scope': 'workspace',
              },
            },
          };
      final port = ExtensionCatalogPort(fake.call);

      final statuses = await port.mcpStatuses(workspace: _scope);

      expect(statuses.map((s) => s.name),
          ['gate0-probe-mcp', 'user-level', 'bad-trust', 'legacy']);
      final project = statuses.first;
      expect(project.workspaceTrust, isNotNull);
      expect(project.workspaceTrust!.declarationDigest, 'digest');
      expect(project.workspaceTrust!.sourcePaths, ['/repo/.zcode/config.json']);
      expect(project.workspaceTrust!.display, 'cmd');
      expect(project.workspaceTrust!.trusted, isFalse);
      expect(project.workspaceTrust!.configuredEnabled, isFalse);
      expect(project.workspaceTrust!.transport, 'stdio');
      expect(project.workspaceTrust!.hasDigest, isTrue);
      expect(project.scope, isNull, reason: '4.0.0 emits no scope');
      expect(statuses[1].workspaceTrust, isNull);
      expect(statuses[2].workspaceTrust, isNull);
      expect(statuses[3].scope, 'workspace');
    });

    test('workspaceTrust defaults fail closed', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {
            'statuses': {
              'empty': {'status': 'connected', 'workspaceTrust': {}},
            },
          };
      final port = ExtensionCatalogPort(fake.call);

      final trust =
          (await port.mcpStatuses(workspace: _scope)).single.workspaceTrust!;

      expect(trust.declarationDigest, '');
      expect(trust.sourcePaths, isEmpty);
      expect(trust.display, '');
      expect(trust.trusted, isFalse);
      expect(trust.configuredEnabled, isTrue);
      expect(trust.transport, isNull);
      expect(trust.hasDigest, isFalse);
    });

    test('tolerates a non-record answer as empty', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {'statuses': []};
      final port = ExtensionCatalogPort(fake.call);

      expect(await port.mcpStatuses(workspace: _scope), isEmpty);
    });

    test('setMcpTrust sends the flat payload and parses the result', () async {
      final fake = FakeDesktop();
      var answer = <String, dynamic>{'accepted': true};
      fake.handlers[Channels.mcpSync] = (method, args) => answer;
      final port = ExtensionCatalogPort(fake.call);

      final result = await port.setMcpTrust(
        workspace: _scope,
        serverName: 'server',
        declarationDigest: 'digest',
        trusted: true,
      );

      final call = fake.calls.single;
      expect(call.$1, Channels.mcpSync);
      expect(call.$2, 'setWorkspaceMcpTrust');
      expect(call.$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
        'serverName': 'server',
        'declarationDigest': 'digest',
        'trusted': true,
      });
      expect(result.accepted, isTrue);
      expect(result.reasonCode, isNull);

      answer = <String, dynamic>{
        'accepted': false,
        'reasonCode': 'workspace_mcp_declaration_changed',
      };
      final refused = await port.setMcpTrust(
        workspace: _scope,
        serverName: 'server',
        declarationDigest: 'digest',
        trusted: true,
      );
      expect(refused.accepted, isFalse);
      expect(refused.reasonCode, 'workspace_mcp_declaration_changed');
    });
  });

  group('mcpTrustActionable', () {
    const project = {'workspacePath': '/repo'};

    test('trust + digest + sourcePaths ownership decide the switch', () {
      expect(mcpTrustActionable(_mcp(trust: _trust()), project), isTrue);
      expect(
        mcpTrustActionable(
          _mcp(status: 'untrusted', trust: _trust()),
          project,
        ),
        isTrue,
        reason: 'untrusted still gets a switch to grant trust',
      );
      expect(mcpTrustActionable(_mcp(), project), isFalse,
          reason: 'user-level entries carry no trust block');
      expect(mcpTrustActionable(_mcp(trust: _trust(digest: '')), project),
          isFalse);
      expect(
        mcpTrustActionable(_mcp(status: 'disabled', trust: _trust()), project),
        isFalse,
      );
      expect(
        mcpTrustActionable(
          _mcp(trust: _trust(configuredEnabled: false)),
          project,
        ),
        isFalse,
      );
      expect(
        mcpTrustActionable(_mcp(scope: 'user', trust: _trust()), project),
        isFalse,
        reason: 'legacy scope is a compatibility guard only',
      );
      expect(
        mcpTrustActionable(
          _mcp(scope: 'workspace', trust: _trust()),
          project,
        ),
        isTrue,
      );
    });

    test('sourcePaths must belong to the current project', () {
      expect(
        mcpTrustActionable(
          _mcp(trust: _trust(sourcePaths: const [])),
          project,
        ),
        isFalse,
        reason: 'empty sourcePaths fail closed',
      );
      expect(
        mcpTrustActionable(
          _mcp(trust: _trust(sourcePaths: const ['/other/config.json'])),
          project,
        ),
        isFalse,
      );
      expect(
        mcpTrustActionable(
          _mcp(trust: _trust(sourcePaths: const ['/repo2/config.json'])),
          project,
        ),
        isFalse,
        reason: '/repo must not match /repo2',
      );
      expect(
        mcpTrustActionable(
          _mcp(trust: _trust(sourcePaths: const ['/repo-other/config.json'])),
          project,
        ),
        isFalse,
      );
      expect(
        mcpTrustActionable(
          _mcp(trust: _trust(sourcePaths: const ['/repo'])),
          project,
        ),
        isTrue,
        reason: 'an exact project path is inside the project',
      );
      expect(
        mcpTrustActionable(
          _mcp(
            trust: _trust(
              sourcePaths: const ['/repo/.zcode/config.json'],
            ),
          ),
          const {'workspacePath': '/repo/'},
        ),
        isTrue,
        reason: 'trailing separators are normalized',
      );
      expect(
        mcpTrustActionable(
          _mcp(
            trust: _trust(
              sourcePaths: const ['c:/repo/.zcode/config.json'],
            ),
          ),
          const {'workspacePath': r'C:\Repo'},
        ),
        isTrue,
        reason: 'separators and case are normalized',
      );
      expect(
        mcpTrustActionable(_mcp(trust: _trust()), const {}),
        isFalse,
        reason: 'no project path means no ownership proof',
      );
    });
  });

  group('plugins', () {
    test('reads and writes use the user scope', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.pluginManagement] = (method, args) => {
            'plugins': [
              {'id': 'p1', 'name': 'Anet', 'enabled': true},
            ],
            'diagnostics': [],
          };
      final port = ExtensionCatalogPort(fake.call);

      final catalog = await port.plugins(workspace: _scope);

      final read = fake.calls.single;
      expect(read.$2, 'listPlugins');
      expect(read.$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
        'configScope': 'user',
      });
      expect(catalog.plugins.single.id, 'p1');

      final write = await port.setPluginEnabled(
        workspace: _scope,
        pluginId: 'p1',
        enabled: false,
      );
      final writeCall = fake.calls.last;
      expect(writeCall.$2, 'setPluginEnabled');
      expect(writeCall.$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
        'pluginId': 'p1',
        'enabled': false,
        'scope': 'user',
      });
      expect(write.enabled, isNull);
      expect(write.plugin, isNull);
    });

    test('unwraps {plugins, diagnostics} and keeps optional origins', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.pluginManagement] = (method, args) => {
            'plugins': [
              {
                'id': 'p1',
                'name': 'Anet',
                'version': '1.2.0',
                'description': 'd',
                'enabled': true,
                'enabledSource': 'user',
              },
              {
                'id': 'p2',
                'name': 'Plain',
                'enabled': false,
              },
              {'name': 'no id'},
            ],
            'diagnostics': [
              {
                'code': 'c',
                'message': 'm',
                'pluginId': 'p1',
                'severity': 'warn',
              },
            ],
          };
      final port = ExtensionCatalogPort(fake.call);

      final catalog = await port.plugins(workspace: _scope);

      expect(catalog.plugins.map((p) => p.id), ['p1', 'p2']);
      expect(catalog.plugins.first.enabledSource, 'user');
      expect(catalog.plugins.first.version, '1.2.0');
      expect(catalog.plugins.last.enabledSource, isNull);
      expect(catalog.diagnostics.single.pluginId, 'p1');
      expect(catalog.diagnostics.single.severity, 'warn');
    });

    test('echoes {plugin, enabled} and leaves omitted fields null', () async {
      final fake = FakeDesktop();
      var answer = <String, dynamic>{
        'plugin': {'id': 'p1', 'name': 'Anet', 'enabled': false},
        'enabled': false,
      };
      fake.handlers[Channels.pluginManagement] = (method, args) => answer;
      final port = ExtensionCatalogPort(fake.call);

      final first = await port.setPluginEnabled(
          workspace: _scope, pluginId: 'p1', enabled: false);
      expect(first.enabled, isFalse);
      expect(first.plugin?.id, 'p1');

      answer = <String, dynamic>{};
      final second = await port.setPluginEnabled(
          workspace: _scope, pluginId: 'p1', enabled: true);
      expect(second.enabled, isNull);
      expect(second.plugin, isNull);
    });
  });

  group('skills', () {
    test(
        'parses the {skills, capability, diagnostics} envelope and ignores '
        'body', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.skills] = (method, args) => {
            'skills': [
              {
                'id': 'glm:user:triage:hash',
                'name': 'triage',
                'path': '/skills/triage',
                'scope': 'user',
                'description': 'd',
                'argumentHint': 'hint',
                'enabled': true,
                'pluginName': 'triage-pack',
                'pluginId': 'triage-pack@market',
                'body': 'x' * 1024,
              },
              {'id': 'no-name', 'name': ''},
              'junk',
            ],
            'capability': {'large': true},
            'diagnostics': ['large'],
          };
      final port = ExtensionCatalogPort(fake.call);

      final skills = await port.skills(workspace: _scope);

      expect(skills, hasLength(1));
      final skill = skills.single;
      expect(skill, isA<SkillEntry>());
      expect(skill.id, 'glm:user:triage:hash');
      expect(skill.scope, 'user');
      expect(skill.enabled, isTrue);
      expect(skill.pluginName, 'triage-pack');
      expect(skill.pluginId, 'triage-pack@market');
      expect(fake.calls.single.$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
        'provider': 'glm',
      });
    });

    test('accepts a bare list answer', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.skills] = (method, args) => [
            {
              'id': 's1',
              'name': 'one',
              'scope': 'plugin',
              'enabled': false,
              'pluginName': 'pack',
            },
          ];
      final port = ExtensionCatalogPort(fake.call);

      final skills = await port.skills(workspace: _scope);

      expect(skills.single.name, 'one');
      expect(skills.single.scope, 'plugin');
      expect(skills.single.pluginName, 'pack');
      expect(skills.single.pluginId, isNull);
      expect(skills.single.enabled, isFalse);
    });

    test('setSkillEnabled sends provider and the entry scope', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.skills] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);

      await port.setSkillEnabled(
        projectScope: _scope,
        skillId: 's1',
        enabled: true,
        entryScope: 'user',
      );

      final call = fake.calls.single;
      expect(call.$1, Channels.skills);
      expect(call.$2, 'setEnabled');
      expect(call.$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
        'provider': 'glm',
        'scope': 'user',
        'skillId': 's1',
        'enabled': true,
      });

      await port.setSkillEnabled(
        projectScope: _scope,
        skillId: 's2',
        enabled: false,
      );
      expect((fake.calls.last.$3.single as Map).containsKey('scope'), isFalse);
    });
  });

  group('hooks', () {
    test('read and write payloads carry the real workspace path as identity',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.hooks] = (method, args) => switch (method) {
            'loadHooks' => {'hooks': <Object>[]},
            'saveHooks' => null,
            'grantWorkspaceHookTrust' => {'accepted': true},
            _ => throw StateError('unexpected $method'),
          };
      final port = ExtensionCatalogPort(fake.call);

      await port.hooks(workspace: const {'workspacePath': '/repo'});
      await port.hooks(workspace: _scope);
      final snapshot = HooksSnapshot(
        hooks: [
          _hook({'id': 'h1', 'event': 'E', 'command': 'c'})
        ],
      );
      await port.saveHooks(
        workspace: const {'workspacePath': '/repo'},
        snapshot: snapshot,
        hookId: 'h1',
        enabled: false,
      );
      await port.grantHookTrust(
        workspace: const {'workspacePath': '/repo'},
        bundleDigest: 'b',
        hookDeclarationDigest: 'h',
      );

      expect(fake.calls[0].$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': '/repo',
      });
      expect(fake.calls[1].$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
      });
      expect((fake.calls[2].$3.single as Map)['workspaceIdentity'], '/repo');
      expect((fake.calls[3].$3.single as Map)['workspaceIdentity'], '/repo');
    });

    test('parses the 4.0.0 location / workspaceHook shape', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.hooks] = (method, args) => {
            'hooks': [
              {
                'id': 'workspace-hook-0-PreToolUse-0-0',
                'event': 'PreToolUse',
                'command': 'python /repo/.zcode/hooks/pre.py',
                'matcher': '*',
                'enabled': true,
                'editable': true,
                'configuredState': {'sourceRootEnabled': true},
                'workspaceHook': {
                  'sourceRootEnabled': true,
                  'declarationEnabled': true,
                  'runtimeHooksEnabled': true,
                  'configuredEnabled': true,
                  'sourcePath': '/repo/.zcode/config.json',
                  'reviewItemId': 'workspace-hook-0-PreToolUse-0-0',
                  'sourceFileIndex': 0,
                  'workspaceIdentity': '/repo',
                  'bundleDigest': 'bundle',
                  'hookDeclarationDigest': 'decl',
                  'trustState': 'pending_trust',
                  'scriptUnavailable': true,
                },
                'location': {
                  'source': 'zcode',
                  'scope': 'project',
                  'directoryPath': '/repo/.zcode',
                  'projectPath': '/repo',
                },
              },
              {
                'id': 'user-hook',
                'event': 'Stop',
                'command': 'echo stop',
                'enabled': true,
                'editable': true,
                'location': {'source': 'claude', 'scope': 'user'},
              },
            ],
            'hooksEnabled': true,
            'workspaceHookSnapshot': {'schemaVersion': 1},
          };
      final port = ExtensionCatalogPort(fake.call);

      final snapshot = await port.hooks(workspace: _scope);

      expect(snapshot.complete, isTrue);
      expect(snapshot.hooksEnabled, isTrue);
      expect(snapshot.workspaceHookSnapshot, {'schemaVersion': 1});
      expect(snapshot.hooks, hasLength(2));
      final project = snapshot.hooks.first;
      expect(project.isProject, isTrue);
      expect(project.isZcode, isTrue);
      expect(project.location?.source, 'zcode');
      expect(project.location?.directoryPath, '/repo/.zcode');
      expect(project.location?.projectPath, '/repo');
      expect(project.workspaceHook?.workspaceIdentity, '/repo');
      expect(project.workspaceHook?.bundleDigest, 'bundle');
      expect(project.workspaceHook?.hookDeclarationDigest, 'decl');
      expect(project.workspaceHook?.reviewItemId,
          'workspace-hook-0-PreToolUse-0-0');
      expect(project.workspaceHook?.sourceFileIndex, 0);
      expect(project.workspaceHook?.trustState, 'pending_trust');
      expect(project.raw['workspaceHook'], contains('scriptUnavailable'));
      expect(project.needsTrust, isTrue);
      expect(project.hasTrustDigests, isTrue);
      expect(project.canTrust, isTrue);
      expect(project.canTrustIn(_scope), isTrue);
      expect(project.canToggle, isFalse,
          reason: 'a pending-trust hook shows the trust button, not a toggle');
      expect(snapshot.hooks.last.isProject, isFalse);
      expect(snapshot.hooks.last.isZcode, isFalse);
    });

    test('editable defaults follow the desktop source rules', () {
      final noLocation = _hook({'id': 'h1', 'event': 'E', 'command': 'c'});
      expect(noLocation.location, isNull);
      expect(noLocation.editable, isTrue);
      expect(noLocation.isZcode, isTrue);
      expect(noLocation.canToggle, isTrue);

      final zcode = _hook({
        'id': 'h2',
        'event': 'E',
        'command': 'c',
        'location': {'source': 'zcode', 'scope': 'project'},
      });
      expect(zcode.editable, isTrue);

      final claude = _hook({
        'id': 'h3',
        'event': 'E',
        'command': 'c',
        'location': {'source': 'claude', 'scope': 'user'},
      });
      expect(claude.editable, isFalse);
      expect(claude.canToggle, isFalse);

      final explicit = _hook({
        'id': 'h4',
        'event': 'E',
        'command': 'c',
        'editable': false,
        'location': {'source': 'zcode', 'scope': 'project'},
      });
      expect(explicit.editable, isFalse);
      expect(explicit.canToggle, isFalse);

      final legacy = _hook({
        'id': 'h5',
        'event': 'E',
        'command': 'c',
        'location': 'workspace',
      });
      expect(legacy.location, isNull);
      expect(legacy.raw['location'], 'workspace');
      expect(legacy.editable, isFalse);
      expect(legacy.isZcode, isFalse);
      expect(legacy.canToggle, isFalse);
    });

    test('trust gates require a trustable state and both digests', () {
      HookEntry hook(Map<String, dynamic> workspaceHook) => _hook({
            'id': 'h1',
            'event': 'E',
            'command': 'c',
            'workspaceHook': workspaceHook,
          });

      final pending = hook({
        'bundleDigest': 'b',
        'hookDeclarationDigest': 'd',
        'trustState': 'pending_trust',
      });
      expect(pending.needsTrust, isTrue);
      expect(pending.canTrust, isTrue);

      expect(
        hook({
          'hookDeclarationDigest': 'd',
          'trustState': 'pending_trust',
        }).canTrust,
        isFalse,
      );
      expect(
        hook({
          'bundleDigest': 'b',
          'trustState': 'pending_trust',
        }).canTrust,
        isFalse,
      );
      final blocked = hook({
        'bundleDigest': 'b',
        'hookDeclarationDigest': 'd',
        'trustState': 'blocked_untrusted',
      });
      expect(blocked.needsTrust, isTrue);
      expect(blocked.canTrust, isFalse);
      expect(
        hook({
          'bundleDigest': 'b',
          'hookDeclarationDigest': 'd',
          'trustState': 'blocked_policy',
        }).canTrust,
        isFalse,
      );
      final trusted = hook({
        'bundleDigest': 'b',
        'hookDeclarationDigest': 'd',
        'trustState': 'trusted_persistent',
      });
      expect(trusted.needsTrust, isFalse);
      expect(trusted.canTrust, isFalse);
      expect(trusted.canToggle, isTrue);
      final unknown = hook({
        'bundleDigest': 'b',
        'hookDeclarationDigest': 'd',
        'trustState': 'weird',
      });
      expect(unknown.needsTrust, isTrue);
      expect(unknown.canTrust, isFalse);
      expect(
        hook({
          'bundleDigest': 'b',
          'hookDeclarationDigest': 'd',
        }).canTrust,
        isFalse,
      );
    });

    test('canTrustIn compares the real workspace path, null identity allowed',
        () {
      HookEntry hook(String? identity) => _hook({
            'id': 'h1',
            'event': 'E',
            'command': 'c',
            'workspaceHook': {
              'workspaceIdentity': identity,
              'bundleDigest': 'b',
              'hookDeclarationDigest': 'd',
              'trustState': 'pending_trust',
            },
          });

      expect(hook(null).canTrustIn(const {'workspacePath': '/repo'}), isTrue);
      expect(
          hook('/repo').canTrustIn(const {'workspacePath': '/repo'}), isTrue);
      expect(
        hook(r'C:\Repo').canTrustIn(const {'workspacePath': 'c:/repo'}),
        isTrue,
      );
      expect(
          hook('/repo2').canTrustIn(const {'workspacePath': '/repo'}), isFalse);
      expect(
          hook('/repo').canTrustIn(const {'workspacePath': '/repo2'}), isFalse);
      expect(hook('/repo').canTrustIn(const {}), isFalse);
      expect(
        hook('/repo').canTrustIn(const {'workspacePath': '/repo/'}),
        isTrue,
      );
    });

    test('HooksSnapshot.complete is false for any unreadable entry', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.hooks] = (method, args) => {
            'hooks': [
              {'id': 'good', 'event': 'E', 'command': 'c'},
              'junk',
              {'event': 'no id'},
            ],
          };
      final port = ExtensionCatalogPort(fake.call);

      final snapshot = await port.hooks(workspace: _scope);

      expect(snapshot.complete, isFalse);
      expect(snapshot.hooks.map((h) => h.id), ['good']);

      fake.handlers[Channels.hooks] = (method, args) => {'hooks': 'junk'};
      expect((await port.hooks(workspace: _scope)).complete, isFalse);
      fake.handlers[Channels.hooks] = (method, args) => 'junk';
      expect((await port.hooks(workspace: _scope)).complete, isFalse);
    });

    test('saveHooks sends the complete snapshot with only the target enabled',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.hooks] = (method, args) => {
            'hooks': [
              {
                'id': 'h1',
                'event': 'E1',
                'command': 'c1',
                'enabled': true,
                'matcher': '*',
              },
              {
                'id': 'h2',
                'event': 'E2',
                'command': 'c2',
                'enabled': true,
              },
            ],
          };
      final port = ExtensionCatalogPort(fake.call);
      final snapshot = await port.hooks(workspace: _scope);

      fake.handlers[Channels.hooks] = (method, args) => null;
      await port.saveHooks(
        workspace: const {'workspacePath': '/repo'},
        snapshot: snapshot,
        hookId: 'h1',
        enabled: false,
      );

      final call = fake.calls.last;
      expect(call.$2, 'saveHooks');
      final payload = call.$3.single as Map;
      expect(payload['workspacePath'], '/repo');
      expect(payload['workspaceIdentity'], '/repo');
      final hooks = payload['hooks'] as List;
      expect(hooks, hasLength(2));
      expect(hooks[0], containsPair('id', 'h1'));
      expect(hooks[0], containsPair('enabled', false));
      expect(hooks[0], containsPair('matcher', '*'));
      expect(hooks[1], containsPair('id', 'h2'));
      expect(hooks[1], containsPair('enabled', true),
          reason: 'only the target entry changes');
    });

    test('saveHooks refuses an incomplete snapshot or an unknown target',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.hooks] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);
      final hook = _hook({'id': 'h1', 'event': 'E', 'command': 'c'});

      await expectLater(
        port.saveHooks(
          workspace: _scope,
          snapshot: const HooksSnapshot(complete: false),
          hookId: 'h1',
          enabled: false,
        ),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        port.saveHooks(
          workspace: _scope,
          snapshot: HooksSnapshot(hooks: [hook]),
          hookId: 'other',
          enabled: false,
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(fake.calls, isEmpty, reason: 'fail before any RPC');
    });

    test('grantHookTrust sends both digests and parses the result', () async {
      final fake = FakeDesktop();
      var answer = <String, dynamic>{
        'accepted': true,
        'reasonCode': 'workspace_hooks_snapshot_mismatch',
      };
      fake.handlers[Channels.hooks] = (method, args) => answer;
      final port = ExtensionCatalogPort(fake.call);

      final result = await port.grantHookTrust(
        workspace: const {'workspacePath': '/repo'},
        bundleDigest: 'bundle',
        hookDeclarationDigest: 'decl',
      );

      final call = fake.calls.single;
      expect(call.$1, Channels.hooks);
      expect(call.$2, 'grantWorkspaceHookTrust');
      expect(call.$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': '/repo',
        'bundleDigest': 'bundle',
        'hookDeclarationDigest': 'decl',
      });
      expect(result.accepted, isTrue);
      expect(result.reasonCode, 'workspace_hooks_snapshot_mismatch');

      answer = <String, dynamic>{};
      final refused = await port.grantHookTrust(
        workspace: _scope,
        bundleDigest: 'bundle',
        hookDeclarationDigest: 'decl',
      );
      expect(refused.accepted, isFalse);
      expect(refused.reasonCode, isNull);
    });
  });

  group('outputStyles', () {
    test('lists styles without arguments', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.outputStyle] = (method, args) => {
            'styles': [
              {
                'id': 's1',
                'name': 'Concise',
                'description': 'short',
                'content': 'c',
                'enabled': true,
                'isBuiltIn': true,
              },
              {'name': 'no id'},
            ],
          };
      final port = ExtensionCatalogPort(fake.call);

      final styles = await port.outputStyles();

      final call = fake.calls.single;
      expect(call.$2, 'listStyles');
      expect(call.$3, isEmpty);
      expect(styles.single.name, 'Concise');
      expect(styles.single.isBuiltIn, isTrue);
      expect(styles.single.enabled, isTrue);
    });

    test('setActiveStyle sends only styleId and ignores the answer', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.outputStyle] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);

      await port.setActiveStyle(styleId: 'explanatory');

      final call = fake.calls.single;
      expect(call.$1, Channels.outputStyle);
      expect(call.$2, 'setActiveStyle');
      expect(call.$3.single, {'styleId': 'explanatory'});
    });
  });

  group('degradation', () {
    test('an unknown read method maps to ExtensionUnsupportedException',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.hooks] = (method, args) => throw missing(method);
      final port = ExtensionCatalogPort(fake.call);

      await expectLater(
        port.hooks(workspace: _scope),
        throwsA(isA<ExtensionUnsupportedException>()
            .having((e) => e.op, 'op', 'hooks')
            .having((e) => e.channel, 'channel', Channels.hooks)),
      );
    });

    test('an unknown write method maps to ExtensionUnsupportedException',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.outputStyle] =
          (method, args) => throw missing(method);
      final port = ExtensionCatalogPort(fake.call);

      await expectLater(
        port.setActiveStyle(styleId: 'default'),
        throwsA(isA<ExtensionUnsupportedException>()
            .having((e) => e.op, 'op', 'setOutputStyle')
            .having((e) => e.channel, 'channel', Channels.outputStyle)),
      );
    });

    test('validation errors surface verbatim instead of advancing', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.pluginManagement] = (method, args) =>
          throw ChannelRpcError('expected string, received undefined', null);
      final port = ExtensionCatalogPort(fake.call);

      await expectLater(
        port.plugins(workspace: _scope),
        throwsA(isA<ChannelRpcError>()
            .having((e) => e.message, 'message', contains('expected string'))),
      );
      expect(fake.calls, hasLength(1));
    });

    test('probes stay per channel: a plugin method never rides mcp-sync',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {'statuses': {}};
      fake.handlers[Channels.pluginManagement] =
          (method, args) => {'plugins': [], 'diagnostics': []};
      final port = ExtensionCatalogPort(fake.call);

      await port.mcpStatuses(workspace: _scope);
      await port.plugins(workspace: _scope);

      expect(fake.calls.map((c) => (c.$1, c.$2)), [
        (Channels.mcpSync, 'listWorkspaceMcpServerStatuses'),
        (Channels.pluginManagement, 'listPlugins'),
      ]);
    });
  });

  group('subagents (official 4.2.0 management surface)', () {
    test('list sends one workspace object plus mode and parses every field',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) {
        expect(method, 'list');
        expect(args.single, {
          'workspacePath': '/repo',
          'workspaceIdentity': 'repo-id',
          'mode': 'allRuntimeScopes',
        });
        return {
          'agents': [
            {
              'id': 'built-in:general-purpose',
              'name': 'general-purpose',
              'description': 'General-purpose agent',
              'scope': 'built-in',
              'source': 'built-in',
              'enabled': true,
              'readOnly': true,
              'path': 'built-in:general-purpose',
              'modelSelection': {
                'providerId': 'glm',
                'modelId': 'glm-5.2',
                'options': {'reasoningLevel': 'high', 'extra': 1},
              },
              'modelSelectionOverride': null,
              'inheritParentModel': true,
              'systemPrompt': '',
              'tools': ['*', 7],
              'color': 'blue',
              'injectAgentsMd': true,
            },
            {
              'id': 'plugin:reviewer',
              'name': 'reviewer',
              'scope': 'plugin',
              'source': 'plugin',
              'enabled': true,
              'readOnly': true,
              'path': 'plugin:reviewer',
              'modelSelectionOverride': {
                'providerId': 'kimi',
                'modelId': 'moonshot-v2',
              },
              'injectAgentsMd': 'yes',
              'tools': 'not-a-list',
            },
          ],
          'capability': {
            'userScopeAvailable': false,
            'userScopeReason': 'desktop_only',
          },
          'diagnostics': [
            {
              'code': 'agent_read_failed',
              'message': 'migration failed',
              'path': '/agents',
            },
          ],
        };
      };
      final port = ExtensionCatalogPort(fake.call);

      final view = await port.subagents(workspace: _scope);

      expect(view.agents, hasLength(2));
      final builtIn = view.agents.first;
      expect(builtIn.id, 'built-in:general-purpose');
      expect(builtIn.scope, 'built-in');
      expect(builtIn.group, 'built-in');
      expect(builtIn.enabled, isTrue);
      expect(builtIn.readOnly, isTrue);
      expect(builtIn.path, 'built-in:general-purpose');
      expect(builtIn.inheritParentModel, isTrue);
      expect(builtIn.modelSelection!.composite, 'glm/glm-5.2');
      expect(builtIn.modelSelection!.reasoningLevel, 'high');
      expect(builtIn.explicitModelSelection!.composite, 'glm/glm-5.2');
      expect(builtIn.tools, ['*']);
      expect(builtIn.color, 'blue');
      expect(builtIn.injectAgentsMd, isTrue);
      expect(builtIn.raw['description'], 'General-purpose agent');
      final plugin = view.agents.last;
      expect(plugin.group, 'plugin');
      expect(plugin.modelSelection, isNull);
      expect(plugin.explicitModelSelection!.composite, 'kimi/moonshot-v2');
      expect(plugin.injectAgentsMd, isNull,
          reason: 'a non-bool value degrades to null');
      expect(plugin.tools, isNull, reason: 'a non-list value degrades to null');
      expect(view.userScopeAvailable, isFalse);
      expect(view.userScopeReason, 'desktop_only');
      expect(view.diagnostics.single.code, 'agent_read_failed');
      expect(view.diagnostics.single.message, 'migration failed');
      expect(view.diagnostics.single.path, '/agents');
      expect(fake.calls.single.$3.single, isA<Map>());
    });

    test('capability defaults to available when missing or malformed',
        () async {
      for (final capability in <Object?>[
        null,
        'desktop',
        {'userScopeAvailable': 'yes', 'userScopeReason': 7},
      ]) {
        final fake = FakeDesktop();
        fake.handlers[Channels.subagents] = (method, args) => {
              'agents': <Object>[],
              if (capability != null) 'capability': capability,
            };
        final port = ExtensionCatalogPort(fake.call);

        final view = await port.subagents(workspace: _scope);

        expect(view.userScopeAvailable, isTrue,
            reason: 'missing / malformed capability reads as available');
        expect(view.agents, isEmpty);
      }
    });

    test('setAgentEnabled sends exactly {agentId, enabled}', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);

      await port.setAgentEnabled(agentId: 'u1', enabled: false);

      final call = fake.calls.single;
      expect(call.$1, Channels.subagents);
      expect(call.$2, 'setEnabled');
      final payload = call.$3.single as Map<String, dynamic>;
      expect(payload, {'agentId': 'u1', 'enabled': false});
      // Negative assertions: no scope / name / config bleed into setEnabled.
      expect(payload.keys.toSet(), {'agentId', 'enabled'});
      expect(payload.containsKey('scope'), isFalse);
      expect(payload.containsKey('name'), isFalse);
      expect(payload.containsKey('config'), isFalse);
    });

    test('setBuiltInAgentModel sends {agentName, modelSelection, '
        'inheritParentModel}', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);

      await port.setBuiltInAgentModel(agentName: 'general-purpose');
      await port.setBuiltInAgentModel(
        agentName: 'Explore',
        modelSelection: {
          'providerId': 'glm',
          'modelId': 'glm-5.2',
          'options': {'reasoningLevel': 'high'},
        },
      );
      await port.setBuiltInAgentModel(
        agentName: 'Explore',
        inheritParentModel: true,
      );

      expect(fake.calls.map((c) => c.$2).toSet(), {'setBuiltInModelOverride'});
      final clear = fake.calls[0].$3.single as Map<String, dynamic>;
      expect(clear, {
        'agentName': 'general-purpose',
        'modelSelection': null,
        'inheritParentModel': false,
      });
      final set = fake.calls[1].$3.single as Map<String, dynamic>;
      expect(set['modelSelection'], {
        'providerId': 'glm',
        'modelId': 'glm-5.2',
        'options': {'reasoningLevel': 'high'},
      });
      final follow = fake.calls[2].$3.single as Map<String, dynamic>;
      expect(follow, {
        'agentName': 'Explore',
        'modelSelection': null,
        'inheritParentModel': true,
      });
      for (final call in fake.calls) {
        final payload = call.$3.single as Map<String, dynamic>;
        expect(payload.keys.toSet(),
            {'agentName', 'modelSelection', 'inheritParentModel'});
        expect(payload.containsKey('agentId'), isFalse);
        expect(payload.containsKey('scope'), isFalse);
      }
    });

    test('setPluginAgentModel sends {agentId, modelSelection}', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);

      await port.setPluginAgentModel(agentId: 'plugin:reviewer');
      await port.setPluginAgentModel(
        agentId: 'plugin:reviewer',
        modelSelection: {'providerId': 'glm', 'modelId': 'glm-5.2'},
      );

      final first = fake.calls[0].$3.single as Map<String, dynamic>;
      expect(first, {'agentId': 'plugin:reviewer', 'modelSelection': null});
      final second = fake.calls[1].$3.single as Map<String, dynamic>;
      expect(second['modelSelection'],
          {'providerId': 'glm', 'modelId': 'glm-5.2'});
      for (final call in fake.calls) {
        expect(call.$2, 'setPluginAgentModelOverride');
        final payload = call.$3.single as Map<String, dynamic>;
        expect(payload.keys.toSet(), {'agentId', 'modelSelection'});
        expect(payload.containsKey('agentName'), isFalse);
        expect(payload.containsKey('inheritParentModel'), isFalse);
      }
    });

    test('createSubagent sends {config, scope} without a file path', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);
      const config = {
        'name': 'code-reviewer',
        'description': 'reviews code',
        'systemPrompt': 'be strict',
        'tools': ['*'],
        'color': 'blue',
        'injectAgentsMd': true,
      };

      await port.createSubagent(config: config);

      final call = fake.calls.single;
      expect(call.$2, 'createAgent');
      final payload = call.$3.single as Map<String, dynamic>;
      expect(payload, {'config': config, 'scope': 'user'});
      expect(payload.keys.toSet(), {'config', 'scope'});
      expect(payload.containsKey('oldFilePath'), isFalse);
      expect(payload.containsKey('agentId'), isFalse);
      expect(payload.containsKey('workspacePath'), isFalse);
    });

    test('updateSubagent sends {agentId, config, oldFilePath}', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);
      const config = {'name': 'code-reviewer', 'systemPrompt': 'updated'};

      await port.updateSubagent(
        agentId: 'u1',
        config: config,
        oldFilePath: '/agents/code-reviewer.md',
      );

      final call = fake.calls.single;
      expect(call.$2, 'updateAgent');
      final payload = call.$3.single as Map<String, dynamic>;
      expect(payload, {
        'agentId': 'u1',
        'config': config,
        'oldFilePath': '/agents/code-reviewer.md',
      });
      expect(payload.keys.toSet(), {'agentId', 'config', 'oldFilePath'});
      expect(payload.containsKey('scope'), isFalse);
      expect(payload.containsKey('workspacePath'), isFalse);
    });

    test('updateSubagent omits an absent or empty oldFilePath', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);
      const config = {'name': 'code-reviewer', 'systemPrompt': 'updated'};

      await port.updateSubagent(agentId: 'u1', config: config);
      await port.updateSubagent(
        agentId: 'u2',
        config: config,
        oldFilePath: '',
      );

      expect(fake.calls, hasLength(2));
      for (final call in fake.calls) {
        final payload = call.$3.single as Map<String, dynamic>;
        expect(payload.keys.toSet(), {'agentId', 'config'},
            reason: 'oldFilePath is wire-optional');
        expect(payload.containsKey('oldFilePath'), isFalse);
        expect(payload.containsKey('scope'), isFalse);
        expect(payload.containsKey('workspacePath'), isFalse);
      }
    });

    test('deleteSubagent sends {agentId, filePath} without config', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) => null;
      final port = ExtensionCatalogPort(fake.call);

      await port.deleteSubagent(
        agentId: 'u1',
        filePath: '/agents/code-reviewer.md',
      );

      final call = fake.calls.single;
      expect(call.$2, 'deleteAgent');
      final payload = call.$3.single as Map<String, dynamic>;
      expect(payload, {
        'agentId': 'u1',
        'filePath': '/agents/code-reviewer.md',
      });
      expect(payload.keys.toSet(), {'agentId', 'filePath'});
      expect(payload.containsKey('config'), isFalse);
      expect(payload.containsKey('oldFilePath'), isFalse);
    });

    test('a missing list method reads as the unsupported classification',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.subagents] = (method, args) =>
          throw missing('list');
      final port = ExtensionCatalogPort(fake.call);

      await expectLater(
        port.subagents(workspace: _scope),
        throwsA(isA<ExtensionUnsupportedException>()
            .having((e) => e.op, 'op', 'subagents')
            .having((e) => e.channel, 'channel', Channels.subagents)),
      );
    });
  });
}
