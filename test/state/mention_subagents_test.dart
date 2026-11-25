import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/connection_params.dart';

import '../helpers/fake_device_session.dart';

/// R7: the desktop handler reads ONE argument object
/// (`{workspacePath, workspaceIdentity?, mode}`); the old empty-array call
/// failed its path normalization and collapsed to an empty list.
RemoteConnectionParams _params() => RemoteConnectionParams.parse(
      'https://zcode.z.ai/remote/v4?sid=s&hash=h&t=1&mid=m&app_version=3.19.1',
    )!;

void main() {
  group('DeviceSession.mentionSubagents wire shape', () {
    test('sends one argument object with the workspace scope and mode',
        () async {
      final fake = FakeDeviceSession(
        deviceId: 'd1',
        params: _params(),
        workspaces: const [
          {'workspacePath': '/repo', 'workspaceIdentity': 'repo-id'},
        ],
        channelHandler: (channel, method, args) async => {
          'agents': [
            {'id': 'a1', 'name': 'Explore', 'description': 'search'},
          ],
        },
      );

      final agents = await fake.mentionSubagents();

      final call = fake.channelCalls.single;
      expect(call.$1, Channels.subagents);
      expect(call.$2, 'list');
      expect(call.$3, hasLength(1),
          reason: 'a single argument object, not an empty array');
      expect(call.$3.single, {
        'workspacePath': '/repo',
        'workspaceIdentity': 'repo-id',
        'mode': 'allRuntimeScopes',
      });
      expect(agents, [
        {'id': 'a1', 'name': 'Explore', 'description': 'search'},
      ]);
      await fake.dispose();
    });

    test('omits workspaceIdentity when the workspace row has none', () async {
      final fake = FakeDeviceSession(
        deviceId: 'd2',
        params: _params(),
        workspaces: const [
          {'workspacePath': '/repo/app'},
        ],
        channelHandler: (channel, method, args) async => {'agents': <Object>[]},
      );

      await fake.mentionSubagents();

      final arg = fake.channelCalls.single.$3.single as Map;
      expect(arg.keys.toSet(), {'workspacePath', 'mode'});
      expect(arg['workspacePath'], '/repo/app');
      expect(arg['mode'], 'allRuntimeScopes');
      await fake.dispose();
    });

    test('no active workspace answers empty without any request', () async {
      final fake = FakeDeviceSession(
        deviceId: 'd3',
        params: _params(),
        workspaces: const [],
        channelHandler: (channel, method, args) async =>
            throw StateError('must not send'),
      );

      expect(await fake.mentionSubagents(), isEmpty);
      expect(fake.channelCalls, isEmpty);
      await fake.dispose();
    });
  });
}
