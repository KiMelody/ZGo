import 'dart:async';

import 'package:flutter/material.dart';

import '../../protocol/extension_catalog.dart';
import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/page_frame.dart';
import '../widgets/settings_group.dart';
import 'extension_scope.dart';

/// Global plugin page of one connected desktop. Both the list and the switch
/// use the user scope (`configScope` / `scope: 'user'`); the workspace payload
/// only supplies the desktop-side context the channel requires. A project
/// plugin override on the desktop still wins (footer note).
class ExtensionPluginsPage extends StatefulWidget {
  final ExtensionCatalogHost host;

  /// Selected project projection from the overview. `null` falls back to
  /// [ExtensionCatalogHost.extensionScope] (the active workspace).
  final Map<String, dynamic>? project;

  const ExtensionPluginsPage({
    super.key,
    required this.host,
    this.project,
  });

  @override
  State<ExtensionPluginsPage> createState() => _ExtensionPluginsPageState();
}

class _ExtensionPluginsPageState extends State<ExtensionPluginsPage> {
  int _generation = 0;
  String? _signature;

  bool _loading = false;
  bool _failed = false;
  bool _unsupported = false;
  List<PluginEntry> _plugins = const [];
  final Set<String> _pending = {};

  Map<String, dynamic>? get _workspace {
    final project = widget.project;
    if (project != null) {
      final path = project['workspacePath'];
      if (path is String && path.isNotEmpty) {
        final identity = project['workspaceIdentity'];
        return {
          'workspacePath': path,
          if (identity is String && identity.isNotEmpty)
            'workspaceIdentity': identity,
        };
      }
    }
    return widget.host.extensionScope;
  }

  @override
  void initState() {
    super.initState();
    final host = widget.host;
    if (host is Listenable) {
      (host as Listenable).addListener(_onHostChanged);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    final host = widget.host;
    if (host is Listenable) {
      (host as Listenable).removeListener(_onHostChanged);
    }
    super.dispose();
  }

  void _onHostChanged() {
    if (!mounted) return;
    scheduleMicrotask(_sync);
  }

  void _sync() {
    if (!mounted) return;
    final host = widget.host;
    final workspace = _workspace;
    final signature =
        '${host.sessionReady}|${workspace?['workspacePath']}|${workspace?['workspaceIdentity']}';
    if (signature == _signature) return;
    _signature = signature;
    final generation = ++_generation;
    if (!host.sessionReady) {
      setState(_clear);
      return;
    }
    if (workspace == null) {
      setState(_clear);
      return;
    }
    setState(() {
      _clear();
      _loading = true;
    });
    _load(generation, host, workspace);
  }

  void _clear() {
    _loading = false;
    _failed = false;
    _unsupported = false;
    _plugins = const [];
    _pending.clear();
  }

  bool _still(int generation) => mounted && generation == _generation;

  Future<void> _load(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> workspace,
  ) async {
    try {
      final catalog =
          await host.extensionCatalogPort.plugins(workspace: workspace);
      if (!_still(generation)) return;
      setState(() {
        _plugins = catalog.plugins;
        _loading = false;
      });
    } on ExtensionUnsupportedException {
      if (!_still(generation)) return;
      setState(() {
        _unsupported = true;
        _loading = false;
      });
    } catch (_) {
      if (!_still(generation)) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  void _retry() {
    final host = widget.host;
    final workspace = _workspace;
    if (!mounted || !host.sessionReady || workspace == null) return;
    final generation = ++_generation;
    setState(() {
      _clear();
      _loading = true;
    });
    _load(generation, host, workspace);
  }

  /// No optimistic flip: the row keeps its value until the desktop answers.
  /// A missing `enabled` in the answer falls back to the submitted value; a
  /// failure keeps the old value and says so.
  Future<void> _toggle(PluginEntry plugin, bool enabled) async {
    final host = widget.host;
    final workspace = _workspace;
    if (!host.sessionReady || workspace == null) return;
    if (_pending.contains(plugin.id)) return;
    final generation = _generation;
    setState(() => _pending.add(plugin.id));
    try {
      final result = await host.extensionCatalogPort.setPluginEnabled(
        workspace: workspace,
        pluginId: plugin.id,
        enabled: enabled,
      );
      if (!_still(generation)) return;
      final echoed = result.enabled ?? result.plugin?.enabled ?? enabled;
      final source = result.plugin?.enabledSource ?? plugin.enabledSource;
      setState(() {
        _plugins = [
          for (final item in _plugins)
            item.id == plugin.id
                ? item.copyWith(enabled: echoed, enabledSource: source)
                : item,
        ];
      });
    } catch (_) {
      if (!_still(generation)) return;
      if (!mounted) return;
      _toast(trP(context, 'extensions.toggleFailed', [
        plugin.name.isEmpty ? plugin.id : plugin.name,
      ]));
    } finally {
      if (mounted) setState(() => _pending.remove(plugin.id));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final unavailable = extensionScopeUnavailable(
      context,
      sessionReady: widget.host.sessionReady,
      hasScope: _workspace != null,
      disconnectedIcon: ZSymbols.extension,
    );
    final hasData =
        !_loading && !_failed && !_unsupported && _plugins.isNotEmpty;
    final enabled = _plugins.where((plugin) => plugin.enabled).length;
    return ZPageFrame(
      appBar: AppBar(title: Text(tr(context, 'extensions.plugins'))),
      description: unavailable == null
          ? ExtensionScopeHeader(
              scope: ExtensionScopeKind.global,
              title: tr(context, 'extensions.globalNote'),
              countText: hasData
                  ? trP(context, 'extensions.pluginsSummary',
                      ['${_plugins.length}', '$enabled'])
                  : null,
              note: tr(context, 'extensions.pluginsPageNote'),
            )
          : null,
      child: unavailable ?? _body(context, hasData),
    );
  }

  Widget _body(BuildContext context, bool hasData) {
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        ZSectionLabel(
          text: tr(context, 'extensions.installed'),
          trailing: hasData
              ? Text(trP(context, 'extensions.count', ['${_plugins.length}']))
              : null,
        ),
        ZSettingsGroup(
          children: hasData
              ? [
                  for (final plugin in _plugins) _pluginRow(context, plugin),
                ]
              : [
                  extensionSectionStatus(
                    context,
                    loading: _loading,
                    failed: _failed,
                    unsupported: _unsupported,
                    onRetry: _retry,
                  ),
                ],
        ),
        const SizedBox(height: ZSpacing.cardGap),
        Text(
          tr(context, 'extensions.pluginsFooter'),
          style: ZType.caption.copyWith(color: ZInk.faint(context)),
        ),
      ],
    );
  }

  Widget _pluginRow(BuildContext context, PluginEntry plugin) {
    final pending = _pending.contains(plugin.id);
    final caption = [
      if (plugin.version.isNotEmpty) plugin.version,
      tr(context, _pluginSourceKey(plugin.enabledSource)),
    ].join(' · ');
    return ZSettingsRow(
      icon: ZSymbols.extension,
      title: plugin.name.isEmpty ? plugin.id : plugin.name,
      subtitle: caption,
      trailing: Switch(
        value: plugin.enabled,
        onChanged: pending ? null : (value) => _toggle(plugin, value),
      ),
    );
  }

  String _pluginSourceKey(String? source) {
    if (source == null || source.isEmpty) {
      return 'extensions.pluginSource.default';
    }
    return switch (source) {
      'user' => 'extensions.pluginSource.user',
      'workspace' => 'extensions.pluginSource.workspace',
      _ => 'extensions.pluginSource.unknown',
    };
  }
}
