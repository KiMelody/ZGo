import 'channel_client.dart';
import 'method_probe.dart';

/// Remote extension catalog of the connected desktop: MCP server statuses,
/// plugins, project memories, hooks and output styles. One port owns all five
/// channels (unlike the single-channel [AutomationPort]); every operation
/// passes its channel explicitly to [call].
///
/// Method-name status (2026-11-22, live-probed desktop 3.19.1 — see
/// `.trellis/tasks/11-21-extension-panels/research/probe-hooks-output-style.md`):
/// - `listWorkspaceMcpServerStatuses` / `listPlugins` / `listProjectMemories` /
///   `loadHooks` / `listStyles` are CONFIRMED reachable.
/// - `getHooks` / `listHooks` / `getStyles` do NOT exist (live "Method not
///   found"), so they stay out of the candidate tables (ADR-0003: a candidate
///   table lists real alternatives, never invented fallbacks).
/// - `getUserStylesDirectory` exists but is out of scope (no display need).
///
/// Wire schema of the five payloads (zod-style, from
/// `.local-archive/asar3182/host/chunk-IEBWXNOE.js` + the 3.19.1 live probe):
/// ```text
/// // The remote channel takes the workspace scope FLATTENED on the payload
/// // (the nested `{workspace: {...}}` object is the desktop-internal service
/// // schema and is rejected by the channel handler). The client never sends
/// // `workspaceKey`; the desktop resolves it from `workspacePath`.
/// workspaceScope = { workspacePath: string, workspaceIdentity?: string }
///
/// mcpStatuses(workspaceScope) -> {
///   statuses: record<serverName, {
///     status: 'connecting'|'connected'|'disabled'|'disconnected'|'failed'|'untrusted',
///     workspaceTrust?: string,
///     transport: 'stdio'|'http'|'sse',
///     toolCount: number(int >= 0),
///     updatedAt: string,
///     error?: string, failureKind?: string,
///     protocolEra?: string,          // 3.19.1 addition, not consumed
///   }>,
/// }
///
/// plugins({...workspaceScope, configScope: 'workspace'}) -> {
///   plugins: list<{
///     id: string, name: string, version?: string, description?: string,
///     enabled: boolean,
///     enabledSource?: 'user'|'workspace',  // missing = inherited default
///     packageStatus?: string,
///     // author / rootPath / skillCount / marketplace / components … not consumed
///   }>,
///   diagnostics: list<{code, message, pluginId, severity}>,
/// }
///
/// setPluginEnabled({...workspaceScope, pluginId, enabled, scope: 'workspace'})
///   -> { plugin?: pluginItem, enabled?: boolean }
///
/// projectMemories() -> list<{
///   id: string, label: string, updatedAt: string,
///   files: list<{name, path, kind, size, updatedAt}>,
/// }>
///
/// hooks({workspacePath}) -> {
///   hooks: list<{id, event, command, matcher?, enabled, editable,
///                configuredState, location, timeout?, type?, workspaceHook?}>,
///   hooksEnabled?: boolean,
///   workspaceHookSnapshot?: map,     // first version does not consume it
/// }
///
/// outputStyles() -> {
///   styles: list<{id, name, description, content, enabled, isBuiltIn}>,
/// }
/// ```
///
/// `configScope` / `scope` are constants folded into the payload here: the
/// first version only ever shows the workspace-effective view, so the list and
/// the toggle cannot disagree (live evidence: `workspace` = workspace-effective
/// state, `user` = user-level raw state).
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
    'plugins': Channels.pluginManagement,
    'setPluginEnabled': Channels.pluginManagement,
    'projectMemories': Channels.memory,
    'hooks': Channels.hooks,
    'outputStyles': Channels.outputStyle,
  };

  /// Operation → candidate method names (live-confirmed name first). The read
  /// operations carry no write method name; the single write operation
  /// (`setPluginEnabled`) carries only its own method.
  static const Map<String, List<String>> opCandidates = {
    'mcpStatuses': ['listWorkspaceMcpServerStatuses'],
    'plugins': ['listPlugins'],
    'setPluginEnabled': ['setPluginEnabled'],
    'projectMemories': ['listProjectMemories'],
    'hooks': ['loadHooks'],
    'outputStyles': ['listStyles'],
  };

  /// Read-only operations (their candidate tables must stay write-free).
  static const List<String> readOps = [
    'mcpStatuses',
    'plugins',
    'projectMemories',
    'hooks',
    'outputStyles',
  ];

  /// Write operations of this port (the only one is the plugin toggle).
  static const List<String> writeOps = ['setPluginEnabled'];

  late final Map<String, MethodProbe> _probes = {
    for (final channel in opChannels.values.toSet())
      channel: MethodProbe((method, args) => call(channel, method, args)),
  };

  Future<dynamic> _run(String op, Map<String, dynamic>? payload) {
    final channel = opChannels[op];
    final candidates = opCandidates[op];
    if (channel == null || candidates == null) {
      throw ArgumentError.value(op, 'op', 'unknown extension catalog op');
    }
    return _probes[channel]!.run(
      op,
      candidates,
      argsOf: payload == null ? null : (_) => <Object?>[payload],
    );
  }

  // ------------------------------------------------------------------- MCP

  /// MCP server statuses of [workspace] (read-only). The desktop answers a
  /// record keyed by server name; this normalizes it to a list.
  Future<List<McpServerStatus>> mcpStatuses({
    required Map<String, dynamic> workspace,
  }) async {
    final res = await _run('mcpStatuses', {...workspace});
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

  // --------------------------------------------------------------- plugins

  /// Plugin list of [workspace] (`configScope: 'workspace'` = the effective
  /// workspace view).
  Future<PluginCatalog> plugins({
    required Map<String, dynamic> workspace,
  }) async {
    final res = await _run('plugins', {
      ...workspace,
      'configScope': 'workspace',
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

  /// Enables/disables one plugin (`scope: 'workspace'`, same view as the
  /// list). The response is echoed back for the row backfill; missing fields
  /// stay null so the UI can fall back to the submitted value.
  Future<PluginToggleResult> setPluginEnabled({
    required Map<String, dynamic> workspace,
    required String pluginId,
    required bool enabled,
  }) async {
    final res = await _run('setPluginEnabled', {
      ...workspace,
      'pluginId': pluginId,
      'enabled': enabled,
      'scope': 'workspace',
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

  // -------------------------------------------------------------- memories

  /// Project memory directories (no workspace argument on the wire).
  Future<List<MemoryDirectoryEntry>> projectMemories() async {
    final res = await _run('projectMemories', null);
    if (res is! List) return const [];
    return [
      for (final item in res)
        if (item is Map)
          if ('${item['id'] ?? ''}'.isNotEmpty)
            MemoryDirectoryEntry.fromMap(Map<String, dynamic>.from(item)),
    ];
  }

  // ----------------------------------------------------------------- hooks

  /// Hooks of [workspace] (read-only). The payload carries ONLY
  /// `workspacePath` — the 3.19.1 probe sent exactly that and the identity
  /// tolerance is unverified, so no extra key rides along.
  Future<HooksSnapshot> hooks({
    required Map<String, dynamic> workspace,
  }) async {
    final res = await _run('hooks', {
      'workspacePath': workspace['workspacePath'],
    });
    if (res is! Map) return const HooksSnapshot();
    final list = res['hooks'];
    final enabled = res['hooksEnabled'];
    return HooksSnapshot(
      hooks: [
        if (list is List)
          for (final item in list)
            if (item is Map)
              if ('${item['id'] ?? ''}'.isNotEmpty)
                HookEntry.fromMap(Map<String, dynamic>.from(item)),
      ],
      hooksEnabled: enabled is bool ? enabled : null,
    );
  }

  // ----------------------------------------------------------- output styles

  /// Output styles (no arguments on the wire; read-only).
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

  const McpServerStatus({
    required this.name,
    required this.status,
    this.transport,
    this.toolCount,
    this.updatedAt,
    this.error,
    this.failureKind,
  });

  /// Status vocabulary of the desktop schema (`ML` in 3.18.2). `error` is a
  /// FIELD, not a status value.
  static const knownStatuses = [
    'connecting',
    'connected',
    'disabled',
    'disconnected',
    'failed',
    'untrusted',
  ];

  bool get isKnownStatus => knownStatuses.contains(status);

  factory McpServerStatus.fromEntry(String name, Map<String, dynamic> raw) =>
      McpServerStatus(
        name: name,
        status: '${raw['status'] ?? ''}',
        transport: _text(raw['transport']),
        toolCount: (raw['toolCount'] as num?)?.toInt(),
        updatedAt: _text(raw['updatedAt']),
        error: _text(raw['error']),
        failureKind: _text(raw['failureKind']),
      );
}

/// One plugin row. `enabledSource` is the optional origin
/// (`user`/`workspace`); a missing field means the inherited default.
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

/// One project-memory directory (group + file members).
class MemoryDirectoryEntry {
  final String id;
  final String label;
  final String? updatedAt;
  final List<MemoryFile> files;

  const MemoryDirectoryEntry({
    required this.id,
    required this.label,
    this.updatedAt,
    this.files = const [],
  });

  factory MemoryDirectoryEntry.fromMap(Map<String, dynamic> raw) {
    final files = raw['files'];
    return MemoryDirectoryEntry(
      id: '${raw['id'] ?? ''}',
      label: '${raw['label'] ?? ''}',
      updatedAt: _text(raw['updatedAt']),
      files: [
        if (files is List)
          for (final item in files)
            if (item is Map)
              MemoryFile.fromMap(Map<String, dynamic>.from(item)),
      ],
    );
  }
}

/// One file member of a project-memory directory.
class MemoryFile {
  final String name;
  final String path;
  final String? kind;
  final int? size;
  final String? updatedAt;

  const MemoryFile({
    required this.name,
    required this.path,
    this.kind,
    this.size,
    this.updatedAt,
  });

  factory MemoryFile.fromMap(Map<String, dynamic> raw) => MemoryFile(
        name: '${raw['name'] ?? ''}',
        path: '${raw['path'] ?? ''}',
        kind: _text(raw['kind']),
        size: (raw['size'] as num?)?.toInt(),
        updatedAt: _text(raw['updatedAt']),
      );
}

/// The `{hooks, hooksEnabled?}` envelope of `loadHooks`.
class HooksSnapshot {
  final List<HookEntry> hooks;

  /// Global hooks switch; null when the desktop omits the field (the header
  /// row is then hidden instead of guessed).
  final bool? hooksEnabled;

  const HooksSnapshot({this.hooks = const [], this.hooksEnabled});
}

/// One hook row (read-only).
class HookEntry {
  final String id;
  final String event;
  final String command;
  final String? matcher;
  final bool enabled;
  final bool editable;
  final String? configuredState;
  final String? location;
  final int? timeout;
  final String? type;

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
  });

  factory HookEntry.fromMap(Map<String, dynamic> raw) => HookEntry(
        id: '${raw['id'] ?? ''}',
        event: '${raw['event'] ?? ''}',
        command: '${raw['command'] ?? ''}',
        matcher: _text(raw['matcher']),
        enabled: raw['enabled'] == true,
        editable: raw['editable'] == true,
        configuredState: _text(raw['configuredState']),
        location: _text(raw['location']),
        timeout: (raw['timeout'] as num?)?.toInt(),
        type: _text(raw['type']),
      );
}

/// One output-style row (read-only).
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

String? _text(Object? value) {
  if (value is String && value.isNotEmpty) return value;
  if (value is num) return '$value';
  return null;
}
