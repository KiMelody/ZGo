import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/extension_catalog.dart';

/// One channel of the fake desktop: records every (channel, method, args)
/// triple and answers from a per-method table.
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

void main() {
  group('candidate tables', () {
    test('read ops carry no write method name; the write op carries only '
        'its own method', () {
      const writeNames = {
        'setPluginEnabled',
        'saveHooks',
        'setHookEnabled',
        'setOutputStyle',
        'setStyleEnabled',
        'saveMcpToUserDirectory',
        'setWorkspaceMcpTrust',
        'installPlugin',
        'describePlugin',
      };
      for (final op in ExtensionCatalogPort.readOps) {
        final candidates = ExtensionCatalogPort.opCandidates[op]!.toSet();
        expect(candidates.intersection(writeNames), isEmpty,
            reason: 'read op $op must not probe a write method');
      }
      expect(ExtensionCatalogPort.writeOps, ['setPluginEnabled']);
      expect(
        ExtensionCatalogPort.opCandidates['setPluginEnabled'],
        ['setPluginEnabled'],
      );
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
      expect(ExtensionCatalogPort.opChannels['plugins'],
          Channels.pluginManagement);
      expect(ExtensionCatalogPort.opChannels['setPluginEnabled'],
          Channels.pluginManagement);
      expect(ExtensionCatalogPort.opChannels['projectMemories'],
          Channels.memory);
      expect(ExtensionCatalogPort.opChannels['hooks'], Channels.hooks);
      expect(ExtensionCatalogPort.opChannels['outputStyles'],
          Channels.outputStyle);
    });
  });

  group('probe discipline (spec-forced)', () {
    test('every op probes its candidate table in order, then goes straight '
        'to the resolved method', () async {
      final fake = FakeDesktop()
        ..handlers[Channels.mcpSync] = ((m, a) => {'statuses': {}})
        ..handlers[Channels.pluginManagement] =
            ((m, a) => {'plugins': [], 'diagnostics': []})
        ..handlers[Channels.memory] = ((m, a) => <Object>[])
        ..handlers[Channels.hooks] = ((m, a) => {'hooks': <Object>[]})
        ..handlers[Channels.outputStyle] = ((m, a) => {'styles': <Object>[]});
      final port = ExtensionCatalogPort(fake.call);

      final runs = <String, Future<dynamic> Function()>{
        'mcpStatuses': () => port.mcpStatuses(workspace: _scope),
        'plugins': () => port.plugins(workspace: _scope),
        'projectMemories': port.projectMemories,
        'hooks': () => port.hooks(workspace: _scope),
        'outputStyles': port.outputStyles,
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

    test('the single write op probes only its own method', () async {
      final fake = FakeDesktop()
        ..handlers[Channels.pluginManagement] =
            ((m, a) => {'enabled': true});
      final port = ExtensionCatalogPort(fake.call);

      await port.setPluginEnabled(
          workspace: _scope, pluginId: 'p1', enabled: true);
      await port.setPluginEnabled(
          workspace: _scope, pluginId: 'p1', enabled: false);

      expect(fake.calls.map((c) => c.$2).toSet(), {'setPluginEnabled'});
    });
  });

  group('mcpStatuses', () {
    test('probes the candidate table in order, then goes straight to the '
        'resolved method', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {
            'statuses': {
              'codegraph': {
                'status': 'connected',
                'transport': 'stdio',
                'toolCount': 3,
                'updatedAt': '2026-11-22T10:00:00Z',
              },
            },
          };
      final port = ExtensionCatalogPort(fake.call);

      await port.mcpStatuses(workspace: _scope);
      await port.mcpStatuses(workspace: _scope);

      final methods = fake.channelCalls(Channels.mcpSync)
          .map((c) => c.$2)
          .toList();
      // First round probes the table (one candidate here), the second call
      // lands directly on the remembered method — no re-probing.
      expect(methods,
          ['listWorkspaceMcpServerStatuses', 'listWorkspaceMcpServerStatuses']);
    });

    test('normalizes the statuses record to a list and skips bad entries',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {
            'statuses': {
              'calc': {'status': 'failed', 'error': 'boom', 'failureKind': 'x'},
              '': {'status': 'connected'}, // empty key skipped
              'bad': 'not-a-map', // non-map value skipped
              'deja-vu': {
                'status': 'disabled',
                'transport': 'http',
                'toolCount': 0,
                'updatedAt': 'u',
              },
            },
          };
      final port = ExtensionCatalogPort(fake.call);

      final statuses = await port.mcpStatuses(workspace: _scope);

      expect(statuses.map((s) => s.name), ['calc', 'deja-vu']);
      expect(statuses.first.status, 'failed');
      expect(statuses.first.error, 'boom');
      expect(statuses.first.failureKind, 'x');
      expect(statuses.last.transport, 'http');
      expect(statuses.last.toolCount, 0);
      expect(statuses.last.isKnownStatus, isTrue);
    });

    test('tolerates a non-record answer as empty', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {'statuses': []};
      final port = ExtensionCatalogPort(fake.call);

      expect(await port.mcpStatuses(workspace: _scope), isEmpty);
    });

    test('payload is the flattened workspace scope — the keys are spread at '
        'the top level, never nested under `workspace`', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.mcpSync] = (method, args) => {'statuses': {}};
      final port = ExtensionCatalogPort(fake.call);

      await port.mcpStatuses(workspace: _scope);

      final payload = fake.calls.single.$3.single as Map;
      expect(payload, _scope);
      expect(payload.containsKey('workspace'), isFalse,
          reason: 'the nested workspace ref is the desktop-internal schema');
    });
  });

  group('plugins', () {
    test('sends the flat payload with configScope=workspace (no nested '
        'workspace key, no project scope)', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.pluginManagement] =
          (method, args) => {'plugins': [], 'diagnostics': []};
      final port = ExtensionCatalogPort(fake.call);

      await port.plugins(workspace: _scope);

      final call = fake.calls.single;
      expect(call.$1, Channels.pluginManagement);
      expect(call.$2, 'listPlugins');
      final payload = call.$3.single as Map;
      expect(payload['workspacePath'], '/repo');
      expect(payload['configScope'], 'workspace');
      expect(payload.containsKey('workspace'), isFalse);
      expect(payload.containsKey('project'), isFalse);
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
              {'name': 'no id'}, // skipped: no stable id
            ],
            'diagnostics': [
              {'code': 'c', 'message': 'm', 'pluginId': 'p1',
                'severity': 'warn'},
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
  });

  group('setPluginEnabled', () {
    test('sends the flat write payload with scope=workspace', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.pluginManagement] =
          (method, args) => {'plugin': null, 'enabled': true};
      final port = ExtensionCatalogPort(fake.call);

      await port.setPluginEnabled(
          workspace: _scope, pluginId: 'p1', enabled: true);

      final call = fake.calls.single;
      expect(call.$2, 'setPluginEnabled');
      final payload = call.$3.single as Map;
      expect(payload, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
        'pluginId': 'p1',
        'enabled': true,
        'scope': 'workspace',
      });
      expect(payload.containsKey('workspace'), isFalse);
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

  group('projectMemories', () {
    test('sends no argument and parses directories with file members',
        () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.memory] = (method, args) => [
            {
              'id': 'm1',
              'label': 'Repo memory',
              'updatedAt': 'u',
              'files': [
                {
                  'name': 'notes.md',
                  'path': '/repo/.zcode/memory/notes.md',
                  'kind': 'markdown',
                  'size': 12,
                  'updatedAt': 'u2',
                },
                {'path': '/no-name'}, // still a member (name empty)
              ],
            },
            {'label': 'no id'}, // skipped: no stable id
            'junk', // skipped: not a map
          ];
      final port = ExtensionCatalogPort(fake.call);

      final memories = await port.projectMemories();

      final call = fake.calls.single;
      expect(call.$1, Channels.memory);
      expect(call.$2, 'listProjectMemories');
      expect(call.$3, isEmpty);
      expect(memories.single.label, 'Repo memory');
      expect(memories.single.files.map((f) => f.name), ['notes.md', '']);
      expect(memories.single.files.first.kind, 'markdown');
      expect(memories.single.files.first.size, 12);
    });
  });

  group('hooks', () {
    test('payload carries only workspacePath', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.hooks] =
          (method, args) => {'hooks': [], 'hooksEnabled': true};
      final port = ExtensionCatalogPort(fake.call);

      await port.hooks(workspace: _scope);

      final call = fake.calls.single;
      expect(call.$2, 'loadHooks');
      final payload = call.$3.single as Map;
      expect(payload, {'workspacePath': '/repo'});
    });

    test('unwraps {hooks, hooksEnabled} and leaves an omitted switch null',
        () async {
      final fake = FakeDesktop();
      var answer = <String, dynamic>{
        'hooks': [
          {
            'id': 'h1',
            'event': 'PreToolUse',
            'command': 'echo hi',
            'enabled': true,
            'editable': true,
            'configuredState': 'on',
            'location': 'workspace',
          },
        ],
        'hooksEnabled': false,
        'workspaceHookSnapshot': {'schemaVersion': 1},
      };
      fake.handlers[Channels.hooks] = (method, args) => answer;
      final port = ExtensionCatalogPort(fake.call);

      final snapshot = await port.hooks(workspace: _scope);
      expect(snapshot.hooksEnabled, isFalse);
      expect(snapshot.hooks.single.event, 'PreToolUse');
      expect(snapshot.hooks.single.command, 'echo hi');
      expect(snapshot.hooks.single.editable, isTrue);

      answer = {'hooks': <Object>[]};
      final bare = await port.hooks(workspace: _scope);
      expect(bare.hooksEnabled, isNull);
      expect(bare.hooks, isEmpty);
    });
  });

  group('outputStyles', () {
    test('sends no argument and unwraps {styles}', () async {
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
              {'name': 'no id'}, // skipped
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
  });

  group('degradation', () {
    test('an unknown method rethrows (the page turns it into an empty '
        'section)', () async {
      final fake = FakeDesktop();
      fake.handlers[Channels.hooks] = (method, args) => throw missing(method);
      final port = ExtensionCatalogPort(fake.call);

      await expectLater(
        port.hooks(workspace: _scope),
        throwsA(isA<ChannelRpcError>()),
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
      // No probing fallback: the one candidate was the answer.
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
}
