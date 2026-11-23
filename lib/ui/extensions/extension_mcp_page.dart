import 'dart:async';

import 'package:flutter/material.dart';

import '../../protocol/extension_catalog.dart';
import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';
import 'extension_page_shell.dart';

/// Project-scope MCP page. The only write is the trust switch; server
/// configuration and enablement stay on the desktop. User-level entries,
/// disabled declarations, missing digests and declarations outside the
/// selected project are read-only.
class ExtensionMcpPage extends StatefulWidget {
  final ExtensionCatalogHost host;
  final Map<String, dynamic> project;

  const ExtensionMcpPage({
    super.key,
    required this.host,
    required this.project,
  });

  @override
  State<ExtensionMcpPage> createState() => _ExtensionMcpPageState();
}

class _ExtensionMcpPageState extends State<ExtensionMcpPage> {
  int _generation = 0;
  int _readGeneration = 0;
  String? _signature;

  bool _loading = false;
  bool _failed = false;
  bool _unsupported = false;
  List<McpServerStatus> _servers = const [];
  final Set<String> _pending = {};

  Map<String, dynamic>? get _scope => extensionProjectScope(widget.project);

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
    final scope = _scope;
    final signature =
        '${host.sessionReady}|${scope?['workspacePath']}|${scope?['workspaceIdentity']}';
    if (signature == _signature) return;
    _signature = signature;
    final generation = ++_generation;
    _readGeneration++;
    if (!host.sessionReady || scope == null) {
      setState(_clear);
      return;
    }
    setState(() {
      _clear();
      _loading = true;
    });
    _read(generation, host, scope, initial: true);
  }

  void _clear() {
    _loading = false;
    _failed = false;
    _unsupported = false;
    _servers = const [];
    _pending.clear();
  }

  bool _still(int generation) => mounted && generation == _generation;

  Future<void> _read(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> scope, {
    required bool initial,
  }) async {
    final read = ++_readGeneration;
    try {
      final items =
          await host.extensionCatalogPort.mcpStatuses(workspace: scope);
      if (!_still(generation) || read != _readGeneration) return;
      setState(() {
        _servers = items;
        _loading = false;
        _failed = false;
        _unsupported = false;
      });
    } on ExtensionUnsupportedException {
      if (!_still(generation) || read != _readGeneration) return;
      if (initial) {
        setState(() {
          _unsupported = true;
          _loading = false;
        });
      } else {
        if (!mounted) return;
        _toast(tr(context, 'extensions.unsupported'));
      }
    } catch (_) {
      if (!_still(generation) || read != _readGeneration) return;
      if (initial) {
        setState(() {
          _failed = true;
          _loading = false;
        });
      } else {
        if (!mounted) return;
        _toast(tr(context, 'extensions.failed'));
      }
    }
  }

  void _retry() {
    final host = widget.host;
    final scope = _scope;
    if (!mounted || !host.sessionReady || scope == null) return;
    final generation = ++_generation;
    _readGeneration++;
    setState(() {
      _clear();
      _loading = true;
    });
    _read(generation, host, scope, initial: true);
  }

  /// Writes one trust decision, follows it locally, then re-reads. A rejected
  /// write (accepted == false) shows the mapped reason and still re-reads so
  /// the row reflects the desktop's current state.
  Future<void> _toggleTrust(McpServerStatus item, bool trusted) async {
    final trust = item.workspaceTrust;
    final host = widget.host;
    final scope = _scope;
    if (trust == null ||
        !trust.hasDigest ||
        scope == null ||
        !host.sessionReady) {
      return;
    }
    if (_pending.contains(item.name)) return;
    final generation = _generation;
    setState(() => _pending.add(item.name));
    try {
      final result = await host.extensionCatalogPort.setMcpTrust(
        workspace: scope,
        serverName: item.name,
        declarationDigest: trust.declarationDigest,
        trusted: trusted,
      );
      if (!_still(generation)) return;
      if (!result.accepted) {
        if (!mounted) return;
        _toast(_mcpReason(result.reasonCode));
        await _read(generation, host, scope, initial: false);
        return;
      }
      setState(() {
        _servers = [
          for (final server in _servers)
            server.name == item.name ? _withTrust(server, trusted) : server,
        ];
      });
      await _read(generation, host, scope, initial: false);
    } catch (_) {
      if (!_still(generation)) return;
      if (!mounted) return;
      _toast(tr(context, 'extensions.mcpTrustFailed'));
      await _read(generation, host, scope, initial: false);
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _pending.remove(item.name));
      }
    }
  }

  McpServerStatus _withTrust(McpServerStatus item, bool trusted) {
    final trust = item.workspaceTrust;
    return McpServerStatus(
      name: item.name,
      status: item.status,
      transport: item.transport,
      toolCount: item.toolCount,
      updatedAt: item.updatedAt,
      error: item.error,
      failureKind: item.failureKind,
      scope: item.scope,
      workspaceTrust: trust == null
          ? null
          : McpWorkspaceTrust(
              declarationDigest: trust.declarationDigest,
              sourcePaths: trust.sourcePaths,
              display: trust.display,
              trusted: trusted,
              configuredEnabled: trust.configuredEnabled,
              transport: trust.transport,
            ),
    );
  }

  String _mcpReason(String? code) {
    if (code == null || code.isEmpty) {
      return tr(context, 'extensions.mcpTrustRejected');
    }
    return switch (code) {
      'workspace_mcp_declaration_changed' =>
        tr(context, 'extensions.mcpTrustChanged'),
      'workspace_mcp_trust_unavailable' =>
        tr(context, 'extensions.mcpTrustUnavailable'),
      _ => code,
    };
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr(context, 'extensions.mcp'))),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: zContentMaxWidth),
          child: _body(context),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final host = widget.host;
    if (!host.sessionReady) {
      return ExtensionEmptyState(
        icon: ZSymbols.cloud_off,
        title: tr(context, 'extensions.notConnected'),
        hint: tr(context, 'extensions.notConnectedHint'),
      );
    }
    final scope = _scope;
    if (scope == null) {
      return ExtensionEmptyState(
        icon: ZSymbols.folder_off,
        title: tr(context, 'extensions.noWorkspaceContext'),
        hint: tr(context, 'extensions.noWorkspaceContextHint'),
      );
    }
    final loaded = !_loading && !_failed && !_unsupported;
    final hasData = loaded && _servers.isNotEmpty;
    final connected = _servers.where((s) => s.status == 'connected').length;
    final pending = _servers
        .where((s) =>
            mcpTrustActionable(s, widget.project) &&
            s.workspaceTrust?.trusted != true)
        .length;
    return ListView(
      padding: zScreenPadding(context, top: 8, bottom: 24),
      children: [
        ExtensionScopeCard(
          scope: ExtensionScopeKind.project,
          title: extensionProjectTitle(context, widget.project),
          countText: hasData
              ? trP(context, 'extensions.mcpSummary', [
                  '${_servers.length}',
                  '$connected',
                  '$pending',
                ])
              : null,
          description: tr(context, 'extensions.mcpPageNote'),
        ),
        const SizedBox(height: ZSpacing.cardGap),
        ExtensionSection(
          label: tr(context, 'extensions.mcp'),
          note: hasData
              ? trP(context, 'extensions.count', ['${_servers.length}'])
              : null,
          rows: hasData
              ? [
                  for (final server in _servers) _serverRow(context, server),
                ]
              : [
                  ExtensionAsyncBody(
                    loading: _loading,
                    failed: _failed,
                    unsupported: _unsupported,
                    empty: loaded,
                    onRetry: _retry,
                  ),
                ],
        ),
      ],
    );
  }

  Widget _serverRow(BuildContext context, McpServerStatus item) {
    final trust = item.workspaceTrust;
    Widget? trailing;
    if (item.status == 'disabled' ||
        (trust != null && !trust.configuredEnabled)) {
      trailing = _note(context, 'extensions.mcpDesktopDisabled');
    } else if (trust == null) {
      trailing = _note(context, 'extensions.mcpReadOnly');
    } else if (!trust.hasDigest) {
      trailing = _note(context, 'extensions.mcpMissingDigest');
    } else if (item.scope != null && item.scope != 'workspace') {
      trailing = _note(context, 'extensions.mcpUserLevel');
    } else if (!mcpTrustActionable(item, widget.project)) {
      trailing = _note(context, 'extensions.mcpUserLevel');
    } else {
      final pending = _pending.contains(item.name);
      trailing = Switch(
        value: trust.trusted,
        onChanged: pending ? null : (value) => _toggleTrust(item, value),
      );
    }
    return ExtensionRow(
      icon: ZSymbols.cloud,
      title: item.name,
      subtitle: _subtitle(context, item),
      showChevron: false,
      trailing: trailing,
    );
  }

  Widget _note(BuildContext context, String key) => Text(
        tr(context, key),
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      );

  String _subtitle(BuildContext context, McpServerStatus item) {
    final parts = <String>[
      _statusLabel(context, item.status),
      if (item.transport != null && item.transport!.isNotEmpty) item.transport!,
      if (item.toolCount != null)
        trP(context, 'extensions.mcpTools', ['${item.toolCount}']),
      if (item.error != null && item.error!.isNotEmpty) item.error!,
    ];
    return parts.join(' · ');
  }

  String _statusLabel(BuildContext context, String status) {
    final known = McpServerStatus.knownStatuses.contains(status);
    return tr(
      context,
      known ? 'extensions.mcpStatus.$status' : 'extensions.mcpStatus.unknown',
    );
  }
}
