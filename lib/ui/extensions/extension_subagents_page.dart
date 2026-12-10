import 'dart:async';

import 'package:flutter/material.dart';

import '../../protocol/extension_catalog.dart';
import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/page_frame.dart';
import '../widgets/search_field.dart';
import '../widgets/section_status.dart';
import '../widgets/settings_group.dart';
import 'extension_scope.dart';
import 'extension_search.dart';
import 'subagent_form_page.dart';
import 'subagent_model_sheet.dart';

/// Project-scope subagent management page (design §1/§2): installed (user)
/// agents are toggleable and editable, workspace agents are read-only,
/// plugin / built-in agents expose only a model override. Sits behind the
/// extension overview's project group; every write is followed by a local
/// echo, never a full reload.
class ExtensionSubagentsPage extends StatefulWidget {
  final ExtensionCatalogHost host;
  final Map<String, dynamic> project;

  const ExtensionSubagentsPage({
    super.key,
    required this.host,
    required this.project,
  });

  @override
  State<ExtensionSubagentsPage> createState() => _ExtensionSubagentsPageState();
}

class _ExtensionSubagentsPageState extends State<ExtensionSubagentsPage> {
  int _generation = 0;
  String? _signature;

  bool _loading = false;
  bool _failed = false;
  bool _unsupported = false;
  SubagentsView _view = const SubagentsView();
  final Set<String> _pending = {};
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  Map<String, dynamic>? get _scope => extensionProjectScope(widget.project);

  List<SubagentAgent> get _agents => _view.agents;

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
    _searchCtrl.dispose();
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
    if (!host.sessionReady || scope == null) {
      setState(_clear);
      return;
    }
    setState(() {
      _clear();
      _loading = true;
    });
    _load(generation, host, scope);
  }

  void _clear() {
    _loading = false;
    _failed = false;
    _unsupported = false;
    _view = const SubagentsView();
    _pending.clear();
  }

  bool _still(int generation) => mounted && generation == _generation;

  Future<void> _load(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> scope,
  ) async {
    try {
      final view = await host.extensionCatalogPort.subagents(workspace: scope);
      if (!_still(generation)) return;
      setState(() {
        _view = view;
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
    final scope = _scope;
    if (!mounted || !host.sessionReady || scope == null) return;
    final generation = ++_generation;
    setState(() {
      _clear();
      _loading = true;
    });
    _load(generation, host, scope);
  }

  String _key(SubagentAgent agent) =>
      '${agent.scope}|${agent.id.isEmpty ? agent.name : agent.id}';

  String _displayName(SubagentAgent agent) =>
      agent.name.isEmpty ? agent.id : agent.name;

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// Writes one user-scope switch and follows the submitted value locally;
  /// plugin / built-in / workspace / unknown rows never reach this method.
  Future<void> _toggle(SubagentAgent agent, bool enabled) async {
    final host = widget.host;
    if (!host.sessionReady || agent.scope != 'user') return;
    final key = _key(agent);
    if (_pending.contains(key) || agent.id.isEmpty) return;
    final generation = _generation;
    setState(() => _pending.add(key));
    try {
      await host.extensionCatalogPort.setAgentEnabled(
        agentId: agent.id,
        enabled: enabled,
      );
      if (!_still(generation)) return;
      setState(() {
        _view = SubagentsView(
          agents: [
            for (final item in _agents)
              _key(item) == key ? item.withEnabled(enabled) : item,
          ],
          userScopeAvailable: _view.userScopeAvailable,
          userScopeReason: _view.userScopeReason,
          diagnostics: _view.diagnostics,
        );
      });
    } catch (_) {
      if (!_still(generation)) return;
      if (!mounted) return;
      _toast(trP(context, 'extensions.toggleFailed', [_displayName(agent)]));
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _pending.remove(key));
      }
    }
  }

  Future<void> _openCreate() async {
    final saved = await Navigator.of(context).push<bool>(
      zRoute(
        (_) => SubagentFormPage(host: widget.host, project: widget.project),
      ),
    );
    if (saved == true) _retry();
  }

  Future<void> _openEdit(SubagentAgent agent) async {
    final saved = await Navigator.of(context).push<bool>(
      zRoute(
        (_) => SubagentFormPage(
          host: widget.host,
          project: widget.project,
          agent: agent,
        ),
      ),
    );
    if (saved == true) _retry();
  }

  Future<void> _openOverride(SubagentAgent agent) async {
    final result = await showSubagentModelOverrideSheet(
      context,
      host: widget.host,
      agent: agent,
    );
    if (result == null || !mounted) return;
    final key = _key(agent);
    setState(() {
      _view = SubagentsView(
        agents: [
          for (final item in _agents)
            _key(item) == key
                ? item.withModelOverride(
                    result.selection,
                    inheritParentModel: result.inheritParentModel,
                  )
                : item,
        ],
        userScopeAvailable: _view.userScopeAvailable,
        userScopeReason: _view.userScopeReason,
        diagnostics: _view.diagnostics,
      );
    });
  }

  bool _overrideAllowed(SubagentAgent agent) {
    if (agent.group == 'built-in') return agent.name.isNotEmpty;
    if (agent.group == 'plugin') return agent.id.startsWith('plugin:');
    return false;
  }

  String _modelSummary(BuildContext context, SubagentAgent agent) {
    if (agent.group == 'built-in' && agent.inheritParentModel) {
      return tr(context, 'extensions.subagentModelFollowMain');
    }
    final model = agent.explicitModelSelection;
    if (model != null) {
      final level = model.reasoningLevel;
      return level == null ? model.modelId : '${model.modelId} · $level';
    }
    return tr(context, 'extensions.subagentModelInherit');
  }

  @override
  Widget build(BuildContext context) {
    final unavailable = extensionScopeUnavailable(
      context,
      sessionReady: widget.host.sessionReady,
      hasScope: _scope != null,
      disconnectedIcon: ZSymbols.devices,
    );
    final hasData =
        !_loading && !_failed && !_unsupported && _agents.isNotEmpty;
    final enabled = _agents.where((agent) => agent.enabled).length;
    final userAvailable = _view.userScopeAvailable;
    return ZPageFrame(
      appBar: AppBar(
        title: Text(tr(context, 'extensions.subagents')),
        actions: [
          if (unavailable == null && userAvailable)
            IconButton(
              tooltip: tr(context, 'extensions.subagentCreate'),
              icon: const Icon(ZSymbols.add),
              onPressed: _openCreate,
            ),
        ],
      ),
      description: unavailable == null
          ? ExtensionScopeHeader(
              scope: ExtensionScopeKind.projectUser,
              title: extensionProjectTitle(context, widget.project),
              countText: hasData
                  ? trP(context, 'extensions.subagentsSummary', [
                      '${_agents.length}',
                      '$enabled',
                    ])
                  : null,
              note: _pageNote(context, userAvailable),
            )
          : null,
      header: unavailable == null && hasData
          ? Padding(
              padding: const EdgeInsets.fromLTRB(
                ZSpacing.screen,
                8,
                ZSpacing.screen,
                0,
              ),
              child: SearchField(
                controller: _searchCtrl,
                hintText: tr(context, 'extensions.subagentSearchHint'),
                clearLabel: tr(context, 'extensions.search.clear'),
                onChanged: (value) => setState(() => _query = value),
                onClear: () => setState(() => _query = ''),
              ),
            )
          : null,
      child: unavailable ?? _body(context, hasData),
    );
  }

  String _pageNote(BuildContext context, bool userAvailable) {
    final lines = <String>[tr(context, 'extensions.subagentsPageNote')];
    if (!userAvailable) {
      lines.add(tr(context, 'extensions.subagentUserScopeDesktopOnly'));
    }
    if (_view.diagnostics.isNotEmpty) {
      final message = _view.diagnostics.first.message.trim();
      if (message.isNotEmpty) lines.add(message);
    }
    return lines.join('\n');
  }

  Widget _body(BuildContext context, bool hasData) {
    final query = _query.trim();
    final filtered = query.isEmpty
        ? _agents
        : _agents.where((agent) => subagentMatchesQuery(agent, query)).toList();
    final noMatches = hasData && query.isNotEmpty && filtered.isEmpty;
    final installed = [
      ...filtered.where(
        (agent) => agent.hasKnownScope && agent.group == 'user',
      ),
      ...filtered.where((agent) => !agent.hasKnownScope),
    ];
    final workspace = filtered
        .where((agent) => agent.hasKnownScope && agent.group == 'workspace')
        .toList();
    final plugin = filtered
        .where((agent) => agent.hasKnownScope && agent.group == 'plugin')
        .toList();
    final builtIn = filtered
        .where((agent) => agent.hasKnownScope && agent.group == 'built-in')
        .toList();
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        if (!hasData) ...[
          ZSectionLabel(text: tr(context, 'extensions.subagents')),
          ZSettingsGroup(
            children: [
              extensionSectionStatus(
                context,
                loading: _loading,
                failed: _failed,
                unsupported: _unsupported,
                onRetry: _retry,
              ),
            ],
          ),
        ] else if (noMatches)
          ZSectionStatus.empty(
            message: tr(context, 'extensions.subagentSearchEmpty'),
          )
        else ...[
          if (installed.isNotEmpty)
            _group(context, 'extensions.subagentGroupUser', installed),
          if (workspace.isNotEmpty)
            _group(context, 'extensions.subagentGroupWorkspace', workspace),
          if (plugin.isNotEmpty)
            _group(context, 'extensions.subagentGroupPlugin', plugin),
          if (builtIn.isNotEmpty)
            _group(context, 'extensions.subagentGroupBuiltIn', builtIn),
        ],
      ],
    );
  }

  Widget _group(
    BuildContext context,
    String labelKey,
    List<SubagentAgent> agents,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZSectionLabel(
          text: tr(context, labelKey),
          trailing: Text(trP(context, 'extensions.count', ['${agents.length}'])),
        ),
        ZSettingsGroup(
          children: [
            for (final agent in agents) _agentRow(context, agent),
          ],
        ),
      ],
    );
  }

  Widget _agentRow(
    BuildContext context,
    SubagentAgent agent,
  ) {
    final pending = _pending.contains(_key(agent));
    final description = agent.description;
    // An unrecognized scope always renders read-only, even when the raw
    // `source` would otherwise classify it as a plugin row.
    final known = agent.hasKnownScope;
    final String subtitle;
    if (description != null && description.isNotEmpty) {
      subtitle = description;
    } else if (known &&
        agent.group == 'plugin' &&
        !agent.id.startsWith('plugin:')) {
      subtitle = tr(context, 'extensions.subagentOverrideUnavailable');
    } else {
      subtitle = tr(context, 'extensions.subagentNoDescription');
    }
    final VoidCallback? onTap;
    if (!known) {
      onTap = null;
    } else if (agent.group == 'user') {
      onTap = () => _openEdit(agent);
    } else if (agent.group == 'plugin') {
      onTap = agent.id.startsWith('plugin:')
          ? () => _openOverride(agent)
          : null;
    } else if (agent.group == 'built-in') {
      onTap = _overrideAllowed(agent) ? () => _openOverride(agent) : null;
    } else {
      onTap = null;
    }
    final Widget? trailing;
    if (!known) {
      trailing = null;
    } else if (agent.group == 'user') {
      trailing = _view.userScopeAvailable
          ? Semantics(
              label: trP(context, 'extensions.subagentToggle', [
                _displayName(agent),
              ]),
              child: Switch(
                value: agent.enabled,
                onChanged: pending || agent.id.isEmpty
                    ? null
                    : (value) => _toggle(agent, value),
              ),
            )
          : null;
    } else if (agent.group == 'workspace') {
      trailing = _note(context, 'extensions.subagentWorkspaceRowNote');
    } else if (agent.group == 'plugin') {
      trailing = agent.id.startsWith('plugin:')
          ? _modelTrailing(context, agent)
          : _note(context, 'extensions.subagentOverrideUnavailable');
    } else if (agent.group == 'built-in') {
      trailing = _overrideAllowed(agent)
          ? _modelTrailing(context, agent)
          : _note(context, 'extensions.subagentOverrideUnavailable');
    } else {
      trailing = null;
    }
    return ZSettingsRow(
      icon: ZSymbols.smart_toy,
      title: _displayName(agent),
      subtitle: subtitle,
      trailing: trailing,
      onTap: onTap,
    );
  }

  Widget _modelTrailing(BuildContext context, SubagentAgent agent) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 180),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              _modelSummary(context, agent),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.caption.copyWith(color: ZInk.muted(context)),
            ),
          ),
          const SizedBox(width: 4),
          ZSettingsRow.tailIcon(context, ZSymbols.chevron_right),
        ],
      ),
    );
  }

  Widget _note(BuildContext context, String key) => Text(
        tr(context, key),
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      );
}
