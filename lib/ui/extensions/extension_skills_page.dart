import 'dart:async';

import 'package:flutter/material.dart';

import '../../protocol/conversation_state.dart' show SkillEntry;
import '../../protocol/extension_catalog.dart';
import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/search_field.dart';
import 'extension_page_shell.dart';
import 'extension_search.dart';

/// Project-scope skill page. Project and user skills are toggleable; plugin
/// skills follow their plugin and are read-only.
class ExtensionSkillsPage extends StatefulWidget {
  final ExtensionCatalogHost host;
  final Map<String, dynamic> project;

  const ExtensionSkillsPage({
    super.key,
    required this.host,
    required this.project,
  });

  @override
  State<ExtensionSkillsPage> createState() => _ExtensionSkillsPageState();
}

class _ExtensionSkillsPageState extends State<ExtensionSkillsPage> {
  int _generation = 0;
  String? _signature;

  bool _loading = false;
  bool _failed = false;
  bool _unsupported = false;
  List<SkillEntry> _skills = const [];
  final Set<String> _pending = {};
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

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
    _skills = const [];
    _pending.clear();
  }

  bool _still(int generation) => mounted && generation == _generation;

  Future<void> _load(
    int generation,
    ExtensionCatalogHost host,
    Map<String, dynamic> scope,
  ) async {
    try {
      final skills = await host.extensionCatalogPort.skills(workspace: scope);
      if (!_still(generation)) return;
      setState(() {
        _skills = skills;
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

  /// Writes one project/user skill and follows the submitted value locally.
  /// Plugin and unknown scopes never reach this method.
  Future<void> _toggle(SkillEntry skill, bool enabled) async {
    final host = widget.host;
    final scope = _scope;
    if (!host.sessionReady || scope == null) return;
    if (skill.scope != 'workspace' && skill.scope != 'user') return;
    final key = _key(skill);
    if (_pending.contains(key)) return;
    final generation = _generation;
    setState(() => _pending.add(key));
    try {
      await host.extensionCatalogPort.setSkillEnabled(
        projectScope: scope,
        provider: 'glm',
        skillId: skill.id,
        enabled: enabled,
        entryScope: skill.scope,
      );
      if (!_still(generation)) return;
      setState(() {
        _skills = [
          for (final item in _skills)
            _key(item) == key ? _withEnabled(item, enabled) : item,
        ];
      });
    } catch (_) {
      if (!_still(generation)) return;
      if (!mounted) return;
      _toast(trP(context, 'extensions.toggleFailed', [
        skill.name.isEmpty ? skill.id : skill.name,
      ]));
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _pending.remove(key));
      }
    }
  }

  String _key(SkillEntry skill) => '${skill.scope}|${skill.id}';

  SkillEntry _withEnabled(SkillEntry skill, bool enabled) => SkillEntry({
        'id': skill.id,
        'name': skill.name,
        'path': skill.path,
        'scope': skill.scope,
        'description': skill.description,
        'argumentHint': skill.argumentHint,
        'enabled': enabled,
        'pluginName': skill.pluginName,
        'pluginId': skill.pluginId,
      });

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr(context, 'extensions.skills'))),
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
    final hasData = loaded && _skills.isNotEmpty;
    final query = _query.trim();
    final filtered = query.isEmpty
        ? _skills
        : _skills.where((skill) => skillMatchesQuery(skill, query)).toList();
    final noMatches = hasData && query.isNotEmpty && filtered.isEmpty;
    final enabled = _skills.where((skill) => skill.enabled).length;
    final userCount = _skills.where((skill) => skill.scope == 'user').length;
    final projectSkills =
        filtered.where((skill) => skill.scope == 'workspace').toList();
    final pluginSkills =
        filtered.where((skill) => skill.scope == 'plugin').toList();
    final userSkills = filtered
        .where((skill) => skill.scope != 'workspace' && skill.scope != 'plugin')
        .toList();
    return ListView(
      padding: zScreenPadding(context, top: 8, bottom: 24),
      children: [
        ExtensionScopeCard(
          scope: ExtensionScopeKind.projectUser,
          title: extensionProjectTitle(context, widget.project),
          countText: hasData
              ? trP(context, 'extensions.skillsSummary', [
                  '${_skills.length}',
                  '$enabled',
                  '$userCount',
                ])
              : null,
          description: tr(context, 'extensions.skillsPageNote'),
        ),
        if (hasData) ...[
          const SizedBox(height: ZSpacing.cardGap),
          SearchField(
            controller: _searchCtrl,
            hintText: tr(context, 'extensions.skills.searchHint'),
            clearLabel: tr(context, 'extensions.search.clear'),
            onChanged: (value) => setState(() => _query = value),
            onClear: () => setState(() => _query = ''),
          ),
        ],
        const SizedBox(height: ZSpacing.cardGap),
        if (!hasData)
          ExtensionSection(
            label: tr(context, 'extensions.skills'),
            rows: [
              ExtensionAsyncBody(
                loading: _loading,
                failed: _failed,
                unsupported: _unsupported,
                empty: loaded,
                onRetry: _retry,
              ),
            ],
          )
        else if (noMatches)
          ExtensionSearchEmpty(
            label: tr(context, 'extensions.skills.searchEmpty'),
          )
        else ...[
          if (projectSkills.isNotEmpty) ...[
            _group(context, 'extensions.projectSkills', projectSkills),
            const SizedBox(height: ZSpacing.cardGap),
          ],
          if (userSkills.isNotEmpty) ...[
            _group(context, 'extensions.userSkills', userSkills),
            const SizedBox(height: ZSpacing.cardGap),
          ],
          if (pluginSkills.isNotEmpty)
            _group(context, 'extensions.pluginSkills', pluginSkills),
        ],
      ],
    );
  }

  Widget _group(
    BuildContext context,
    String labelKey,
    List<SkillEntry> skills,
  ) {
    return ExtensionSection(
      label: tr(context, labelKey),
      note: trP(context, 'extensions.count', ['${skills.length}']),
      rows: [
        for (final skill in skills) _skillRow(context, skill),
      ],
    );
  }

  Widget _skillRow(BuildContext context, SkillEntry skill) {
    final pending = _pending.contains(_key(skill));
    final Widget? trailing;
    if (skill.scope == 'plugin') {
      trailing = _note(context, 'extensions.followsPlugin');
    } else if (skill.scope == 'workspace' || skill.scope == 'user') {
      trailing = Switch(
        value: skill.enabled,
        onChanged: pending ? null : (value) => _toggle(skill, value),
      );
    } else {
      trailing = _note(context, 'extensions.readOnly');
    }
    final description = skill.description;
    final String subtitle;
    if (skill.scope == 'plugin') {
      final plugin = skill.pluginName;
      subtitle = plugin != null && plugin.isNotEmpty
          ? plugin
          : tr(context, 'extensions.pluginBuiltIn');
    } else {
      subtitle = description != null && description.isNotEmpty
          ? description
          : tr(context, 'extensions.noDescription');
    }
    return ExtensionRow(
      icon: ZSymbols.psychology_alt,
      title: skill.name.isEmpty ? skill.id : skill.name,
      subtitle: subtitle,
      showChevron: false,
      trailing: trailing,
    );
  }

  Widget _note(BuildContext context, String key) => Text(
        tr(context, key),
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      );
}
