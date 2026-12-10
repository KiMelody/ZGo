import 'dart:async';

import 'package:flutter/material.dart';

import '../protocol/conversation_state.dart' show SkillEntry;
import '../protocol/extension_catalog.dart';
import '../state/device_session.dart';
import 'extensions/extension_hooks_page.dart';
import 'extensions/extension_mcp_page.dart';
import 'extensions/extension_plugins_page.dart';
import 'extensions/extension_scope.dart';
import 'extensions/extension_skills_page.dart';
import 'extensions/extension_styles_page.dart';
import 'extensions/extension_subagents_page.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/device_bar.dart';
import 'widgets/device_name.dart';
import 'widgets/page_frame.dart';
import 'widgets/section_status.dart';
import 'widgets/settings_group.dart';
import 'widgets/sheet_scaffold.dart';

/// Extension management overview of one connected desktop: the device bar,
/// the two global categories, the project selector and the three project
/// categories. Rows load their counts independently and only navigate into
/// the section pages; every write lives in those pages.
class ExtensionPanelsPage extends StatefulWidget {
  final ExtensionCatalogHost host;

  /// `null` = entered from the conversation sheet ("current device"); a
  /// non-null value (even empty) is resolved through [deviceDisplayName].
  final String? deviceLabel;

  /// Preferred project path; falls back to the active workspace, then the
  /// first projected project.
  final String? initialProjectPath;

  const ExtensionPanelsPage({
    super.key,
    required this.host,
    this.deviceLabel,
    this.initialProjectPath,
  });

  @override
  State<ExtensionPanelsPage> createState() => _ExtensionPanelsPageState();
}

class _ExtensionPanelsPageState extends State<ExtensionPanelsPage> {
  int _pluginGeneration = 0;
  int _styleGeneration = 0;
  int _projectGeneration = 0;

  String? _pluginSignature;
  String? _styleSignature;
  String? _projectSignature;
  String? _selectedPath;

  bool _pluginsLoading = false;
  bool _pluginsFailed = false;
  bool _pluginsUnsupported = false;
  bool _pluginsNoScope = false;
  int _pluginCount = 0;
  int _pluginEnabled = 0;

  bool _stylesLoading = false;
  bool _stylesFailed = false;
  bool _stylesUnsupported = false;
  List<OutputStyleEntry> _styles = const [];

  bool _mcpLoading = false;
  bool _mcpFailed = false;
  bool _mcpUnsupported = false;
  List<McpServerStatus> _mcp = const [];

  bool _skillsLoading = false;
  bool _skillsFailed = false;
  bool _skillsUnsupported = false;
  List<SkillEntry> _skills = const [];

  bool _hooksLoading = false;
  bool _hooksFailed = false;
  bool _hooksUnsupported = false;
  HooksSnapshot _hooks = const HooksSnapshot();

  bool _subagentsLoading = false;
  bool _subagentsFailed = false;
  bool _subagentsUnsupported = false;
  SubagentsView _subagents = const SubagentsView();

  Listenable? get _hostListenable {
    final host = widget.host;
    return host is Listenable ? host as Listenable : null;
  }

  List<Map<String, dynamic>> get _projects => widget.host.extensionProjects;

  Map<String, dynamic>? get _selectedProject {
    final projects = _projects;
    if (projects.isEmpty) return null;
    final path = _selectedPath;
    if (path != null) {
      for (final project in projects) {
        if (project['workspacePath'] == path) return project;
      }
    }
    return projects.first;
  }

  @override
  void initState() {
    super.initState();
    _selectedPath = _pickProjectPath();
    _hostListenable?.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    _hostListenable?.removeListener(_onChanged);
    super.dispose();
  }

  String? _pickProjectPath() {
    final projects = _projects;
    if (projects.isEmpty) return null;
    final wanted = widget.initialProjectPath ??
        widget.host.extensionScope?['workspacePath'];
    if (wanted is String) {
      for (final project in projects) {
        if (project['workspacePath'] == wanted) return wanted;
      }
    }
    return projects.first['workspacePath'] as String?;
  }

  void _onChanged() {
    if (!mounted) return;
    scheduleMicrotask(_sync);
  }

  void _sync() {
    if (!mounted) return;
    final host = widget.host;
    final projects = host.extensionProjects;
    final scope = host.extensionScope;
    final current = _selectedPath;
    if (current == null ||
        !projects.any((project) => project['workspacePath'] == current)) {
      _selectedPath = _pickProjectPath();
    }
    final project = _selectedProject;
    final ready = host.sessionReady;
    final pluginScope = _pluginScope;
    final pluginSignature =
        '$ready|${pluginScope?['workspacePath']}|${pluginScope?['workspaceIdentity']}';
    final styleSignature =
        '$ready|${scope?['workspacePath']}|${scope?['workspaceIdentity']}';
    final projectSignature =
        '$ready|${project?['workspacePath']}|${project?['workspaceIdentity']}';
    final pluginChanged = pluginSignature != _pluginSignature;
    final styleChanged = styleSignature != _styleSignature;
    final projectChanged = projectSignature != _projectSignature;
    if (!pluginChanged && !styleChanged && !projectChanged) return;
    _pluginSignature = pluginSignature;
    _styleSignature = styleSignature;
    _projectSignature = projectSignature;
    if (!ready) {
      _pluginGeneration++;
      _styleGeneration++;
      _projectGeneration++;
      setState(_clearAll);
      return;
    }
    if (pluginChanged) {
      _pluginGeneration++;
      setState(_clearPlugins);
      _loadPlugins(_pluginGeneration, host, pluginScope);
    }
    if (styleChanged) {
      _styleGeneration++;
      setState(_clearStyles);
      _loadStyles(_styleGeneration, host);
    }
    if (projectChanged) {
      _projectGeneration++;
      setState(_clearProject);
      if (project != null) {
        _loadProject(_projectGeneration, host, project);
      }
    }
  }

  /// The plugin list request uses the selected project, falling back to the
  /// active workspace; its switches stay user-scoped inside the page.
  Map<String, dynamic>? get _pluginScope {
    final project = _selectedProject;
    if (project != null) {
      final projected = extensionProjectScope(project);
      if (projected != null) return projected;
    }
    return widget.host.extensionScope;
  }

  void _clearAll() {
    _clearPlugins();
    _clearStyles();
    _clearProject();
  }

  void _clearPlugins() {
    _pluginsLoading = false;
    _pluginsFailed = false;
    _pluginsUnsupported = false;
    _pluginsNoScope = false;
    _pluginCount = 0;
    _pluginEnabled = 0;
  }

  void _clearStyles() {
    _stylesLoading = false;
    _stylesFailed = false;
    _stylesUnsupported = false;
    _styles = const [];
  }

  void _clearProject() {
    _mcpLoading = false;
    _mcpFailed = false;
    _mcpUnsupported = false;
    _mcp = const [];
    _skillsLoading = false;
    _skillsFailed = false;
    _skillsUnsupported = false;
    _skills = const [];
    _hooksLoading = false;
    _hooksFailed = false;
    _hooksUnsupported = false;
    _hooks = const HooksSnapshot();
    _subagentsLoading = false;
    _subagentsFailed = false;
    _subagentsUnsupported = false;
    _subagents = const SubagentsView();
  }

  bool _stillPlugin(int generation) =>
      mounted && generation == _pluginGeneration;

  bool _stillStyle(int generation) => mounted && generation == _styleGeneration;

  bool _stillProject(int generation) =>
      mounted && generation == _projectGeneration;

  void _loadProject(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> project,
  ) {
    _loadMcp(generation, host, project);
    _loadSkills(generation, host, project);
    _loadHooks(generation, host, project);
    _loadSubagents(generation, host, project);
  }

  Future<void> _loadPlugins(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic>? scope,
  ) async {
    if (scope == null) {
      setState(() {
        _pluginsLoading = false;
        _pluginsFailed = false;
        _pluginsUnsupported = false;
        _pluginsNoScope = true;
        _pluginCount = 0;
        _pluginEnabled = 0;
      });
      return;
    }
    setState(() {
      _pluginsLoading = true;
      _pluginsFailed = false;
      _pluginsUnsupported = false;
      _pluginsNoScope = false;
    });
    try {
      final catalog = await host.extensionCatalogPort.plugins(workspace: scope);
      if (!_stillPlugin(generation)) return;
      setState(() {
        _pluginCount = catalog.plugins.length;
        _pluginEnabled = catalog.plugins.where((p) => p.enabled).length;
        _pluginsLoading = false;
      });
    } on ExtensionUnsupportedException {
      if (!_stillPlugin(generation)) return;
      setState(() {
        _pluginsUnsupported = true;
        _pluginsLoading = false;
      });
    } catch (_) {
      if (!_stillPlugin(generation)) return;
      setState(() {
        _pluginsFailed = true;
        _pluginsLoading = false;
      });
    }
  }

  Future<void> _loadStyles(
    int generation,
    ExtensionCatalogHost host,
  ) async {
    setState(() {
      _stylesLoading = true;
      _stylesFailed = false;
      _stylesUnsupported = false;
    });
    try {
      final styles = await host.extensionCatalogPort.outputStyles();
      if (!_stillStyle(generation)) return;
      setState(() {
        _styles = styles;
        _stylesLoading = false;
      });
    } on ExtensionUnsupportedException {
      if (!_stillStyle(generation)) return;
      setState(() {
        _stylesUnsupported = true;
        _stylesLoading = false;
      });
    } catch (_) {
      if (!_stillStyle(generation)) return;
      setState(() {
        _stylesFailed = true;
        _stylesLoading = false;
      });
    }
  }

  Future<void> _loadMcp(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> project,
  ) async {
    setState(() {
      _mcpLoading = true;
      _mcpFailed = false;
      _mcpUnsupported = false;
    });
    try {
      final items =
          await host.extensionCatalogPort.mcpStatuses(workspace: project);
      if (!_stillProject(generation)) return;
      setState(() {
        _mcp = items;
        _mcpLoading = false;
      });
    } on ExtensionUnsupportedException {
      if (!_stillProject(generation)) return;
      setState(() {
        _mcpUnsupported = true;
        _mcpLoading = false;
      });
    } catch (_) {
      if (!_stillProject(generation)) return;
      setState(() {
        _mcpFailed = true;
        _mcpLoading = false;
      });
    }
  }

  Future<void> _loadSkills(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> project,
  ) async {
    setState(() {
      _skillsLoading = true;
      _skillsFailed = false;
      _skillsUnsupported = false;
    });
    try {
      final skills = await host.extensionCatalogPort.skills(workspace: project);
      if (!_stillProject(generation)) return;
      setState(() {
        _skills = skills;
        _skillsLoading = false;
      });
    } on ExtensionUnsupportedException {
      if (!_stillProject(generation)) return;
      setState(() {
        _skillsUnsupported = true;
        _skillsLoading = false;
      });
    } catch (_) {
      if (!_stillProject(generation)) return;
      setState(() {
        _skillsFailed = true;
        _skillsLoading = false;
      });
    }
  }

  Future<void> _loadHooks(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> project,
  ) async {
    setState(() {
      _hooksLoading = true;
      _hooksFailed = false;
      _hooksUnsupported = false;
    });
    try {
      final snapshot =
          await host.extensionCatalogPort.hooks(workspace: project);
      if (!_stillProject(generation)) return;
      setState(() {
        _hooks = snapshot;
        _hooksLoading = false;
      });
    } on ExtensionUnsupportedException {
      if (!_stillProject(generation)) return;
      setState(() {
        _hooksUnsupported = true;
        _hooksLoading = false;
      });
    } catch (_) {
      if (!_stillProject(generation)) return;
      setState(() {
        _hooksFailed = true;
        _hooksLoading = false;
      });
    }
  }

  Future<void> _loadSubagents(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> project,
  ) async {
    // Request-purity: send the projected scope only (workspacePath +
    // workspaceIdentity), never the display label.
    final scope = extensionProjectScope(project);
    setState(() {
      _subagentsLoading = scope != null;
      _subagentsFailed = scope == null;
      _subagentsUnsupported = false;
    });
    if (scope == null) return;
    try {
      final view =
          await host.extensionCatalogPort.subagents(workspace: scope);
      if (!_stillProject(generation)) return;
      setState(() {
        _subagents = view;
        _subagentsLoading = false;
      });
    } on ExtensionUnsupportedException {
      if (!_stillProject(generation)) return;
      setState(() {
        _subagentsUnsupported = true;
        _subagentsLoading = false;
      });
    } catch (_) {
      if (!_stillProject(generation)) return;
      setState(() {
        _subagentsFailed = true;
        _subagentsLoading = false;
      });
    }
  }

  void _reloadAll() {
    final host = widget.host;
    if (!mounted || !host.sessionReady) return;
    final project = _selectedProject;
    final pluginScope = _pluginScope;
    _pluginGeneration++;
    _styleGeneration++;
    _projectGeneration++;
    setState(() {
      _clearPlugins();
      _clearStyles();
      _clearProject();
    });
    _loadPlugins(_pluginGeneration, host, pluginScope);
    _loadStyles(_styleGeneration, host);
    if (project != null) _loadProject(_projectGeneration, host, project);
  }

  @override
  Widget build(BuildContext context) {
    final ready = widget.host.sessionReady;
    return ZPageFrame(
      appBar: AppBar(title: Text(tr(context, 'extensions.title'))),
      deviceBar: ready ? _deviceBar(context) : null,
      child: ready
          ? _body(context)
          : ZEmptyState(
              icon: ZSymbols.extension,
              title: tr(context, 'extensions.notConnected'),
              hint: tr(context, 'extensions.notConnectedHint'),
            ),
    );
  }

  Widget _body(BuildContext context) {
    final project = _selectedProject;
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        ZSectionLabel(
          text: tr(context, 'extensions.global'),
          trailing: Text(tr(context, 'extensions.globalNote')),
        ),
        ZSettingsGroup(children: [
          _pluginRow(context),
          _styleRow(context),
        ]),
        ZSectionLabel(
          text: tr(context, 'extensions.project'),
          trailing: Text(tr(context, 'extensions.projectNote')),
        ),
        ZSettingsGroup(children: [_projectBar(context)]),
        if (project != null) ...[
          const SizedBox(height: ZSpacing.cardGap),
          _projectRows(context),
        ],
        const SizedBox(height: ZSpacing.cardGap),
        Text(
          tr(context, 'extensions.footer'),
          style: ZType.caption.copyWith(color: ZInk.faint(context)),
        ),
      ],
    );
  }

  String _deviceTitle(BuildContext context) {
    final label = widget.deviceLabel;
    return label == null
        ? tr(context, 'extensions.currentDevice')
        : deviceDisplayName(context, label);
  }

  Widget _deviceBar(BuildContext context) {
    return ZDeviceBar(
      devices: [
        ZDeviceChoice(
          id: 'device',
          label: _deviceTitle(context),
          statusLabel: tr(context, 'extensions.connected'),
          statusTone: ZInk.successTone(context),
        ),
      ],
      selectedId: 'device',
      onChanged: null,
      emptyLabel: tr(context, 'extensions.currentDevice'),
    );
  }

  Widget _scopeTrailing(BuildContext context, ExtensionScopeKind scope) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ExtensionScopePill(scope: scope),
        const SizedBox(width: 8),
        ZSettingsRow.tailIcon(context, ZSymbols.chevron_right),
      ],
    );
  }

  Widget _pluginRow(BuildContext context) {
    final subtitle = _summary(
      loading: _pluginsLoading,
      failed: _pluginsFailed,
      unsupported: _pluginsUnsupported,
      noScope: _pluginsNoScope,
      data: () => _pluginCount == 0
          ? tr(context, 'extensions.empty')
          : trP(context, 'extensions.pluginsSummary',
              ['$_pluginCount', '$_pluginEnabled']),
    );
    return ZSettingsRow(
      icon: ZSymbols.extension,
      title: tr(context, 'extensions.plugins'),
      subtitle: subtitle,
      trailing: _scopeTrailing(context, ExtensionScopeKind.global),
      onTap: _openPlugins,
    );
  }

  Widget _styleRow(BuildContext context) {
    final subtitle = _summary(
      loading: _stylesLoading,
      failed: _stylesFailed,
      unsupported: _stylesUnsupported,
      noScope: false,
      data: () {
        if (_styles.isEmpty) return tr(context, 'extensions.empty');
        return trP(context, 'extensions.stylesSummary', [
          _currentStyleName(),
          '${_styles.length}',
        ]);
      },
    );
    return ZSettingsRow(
      icon: ZSymbols.palette,
      title: tr(context, 'extensions.styles'),
      subtitle: subtitle,
      trailing: _scopeTrailing(context, ExtensionScopeKind.global),
      onTap: _openStyles,
    );
  }

  String _currentStyleName() {
    for (final style in _styles) {
      if (style.enabled) return style.name.isEmpty ? style.id : style.name;
    }
    return _styles.first.name.isEmpty ? _styles.first.id : _styles.first.name;
  }

  Widget _projectBar(BuildContext context) {
    final project = _selectedProject;
    if (project == null) {
      return ZSettingsRow(
        icon: ZSymbols.folder_off,
        title: tr(context, 'extensions.projectUnavailable'),
        subtitle: tr(context, 'extensions.projectUnavailableHint'),
      );
    }
    return ZSettingsRow(
      icon: ZSymbols.folder,
      title: extensionProjectTitle(context, project),
      subtitle: '${project['workspacePath'] ?? ''}',
      trailing: ZSettingsRow.tailIcon(context, ZSymbols.chevron_right),
      onTap: _showProjectPicker,
    );
  }

  Widget _projectRows(BuildContext context) {
    final project = _selectedProject;
    if (project == null) {
      return const SizedBox.shrink();
    }
    final mcpSubtitle = _summary(
      loading: _mcpLoading,
      failed: _mcpFailed,
      unsupported: _mcpUnsupported,
      noScope: false,
      data: () {
        if (_mcp.isEmpty) return tr(context, 'extensions.empty');
        final connected = _mcp.where((s) => s.status == 'connected').length;
        final pending = _mcp
            .where((status) =>
                mcpTrustActionable(status, project) &&
                status.workspaceTrust?.trusted != true)
            .length;
        return trP(context, 'extensions.mcpSummary', [
          '${_mcp.length}',
          '$connected',
          '$pending',
        ]);
      },
    );
    final skillsSubtitle = _summary(
      loading: _skillsLoading,
      failed: _skillsFailed,
      unsupported: _skillsUnsupported,
      noScope: false,
      data: () {
        if (_skills.isEmpty) return tr(context, 'extensions.empty');
        final enabled = _skills.where((s) => s.enabled).length;
        final user = _skills.where((s) => s.scope == 'user').length;
        return trP(context, 'extensions.skillsSummary', [
          '${_skills.length}',
          '$enabled',
          '$user',
        ]);
      },
    );
    final subagentsSubtitle = _summary(
      loading: _subagentsLoading,
      failed: _subagentsFailed,
      unsupported: _subagentsUnsupported,
      noScope: false,
      data: () {
        if (_subagents.agents.isEmpty) return tr(context, 'extensions.empty');
        final enabled =
            _subagents.agents.where((agent) => agent.enabled).length;
        return trP(context, 'extensions.subagentsSummary', [
          '${_subagents.agents.length}',
          '$enabled',
        ]);
      },
    );
    final hooksSubtitle = _summary(
      loading: _hooksLoading,
      failed: _hooksFailed,
      unsupported: _hooksUnsupported,
      noScope: false,
      data: () {
        if (_hooks.hooks.isEmpty) return tr(context, 'extensions.empty');
        final enabled = _hooks.hooks.where((h) => h.enabled).length;
        final pending = _hooks.hooks.where((h) => h.needsTrust).length;
        return trP(context, 'extensions.hooksSummary', [
          '${_hooks.hooks.length}',
          '$enabled',
          '$pending',
        ]);
      },
    );
    return ZSettingsGroup(children: [
      ZSettingsRow(
        icon: ZSymbols.cloud,
        title: tr(context, 'extensions.mcp'),
        subtitle: mcpSubtitle,
        trailing: _scopeTrailing(context, ExtensionScopeKind.project),
        onTap: _openMcp,
      ),
      ZSettingsRow(
        icon: ZSymbols.auto_awesome,
        title: tr(context, 'extensions.skills'),
        subtitle: skillsSubtitle,
        trailing: _scopeTrailing(context, ExtensionScopeKind.projectUser),
        onTap: _openSkills,
      ),
      ZSettingsRow(
        icon: ZSymbols.smart_toy,
        title: tr(context, 'extensions.subagents'),
        subtitle: subagentsSubtitle,
        trailing: _scopeTrailing(context, ExtensionScopeKind.projectUser),
        onTap: _openSubagents,
      ),
      ZSettingsRow(
        icon: ZSymbols.bolt,
        title: tr(context, 'extensions.hooks'),
        subtitle: hooksSubtitle,
        trailing: _scopeTrailing(context, ExtensionScopeKind.projectUser),
        onTap: _openHooks,
      ),
    ]);
  }

  String _summary({
    required bool loading,
    required bool failed,
    required bool unsupported,
    required bool noScope,
    required String Function() data,
  }) {
    if (loading) return tr(context, 'extensions.loading');
    if (unsupported) return tr(context, 'extensions.unsupported');
    if (failed) return tr(context, 'extensions.failed');
    if (noScope) return tr(context, 'extensions.noWorkspaceContext');
    return data();
  }

  Future<void> _openPlugins() async {
    await Navigator.of(context).push(
      zRoute((_) => ExtensionPluginsPage(
            host: widget.host,
            project: _selectedProject,
          )),
    );
    if (!mounted) return;
    _reloadAll();
  }

  Future<void> _openStyles() async {
    await Navigator.of(context).push(
      zRoute((_) => ExtensionStylesPage(host: widget.host)),
    );
    if (!mounted) return;
    _reloadAll();
  }

  Future<void> _openMcp() async {
    final project = _selectedProject;
    if (project == null) return;
    await Navigator.of(context).push(
      zRoute((_) => ExtensionMcpPage(
            host: widget.host,
            project: project,
          )),
    );
    if (!mounted) return;
    _reloadAll();
  }

  Future<void> _openSkills() async {
    final project = _selectedProject;
    if (project == null) return;
    await Navigator.of(context).push(
      zRoute((_) => ExtensionSkillsPage(
            host: widget.host,
            project: project,
          )),
    );
    if (!mounted) return;
    _reloadAll();
  }

  Future<void> _openSubagents() async {
    final project = _selectedProject;
    if (project == null) return;
    await Navigator.of(context).push(
      zRoute((_) => ExtensionSubagentsPage(
            host: widget.host,
            project: project,
          )),
    );
    if (!mounted) return;
    _reloadAll();
  }

  Future<void> _openHooks() async {
    final project = _selectedProject;
    if (project == null) return;
    await Navigator.of(context).push(
      zRoute((_) => ExtensionHooksPage(
            host: widget.host,
            project: project,
          )),
    );
    if (!mounted) return;
    _reloadAll();
  }

  Future<void> _showProjectPicker() async {
    final projects = widget.host.extensionProjects;
    if (projects.isEmpty) return;
    final selected = await showZSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheetContext) => zSheetScaffold(
        sheetContext,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding:
                  const EdgeInsets.fromLTRB(ZSpacing.card, 4, ZSpacing.card, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '${tr(context, 'extensions.selectProject')} · '
                  '${_deviceTitle(context)}',
                  style: ZType.heading,
                ),
              ),
            ),
            for (final project in projects)
              ListTile(
                leading: const Icon(ZSymbols.folder, size: 20),
                title: Text(extensionProjectTitle(context, project)),
                subtitle: Text('${project['workspacePath'] ?? ''}'),
                trailing: project['workspacePath'] == _selectedPath
                    ? Icon(ZSymbols.check, color: ZInk.accent(context))
                    : null,
                onTap: () =>
                    Navigator.of(sheetContext).pop(project['workspacePath']),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  ZSpacing.card, 8, ZSpacing.card, 16),
              child: Text(
                tr(context, 'extensions.projectPickerNote'),
                style: ZType.caption.copyWith(color: ZInk.faint(context)),
              ),
            ),
          ],
        ),
      ),
    );
    if (!mounted || selected is! String || selected == _selectedPath) return;
    setState(() => _selectedPath = selected);
    _sync();
  }
}
