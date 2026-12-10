import 'channel_client.dart';
import 'conversation_state.dart';
import 'method_probe.dart';

/// Remote extension catalog of the connected desktop: MCP servers, plugins,
/// skills, hooks and output styles. One port owns all five channels (unlike
/// the single-channel [AutomationPort]); every operation passes its channel
/// explicitly to [call].
///
/// Method-name status (2026-11-23, live-probed desktop 4.0.0 — Gate 0 records
/// in `.trellis/tasks/11-23-extension-management/research/`: `write-probe.md`,
/// `mcp-scope.md`, `hook-identity.md`; earlier probes stay historical):
/// - Reads `listWorkspaceMcpServerStatuses` / `listPlugins` / `skills.list` /
///   `loadHooks` / `listStyles` are CONFIRMED reachable.
/// - Writes `setWorkspaceMcpTrust` / `setPluginEnabled` / `skills.setEnabled` /
///   `setActiveStyle` were exercised live (write → re-read → restore).
///   `grantWorkspaceHookTrust` (Wave 4 trust probe, 2026-11-23) and `saveHooks`
///   (final-check switch probe, 2026-11-24) were also exercised live on 4.0.0;
///   both records live in the task `research/` directory.
/// - The previously guessed hook/style read aliases do NOT exist (live
///   "Method not found"), so they stay out of the candidate tables (ADR-0003:
///   a candidate table lists real alternatives, never invented fallbacks).
/// - The memory domain was removed from the extension surface; project
///   memories are not part of this task.
///
/// Wire schema (flat workspace scope; the nested `{workspace: {...}}` object is
/// the desktop-internal service schema and is rejected by the channel):
/// ```text
/// workspaceScope = { workspacePath: string, workspaceIdentity?: string }
///
/// mcpStatuses({...workspaceScope, mode: 'status'}) -> {
///   statuses: record<serverName, {
///     status: 'connecting'|'connected'|'disabled'|'disconnected'|'failed'|'untrusted',
///     workspaceTrust?: {              // only project-declared, distinct servers
///       declarationDigest: string,    // empty = no switch, "missing digest"
///       sourcePaths: list<string>,    // files declaring the server; empty = read-only
///       display: string, trusted: bool, configuredEnabled: bool,
///       transport?: 'stdio'|'http'|'sse',
///     },
///     transport: 'stdio'|'http'|'sse',
///     toolCount: number(int >= 0),
///     updatedAt: string,
///     error?: string, failureKind?: string,
///     scope?: 'user'|'workspace',     // NOT emitted by 4.0.0; compat parse only
///   }>,
/// }
///
/// setMcpTrust({...workspaceScope, serverName, declarationDigest, trusted})
///   -> { accepted: bool, reasonCode?: string }
///
/// plugins({...workspaceScope, configScope: 'user'}) -> {plugins, diagnostics}
/// setPluginEnabled({...workspaceScope, pluginId, enabled, scope: 'user'})
///   -> { plugin?: pluginItem, enabled?: bool }
///
/// skills({...workspaceScope, provider: 'glm'})
///   -> { skills: list<skillItem>, capability?, diagnostics? }  // or a bare list
/// setSkillEnabled({...workspaceScope, provider: 'glm', scope?, skillId, enabled})
///   -> any, ignored
///
/// hooks({...workspaceScope, workspaceIdentity}) -> {
///   hooks: list<{id, event, command, matcher?, enabled, editable,
///                configuredState, location?, workspaceHook?, timeout?, type?}>,
///   hooksEnabled?: bool,
///   workspaceHookSnapshot?: map,
/// }
/// saveHooks({...workspaceScope, hooks: list<hookItem>}) -> any, ignored
/// grantHookTrust({...workspaceScope, bundleDigest, hookDeclarationDigest})
///   -> { accepted: bool, reasonCode?: string }
///
/// outputStyles() -> {styles: list<styleItem>}
/// setActiveStyle({styleId}) -> any, ignored
/// ```
///
/// Gate 0 findings folded into this port:
/// - MCP reads always send `mode: 'status'` (status only, never connect).
///   4.0.0 emits no `scope`; user-level and same-name-merged entries carry no
///   `workspaceTrust`, so trust presence is the project signal. The switch
///   decision still fails closed on empty `sourcePaths` and on paths outside
///   the current project ([mcpTrustActionable]).
/// - Hook identity is request echo, not authority: 4.0.0 bootstraps report
///   `workspaceIdentity: null`, and `loadHooks` echoes whatever was sent.
///   The port backfills the real workspace path and sends the same value to
///   reads, `saveHooks` and `grantHookTrust`; comparisons use
///   [HookEntry.canTrustIn] against the real path.
/// - Plugin list/toggle are user-scope: `configScope: 'user'` and
///   `scope: 'user'` keep the list and the switch on the same view.
/// - `skills.list` returns a large `body` per entry; [skills] keeps only the
///   fields [SkillEntry] models.
class ExtensionCatalogPort {
  /// Binds one channel RPC; the channel varies per operation.
  final Future<dynamic> Function(
    String channel,
    String method,
    List<Object?> args,
  ) call;

  ExtensionCatalogPort(this.call);

  /// Operation → channel. One [MethodProbe] per channel, so a plugin method
  /// can never be sent to the MCP channel (probes are never shared across
  /// channels).
  static const Map<String, String> opChannels = {
    'mcpStatuses': Channels.mcpSync,
    'setMcpTrust': Channels.mcpSync,
    'plugins': Channels.pluginManagement,
    'setPluginEnabled': Channels.pluginManagement,
    'skills': Channels.skills,
    'setSkillEnabled': Channels.skills,
    'hooks': Channels.hooks,
    'saveHooks': Channels.hooks,
    'grantHookTrust': Channels.hooks,
    'outputStyles': Channels.outputStyle,
    'setOutputStyle': Channels.outputStyle,
    'subagents': Channels.subagents,
    'setAgentEnabled': Channels.subagents,
    'setBuiltInAgentModel': Channels.subagents,
    'setPluginAgentModel': Channels.subagents,
    'createSubagent': Channels.subagents,
    'updateSubagent': Channels.subagents,
    'deleteSubagent': Channels.subagents,
  };

  /// Operation → candidate method names (live-confirmed name first). Read
  /// operations carry no write method name; every write operation carries
  /// exactly its own method.
  static const Map<String, List<String>> opCandidates = {
    'mcpStatuses': ['listWorkspaceMcpServerStatuses'],
    'setMcpTrust': ['setWorkspaceMcpTrust'],
    'plugins': ['listPlugins'],
    'setPluginEnabled': ['setPluginEnabled'],
    'skills': ['list'],
    'setSkillEnabled': ['setEnabled'],
    'hooks': ['loadHooks'],
    'saveHooks': ['saveHooks'],
    'grantHookTrust': ['grantWorkspaceHookTrust'],
    'outputStyles': ['listStyles'],
    'setOutputStyle': ['setActiveStyle'],
    'subagents': ['list'],
    'setAgentEnabled': ['setEnabled'],
    'setBuiltInAgentModel': ['setBuiltInModelOverride'],
    'setPluginAgentModel': ['setPluginAgentModelOverride'],
    'createSubagent': ['createAgent'],
    'updateSubagent': ['updateAgent'],
    'deleteSubagent': ['deleteAgent'],
  };

  /// Read-only operations (their candidate tables must stay write-free).
  static const List<String> readOps = [
    'mcpStatuses',
    'plugins',
    'skills',
    'hooks',
    'outputStyles',
    'subagents',
  ];

  /// Write operations of this port.
  static const List<String> writeOps = [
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
  ];

  late final Map<String, MethodProbe> _probes = {
    for (final channel in opChannels.values.toSet())
      channel: MethodProbe((method, args) => call(channel, method, args)),
  };

  Future<dynamic> _run(String op, Map<String, dynamic>? payload) async {
    final channel = opChannels[op];
    final candidates = opCandidates[op];
    if (channel == null || candidates == null) {
      throw ArgumentError.value(op, 'op', 'unknown extension catalog op');
    }
    try {
      return await _probes[channel]!.run(
        op,
        candidates,
        argsOf: payload == null ? null : (_) => <Object?>[payload],
      );
    } on ChannelRpcError catch (e) {
      // Old desktops: the whole classification is unsupported, not a
      // transient failure. Other RPC errors (validation / transport) keep
      // their original type so the page can offer a retry.
      if (MethodProbe.missingMethod(e.message)) {
        throw ExtensionUnsupportedException(op, channel, e.message);
      }
      rethrow;
    }
  }

  // ------------------------------------------------------------------- MCP

  /// MCP server statuses of [workspace]. Always sends `mode: 'status'`: the
  /// extension UI only reads state and must never make the desktop connect
  /// idle servers. The desktop answers a record keyed by server name; this
  /// normalizes it to a list.
  Future<List<McpServerStatus>> mcpStatuses({
    required Map<String, dynamic> workspace,
  }) async {
    final res = await _run('mcpStatuses', {
      ...workspace,
      'mode': 'status',
    });
    if (res is! Map) return const [];
    final statuses = res['statuses'];
    if (statuses is! Map) return const [];
    return [
      for (final entry in statuses.entries)
        if (entry.key is String &&
            (entry.key as String).isNotEmpty &&
            entry.value is Map)
          McpServerStatus.fromEntry(
            entry.key as String,
            Map<String, dynamic>.from(entry.value as Map<dynamic, dynamic>),
          ),
    ];
  }

  /// Grants or revokes trust for one project-declared MCP server. The digest
  /// comes from the last [mcpStatuses] answer; the desktop rejects a stale
  /// one with `accepted: false` + a reason code.
  Future<McpTrustResult> setMcpTrust({
    required Map<String, dynamic> workspace,
    required String serverName,
    required String declarationDigest,
    required bool trusted,
  }) async {
    final res = await _run('setMcpTrust', {
      ...workspace,
      'serverName': serverName,
      'declarationDigest': declarationDigest,
      'trusted': trusted,
    });
    if (res is! Map) return const McpTrustResult(accepted: false);
    return McpTrustResult.fromMap(Map<String, dynamic>.from(res));
  }

  // --------------------------------------------------------------- plugins

  /// Plugin list of [workspace] in the user scope: the switch is user-wide,
  /// so the list must show the same user-level state it toggles.
  Future<PluginCatalog> plugins({
    required Map<String, dynamic> workspace,
  }) async {
    final res = await _run('plugins', {
      ...workspace,
      'configScope': 'user',
    });
    if (res is! Map) return const PluginCatalog();
    final list = res['plugins'];
    final diagnostics = res['diagnostics'];
    return PluginCatalog(
      plugins: [
        if (list is List)
          for (final item in list)
            if (item is Map)
              if ('${item['id'] ?? ''}'.isNotEmpty)
                PluginEntry.fromMap(Map<String, dynamic>.from(item)),
      ],
      diagnostics: [
        if (diagnostics is List)
          for (final item in diagnostics)
            if (item is Map)
              PluginDiagnostic.fromMap(Map<String, dynamic>.from(item)),
      ],
    );
  }

  /// Enables/disables one plugin (`scope: 'user'`, same view as the list).
  /// The response is echoed back for the row backfill; missing fields stay
  /// null so the UI can fall back to the submitted value.
  Future<PluginToggleResult> setPluginEnabled({
    required Map<String, dynamic> workspace,
    required String pluginId,
    required bool enabled,
  }) async {
    final res = await _run('setPluginEnabled', {
      ...workspace,
      'pluginId': pluginId,
      'enabled': enabled,
      'scope': 'user',
    });
    if (res is! Map) return const PluginToggleResult();
    final plugin = res['plugin'];
    final echoed = res['enabled'];
    return PluginToggleResult(
      plugin: plugin is Map
          ? PluginEntry.fromMap(Map<String, dynamic>.from(plugin))
          : null,
      enabled: echoed is bool ? echoed : null,
    );
  }

  // ---------------------------------------------------------------- skills

  /// Skills of [workspace]. Accepts both the 4.0.0 envelope
  /// `{skills, capability, diagnostics}` and a bare list; only the entries'
  /// consumed fields are kept (`capability`, `diagnostics` and each entry's
  /// large `body` are ignored).
  Future<List<SkillEntry>> skills({
    required Map<String, dynamic> workspace,
  }) async {
    final res = await _run('skills', {
      ...workspace,
      'provider': 'glm',
    });
    final raw = res is List ? res : (res is Map ? res['skills'] : null);
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map) SkillEntry(Map<String, dynamic>.from(item)),
    ].where((s) => s.name.isNotEmpty).toList();
  }

  /// Enables/disables one non-plugin skill. [projectScope] is the
  /// `{workspacePath, workspaceIdentity?}` of the selected project;
  /// [entryScope] is the skill's own `workspace` / `user` scope. Plugin
  /// skills are not writable and must not call this.
  Future<void> setSkillEnabled({
    required Map<String, dynamic> projectScope,
    String provider = 'glm',
    required String skillId,
    required bool enabled,
    String? entryScope,
  }) async {
    await _run('setSkillEnabled', {
      ...projectScope,
      'provider': provider,
      if (entryScope != null && entryScope.isNotEmpty) 'scope': entryScope,
      'skillId': skillId,
      'enabled': enabled,
    });
  }

  // ----------------------------------------------------------------- hooks

  /// Hooks of [workspace]. The payload carries the real workspace path as
  /// `workspaceIdentity` (backfilled when the caller has none) because
  /// 4.0.0 only echoes identity and never validates it.
  Future<HooksSnapshot> hooks({
    required Map<String, dynamic> workspace,
  }) async {
    final res = await _run('hooks', _hookScope(workspace));
    if (res is! Map) return const HooksSnapshot(complete: false);
    return HooksSnapshot.fromMap(Map<String, dynamic>.from(res));
  }

  /// Saves the full hook list from a complete [snapshot], changing only the
  /// `enabled` flag of [hookId]. The desktop rebuilds its event table from
  /// the submitted list, so a partial list would delete configuration; an
  /// incomplete snapshot or an unknown target is refused here.
  Future<void> saveHooks({
    required Map<String, dynamic> workspace,
    required HooksSnapshot snapshot,
    required String hookId,
    required bool enabled,
  }) async {
    if (!snapshot.complete) {
      throw StateError('cannot save an incomplete hooks snapshot');
    }
    var found = false;
    final hooks = <Map<String, dynamic>>[];
    for (final hook in snapshot.hooks) {
      final target = hook.id == hookId;
      if (target) found = true;
      hooks.add(hook.toSaveJson(enabled: target ? enabled : null));
    }
    if (!found) {
      throw ArgumentError.value(hookId, 'hookId', 'not in the hooks snapshot');
    }
    assert(hooks.length == snapshot.hooks.length);
    await _run('saveHooks', {
      ..._hookScope(workspace),
      'hooks': hooks,
    });
  }

  /// Grants persistent trust for the project hook declaration identified by
  /// the digests of the last [hooks] answer.
  Future<HookTrustResult> grantHookTrust({
    required Map<String, dynamic> workspace,
    required String bundleDigest,
    required String hookDeclarationDigest,
  }) async {
    final res = await _run('grantHookTrust', {
      ..._hookScope(workspace),
      'bundleDigest': bundleDigest,
      'hookDeclarationDigest': hookDeclarationDigest,
    });
    if (res is! Map) return const HookTrustResult(accepted: false);
    return HookTrustResult.fromMap(Map<String, dynamic>.from(res));
  }

  /// Read and write hooks payloads carry the same identity: the explicit one
  /// when present, otherwise the real workspace path. 4.0.0 ignores
  /// validation and echoes the request value, so both sides must agree.
  static Map<String, dynamic> _hookScope(Map<String, dynamic> workspace) {
    final scope = <String, dynamic>{...workspace};
    final path = scope['workspacePath'];
    final identity = scope['workspaceIdentity'];
    if ((identity is! String || identity.isEmpty) &&
        path is String &&
        path.isNotEmpty) {
      scope['workspaceIdentity'] = path;
    }
    return scope;
  }

  // ----------------------------------------------------------- output styles

  /// Output styles (no arguments on the wire).
  Future<List<OutputStyleEntry>> outputStyles() async {
    final res = await _run('outputStyles', null);
    if (res is! Map) return const [];
    final list = res['styles'];
    if (list is! List) return const [];
    return [
      for (final item in list)
        if (item is Map)
          if ('${item['id'] ?? ''}'.isNotEmpty)
            OutputStyleEntry.fromMap(Map<String, dynamic>.from(item)),
    ];
  }

  /// Activates one output style. The desktop writes the user-level setting;
  /// the response is ignored and the page re-reads the list.
  Future<void> setActiveStyle({required String styleId}) async {
    await _run('setOutputStyle', {'styleId': styleId});
  }

  // -------------------------------------------------------------- subagents

  /// Subagent management list (desktop 4.2.0 `subagents.list`): one
  /// argument object, `mode: 'allRuntimeScopes'` for the four runtime
  /// scopes. The answer is `{agents, capability, diagnostics}`.
  Future<SubagentsView> subagents({
    required Map<String, dynamic> workspace,
  }) async {
    final res = await _run('subagents', {
      ...workspace,
      'mode': 'allRuntimeScopes',
    });
    if (res is! Map) return const SubagentsView();
    return SubagentsView.fromMap(Map<String, dynamic>.from(res));
  }

  /// Enables / disables one user-scope subagent (`setEnabled`). The desktop
  /// only applies the disabled set to `scope == 'user'` entries.
  Future<void> setAgentEnabled({
    required String agentId,
    required bool enabled,
  }) async {
    await _run('setAgentEnabled', {'agentId': agentId, 'enabled': enabled});
  }

  /// Sets / clears one built-in subagent's model override
  /// (`setBuiltInModelOverride`). A null [modelSelection] clears the
  /// override; [inheritParentModel] records "follow the main model".
  Future<void> setBuiltInAgentModel({
    required String agentName,
    Map<String, dynamic>? modelSelection,
    bool inheritParentModel = false,
  }) async {
    await _run('setBuiltInAgentModel', {
      'agentName': agentName,
      'modelSelection': modelSelection,
      'inheritParentModel': inheritParentModel,
    });
  }

  /// Sets / clears one plugin subagent's model override
  /// (`setPluginAgentModelOverride`). The desktop rejects ids without the
  /// `plugin:` prefix; the page gates the entry on that prefix.
  Future<void> setPluginAgentModel({
    required String agentId,
    Map<String, dynamic>? modelSelection,
  }) async {
    await _run('setPluginAgentModel', {
      'agentId': agentId,
      'modelSelection': modelSelection,
    });
  }

  /// Creates one user-scope subagent (`createAgent`); [config] is the
  /// official user-agent config object.
  Future<void> createSubagent({
    required Map<String, dynamic> config,
    String scope = 'user',
  }) async {
    await _run('createSubagent', {'config': config, 'scope': scope});
  }

  /// Updates one user-scope subagent (`updateAgent`); [oldFilePath] is the
  /// list-reported [SubagentAgent.path] — wire-optional, so a row without a
  /// path omits the key instead of blocking the save.
  Future<void> updateSubagent({
    required String agentId,
    required Map<String, dynamic> config,
    String? oldFilePath,
  }) async {
    await _run('updateSubagent', {
      'agentId': agentId,
      'config': config,
      if (oldFilePath != null && oldFilePath.isNotEmpty)
        'oldFilePath': oldFilePath,
    });
  }

  /// Deletes one subagent (`deleteAgent`); [filePath] is the list-reported
  /// [SubagentAgent.path].
  Future<void> deleteSubagent({
    required String agentId,
    required String filePath,
  }) async {
    await _run('deleteSubagent', {'agentId': agentId, 'filePath': filePath});
  }
}

/// The desktop does not expose one of the methods this port needs: the
/// extension classification is unsupported on that build. Distinct from
/// transport / validation failures, which stay retryable.
class ExtensionUnsupportedException implements Exception {
  final String op;
  final String channel;
  final String message;

  const ExtensionUnsupportedException(this.op, this.channel, this.message);

  @override
  String toString() => 'ExtensionUnsupportedException: $channel.$op: $message';
}

/// One model selection of a subagent (`{providerId, modelId,
/// options?:{reasoningLevel}}`). Both ids are required on the wire; a
/// malformed value degrades to null at the caller.
class SubagentModelSelection {
  final String providerId;
  final String modelId;
  final String? reasoningLevel;

  const SubagentModelSelection({
    required this.providerId,
    required this.modelId,
    this.reasoningLevel,
  });

  /// Composite `provider/model` value — the `model` config option's value.
  String get composite => '$providerId/$modelId';

  /// Wire shape; `options` is omitted when no level was picked (the
  /// desktop's normalize step also drops an empty options object).
  Map<String, dynamic> toJson() => {
        'providerId': providerId,
        'modelId': modelId,
        if (reasoningLevel != null)
          'options': {'reasoningLevel': reasoningLevel},
      };

  static SubagentModelSelection? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final providerId = raw['providerId'];
    final modelId = raw['modelId'];
    if (providerId is! String || providerId.isEmpty) return null;
    if (modelId is! String || modelId.isEmpty) return null;
    final options = raw['options'];
    final level = options is Map ? options['reasoningLevel'] : null;
    return SubagentModelSelection(
      providerId: providerId,
      modelId: modelId,
      reasoningLevel: level is String && level.isNotEmpty ? level : null,
    );
  }
}

/// One subagent of `subagents.list`. Everything except [id]/[name] is
/// wire-optional and parsed defensively (the drift policy of the other
/// extension parsers); [raw] keeps the original map for the edit form.
class SubagentAgent {
  final String id;
  final String name;
  final String? description;
  final String scope;
  final String? source;
  final bool enabled;
  final bool readOnly;
  final String? path;

  /// Model fields: the semantics between the effective selection and the
  /// explicit override are unverified (design §2.1). [explicitModelSelection]
  /// prefers the override and falls back to the effective field; a real
  /// device may flip that preference.
  final SubagentModelSelection? modelSelection;
  final SubagentModelSelection? modelSelectionOverride;
  final bool inheritParentModel;
  final String? systemPrompt;
  final List<String>? tools;
  final String? color;
  final bool? injectAgentsMd;
  final Map<String, dynamic> raw;

  const SubagentAgent({
    required this.id,
    required this.name,
    this.description,
    this.scope = '',
    this.source,
    this.enabled = true,
    this.readOnly = false,
    this.path,
    this.modelSelection,
    this.modelSelectionOverride,
    this.inheritParentModel = false,
    this.systemPrompt,
    this.tools,
    this.color,
    this.injectAgentsMd,
    this.raw = const {},
  });

  /// Explicit override as the row summary / sheet pre-selection read it:
  /// the override field first, the effective field as the unverified
  /// fallback (design §2.1).
  SubagentModelSelection? get explicitModelSelection =>
      modelSelectionOverride ?? modelSelection;

  /// Scope group of the management page; an unrecognized scope reads as
  /// the user group, and [hasKnownScope] marks it read-only.
  String get group {
    if (scope == 'workspace') return 'workspace';
    if (scope == 'plugin' || source == 'plugin') return 'plugin';
    if (scope == 'built-in') return 'built-in';
    return 'user';
  }

  bool get hasKnownScope =>
      scope == 'user' ||
      scope == 'workspace' ||
      scope == 'plugin' ||
      scope == 'built-in';

  factory SubagentAgent.fromMap(Map<String, dynamic> raw) {
    final tools = raw['tools'];
    final inject = raw['injectAgentsMd'];
    return SubagentAgent(
      id: '${raw['id'] ?? ''}',
      name: '${raw['name'] ?? raw['id'] ?? ''}',
      description: _text(raw['description']),
      scope: '${raw['scope'] ?? ''}',
      source: _text(raw['source']),
      enabled: raw['enabled'] != false,
      readOnly: raw['readOnly'] == true,
      path: _text(raw['path']),
      modelSelection: SubagentModelSelection.fromMap(raw['modelSelection']),
      modelSelectionOverride:
          SubagentModelSelection.fromMap(raw['modelSelectionOverride']),
      inheritParentModel: raw['inheritParentModel'] == true,
      systemPrompt: _text(raw['systemPrompt']),
      tools: tools is List
          ? [
              for (final tool in tools)
                if (tool is String && tool.isNotEmpty) tool,
            ]
          : null,
      color: _text(raw['color']),
      injectAgentsMd: inject is bool ? inject : null,
      raw: Map<String, dynamic>.from(raw),
    );
  }

  /// Local echo of one successful `setEnabled` write.
  SubagentAgent withEnabled(bool value) => SubagentAgent(
        id: id,
        name: name,
        description: description,
        scope: scope,
        source: source,
        enabled: value,
        readOnly: readOnly,
        path: path,
        modelSelection: modelSelection,
        modelSelectionOverride: modelSelectionOverride,
        inheritParentModel: inheritParentModel,
        systemPrompt: systemPrompt,
        tools: tools,
        color: color,
        injectAgentsMd: injectAgentsMd,
        raw: raw,
      );

  /// Local echo of one successful model-override write. Both model fields
  /// collapse to the submitted selection so the row summary reflects the
  /// write even though the effective/override split is unverified.
  SubagentAgent withModelOverride(
    SubagentModelSelection? selection, {
    required bool inheritParentModel,
  }) =>
      SubagentAgent(
        id: id,
        name: name,
        description: description,
        scope: scope,
        source: source,
        enabled: enabled,
        readOnly: readOnly,
        path: path,
        modelSelection: selection,
        modelSelectionOverride: selection,
        inheritParentModel: inheritParentModel,
        systemPrompt: systemPrompt,
        tools: tools,
        color: color,
        injectAgentsMd: injectAgentsMd,
        raw: raw,
      );
}

/// One `diagnostics` entry of `subagents.list`.
class SubagentDiagnostic {
  final String code;
  final String message;
  final String? path;

  const SubagentDiagnostic({this.code = '', this.message = '', this.path});

  factory SubagentDiagnostic.fromMap(Map<String, dynamic> raw) =>
      SubagentDiagnostic(
        code: '${raw['code'] ?? ''}',
        message: '${raw['message'] ?? ''}',
        path: _text(raw['path']),
      );
}

/// The `{agents, capability, diagnostics}` envelope of `subagents.list`.
/// `userScopeAvailable` is a runtime verdict of the desktop (not a version
/// gate); a missing / malformed field reads as available (design §1).
class SubagentsView {
  final List<SubagentAgent> agents;
  final bool userScopeAvailable;
  final String? userScopeReason;
  final List<SubagentDiagnostic> diagnostics;

  const SubagentsView({
    this.agents = const [],
    this.userScopeAvailable = true,
    this.userScopeReason,
    this.diagnostics = const [],
  });

  factory SubagentsView.fromMap(Map<String, dynamic> raw) {
    final capability = raw['capability'];
    var available = true;
    String? reason;
    if (capability is Map) {
      final flag = capability['userScopeAvailable'];
      if (flag is bool) available = flag;
      reason = _text(capability['userScopeReason']);
    }
    final list = raw['agents'];
    final diagnostics = raw['diagnostics'];
    return SubagentsView(
      agents: list is List
          ? [
              for (final item in list)
                if (item is Map)
                  if ('${item['id'] ?? item['name'] ?? ''}'.isNotEmpty)
                    SubagentAgent.fromMap(Map<String, dynamic>.from(item)),
            ]
          : const [],
      userScopeAvailable: available,
      userScopeReason: reason,
      diagnostics: diagnostics is List
          ? [
              for (final item in diagnostics)
                if (item is Map)
                  SubagentDiagnostic.fromMap(Map<String, dynamic>.from(item)),
            ]
          : const [],
    );
  }
}

/// One MCP server entry, normalized from the `statuses` record.
class McpServerStatus {
  final String name;
  final String status;
  final String? transport;
  final int? toolCount;
  final String? updatedAt;
  final String? error;
  final String? failureKind;

  /// 4.0.0 does not emit `scope`; parsed only for older-desktop
  /// compatibility and never used as the primary project signal.
  final String? scope;

  /// Project-declaration trust block; null for user-level, plugin-bundled
  /// and same-name-merged entries.
  final McpWorkspaceTrust? workspaceTrust;

  const McpServerStatus({
    required this.name,
    required this.status,
    this.transport,
    this.toolCount,
    this.updatedAt,
    this.error,
    this.failureKind,
    this.scope,
    this.workspaceTrust,
  });

  /// Status vocabulary of the 4.0.0 desktop schema. `error` is a FIELD, not
  /// a status value.
  static const knownStatuses = [
    'connecting',
    'connected',
    'disabled',
    'disconnected',
    'failed',
    'untrusted',
  ];

  bool get isKnownStatus => knownStatuses.contains(status);

  factory McpServerStatus.fromEntry(String name, Map<String, dynamic> raw) {
    final trust = raw['workspaceTrust'];
    return McpServerStatus(
      name: name,
      status: '${raw['status'] ?? ''}',
      transport: _text(raw['transport']),
      toolCount: (raw['toolCount'] as num?)?.toInt(),
      updatedAt: _text(raw['updatedAt']),
      error: _text(raw['error']),
      failureKind: _text(raw['failureKind']),
      scope: _text(raw['scope']),
      workspaceTrust: trust is Map
          ? McpWorkspaceTrust.fromMap(Map<String, dynamic>.from(trust))
          : null,
    );
  }
}

/// The `workspaceTrust` block of a project-declared MCP server. Missing
/// fields fail closed: an empty digest hides the switch, and empty
/// [sourcePaths] keeps the row read-only.
class McpWorkspaceTrust {
  /// Empty string when the desktop omits it; [hasDigest] is then false.
  final String declarationDigest;

  /// Files that declared the server (absolute paths). Used to prove the
  /// trust belongs to the selected project; empty = fail-closed.
  final List<String> sourcePaths;

  final String display;
  final bool trusted;

  /// Missing field defaults to true (the desktop's own default); an explicit
  /// false means the server is disabled at declaration level.
  final bool configuredEnabled;
  final String? transport;

  const McpWorkspaceTrust({
    this.declarationDigest = '',
    this.sourcePaths = const [],
    this.display = '',
    this.trusted = false,
    this.configuredEnabled = true,
    this.transport,
  });

  bool get hasDigest => declarationDigest.isNotEmpty;

  factory McpWorkspaceTrust.fromMap(Map<String, dynamic> raw) =>
      McpWorkspaceTrust(
        declarationDigest: _text(raw['declarationDigest']) ?? '',
        sourcePaths: [
          if (raw['sourcePaths'] is List)
            for (final path in raw['sourcePaths'] as List)
              if (path is String && path.isNotEmpty) path,
        ],
        display: _text(raw['display']) ?? '',
        trusted: raw['trusted'] == true,
        configuredEnabled: raw['configuredEnabled'] != false,
        transport: _text(raw['transport']),
      );
}

/// The `{accepted, reasonCode?}` answer of `setWorkspaceMcpTrust`.
class McpTrustResult {
  final bool accepted;
  final String? reasonCode;

  const McpTrustResult({required this.accepted, this.reasonCode});

  factory McpTrustResult.fromMap(Map<String, dynamic> raw) => McpTrustResult(
        accepted: raw['accepted'] == true,
        reasonCode: _text(raw['reasonCode']),
      );
}

/// One plugin row. `enabledSource` is the optional origin
/// (`user`/`workspace`); a missing field means the inherited default. The
/// extension page reads it as a subtitle only, never as a scope gate.
class PluginEntry {
  final String id;
  final String name;
  final String version;
  final String description;
  final bool enabled;
  final String? enabledSource;
  final String? packageStatus;

  const PluginEntry({
    required this.id,
    required this.name,
    required this.version,
    required this.description,
    required this.enabled,
    this.enabledSource,
    this.packageStatus,
  });

  factory PluginEntry.fromMap(Map<String, dynamic> raw) => PluginEntry(
        id: '${raw['id'] ?? ''}',
        name: '${raw['name'] ?? raw['id'] ?? ''}',
        version: '${raw['version'] ?? ''}',
        description: '${raw['description'] ?? ''}',
        enabled: raw['enabled'] == true,
        enabledSource: _text(raw['enabledSource']),
        packageStatus: _text(raw['packageStatus']),
      );

  PluginEntry copyWith({bool? enabled, String? enabledSource}) => PluginEntry(
        id: id,
        name: name,
        version: version,
        description: description,
        enabled: enabled ?? this.enabled,
        enabledSource: enabledSource ?? this.enabledSource,
        packageStatus: packageStatus,
      );
}

/// One `diagnostics` entry of the plugin list (kept for the wire contract;
/// the first version renders no diagnostics).
class PluginDiagnostic {
  final String code;
  final String message;
  final String? pluginId;
  final String? severity;

  const PluginDiagnostic({
    required this.code,
    required this.message,
    this.pluginId,
    this.severity,
  });

  factory PluginDiagnostic.fromMap(Map<String, dynamic> raw) =>
      PluginDiagnostic(
        code: '${raw['code'] ?? ''}',
        message: '${raw['message'] ?? ''}',
        pluginId: _text(raw['pluginId']),
        severity: _text(raw['severity']),
      );
}

/// The `{plugins, diagnostics}` envelope.
class PluginCatalog {
  final List<PluginEntry> plugins;
  final List<PluginDiagnostic> diagnostics;

  const PluginCatalog({
    this.plugins = const [],
    this.diagnostics = const [],
  });
}

/// The `{plugin?, enabled?}` answer of `setPluginEnabled`; null fields mean
/// the desktop omitted them (the UI falls back to the submitted value).
class PluginToggleResult {
  final PluginEntry? plugin;
  final bool? enabled;

  const PluginToggleResult({this.plugin, this.enabled});
}

/// Structured `location` of one hook. A legacy string location is NOT
/// converted: [HookEntry.location] stays null and the raw string remains in
/// [HookEntry.raw].
class HookLocation {
  final String? source;
  final String? scope;
  final String? directoryPath;
  final String? projectPath;

  const HookLocation({
    this.source,
    this.scope,
    this.directoryPath,
    this.projectPath,
  });

  factory HookLocation.fromMap(Map<String, dynamic> raw) => HookLocation(
        source: _text(raw['source']),
        scope: _text(raw['scope']),
        directoryPath: _text(raw['directoryPath']),
        projectPath: _text(raw['projectPath']),
      );
}

/// The `workspaceHook` block of a project hook. `scriptUnavailable` is not
/// parsed: 4.0.0 has no source for it and the page never consumes it.
class HookWorkspaceRef {
  final String? workspaceIdentity;
  final String? bundleDigest;
  final String? hookDeclarationDigest;
  final String? reviewItemId;
  final int? sourceFileIndex;

  /// `not_applicable` / `pending_trust` / `trusted_persistent` /
  /// `blocked_untrusted` / `blocked_policy` / `revoked` / `stale_digest`.
  final String? trustState;

  const HookWorkspaceRef({
    this.workspaceIdentity,
    this.bundleDigest,
    this.hookDeclarationDigest,
    this.reviewItemId,
    this.sourceFileIndex,
    this.trustState,
  });

  factory HookWorkspaceRef.fromMap(Map<String, dynamic> raw) =>
      HookWorkspaceRef(
        workspaceIdentity: _text(raw['workspaceIdentity']),
        bundleDigest: _text(raw['bundleDigest']),
        hookDeclarationDigest: _text(raw['hookDeclarationDigest']),
        reviewItemId: _text(raw['reviewItemId']),
        sourceFileIndex: (raw['sourceFileIndex'] as num?)?.toInt(),
        trustState: _text(raw['trustState']),
      );
}

/// One hook row. [raw] keeps the original wire map so `saveHooks` can send
/// the complete list back without losing fields this model does not consume.
class HookEntry {
  final String id;
  final String event;
  final String command;
  final String? matcher;
  final bool enabled;
  final bool editable;
  final String? configuredState;
  final HookLocation? location;
  final int? timeout;
  final String? type;
  final HookWorkspaceRef? workspaceHook;
  final Map<String, dynamic> raw;

  const HookEntry({
    required this.id,
    required this.event,
    required this.command,
    this.matcher,
    required this.enabled,
    required this.editable,
    this.configuredState,
    this.location,
    this.timeout,
    this.type,
    this.workspaceHook,
    required this.raw,
  });

  factory HookEntry.fromMap(Map<String, dynamic> raw) {
    final rawLocation = raw['location'];
    final location = rawLocation is Map
        ? HookLocation.fromMap(Map<String, dynamic>.from(rawLocation))
        : null;
    final rawWorkspace = raw['workspaceHook'];
    final workspaceHook = rawWorkspace is Map
        ? HookWorkspaceRef.fromMap(Map<String, dynamic>.from(rawWorkspace))
        : null;
    final explicitEditable = raw['editable'];
    return HookEntry(
      id: '${raw['id'] ?? ''}',
      event: '${raw['event'] ?? ''}',
      command: '${raw['command'] ?? ''}',
      matcher: _text(raw['matcher']),
      enabled: raw['enabled'] == true,
      // Desktop default: no location or a zcode source is editable; a
      // legacy string location (or claude/agents/plugin) is read-only
      // unless the payload explicitly says editable.
      editable: explicitEditable is bool
          ? explicitEditable
          : rawLocation == null || location?.source == 'zcode',
      configuredState: _text(raw['configuredState']),
      location: location,
      timeout: (raw['timeout'] as num?)?.toInt(),
      type: _text(raw['type']),
      workspaceHook: workspaceHook,
      raw: Map<String, dynamic>.from(raw),
    );
  }

  bool get isProject => location?.scope == 'project';

  /// zcode-sourced (or no location block at all). Only these rows get a
  /// toggle; plugin/agents/claude hooks are read-only in this page.
  bool get isZcode =>
      location?.source == 'zcode' ||
      (location == null && raw['location'] == null);

  bool get needsTrust =>
      workspaceHook != null &&
      workspaceHook!.trustState != 'trusted_persistent';

  bool get hasTrustDigests =>
      (workspaceHook?.bundleDigest?.isNotEmpty ?? false) &&
      (workspaceHook?.hookDeclarationDigest?.isNotEmpty ?? false);

  bool get canTrust {
    final state = workspaceHook?.trustState;
    return needsTrust &&
        hasTrustDigests &&
        (state == 'pending_trust' ||
            state == 'revoked' ||
            state == 'stale_digest');
  }

  /// Trust button gate: the trust state must allow it and the identity, when
  /// present, must equal the real selected project path. 4.0.0 only echoes
  /// identity, so a null identity is allowed (the desktop resolves by path).
  bool canTrustIn(Map<String, dynamic> scope) {
    if (!canTrust) return false;
    final identity = workspaceHook?.workspaceIdentity;
    return identity == null || _samePath(identity, scope['workspacePath']);
  }

  bool get canToggle => editable && !needsTrust && isZcode;

  /// The entry as `saveHooks` expects it: the original wire map with only
  /// the requested `enabled` override applied.
  Map<String, dynamic> toSaveJson({bool? enabled}) => {
        ...raw,
        if (enabled != null) 'enabled': enabled,
      };
}

/// The `{hooks, hooksEnabled?, workspaceHookSnapshot?}` envelope of
/// `loadHooks`. [complete] is false when the payload or any entry cannot be
/// fully read; [saveHooks] refuses to write then.
class HooksSnapshot {
  final List<HookEntry> hooks;

  /// Global hooks switch; null when the desktop omits the field (the header
  /// row is then hidden instead of guessed).
  final bool? hooksEnabled;

  /// First version does not consume it; kept for the wire contract.
  final Map<String, dynamic>? workspaceHookSnapshot;

  final bool complete;

  const HooksSnapshot({
    this.hooks = const [],
    this.hooksEnabled,
    this.workspaceHookSnapshot,
    this.complete = true,
  });

  factory HooksSnapshot.fromMap(Map<String, dynamic> raw) {
    var complete = true;
    final hooks = <HookEntry>[];
    final list = raw['hooks'];
    if (list is List) {
      for (final item in list) {
        if (item is! Map) {
          complete = false;
          continue;
        }
        final map = Map<String, dynamic>.from(item);
        final id = map['id'];
        if (id is! String || id.isEmpty) {
          complete = false;
          continue;
        }
        hooks.add(HookEntry.fromMap(map));
      }
    } else {
      // A successful answer always carries the list; its absence must not
      // turn into an empty save that wipes the desktop config.
      complete = false;
    }
    final snapshot = raw['workspaceHookSnapshot'];
    final enabled = raw['hooksEnabled'];
    return HooksSnapshot(
      hooks: hooks,
      hooksEnabled: enabled is bool ? enabled : null,
      workspaceHookSnapshot:
          snapshot is Map ? Map<String, dynamic>.from(snapshot) : null,
      complete: complete,
    );
  }
}

/// The `{accepted, reasonCode?}` answer of `grantWorkspaceHookTrust`.
class HookTrustResult {
  final bool accepted;
  final String? reasonCode;

  const HookTrustResult({required this.accepted, this.reasonCode});

  factory HookTrustResult.fromMap(Map<String, dynamic> raw) => HookTrustResult(
        accepted: raw['accepted'] == true,
        reasonCode: _text(raw['reasonCode']),
      );
}

/// One output-style row.
class OutputStyleEntry {
  final String id;
  final String name;
  final String description;
  final String content;
  final bool enabled;
  final bool isBuiltIn;

  const OutputStyleEntry({
    required this.id,
    required this.name,
    required this.description,
    required this.content,
    required this.enabled,
    required this.isBuiltIn,
  });

  factory OutputStyleEntry.fromMap(Map<String, dynamic> raw) =>
      OutputStyleEntry(
        id: '${raw['id'] ?? ''}',
        name: '${raw['name'] ?? raw['id'] ?? ''}',
        description: '${raw['description'] ?? ''}',
        content: '${raw['content'] ?? ''}',
        enabled: raw['enabled'] == true,
        isBuiltIn: raw['isBuiltIn'] == true,
      );
}

/// Whether the MCP trust switch is actionable for [project].
///
/// Order matters and mirrors the row rendering: disabled / declaration
/// disabled first, then trust presence and digest, then the optional legacy
/// `scope` guard, then source-path ownership. The `scope` check only fires
/// when an older desktop actually sends the field (4.0.0 never does).
bool mcpTrustActionable(McpServerStatus item, Map<String, dynamic> project) {
  final trust = item.workspaceTrust;
  if (trust == null || !trust.hasDigest) return false;
  if (item.status == 'disabled' || !trust.configuredEnabled) return false;
  if (item.scope != null && item.scope != 'workspace') return false;
  return _trustBelongsToWorkspace(trust, project['workspacePath']);
}

/// True when at least one declaration file sits inside [workspacePath].
/// Empty source paths fail closed; the comparison is separator- and
/// case-normalized, exact or separator-prefixed (`/repo` never matches
/// `/repo2`).
bool _trustBelongsToWorkspace(
  McpWorkspaceTrust trust,
  Object? workspacePath,
) {
  if (workspacePath is! String || workspacePath.isEmpty) return false;
  if (trust.sourcePaths.isEmpty) return false;
  for (final source in trust.sourcePaths) {
    if (_pathWithin(source, workspacePath)) return true;
  }
  return false;
}

bool _pathWithin(String path, String root) {
  final candidate = _normalizePath(path);
  final base = _normalizePath(root);
  if (candidate.isEmpty || base.isEmpty) return false;
  if (candidate == base) return true;
  if (base == '/') return candidate.startsWith('/');
  return candidate.startsWith('$base/');
}

bool _samePath(String a, Object? b) {
  if (b is! String || b.isEmpty) return false;
  final left = _normalizePath(a);
  final right = _normalizePath(b);
  return left.isNotEmpty && left == right;
}

String _normalizePath(String path) {
  var normalized = path.trim().replaceAll('\\', '/');
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized.toLowerCase();
}

String? _text(Object? value) {
  if (value is String && value.isNotEmpty) return value;
  if (value is num) return '$value';
  return null;
}
