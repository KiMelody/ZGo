/// Permission interaction options, normalized for the card's row list
/// (design 1.2/1.3).
///
/// Everything here is BuildContext-free: rows carry lexicon keys or the raw
/// wire label, and the widget layer resolves them. The rules mirror the
/// official 4.0.0 web client (`research/official-permission-card.md`): row
/// sources, kind normalization, stable ordering, label/description
/// precedence and the always-allow rule prefixes.
library;

/// One row of the permission card's option list (design 1.2).
class PermissionOptionRow {
  const PermissionOptionRow({
    required this.optionId,
    required this.kind,
    required this.labelKey,
    required this.labelText,
    required this.descriptionKey,
    required this.rulePrefixes,
    required this.isFullAccess,
  });

  /// Wire option id (`fullAccess` on the synthesized row).
  final String optionId;

  /// Normalized kind: allowOnce | allowAlways | rejectOnce | rejectAlways |
  /// custom.
  final String kind;

  /// Lexicon key for the label; null = render [labelText] verbatim.
  ///
  /// The full-access row keeps the table label here; when the payload
  /// declares `modeSwitch` the renderer swaps in the switch copy (design 1.3,
  /// selector state is local to the widget).
  final String? labelKey;

  /// Raw wire label, rendered when [labelKey] is null.
  final String labelText;

  /// Lexicon key for the secondary line; null = no description.
  final String? descriptionKey;

  /// Always-allow rule prefixes (≤5, bash `:*` rules only), rendered for
  /// display: first line only, capped at 158 characters plus an ellipsis.
  final List<String> rulePrefixes;

  /// True = the full-access row: optionId `fullAccess` and the payload
  /// declares `modeSwitch` (official `D`). Without `modeSwitch` it is an
  /// ordinary custom option.
  final bool isFullAccess;
}

/// Keyword classification of a wire `kind` (official `F3`).
///
/// Non-strings read as empty; the value is trimmed and lowercased. Allow /
/// approve beats reject / deny when both appear, and `always` splits each
/// side into its always variant. Everything else is `custom`.
String normalizePermissionKind(Object? raw) {
  final value = raw is String ? raw.trim().toLowerCase() : '';
  final allow = value.contains('allow') || value.contains('approve');
  final reject = value.contains('reject') || value.contains('deny');
  final always = value.contains('always');
  if (allow && always) return 'allowAlways';
  if (allow) return 'allowOnce';
  if (reject && always) return 'rejectAlways';
  if (reject) return 'rejectOnce';
  return 'custom';
}

/// Canonical wire labels per normalized kind (official `$Vn`). `custom` has
/// no spellings, so a custom option's label always reads as non-canonical
/// (an empty label counts as canonical).
const Map<String, Set<String>> _canonicalLabels = {
  'allowOnce': {'allow', 'allow once', 'approve'},
  'allowAlways': {'always allow', 'allow always', 'approve always'},
  'rejectOnce': {'deny', 'deny once', 'reject', 'reject once'},
  'rejectAlways': {
    'always deny',
    'deny always',
    'always reject',
    'reject always',
  },
};

/// English label table (official `zHn`): any kind looks it up, a hit wins
/// over the kind-derived label.
class _KnownLabel {
  const _KnownLabel(this.labelKey, [this.descriptionKey]);

  final String labelKey;
  final String? descriptionKey;
}

const Map<String, _KnownLabel> _knownLabels = {
  'full access': _KnownLabel(
    'chat.interact.fullAccess',
    'chat.interact.fullAccess.desc',
  ),
  'always allow in this project': _KnownLabel('chat.interact.allowForProject'),
  'always allow in this session': _KnownLabel(
    'chat.interact.allowForSession',
    'chat.interact.allowForSession.desc',
  ),
};

/// Kind -> label key (official `LHn`).
String? _kindLabelKey(String kind) => switch (kind) {
      'allowOnce' => 'chat.interact.allowOnce',
      'allowAlways' => 'chat.interact.allowAlways',
      'rejectOnce' => 'chat.interact.deny',
      'rejectAlways' => 'chat.interact.denyAlways',
      _ => null,
    };

/// Kind + scope -> description key (official `VHn`).
String? _kindDescriptionKey(String kind, String scope) => switch (kind) {
      'allowOnce' => 'chat.interact.allowOnce.desc',
      'allowAlways' => 'chat.interact.allowAlways.desc.$scope',
      'rejectOnce' => 'chat.interact.denyOnce.desc',
      'rejectAlways' => 'chat.interact.denyAlways.desc.$scope',
      _ => null,
    };

/// Table lookup form: trim, collapse inner whitespace, lowercase.
String _lookupLabel(String label) =>
    label.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

/// Builds the card's rows: every payload option plus the full-access row
/// (appended last, then stably sorted by kind weight — official `pUn`/`rHn`).
List<PermissionOptionRow> permissionOptionRows(Map payload) {
  final options = <Map>[];
  final declared = payload['options'];
  if (declared is List) {
    for (final option in declared) {
      if (option is Map) options.add(option);
    }
  }
  final fullAccessOption = payload['fullAccessOption'];
  if (fullAccessOption is Map) {
    options.add(fullAccessOption);
  } else if (payload['modeSwitch'] == 'fullAccessOnly') {
    // Official synthesis: `fullAccessOnly` without the option still yields
    // the single full-access row.
    options.add(const {
      'optionId': 'fullAccess',
      'kind': 'custom',
      'label': 'Full access',
    });
  }
  final indexed = <({int index, double weight, PermissionOptionRow row})>[];
  for (var index = 0; index < options.length; index++) {
    final row = _permissionRow(payload, options[index]);
    indexed.add((index: index, weight: _rowWeight(row), row: row));
  }
  indexed.sort((a, b) {
    final byWeight = a.weight.compareTo(b.weight);
    return byWeight == 0 ? a.index.compareTo(b.index) : byWeight;
  });
  return [for (final entry in indexed) entry.row];
}

/// Official weights: allowOnce 0, allowAlways 1, fullAccess 1.5,
/// rejectOnce 2, rejectAlways 3, custom 4.
double _rowWeight(PermissionOptionRow row) {
  if (row.optionId == 'fullAccess') return 1.5;
  return switch (row.kind) {
    'allowOnce' => 0.0,
    'allowAlways' => 1.0,
    'rejectOnce' => 2.0,
    'rejectAlways' => 3.0,
    _ => 4.0,
  };
}

PermissionOptionRow _permissionRow(Map payload, Map option) {
  final optionId =
      option['optionId'] is String ? option['optionId'] as String : '';
  final kind = normalizePermissionKind(option['kind']);
  final label = option['label'] is String ? option['label'] as String : '';
  final lookup = _lookupLabel(label);
  final scope = permissionScope(payload);
  // Official: the canonical project label plus a command scope reads as
  // 「始终允许此命令」 regardless of kind.
  final allowCommand =
      lookup == 'always allow in this project' && scope == 'command';
  final entry = _knownLabels[lookup];
  final canonical = label.trim().isEmpty ||
      (_canonicalLabels[kind] ?? const <String>{}).contains(lookup);

  final String? labelKey;
  if (allowCommand) {
    labelKey = 'chat.interact.allowCommand';
  } else if (entry != null) {
    labelKey = entry.labelKey;
  } else if (canonical) {
    labelKey = _kindLabelKey(kind);
  } else {
    labelKey = null;
  }

  // Description order (official): allowCommand, table entry description,
  // kind + scope. A non-canonical label without a table hit drops the
  // secondary line entirely (design 1.2 rule 6).
  final String? descriptionKey;
  if (allowCommand) {
    descriptionKey = 'chat.interact.allowCommand.desc';
  } else if (entry?.descriptionKey != null) {
    descriptionKey = entry!.descriptionKey;
  } else if (canonical || entry != null) {
    descriptionKey = _kindDescriptionKey(kind, scope);
  } else {
    descriptionKey = null;
  }

  return PermissionOptionRow(
    optionId: optionId,
    kind: kind,
    labelKey: labelKey,
    labelText: label,
    descriptionKey: descriptionKey,
    rulePrefixes:
        kind == 'allowAlways' ? allowAlwaysRulePrefixes(option) : const [],
    isFullAccess: payload['modeSwitch'] != null && optionId == 'fullAccess',
  );
}

/// Display form of a rule prefix (official `MHn`): the first line only, at
/// most 158 characters (trimmed of trailing whitespace), always followed by
/// a space and an ellipsis. Both `length`/`substring` and the JS
/// `length`/`slice` count UTF-16 code units.
String _rulePrefixDisplay(String prefix) {
  final lineBreak = prefix.indexOf(RegExp(r'\r?\n'));
  final line = lineBreak == -1 ? prefix : prefix.substring(0, lineBreak);
  final head = line.length > 158 ? line.substring(0, 158) : line;
  return '${head.trimRight()} …';
}

/// Inline always-allow rule prefixes (official `NHn`): `addRules` + `allow`
/// updates, bash rules whose `ruleContent` ends with `:*` (the suffix is
/// dropped), at most five. Each prefix comes back in display form (see
/// [_rulePrefixDisplay]).
List<String> allowAlwaysRulePrefixes(Map option) {
  final response = option['response'];
  if (response is! Map) return const <String>[];
  final updates = response['permissionUpdates'];
  if (updates is! List) return const <String>[];
  final prefixes = <String>[];
  for (final update in updates) {
    if (update is! Map) continue;
    if (update['type'] != 'addRules' || update['behavior'] != 'allow') {
      continue;
    }
    final rules = update['rules'];
    if (rules is! List) continue;
    for (final rule in rules) {
      if (rule is! Map) continue;
      final toolName = rule['toolName'];
      if (toolName is! String || toolName.toLowerCase() != 'bash') continue;
      final ruleContent = rule['ruleContent'];
      if (ruleContent is! String) continue;
      final content = ruleContent.trim();
      if (!content.endsWith(':*')) continue;
      prefixes.add(
        _rulePrefixDisplay(content.substring(0, content.length - 2)),
      );
      if (prefixes.length == 5) return prefixes;
    }
  }
  return prefixes;
}

/// Scope of a permission request (official `eo`): the payload's `detail`
/// carries a command or a file path (`research/official-permission-scope.md`).
String permissionScope(Map payload) {
  final detail = payload['detail'];
  final raw = detail ??
      <String, Object?>{
        'toolCallId': payload['toolCallId'],
        'toolName': payload['toolName'],
      };
  if (_findCommand(_commandRoot(raw), Set<Object>.identity(), true) != null) {
    return 'command';
  }
  return _hasFilePath(raw, Set<Object>.identity()) ? 'file' : 'generic';
}

/// Command key names (official `Va`).
const Set<String> _commandKeys = {'command', 'cmd', 'script', 'shellcommand'};

/// Argument key names appended to a command (official `Ha`).
const Set<String> _argumentKeys = {'args', 'argv', 'arguments'};

/// File path key names (official `Ua`).
const Set<String> _filePathKeys = {
  'path',
  'paths',
  'file',
  'file_path',
  'filepath',
  'files',
  'filename',
  'filenames',
  'target',
  'targets',
  'location',
  'locations',
};

/// Keys whose values never count as paths (official `Wa`).
const Set<String> _ignoredPathKeys = {'cwd', 'directory', 'workingdirectory'};

/// Keys traversed in order before the remaining values (official `W`).
const List<String> _commandTraversalKeys = [
  'rawInput',
  'input',
  'params',
  'toolCall',
];

/// Command search root (official `Ja`): `rawInput`, then `input`, then the
/// object itself.
Object? _commandRoot(Object? raw) {
  if (raw is! Map) return raw;
  if (raw.containsKey('rawInput')) return raw['rawInput'];
  if (raw.containsKey('input')) return raw['input'];
  return raw;
}

/// Finds a command (official `W`). Only [allowString] positions accept a
/// bare string; nested traversals always pass false, so array elements and
/// `toolCall` strings never count.
String? _findCommand(Object? value, Set<Object> visited, bool allowString) {
  if (value is String) {
    if (!allowString) return null;
    final command = value.trim().replaceAll('\r\n', '\n');
    return command.isEmpty ? null : command;
  }
  if (value is List) {
    if (visited.contains(value)) return null;
    visited.add(value);
    for (final item in value) {
      final command = _findCommand(item, visited, false);
      if (command != null) return command;
    }
    return null;
  }
  if (value is! Map) return null;
  if (visited.contains(value)) return null;
  visited.add(value);
  final command = _commandInObject(value);
  if (command != null) return command;
  for (final key in _commandTraversalKeys) {
    if (!value.containsKey(key)) continue;
    final nested = _findCommand(value[key], visited, key != 'toolCall');
    if (nested != null) return nested;
  }
  for (final nestedValue in value.values) {
    if (nestedValue is! List && nestedValue is! Map) continue;
    final nested = _findCommand(nestedValue, visited, false);
    if (nested != null) return nested;
  }
  return null;
}

/// Command within one object (official `Ya`): the first command-keyed string
/// in insertion order, plus the first non-empty argument list.
String? _commandInObject(Map object) {
  for (final entry in object.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String ||
        !_commandKeys.contains(key.toLowerCase()) ||
        value is! String) {
      continue;
    }
    final command = value.trim().replaceAll('\r\n', '\n');
    if (command.isEmpty) continue;
    for (final argumentEntry in object.entries) {
      final argumentKey = argumentEntry.key;
      if (argumentKey is! String ||
          !_argumentKeys.contains(argumentKey.toLowerCase())) {
        continue;
      }
      final arguments = _argumentStrings(argumentEntry.value);
      if (arguments.isNotEmpty) return '$command ${arguments.join(' ')}';
    }
    return command;
  }
  return null;
}

/// Argument list conversion (official `qa`): strings are trimmed, numbers
/// and booleans stringified, everything else dropped.
List<String> _argumentStrings(Object? value) {
  if (value is! List) return const <String>[];
  final arguments = <String>[];
  for (final item in value) {
    final String text;
    if (item is String) {
      text = item.trim();
    } else if (item is num || item is bool) {
      text = item.toString();
    } else {
      text = '';
    }
    if (text.isNotEmpty) arguments.add(text);
  }
  return arguments;
}

/// Whether a file path hides anywhere in [value] (official `Qa`). Ignored
/// keys are skipped entirely; file path keys hand their value to
/// [_filePathValue] and are not traversed further.
bool _hasFilePath(Object? value, Set<Object> visited) {
  if (value is List) {
    if (visited.contains(value)) return false;
    visited.add(value);
    for (final item in value) {
      if (_hasFilePath(item, visited)) return true;
    }
    return false;
  }
  if (value is! Map || visited.contains(value)) return false;
  visited.add(value);
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) continue;
    final lookup = key.toLowerCase();
    if (_ignoredPathKeys.contains(lookup)) continue;
    if (_filePathKeys.contains(lookup)) {
      if (_filePathValue(entry.value, visited)) return true;
      continue;
    }
    final nested = entry.value;
    if (nested is List || nested is Map) {
      if (_hasFilePath(nested, visited)) return true;
    }
  }
  return false;
}

/// Whether a file path key's value holds one usable path (official `Za`):
/// a non-blank string, an array of such values, or an object with a
/// non-blank `path` or nested values.
bool _filePathValue(Object? value, Set<Object> visited) {
  if (value is String) return _collapseWhitespace(value).isNotEmpty;
  if (value is List) {
    if (visited.contains(value)) return false;
    visited.add(value);
    for (final item in value) {
      if (_filePathValue(item, visited)) return true;
    }
    return false;
  }
  if (value is! Map || visited.contains(value)) return false;
  visited.add(value);
  final path = value['path'];
  if (path is String && _collapseWhitespace(path).isNotEmpty) return true;
  for (final nested in value.values) {
    if (_filePathValue(nested, visited)) return true;
  }
  return false;
}

/// Trim and collapse whitespace runs (official `Ga`).
String _collapseWhitespace(String value) =>
    value.trim().replaceAll(RegExp(r'\s+'), ' ');

/// Whether the full-access row shows the guarded/yolo selector (official
/// `g`): `modeSwitch == 'choose'` and the session is in neither mode yet.
/// `fullAccessOnly` never shows it.
bool fullAccessSelectorShown({
  required Object? modeSwitch,
  required String? currentMode,
}) =>
    modeSwitch == 'choose' && currentMode != 'guarded' && currentMode != 'yolo';

/// Option id submitted by the full-access row: `guarded` selection switches
/// through `allowAndSwitchGuarded`, everything else submits `fullAccess`.
String fullAccessSubmitId({
  required bool selectorShown,
  required String selectorChoice,
}) {
  if (!selectorShown) return 'fullAccess';
  return selectorChoice == 'guarded' ? 'allowAndSwitchGuarded' : 'fullAccess';
}
