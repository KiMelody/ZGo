import '../../protocol/conversation_state.dart' show SkillEntry;
import '../../protocol/extension_catalog.dart' show HookEntry, SubagentAgent;

/// Case-insensitive substring match used by the subagent list. Empty or
/// whitespace-only queries match everything. Fields: name and description
/// (the two the management page searches).
bool subagentMatchesQuery(SubagentAgent agent, String query) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return true;
  return _matches(agent.name, needle) || _matches(agent.description, needle);
}

/// Case-insensitive substring match used by the skills list. Empty or
/// whitespace-only queries match everything. Fields: name, description and
/// the owning plugin name (the same three the official client searches).
bool skillMatchesQuery(SkillEntry skill, String query) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return true;
  return _matches(skill.name, needle) ||
      _matches(skill.description, needle) ||
      _matches(skill.pluginName, needle);
}

/// Case-insensitive substring match used by the hooks list. Empty or
/// whitespace-only queries match everything. Fields mirror the official
/// client: event, type, matcher, command, every string in `args`, and the
/// location's `directoryPath`. `args` is not modelled on [HookEntry], so it
/// comes from the raw wire map and is skipped unless it is a string list.
bool hookMatchesQuery(HookEntry hook, String query) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return true;
  if (_matches(hook.event, needle) ||
      _matches(hook.type, needle) ||
      _matches(hook.matcher, needle) ||
      _matches(hook.command, needle) ||
      _matches(hook.location?.directoryPath, needle)) {
    return true;
  }
  final args = hook.raw['args'];
  if (args is List) {
    for (final arg in args) {
      if (arg is String && arg.toLowerCase().contains(needle)) return true;
    }
  }
  return false;
}

bool _matches(String? value, String needle) =>
    value != null && value.toLowerCase().contains(needle);
