import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/conversation_state.dart';
import 'package:zgo/protocol/extension_catalog.dart';
import 'package:zgo/ui/extensions/extension_search.dart';

SkillEntry _skill({
  String id = 's1',
  String name = 'CodeReview',
  String? description = 'Review changes',
  String? pluginName,
}) =>
    SkillEntry({
      'id': id,
      'name': name,
      'path': '/repo/app/.zcode/skills/$id',
      'scope': 'workspace',
      if (description != null) 'description': description,
      'enabled': true,
      if (pluginName != null) 'pluginName': pluginName,
    });

HookEntry _hook({
  String event = 'PreToolUse',
  String command = 'echo hook',
  String? type,
  String? matcher,
  List<Object?>? args,
  String? directoryPath,
}) =>
    HookEntry.fromMap({
      'id': 'h1',
      'event': event,
      'command': command,
      'enabled': true,
      if (type != null) 'type': type,
      if (matcher != null) 'matcher': matcher,
      if (args != null) 'args': args,
      'location': {
        'source': 'zcode',
        'scope': 'project',
        if (directoryPath != null) 'directoryPath': directoryPath,
      },
    });

void main() {
  group('skillMatchesQuery', () {
    test('empty and whitespace queries match everything', () {
      final skill = _skill();
      expect(skillMatchesQuery(skill, ''), isTrue);
      expect(skillMatchesQuery(skill, '   '), isTrue);
    });

    test('matches name, description and plugin name case-insensitively', () {
      final skill = _skill(pluginName: 'toolkit');
      expect(skillMatchesQuery(skill, 'codereview'), isTrue);
      expect(skillMatchesQuery(skill, 'REVIEW'), isTrue);
      expect(skillMatchesQuery(skill, 'TOOLKIT'), isTrue);
    });

    test('trims the query and returns false when nothing matches', () {
      final skill = _skill();
      expect(skillMatchesQuery(skill, '  review  '), isTrue);
      expect(skillMatchesQuery(skill, 'missing'), isFalse);
    });
  });

  group('hookMatchesQuery', () {
    test('empty and whitespace queries match everything', () {
      final hook = _hook();
      expect(hookMatchesQuery(hook, ''), isTrue);
      expect(hookMatchesQuery(hook, '  '), isTrue);
    });

    test('matches event, type, matcher and command case-insensitively', () {
      final hook = _hook(
        event: 'PostToolUse',
        type: 'command',
        matcher: '*.dart',
        command: 'python guard.py',
      );
      expect(hookMatchesQuery(hook, 'posttooluse'), isTrue);
      expect(hookMatchesQuery(hook, 'COMMAND'), isTrue);
      expect(hookMatchesQuery(hook, '.DART'), isTrue);
      expect(hookMatchesQuery(hook, 'GUARD'), isTrue);
    });

    test('matches every string argument and the location directory', () {
      final hook = _hook(
        args: const ['--strict', '--verbose'],
        directoryPath: '/repo/app',
      );
      expect(hookMatchesQuery(hook, 'verbose'), isTrue);
      expect(hookMatchesQuery(hook, '/repo'), isTrue);
      expect(hookMatchesQuery(hook, 'missing'), isFalse);
    });

    test('skips a missing or non-string argument list without throwing', () {
      final noArgs = _hook();
      expect(hookMatchesQuery(noArgs, 'verbose'), isFalse);

      final notAList = HookEntry.fromMap(const {
        'id': 'h2',
        'event': 'Stop',
        'command': 'echo hook',
        'enabled': true,
        'args': 'not-a-list',
        'location': {'source': 'zcode', 'scope': 'project'},
      });
      expect(hookMatchesQuery(notAList, 'not'), isFalse);

      final mixed = _hook(args: const [1, null, 'ok']);
      expect(hookMatchesQuery(mixed, 'ok'), isTrue);
      expect(hookMatchesQuery(mixed, '1'), isFalse);
    });
  });
}
