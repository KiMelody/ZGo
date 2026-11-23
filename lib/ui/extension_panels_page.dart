import 'dart:async';

import 'package:flutter/material.dart';

import '../protocol/extension_catalog.dart';
import '../state/device_session.dart';
import '../state/device_store.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/dropdown_field.dart';
import 'widgets/pressable.dart';

/// Remote extension management of one desktop: MCP server statuses, plugins
/// (with the enable switch), project memories, and the read-only hooks /
/// output-style lists.
///
/// Each of the five sections loads independently and degrades to its own
/// empty state with a retry (read failures stay silent: no banner, no link
/// rebuild — the port rides `DeviceSession.callChannelQuiet`). The page as a
/// whole has two empty states: no usable session ("device not connected") and
/// a connected session with no active workspace ("no active workspace").
class ExtensionPanelsPage extends StatefulWidget {
  final DeviceStore store;
  final DeviceSessionHub hub;
  final String? initialDeviceId;

  /// Test seam: an explicit host instead of `hub.sessionOf(deviceId)`. A fake
  /// may implement [Listenable] so state flips wake the page like a real
  /// session notification does.
  final ExtensionCatalogHost? host;

  const ExtensionPanelsPage({
    super.key,
    required this.store,
    required this.hub,
    this.initialDeviceId,
    this.host,
  });

  @override
  State<ExtensionPanelsPage> createState() => _ExtensionPanelsPageState();
}

class _ExtensionPanelsPageState extends State<ExtensionPanelsPage> {
  String? _deviceId;

  /// Token of the last load round: device id + workspace path/identity. A
  /// change (device switch, session becoming ready, workspace appearing)
  /// triggers a fresh five-domain load without any manual retry.
  String? _loadToken;

  /// Signature of the last rendered device/readiness/scope combination; a
  /// change rebuilds the body (so the empty states and the sections follow
  /// the session without a manual refresh).
  String? _stateSignature;

  // Per-domain state: each section owns its own loading / data / failure.
  bool _mcpLoading = false;
  List<McpServerStatus> _mcp = const [];
  bool _mcpFailed = false;

  bool _pluginsLoading = false;
  List<PluginEntry> _plugins = const [];
  bool _pluginsFailed = false;
  final Set<String> _pluginPending = {};

  bool _memoriesLoading = false;
  List<MemoryDirectoryEntry> _memories = const [];
  bool _memoriesFailed = false;

  bool _hooksLoading = false;
  HooksSnapshot _hooks = const HooksSnapshot();
  bool _hooksFailed = false;

  bool _stylesLoading = false;
  List<OutputStyleEntry> _styles = const [];
  bool _stylesFailed = false;

  /// The injected host when it can also notify (fake hosts implement
  /// [Listenable] so a state flip wakes the page like a real session does).
  Listenable? get _hostListenable {
    final host = widget.host;
    if (host is! Listenable) return null;
    return host as Listenable;
  }

  @override
  void initState() {
    super.initState();
    widget.store.load();
    _deviceId = widget.initialDeviceId;
    widget.store.addListener(_onChanged);
    widget.hub.addListener(_onChanged);
    _hostListenable?.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onChanged());
  }

  @override
  void dispose() {
    widget.store.removeListener(_onChanged);
    widget.hub.removeListener(_onChanged);
    _hostListenable?.removeListener(_onChanged);
    super.dispose();
  }

  List<Device> get _devices =>
      widget.store.devices.where((d) => d.params != null).toList();

  ExtensionCatalogHost? get _host =>
      widget.host ??
      (_deviceId == null ? null : widget.hub.sessionOf(_deviceId!));

  Map<String, dynamic>? get _scope => _host?.extensionScope;

  /// A notifier fired (session state, device list, workspace) — resync out of
  /// the notification call stack so a notify during a build never turns into
  /// a setState-during-build.
  void _onChanged() {
    if (!mounted) return;
    scheduleMicrotask(_sync);
  }

  void _sync() {
    if (!mounted) return;
    final devices = _devices;
    var deviceId = _deviceId;
    if (deviceId == null || !devices.any((d) => d.id == deviceId)) {
      deviceId = devices.isEmpty ? null : devices.first.id;
      if (deviceId != _deviceId) {
        setState(() => _deviceId = deviceId);
      }
    }
    final host = _host;
    final scope = host?.extensionScope;
    final ready = host?.sessionReady ?? false;
    // Rebuild on every meaningful state move (the injected fake host is a
    // plain Listenable, so this page's own rebuild is what surfaces a
    // sessionReady / workspace flip).
    final signature =
        '$deviceId|$ready|${scope?['workspacePath']}|${scope?['workspaceIdentity']}';
    final loadable = host != null && ready && scope != null;
    final token = loadable ? signature : null;
    final needsRebuild = signature != _stateSignature;
    final needsLoad = token != _loadToken;
    if (!needsRebuild && !needsLoad) return;
    _stateSignature = signature;
    _loadToken = token;
    setState(() {});
    if (needsLoad && loadable) _loadAll(host, scope);
  }

  void _loadAll(ExtensionCatalogHost host, Map<String, dynamic> scope) {
    _loadMcp(host, scope);
    _loadPlugins(host, scope);
    _loadMemories(host);
    _loadHooks(host, scope);
    _loadStyles(host);
  }

  /// True when the answer still belongs to the currently shown device and
  /// workspace (a device switch or workspace move discards stale rounds).
  bool _stillCurrent(ExtensionCatalogHost host, [Map<String, dynamic>? scope]) {
    if (!mounted || !identical(_host, host)) return false;
    if (scope == null) return true;
    final current = _scope;
    if (current == null) return false;
    return current['workspacePath'] == scope['workspacePath'] &&
        current['workspaceIdentity'] == scope['workspaceIdentity'];
  }

  Future<void> _loadMcp(
      ExtensionCatalogHost host, Map<String, dynamic> scope) async {
    setState(() {
      _mcpLoading = true;
      _mcpFailed = false;
    });
    try {
      final items = await host.extensionCatalogPort.mcpStatuses(workspace: scope);
      if (!_stillCurrent(host, scope)) return;
      setState(() {
        _mcp = items;
        _mcpLoading = false;
      });
    } catch (_) {
      if (!_stillCurrent(host, scope)) return;
      setState(() {
        _mcpFailed = true;
        _mcpLoading = false;
      });
    }
  }

  Future<void> _loadPlugins(
      ExtensionCatalogHost host, Map<String, dynamic> scope) async {
    setState(() {
      _pluginsLoading = true;
      _pluginsFailed = false;
    });
    try {
      final catalog =
          await host.extensionCatalogPort.plugins(workspace: scope);
      if (!_stillCurrent(host, scope)) return;
      setState(() {
        _plugins = catalog.plugins;
        _pluginsLoading = false;
      });
    } catch (_) {
      if (!_stillCurrent(host, scope)) return;
      setState(() {
        _pluginsFailed = true;
        _pluginsLoading = false;
      });
    }
  }

  Future<void> _loadMemories(ExtensionCatalogHost host) async {
    setState(() {
      _memoriesLoading = true;
      _memoriesFailed = false;
    });
    try {
      final items = await host.extensionCatalogPort.projectMemories();
      if (!_stillCurrent(host)) return;
      setState(() {
        _memories = items;
        _memoriesLoading = false;
      });
    } catch (_) {
      if (!_stillCurrent(host)) return;
      setState(() {
        _memoriesFailed = true;
        _memoriesLoading = false;
      });
    }
  }

  Future<void> _loadHooks(
      ExtensionCatalogHost host, Map<String, dynamic> scope) async {
    setState(() {
      _hooksLoading = true;
      _hooksFailed = false;
    });
    try {
      final snapshot = await host.extensionCatalogPort.hooks(workspace: scope);
      if (!_stillCurrent(host, scope)) return;
      setState(() {
        _hooks = snapshot;
        _hooksLoading = false;
      });
    } catch (_) {
      if (!_stillCurrent(host, scope)) return;
      setState(() {
        _hooksFailed = true;
        _hooksLoading = false;
      });
    }
  }

  Future<void> _loadStyles(ExtensionCatalogHost host) async {
    setState(() {
      _stylesLoading = true;
      _stylesFailed = false;
    });
    try {
      final items = await host.extensionCatalogPort.outputStyles();
      if (!_stillCurrent(host)) return;
      setState(() {
        _styles = items;
        _stylesLoading = false;
      });
    } catch (_) {
      if (!_stillCurrent(host)) return;
      setState(() {
        _stylesFailed = true;
        _stylesLoading = false;
      });
    }
  }

  /// Plugin enable/disable: no optimistic flip — the row keeps its value
  /// until the desktop answers; a missing `enabled` in the answer falls back
  /// to the submitted value; a failure keeps the old value and says so.
  Future<void> _togglePlugin(PluginEntry entry, bool next) async {
    final host = _host;
    final scope = _scope;
    if (host == null || scope == null) return;
    if (_pluginPending.contains(entry.id)) return;
    setState(() => _pluginPending.add(entry.id));
    try {
      final res = await host.extensionCatalogPort.setPluginEnabled(
        workspace: scope,
        pluginId: entry.id,
        enabled: next,
      );
      // A device/workspace switch while the toggle was in flight: the answer
      // belongs to the previous list and must not rewrite the current rows.
      if (!_stillCurrent(host, scope)) return;
      final echoed = res.enabled ?? res.plugin?.enabled ?? next;
      final source = res.plugin?.enabledSource ?? entry.enabledSource;
      setState(() {
        _plugins = [
          for (final p in _plugins)
            p.id == entry.id
                ? p.copyWith(enabled: echoed, enabledSource: source)
                : p,
        ];
      });
    } catch (_) {
      if (!mounted) return;
      if (!_stillCurrent(host, scope)) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(trP(context, 'settings.extensions.toggleFailed',
            [entry.name.isEmpty ? entry.id : entry.name])),
      ));
    } finally {
      if (mounted) setState(() => _pluginPending.remove(entry.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr(context, 'settings.extensions.title'))),
      body: AnimatedBuilder(
        animation: Listenable.merge([
          widget.store,
          widget.hub,
          if (widget.host is Listenable) widget.host as Listenable,
        ]),
        builder: (context, _) {
          final devices = _devices;
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: zContentMaxWidth),
              child: devices.isEmpty
                  ? Center(
                      child: Text(tr(context, 'sched.noDevices'),
                          style: ZType.body.copyWith(color: ZInk.muted(context))),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                              ZSpacing.screen, 12, ZSpacing.screen, 4),
                          child: DropdownField<String>(
                            value: _deviceId,
                            decoration: InputDecoration(
                              labelText: tr(context, 'sched.device'),
                              suffixIcon: const Icon(ZSymbols.desktop_windows,
                                  size: 18),
                            ),
                            items: [
                              for (final d in devices)
                                DropdownMenuItem(
                                    value: d.id, child: Text(d.label)),
                            ],
                            onChanged: (v) {
                              if (v == null) return;
                              setState(() => _deviceId = v);
                              _onChanged();
                            },
                          ),
                        ),
                        Expanded(child: _body(context)),
                      ],
                    ),
            ),
          );
        },
      ),
    );
  }

  Widget _body(BuildContext context) {
    final host = _host;
    if (host == null || !host.sessionReady) {
      return _fullEmpty(context, 'settings.extensions.notConnected',
          'settings.extensions.notConnectedHint');
    }
    if (_scope == null) {
      return _fullEmpty(context, 'settings.extensions.noWorkspace',
          'settings.extensions.noWorkspaceHint');
    }
    return ListView(
      padding: zScreenPadding(context, top: 8, bottom: 24),
      children: [
        _mcpSection(context),
        const SizedBox(height: ZSpacing.cardGap),
        _pluginsSection(context),
        const SizedBox(height: ZSpacing.cardGap),
        _memoriesSection(context),
        const SizedBox(height: ZSpacing.cardGap),
        _hooksSection(context),
        const SizedBox(height: ZSpacing.cardGap),
        _stylesSection(context),
      ],
    );
  }

  /// Full-page empty state: text only (no jump button — neither state has a
  /// destination this page could offer).
  Widget _fullEmpty(BuildContext context, String titleKey, String hintKey) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(ZSpacing.emptyState),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(ZSymbols.extension, size: 44, color: ZInk.ghost(context)),
            const SizedBox(height: 16),
            Text(tr(context, titleKey),
                style: ZType.heading.copyWith(color: ZInk.solid(context))),
            const SizedBox(height: 8),
            Text(
              tr(context, hintKey),
              textAlign: TextAlign.center,
              style: ZType.body.copyWith(color: ZInk.faint(context)),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------- scaffolding

  Widget _sectionCard(BuildContext context, String titleKey,
      {String? headerNote, required List<Widget> rows}) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(ZListRow.padding.horizontal, 12,
                ZListRow.padding.horizontal, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(tr(context, titleKey), style: ZType.heading),
                ),
                if (headerNote != null)
                  Text(
                    headerNote,
                    style: ZType.caption.copyWith(color: ZInk.muted(context)),
                  ),
              ],
            ),
          ),
          ...rows,
        ],
      ),
    );
  }

  /// Row separator: the theme's divider (14% strength, 14dp end insets) —
  /// the one structural line of the gentle series.
  Widget _divider() => const Divider(height: 1);

  Widget _sectionBody(BuildContext context,
      {required bool loading,
      required bool failed,
      required bool empty,
      required VoidCallback onRetry,
      required List<Widget> rows}) {
    if (loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    if (failed || empty) {
      return Padding(
        padding: EdgeInsets.fromLTRB(ZListRow.padding.horizontal, 4,
            ZListRow.padding.horizontal, 12),
        child: Row(
          children: [
            Expanded(
              child: Text(
                tr(context, 'settings.extensions.empty'),
                style: ZType.sub.copyWith(color: ZInk.faint(context)),
              ),
            ),
            TextButton(
              onPressed: onRetry,
              child: Text(tr(context, 'tasks.retry')),
            ),
          ],
        ),
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
  }

  // ------------------------------------------------------------------- MCP

  Widget _mcpSection(BuildContext context) {
    final host = _host;
    final scope = _scope;
    final rows = <Widget>[];
    for (var i = 0; i < _mcp.length; i++) {
      rows.add(_mcpRow(context, _mcp[i]));
      if (i != _mcp.length - 1) rows.add(_divider());
    }
    return _sectionCard(context, 'settings.extensions.section.mcp',
        rows: [
          _sectionBody(context,
              loading: _mcpLoading,
              failed: _mcpFailed,
              empty: _mcp.isEmpty,
              onRetry: () {
                if (host != null && scope != null) _loadMcp(host, scope);
              },
              rows: rows),
        ]);
  }

  /// Status vocabulary → tr key; unknown values keep the raw token in the
  /// caption instead of the badge (i18n.md:57).
  String _mcpStatusKey(String status) => switch (status) {
        'connecting' => 'settings.extensions.mcpStatus.connecting',
        'connected' => 'settings.extensions.mcpStatus.connected',
        'disabled' => 'settings.extensions.mcpStatus.disabled',
        'disconnected' => 'settings.extensions.mcpStatus.disconnected',
        'failed' => 'settings.extensions.mcpStatus.failed',
        'untrusted' => 'settings.extensions.mcpStatus.untrusted',
        _ => 'settings.extensions.mcpStatus.unknown',
      };

  Color _mcpStatusTone(BuildContext context, String status) => switch (status) {
        'connected' => ZInk.successTone(context),
        'failed' => ZInk.dangerTone(context),
        'untrusted' || 'connecting' => ZInk.warningTone(context),
        _ => ZInk.muted(context),
      };

  Widget _mcpRow(BuildContext context, McpServerStatus item) {
    final known = item.isKnownStatus;
    final caption = [
      if (item.transport != null) item.transport!,
      if (item.toolCount != null)
        trP(context, 'settings.extensions.toolCount', ['${item.toolCount}']),
      if (!known && item.status.isNotEmpty) item.status,
      if (item.error != null) item.error!,
    ].join(' · ');
    final tone = _mcpStatusTone(context, item.status);
    return Padding(
      padding: ZListRow.padding,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(item.name,
                    style: ZType.bodyStrong,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                if (caption.isNotEmpty)
                  Text(caption,
                      style: ZType.caption.copyWith(color: ZInk.muted(context)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(tr(context, _mcpStatusKey(item.status)),
              style: ZType.caption
                  .copyWith(fontWeight: FontWeight.w500, color: tone)),
        ],
      ),
    );
  }

  // --------------------------------------------------------------- plugins

  Widget _pluginsSection(BuildContext context) {
    final host = _host;
    final scope = _scope;
    final rows = <Widget>[];
    for (var i = 0; i < _plugins.length; i++) {
      rows.add(_pluginRow(context, _plugins[i]));
      if (i != _plugins.length - 1) rows.add(_divider());
    }
    return _sectionCard(context, 'settings.extensions.section.plugins',
        rows: [
          _sectionBody(context,
              loading: _pluginsLoading,
              failed: _pluginsFailed,
              empty: _plugins.isEmpty,
              onRetry: () {
                if (host != null && scope != null) _loadPlugins(host, scope);
              },
              rows: rows),
        ]);
  }

  String _pluginSourceKey(String? source) => switch (source) {
        'user' => 'settings.extensions.pluginSource.user',
        'workspace' => 'settings.extensions.pluginSource.workspace',
        null => 'settings.extensions.pluginSource.default',
        _ => 'settings.extensions.pluginSource.unknown',
      };

  Widget _pluginRow(BuildContext context, PluginEntry item) {
    final pending = _pluginPending.contains(item.id);
    final caption = [
      if (item.version.isNotEmpty) item.version,
      tr(context, _pluginSourceKey(item.enabledSource)),
    ].join(' · ');
    return ZPressRow(
      onTap: pending ? null : () => _togglePlugin(item, !item.enabled),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: ZListRow.twoLineHeight),
        child: Padding(
          padding: ZListRow.padding,
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(item.name,
                        style: ZType.body,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    Text(caption,
                        style:
                            ZType.caption.copyWith(color: ZInk.muted(context)),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              Switch(
                value: item.enabled,
                onChanged:
                    pending ? null : (v) => _togglePlugin(item, v),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // -------------------------------------------------------------- memories

  Widget _memoriesSection(BuildContext context) {
    final host = _host;
    final rows = <Widget>[];
    for (var i = 0; i < _memories.length; i++) {
      rows.add(_memoryGroup(context, _memories[i]));
      if (i != _memories.length - 1) rows.add(_divider());
    }
    return _sectionCard(context, 'settings.extensions.section.memory',
        rows: [
          _sectionBody(context,
              loading: _memoriesLoading,
              failed: _memoriesFailed,
              empty: _memories.isEmpty,
              onRetry: () {
                if (host != null) _loadMemories(host);
              },
              rows: rows),
        ]);
  }

  /// One memory directory: the group label plus its file members (an empty
  /// directory renders the group row alone).
  Widget _memoryGroup(BuildContext context, MemoryDirectoryEntry group) {
    return Padding(
      padding: ZListRow.padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(group.label.isEmpty ? group.id : group.label,
              style: ZType.body, maxLines: 1, overflow: TextOverflow.ellipsis),
          for (final file in group.files)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(file.name,
                  style: ZType.caption.copyWith(color: ZInk.faint(context)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
            ),
        ],
      ),
    );
  }

  // ----------------------------------------------------------------- hooks

  Widget _hooksSection(BuildContext context) {
    final host = _host;
    final scope = _scope;
    final rows = <Widget>[];
    for (var i = 0; i < _hooks.hooks.length; i++) {
      rows.add(_hookRow(context, _hooks.hooks[i]));
      if (i != _hooks.hooks.length - 1) rows.add(_divider());
    }
    final global = _hooks.hooksEnabled;
    return _sectionCard(
      context,
      'settings.extensions.section.hooks',
      // Global switch state at the section head: the per-row `enabled` flags
      // read as true even while hooks are globally off, so the header states
      // it explicitly. A desktop that omits the field hides the note; while a
      // new round is in flight (or failed) the previous snapshot must not
      // speak for the new device.
      headerNote: global == null || _hooksLoading || _hooksFailed
          ? null
          : tr(
              context,
              global
                  ? 'settings.extensions.hooksGlobalOn'
                  : 'settings.extensions.hooksGlobalOff',
            ),
      rows: [
        _sectionBody(context,
            loading: _hooksLoading,
            failed: _hooksFailed,
            empty: _hooks.hooks.isEmpty,
            onRetry: () {
              if (host != null && scope != null) _loadHooks(host, scope);
            },
            rows: rows),
      ],
    );
  }

  Widget _hookRow(BuildContext context, HookEntry item) {
    return Padding(
      padding: ZListRow.padding,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(item.event, style: ZType.body, maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                if (item.command.isNotEmpty)
                  Text(item.command,
                      style:
                          ZType.caption.copyWith(color: ZInk.muted(context)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            tr(
              context,
              item.enabled
                  ? 'settings.extensions.enabled'
                  : 'settings.extensions.disabled',
            ),
            style: ZType.caption.copyWith(
              color: item.enabled
                  ? ZInk.successTone(context)
                  : ZInk.muted(context),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------- output styles

  Widget _stylesSection(BuildContext context) {
    final host = _host;
    final rows = <Widget>[];
    for (var i = 0; i < _styles.length; i++) {
      rows.add(_styleRow(context, _styles[i]));
      if (i != _styles.length - 1) rows.add(_divider());
    }
    return _sectionCard(context, 'settings.extensions.section.styles',
        rows: [
          _sectionBody(context,
              loading: _stylesLoading,
              failed: _stylesFailed,
              empty: _styles.isEmpty,
              onRetry: () {
                if (host != null) _loadStyles(host);
              },
              rows: rows),
        ]);
  }

  Widget _styleRow(BuildContext context, OutputStyleEntry item) {
    final caption = [
      if (item.isBuiltIn) tr(context, 'settings.extensions.builtIn'),
      if (item.description.isNotEmpty) item.description,
    ].join(' · ');
    return Padding(
      padding: ZListRow.padding,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(item.name, style: ZType.body, maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                if (caption.isNotEmpty)
                  Text(caption,
                      style:
                          ZType.caption.copyWith(color: ZInk.muted(context)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            tr(
              context,
              item.enabled
                  ? 'settings.extensions.enabled'
                  : 'settings.extensions.disabled',
            ),
            style: ZType.caption.copyWith(
              color: item.enabled
                  ? ZInk.successTone(context)
                  : ZInk.muted(context),
            ),
          ),
        ],
      ),
    );
  }
}
