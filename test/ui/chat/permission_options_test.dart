// Pure-Dart coverage for lib/ui/chat/permission_options.dart (R1 design
// 1.2/1.3): kind normalization, row sources + stable ordering, label and
// description precedence, always-allow rule prefixes, the full-access
// selector gate and the submitted option ids.
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/chat/permission_options.dart';

void main() {
  group('normalizePermissionKind', () {
    test('normalizes the four actionable kinds', () {
      expect(normalizePermissionKind('allowOnce'), 'allowOnce');
      expect(normalizePermissionKind('allowAlways'), 'allowAlways');
      expect(normalizePermissionKind('rejectOnce'), 'rejectOnce');
      expect(normalizePermissionKind('rejectAlways'), 'rejectAlways');
    });

    test('classifies by keywords (trimmed, lowercase)', () {
      expect(normalizePermissionKind(' Allow '), 'allowOnce');
      expect(normalizePermissionKind('approve'), 'allowOnce');
      expect(normalizePermissionKind('Allow Always'), 'allowAlways');
      expect(normalizePermissionKind('deny'), 'rejectOnce');
      expect(normalizePermissionKind('always reject'), 'rejectAlways');
    });

    test('falls back to custom for missing, blank or unknown kinds', () {
      expect(normalizePermissionKind(null), 'custom');
      expect(normalizePermissionKind(''), 'custom');
      expect(normalizePermissionKind(42), 'custom');
      expect(normalizePermissionKind('whatever'), 'custom');
    });
  });

  group('permissionOptionRows', () {
    test('keeps every payload option, sorted by kind weight', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'options': [
          {'optionId': 'alwaysDeny', 'kind': 'rejectAlways'},
          {'optionId': 'customA', 'label': 'A'},
          {'optionId': 'allow', 'kind': 'allowOnce'},
          {'optionId': 'alwaysAllow', 'kind': 'allowAlways'},
          {'optionId': 'reject', 'kind': 'deny'},
          {'optionId': 'customB', 'label': 'B'},
        ],
      });
      expect(
        rows.map((row) => row.optionId),
        ['allow', 'alwaysAllow', 'reject', 'alwaysDeny', 'customA', 'customB'],
      );
      // Missing kind reads as custom (official F3).
      expect(rows[4].kind, 'custom');
      expect(rows[5].kind, 'custom');
    });

    test('appends fullAccessOption and orders it between allow and reject', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'modeSwitch': 'choose',
        'options': [
          {'optionId': 'allow', 'kind': 'allowOnce'},
          {'optionId': 'reject', 'kind': 'deny'},
        ],
        'fullAccessOption': {
          'optionId': 'fullAccess',
          'kind': 'custom',
          'label': 'Full access',
        },
      });
      expect(
        rows.map((row) => row.optionId),
        ['allow', 'fullAccess', 'reject'],
      );
      expect(rows[1].isFullAccess, isTrue);
      expect(rows[1].labelKey, 'chat.interact.fullAccess');
      expect(rows[1].descriptionKey, 'chat.interact.fullAccess.desc');
    });

    test('synthesizes the row when fullAccessOnly has no option', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'modeSwitch': 'fullAccessOnly',
        'options': const [],
      });
      expect(rows, hasLength(1));
      expect(rows.single.optionId, 'fullAccess');
      expect(rows.single.kind, 'custom');
      expect(rows.single.labelKey, 'chat.interact.fullAccess');
      expect(rows.single.descriptionKey, 'chat.interact.fullAccess.desc');
      expect(rows.single.isFullAccess, isTrue);
    });

    test('fullAccessOption without modeSwitch is a plain custom row', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'options': [
          {'optionId': 'allow', 'kind': 'allowOnce'},
        ],
        'fullAccessOption': {
          'optionId': 'fullAccess',
          'kind': 'custom',
          'label': 'Full access',
        },
      });
      expect(rows.last.optionId, 'fullAccess');
      expect(rows.last.isFullAccess, isFalse);
      expect(rows.last.labelKey, 'chat.interact.fullAccess');
      expect(rows.last.descriptionKey, 'chat.interact.fullAccess.desc');
    });
  });

  group('label and description precedence', () {
    test('canonical labels map through the kind', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'options': [
          {
            'optionId': 'o1',
            'kind': 'allowOnce',
            'label': '  Allow   once ',
          },
          {'optionId': 'o2', 'kind': 'allowAlways', 'label': 'Always allow'},
          {'optionId': 'o3', 'kind': 'rejectAlways', 'label': 'Always deny'},
        ],
      });
      expect(rows[0].labelKey, 'chat.interact.allowOnce');
      expect(rows[0].descriptionKey, 'chat.interact.allowOnce.desc');
      expect(rows[1].labelKey, 'chat.interact.allowAlways');
      expect(rows[1].descriptionKey, 'chat.interact.allowAlways.desc.generic');
      expect(rows[2].labelKey, 'chat.interact.denyAlways');
      expect(rows[2].descriptionKey, 'chat.interact.denyAlways.desc.generic');
    });

    test('the English label table wins over the kind, any kind', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'options': [
          {
            'optionId': 'o1',
            'label': 'Always allow in this project',
          },
          {
            'optionId': 'o2',
            'kind': 'allowAlways',
            'label': 'Always allow in this session',
          },
        ],
      });
      // allowAlways sorts before the kind-less (custom) row.
      expect(
        rows.map((row) => row.optionId),
        ['o2', 'o1'],
      );
      expect(rows[1].kind, 'custom');
      expect(rows[1].labelKey, 'chat.interact.allowForProject');
      // Table entry without a description falls through to the kind key;
      // custom has none.
      expect(rows[1].descriptionKey, isNull);
      expect(rows[0].labelKey, 'chat.interact.allowForSession');
      expect(rows[0].descriptionKey, 'chat.interact.allowForSession.desc');
    });

    test('project label with a command scope becomes allowCommand', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'detail': {'command': 'ls'},
        'options': [
          {
            'optionId': 'o1',
            'kind': 'allowAlways',
            'label': 'Always allow in this project',
            'response': {
              'permissionUpdates': [
                {
                  'type': 'addRules',
                  'behavior': 'allow',
                  'rules': [
                    {
                      'toolName': 'Bash',
                      'ruleContent': 'ls:*',
                    },
                  ],
                },
              ],
            },
          },
        ],
      });
      expect(rows.single.labelKey, 'chat.interact.allowCommand');
      expect(rows.single.descriptionKey, 'chat.interact.allowCommand.desc');
      expect(rows.single.rulePrefixes, ['ls …']);
    });

    test('project label without a command scope keeps the kind description',
        () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'options': [
          {
            'optionId': 'o1',
            'kind': 'allowAlways',
            'label': 'Always allow in this project',
          },
        ],
      });
      expect(rows.single.labelKey, 'chat.interact.allowForProject');
      expect(
        rows.single.descriptionKey,
        'chat.interact.allowAlways.desc.generic',
      );
    });

    test('file scope picks the file description for always rows', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'detail': {'file_path': 'src/a.txt'},
        'options': [
          {'optionId': 'o1', 'kind': 'allowAlways', 'label': 'Always allow'},
          {'optionId': 'o2', 'kind': 'rejectAlways', 'label': 'Always deny'},
        ],
      });
      expect(rows[0].descriptionKey, 'chat.interact.allowAlways.desc.file');
      expect(rows[1].descriptionKey, 'chat.interact.denyAlways.desc.file');
    });

    test('non-canonical labels render verbatim without a description', () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'options': [
          {'optionId': 'o1', 'kind': 'allowOnce', 'label': 'Let me through'},
          {'optionId': 'o2', 'label': '再试一次'},
        ],
      });
      for (final row in rows) {
        expect(row.labelKey, isNull);
        expect(row.descriptionKey, isNull);
      }
      expect(rows[0].labelText, 'Let me through');
      expect(rows[1].labelText, '再试一次');
    });

    test('canonical labels without a kind description hide the second line',
        () {
      final rows = permissionOptionRows({
        'kind': 'permission',
        'options': [
          {'optionId': 'o1', 'kind': 'custom', 'label': ''},
        ],
      });
      expect(rows.single.labelKey, isNull);
      expect(rows.single.descriptionKey, isNull);
    });
  });

  group('allowAlwaysRulePrefixes', () {
    test('keeps addRules/allow bash rules ending in :*', () {
      final prefixes = allowAlwaysRulePrefixes({
        'response': {
          'permissionUpdates': [
            {
              'type': 'addRules',
              'behavior': 'allow',
              'rules': [
                {'toolName': 'Bash', 'ruleContent': 'npm test:*'},
                {'toolName': 'bash', 'ruleContent': '  ls -la:*  '},
                {'toolName': 'Read', 'ruleContent': 'read:*'},
                {'toolName': 'Bash', 'ruleContent': 'no suffix'},
              ],
            },
            {
              'type': 'removeRules',
              'behavior': 'allow',
              'rules': [
                {'toolName': 'Bash', 'ruleContent': 'removed:*'},
              ],
            },
            {
              'type': 'addRules',
              'behavior': 'deny',
              'rules': [
                {'toolName': 'Bash', 'ruleContent': 'denied:*'},
              ],
            },
          ],
        },
      });
      expect(prefixes, ['npm test …', 'ls -la …']);
    });

    test('keeps only the first line of a multi-line rule', () {
      final prefixes = allowAlwaysRulePrefixes({
        'response': {
          'permissionUpdates': [
            {
              'type': 'addRules',
              'behavior': 'allow',
              'rules': [
                {'toolName': 'Bash', 'ruleContent': 'git status:*\nrm -rf /*:*'},
                {'toolName': 'Bash', 'ruleContent': 'a:*\r\nb:*'},
              ],
            },
          ],
        },
      });
      expect(prefixes, ['git status:* …', 'a:* …']);
    });

    test('drops trailing whitespace from the first line before the ellipsis',
        () {
      final prefixes = allowAlwaysRulePrefixes({
        'response': {
          'permissionUpdates': [
            {
              'type': 'addRules',
              'behavior': 'allow',
              'rules': [
                {'toolName': 'Bash', 'ruleContent': 'ls -la   :*'},
              ],
            },
          ],
        },
      });
      expect(prefixes.single, 'ls -la …');
    });

    test('caps the display at 158 characters plus an ellipsis', () {
      final long = '${'a' * 200}:*';
      final prefixes = allowAlwaysRulePrefixes({
        'response': {
          'permissionUpdates': [
            {
              'type': 'addRules',
              'behavior': 'allow',
              'rules': [
                {'toolName': 'Bash', 'ruleContent': long},
              ],
            },
          ],
        },
      });
      expect(prefixes.single, '${'a' * 158} …');
      expect(prefixes.single.length, 160);
    });

    test('caps the preview at five prefixes', () {
      final prefixes = allowAlwaysRulePrefixes({
        'response': {
          'permissionUpdates': [
            {
              'type': 'addRules',
              'behavior': 'allow',
              'rules': [
                for (var i = 0; i < 7; i++)
                  {'toolName': 'Bash', 'ruleContent': 'cmd$i:*'},
              ],
            },
          ],
        },
      });
      expect(prefixes, ['cmd0 …', 'cmd1 …', 'cmd2 …', 'cmd3 …', 'cmd4 …']);
    });

    test('rows carry prefixes only for allowAlways', () {
      final option = {
        'optionId': 'o1',
        'kind': 'allowOnce',
        'label': 'Allow once',
        'response': {
          'permissionUpdates': [
            {
              'type': 'addRules',
              'behavior': 'allow',
              'rules': [
                {'toolName': 'Bash', 'ruleContent': 'ls:*'},
              ],
            },
          ],
        },
      };
      final row = permissionOptionRows({
        'kind': 'permission',
        'options': [option],
      }).single;
      expect(row.rulePrefixes, isEmpty);
    });
  });

  group('permissionScope', () {
    Map detail(Object value) => {'detail': value};

    test('reads a command from the detail', () {
      expect(permissionScope(detail({'command': 'ls'})), 'command');
    });

    test('matches detail keys case-insensitively', () {
      expect(permissionScope(detail({'Command': 'ls'})), 'command');
      expect(permissionScope(detail({'FILE_PATH': 'a.txt'})), 'file');
    });

    test('reads a file path from the detail', () {
      expect(permissionScope(detail({'file_path': 'a.txt'})), 'file');
    });

    test('without detail only toolCallId and toolName remain', () {
      expect(permissionScope(const {}), 'generic');
      expect(
        permissionScope(const {'toolCallId': 'c1', 'toolName': 'Bash'}),
        'generic',
      );
    });

    test('unrecognized detail keys read as generic', () {
      expect(permissionScope(detail({'summary': 'ls -la'})), 'generic');
    });

    test('a command wins over a file path', () {
      expect(
        permissionScope(detail({'command': 'ls', 'file_path': 'a.txt'})),
        'command',
      );
    });

    test('cwd and directory never count as file paths', () {
      expect(
        permissionScope(detail({
          'cwd': '/repo',
          'directory': '/repo/app',
        })),
        'generic',
      );
      expect(
        permissionScope(detail({
          'cwd': {'path': '/repo'},
        })),
        'generic',
      );
    });

    test('commands nested under rawInput, input or params are found', () {
      expect(
        permissionScope(detail({
          'rawInput': {'command': 'ls'},
        })),
        'command',
      );
      expect(permissionScope(detail({'input': {'command': 'ls'}})), 'command');
      expect(permissionScope(detail({'params': {'command': 'ls'}})), 'command');
    });

    test('strings count only in rawInput, input or params', () {
      expect(permissionScope(detail({'rawInput': 'ls -la'})), 'command');
      expect(permissionScope(detail({'input': 'ls -la'})), 'command');
      expect(permissionScope(detail({'params': 'ls -la'})), 'command');
      expect(permissionScope(detail({'toolCall': 'ls -la'})), 'generic');
      expect(
        permissionScope(detail({
          'toolCall': {'note': 'ls -la'},
        })),
        'generic',
      );
    });

    test('a blank command is not a command', () {
      expect(permissionScope(detail({'command': '   '})), 'generic');
      expect(permissionScope(detail({'input': '\r\n'})), 'generic');
    });

    test('file path values accept arrays and objects with a path', () {
      expect(permissionScope(detail({'file_path': ['a.txt']})), 'file');
      expect(
        permissionScope(detail({
          'file_path': {'path': 'a.txt'},
        })),
        'file',
      );
      expect(permissionScope(detail({'file_path': ['  ']})), 'generic');
    });
  });

  group('fullAccessSelectorShown', () {
    test('choose shows the selector only outside guarded/yolo', () {
      expect(
        fullAccessSelectorShown(modeSwitch: 'choose', currentMode: 'build'),
        isTrue,
      );
      expect(
        fullAccessSelectorShown(modeSwitch: 'choose', currentMode: 'guarded'),
        isFalse,
      );
      expect(
        fullAccessSelectorShown(modeSwitch: 'choose', currentMode: 'yolo'),
        isFalse,
      );
    });

    test('fullAccessOnly and missing modeSwitch never show it', () {
      expect(
        fullAccessSelectorShown(
          modeSwitch: 'fullAccessOnly',
          currentMode: 'build',
        ),
        isFalse,
      );
      expect(
        fullAccessSelectorShown(modeSwitch: null, currentMode: 'build'),
        isFalse,
      );
    });
  });

  group('fullAccessSubmitId', () {
    test('maps the selector choice to the wire option id', () {
      expect(
        fullAccessSubmitId(selectorShown: false, selectorChoice: 'guarded'),
        'fullAccess',
      );
      expect(
        fullAccessSubmitId(selectorShown: true, selectorChoice: 'guarded'),
        'allowAndSwitchGuarded',
      );
      expect(
        fullAccessSubmitId(selectorShown: true, selectorChoice: 'yolo'),
        'fullAccess',
      );
    });
  });
}
