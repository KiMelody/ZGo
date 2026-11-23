import 'dart:async';

import 'package:flutter/material.dart';

import '../../protocol/conversation_state.dart' show SkillEntry;
import '../../protocol/extension_catalog.dart';
import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';
import 'extension_page_shell.dart';

/// Read-only extension status of the active workspace, opened from the chat
/// overflow menu. It issues only the three read RPCs and never writes.
class ExtensionStatusSheet extends StatefulWidget {
  final ExtensionCatalogHost host;

  /// Opens the extension overview. The caller owns the navigation (and
  /// closing this sheet); a null callback hides the entry.
  final VoidCallback? onManage;

  const ExtensionStatusSheet({
    super.key,
    required this.host,
    this.onManage,
  });

  @override
  State<ExtensionStatusSheet> createState() => _ExtensionStatusSheetState();
}

class _ExtensionStatusSheetState extends State<ExtensionStatusSheet> {
  int _generation = 0;
  String? _signature;

  bool _mcpLoading = false;
  bool _mcpFailed = false;
  List<McpServerStatus> _mcp = const [];

  bool _skillsLoading = false;
  bool _skillsFailed = false;
  List<SkillEntry> _skills = const [];

  bool _hooksLoading = false;
  bool _hooksFailed = false;
  HooksSnapshot _hooks = const HooksSnapshot();

  Map<String, dynamic>? get _scope {
    final scope = widget.host.extensionScope;
    if (scope == null) return null;
    return extensionProjectScope(scope);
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
    final scope = _scope;
    final signature =
        '${host.sessionReady}|${host.extensionScopeIsProject}|${scope?['workspacePath']}|${scope?['workspaceIdentity']}';
    if (signature == _signature) return;
    _signature = signature;
    final generation = ++_generation;
    if (!host.sessionReady || scope == null || !host.extensionScopeIsProject) {
      setState(_clear);
      return;
    }
    setState(() {
      _clear();
      _mcpLoading = true;
      _skillsLoading = true;
      _hooksLoading = true;
    });
    _loadMcp(generation, host, scope);
    _loadSkills(generation, host, scope);
    _loadHooks(generation, host, scope);
  }

  void _clear() {
    _mcpLoading = false;
    _mcpFailed = false;
    _mcp = const [];
    _skillsLoading = false;
    _skillsFailed = false;
    _skills = const [];
    _hooksLoading = false;
    _hooksFailed = false;
    _hooks = const HooksSnapshot();
  }

  bool _still(int generation) => mounted && generation == _generation;

  Future<void> _loadMcp(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> scope,
  ) async {
    try {
      final items =
          await host.extensionCatalogPort.mcpStatuses(workspace: scope);
      if (!_still(generation)) return;
      setState(() {
        _mcp = items;
        _mcpLoading = false;
      });
    } catch (_) {
      if (!_still(generation)) return;
      setState(() {
        _mcpFailed = true;
        _mcpLoading = false;
      });
    }
  }

  Future<void> _loadSkills(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> scope,
  ) async {
    try {
      final skills = await host.extensionCatalogPort.skills(workspace: scope);
      if (!_still(generation)) return;
      setState(() {
        _skills = skills;
        _skillsLoading = false;
      });
    } catch (_) {
      if (!_still(generation)) return;
      setState(() {
        _skillsFailed = true;
        _skillsLoading = false;
      });
    }
  }

  Future<void> _loadHooks(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> scope,
  ) async {
    try {
      final hooks = await host.extensionCatalogPort.hooks(workspace: scope);
      if (!_still(generation)) return;
      setState(() {
        _hooks = hooks;
        _hooksLoading = false;
      });
    } catch (_) {
      if (!_still(generation)) return;
      setState(() {
        _hooksFailed = true;
        _hooksLoading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final host = widget.host;
    final scope = _scope;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ZSpacing.card,
        4,
        ZSpacing.card,
        16,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  tr(context, 'extensions.status.title'),
                  style: ZType.heading,
                ),
              ),
              Text(
                tr(context, 'extensions.status.readOnly'),
                style: ZType.caption.copyWith(color: ZInk.faint(context)),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (!host.sessionReady)
            _neutral(
              context,
              'extensions.notConnected',
              'extensions.notConnectedHint',
            )
          else if (scope == null)
            _neutral(
              context,
              'extensions.status.noScope',
              'extensions.status.noScopeHint',
            )
          else if (!host.extensionScopeIsProject)
            _neutral(
              context,
              'extensions.status.sessionWorkspace',
              'extensions.status.sessionWorkspaceHint',
            )
          else ...[
            _scopeLine(context, scope),
            const SizedBox(height: 12),
            _countsCard(context, scope),
          ],
          if (widget.onManage != null) ...[
            const SizedBox(height: 16),
            FilledButton.tonal(
              onPressed: widget.onManage,
              child: Text(tr(context, 'extensions.status.manage')),
            ),
          ],
        ],
      ),
    );
  }

  Widget _scopeLine(BuildContext context, Map<String, dynamic> scope) {
    final path = scope['workspacePath'];
    return Row(
      children: [
        const ExtensionScopePill(scope: ExtensionScopeKind.project),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            path is String ? path : '',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: ZType.sub.copyWith(color: ZInk.muted(context)),
          ),
        ),
      ],
    );
  }

  Widget _neutral(BuildContext context, String titleKey, String hintKey) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr(context, titleKey), style: ZType.bodyStrong),
          const SizedBox(height: 4),
          Text(
            tr(context, hintKey),
            style: ZType.sub.copyWith(color: ZInk.faint(context)),
          ),
        ],
      ),
    );
  }

  Widget _countsCard(BuildContext context, Map<String, dynamic> scope) {
    final connected =
        _mcp.where((server) => server.status == 'connected').length;
    final mcpPending = _mcp
        .where((server) =>
            mcpTrustActionable(server, scope) &&
            server.workspaceTrust?.trusted != true)
        .length;
    final skillsEnabled = _skills.where((skill) => skill.enabled).length;
    final hooksPending = _hooks.hooks.where((hook) => hook.needsTrust).length;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ExtensionRow(
            icon: ZSymbols.cloud,
            title: tr(context, 'extensions.mcp'),
            subtitle: _summary(
              loading: _mcpLoading,
              failed: _mcpFailed,
              data: () => trP(context, 'extensions.mcpSummary', [
                '${_mcp.length}',
                '$connected',
                '$mcpPending',
              ]),
            ),
            showChevron: false,
          ),
          const Divider(height: 1),
          ExtensionRow(
            icon: ZSymbols.psychology_alt,
            title: tr(context, 'extensions.skills'),
            subtitle: _summary(
              loading: _skillsLoading,
              failed: _skillsFailed,
              data: () => trP(context, 'extensions.status.skillsSummary', [
                '${_skills.length}',
                '$skillsEnabled',
              ]),
            ),
            showChevron: false,
          ),
          const Divider(height: 1),
          ExtensionRow(
            icon: ZSymbols.bolt,
            title: tr(context, 'extensions.hooks'),
            subtitle: _summary(
              loading: _hooksLoading,
              failed: _hooksFailed,
              data: () => trP(context, 'extensions.status.hooksSummary', [
                '${_hooks.hooks.length}',
                '$hooksPending',
              ]),
            ),
            showChevron: false,
          ),
        ],
      ),
    );
  }

  String _summary({
    required bool loading,
    required bool failed,
    required String Function() data,
  }) {
    if (loading) return tr(context, 'extensions.loading');
    if (failed) return tr(context, 'extensions.failed');
    return data();
  }
}
