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
import '../widgets/sheet_scaffold.dart';
import 'extension_scope.dart';
import 'extension_search.dart';

/// Project-scope Hooks page. The only writes are the full-snapshot
/// `saveHooks` toggle and the per-declaration trust grant; blocked states and
/// declarations without digests stay read-only text.
class ExtensionHooksPage extends StatefulWidget {
  final ExtensionCatalogHost host;
  final Map<String, dynamic> project;

  const ExtensionHooksPage({
    super.key,
    required this.host,
    required this.project,
  });

  @override
  State<ExtensionHooksPage> createState() => _ExtensionHooksPageState();
}

class _ExtensionHooksPageState extends State<ExtensionHooksPage> {
  int _generation = 0;
  int _readGeneration = 0;
  String? _signature;

  bool _loading = false;
  bool _failed = false;
  bool _unsupported = false;

  /// A read after the first successful load failed (or became unsupported).
  /// The old snapshot stays on screen, but it may already be stale, so every
  /// write stays blocked until a read succeeds again.
  bool _readFailed = false;
  HooksSnapshot _snapshot = const HooksSnapshot();
  final Set<String> _pending = {};
  final Set<String> _trustPending = {};
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  Map<String, dynamic>? get _scope => extensionProjectScope(widget.project);

  bool get _writesBlocked => !_snapshot.complete || _readFailed;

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
    _readFailed = false;
    _snapshot = const HooksSnapshot();
    _pending.clear();
    _trustPending.clear();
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
      final snapshot = await host.extensionCatalogPort.hooks(workspace: scope);
      if (!_still(generation) || read != _readGeneration) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        _failed = false;
        _unsupported = false;
        _readFailed = false;
      });
    } on ExtensionUnsupportedException {
      if (!_still(generation) || read != _readGeneration) return;
      if (initial) {
        setState(() {
          _unsupported = true;
          _loading = false;
          _readFailed = true;
        });
      } else {
        if (!mounted) return;
        setState(() => _readFailed = true);
        _toast(tr(context, 'extensions.unsupported'));
      }
    } catch (_) {
      if (!_still(generation) || read != _readGeneration) return;
      if (initial) {
        setState(() {
          _failed = true;
          _loading = false;
          _readFailed = true;
        });
      } else {
        if (!mounted) return;
        setState(() => _readFailed = true);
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

  /// `saveHooks` always sends the complete snapshot, so any in-flight toggle
  /// disables the whole switch group. Only the target `enabled` changes.
  Future<void> _toggle(HookEntry hook, bool enabled) async {
    final host = widget.host;
    final scope = _scope;
    final snapshot = _snapshot;
    if (!host.sessionReady || scope == null || _writesBlocked) return;
    if (_pending.isNotEmpty || !snapshot.complete) return;
    if (!snapshot.hooks.any((item) => item.id == hook.id)) return;
    final generation = _generation;
    setState(() => _pending.add(hook.id));
    try {
      await host.extensionCatalogPort.saveHooks(
        workspace: scope,
        snapshot: snapshot,
        hookId: hook.id,
        enabled: enabled,
      );
      if (!_still(generation)) return;
      await _read(generation, host, scope, initial: false);
    } catch (_) {
      if (!_still(generation)) return;
      if (!mounted) return;
      _toast(tr(context, 'extensions.hookSaveFailed'));
      await _read(generation, host, scope, initial: false);
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _pending.remove(hook.id));
      }
    }
  }

  Future<void> _confirmTrust(HookEntry hook) async {
    final host = widget.host;
    final scope = _scope;
    if (!host.sessionReady || scope == null || _writesBlocked) return;
    if (_trustPending.contains(hook.id)) return;
    final confirmed = await showZSheet<bool>(
      context,
      isScrollControlled: true,
      builder: (sheetContext) => zSheetScaffold(
        sheetContext,
        child: _trustSheet(sheetContext, hook),
      ),
    );
    if (!mounted || confirmed != true) return;
    await _grant(hook, scope);
  }

  Future<void> _grant(HookEntry hook, Map<String, dynamic> scope) async {
    final host = widget.host;
    HookEntry? current;
    for (final item in _snapshot.hooks) {
      if (item.id == hook.id) {
        current = item;
        break;
      }
    }
    if (current == null) return;
    // The confirmation showed the declaration read when the sheet opened.
    // If the snapshot changed underneath it, do not grant the new one.
    if (current.workspaceHook?.hookDeclarationDigest !=
        hook.workspaceHook?.hookDeclarationDigest) {
      if (!mounted) return;
      _toast(tr(context, 'extensions.hookTrustChanged'));
      await _read(_generation, host, scope, initial: false);
      return;
    }
    if (!current.canTrustIn(scope)) return;
    final reference = current.workspaceHook;
    final declaration = reference?.hookDeclarationDigest;
    final bundle = _bundleDigest(current);
    if (declaration == null ||
        declaration.isEmpty ||
        bundle == null ||
        !_snapshot.complete) {
      _toast(tr(context, 'extensions.hookMissingDigest'));
      return;
    }
    if (_trustPending.contains(hook.id)) return;
    final generation = _generation;
    setState(() => _trustPending.add(hook.id));
    try {
      final result = await host.extensionCatalogPort.grantHookTrust(
        workspace: scope,
        bundleDigest: bundle,
        hookDeclarationDigest: declaration,
      );
      if (!_still(generation)) return;
      if (!result.accepted) {
        if (!mounted) return;
        _toast(_hookReason(result.reasonCode));
        await _read(generation, host, scope, initial: false);
        return;
      }
      await _read(generation, host, scope, initial: false);
    } catch (_) {
      if (!_still(generation)) return;
      if (!mounted) return;
      _toast(tr(context, 'extensions.hookTrustFailed'));
      await _read(generation, host, scope, initial: false);
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _trustPending.remove(hook.id));
      }
    }
  }

  String? _bundleDigest(HookEntry hook) {
    final fromSnapshot = _snapshot.workspaceHookSnapshot?['bundleDigest'];
    if (fromSnapshot is String && fromSnapshot.isNotEmpty) {
      return fromSnapshot;
    }
    final own = hook.workspaceHook?.bundleDigest;
    return own != null && own.isNotEmpty ? own : null;
  }

  String _hookReason(String? code) {
    if (code == null || code.isEmpty) {
      return tr(context, 'extensions.hookTrustRejected');
    }
    return switch (code) {
      'workspace_hooks_bundle_changed' ||
      'workspace_hooks_snapshot_mismatch' =>
        tr(context, 'extensions.hookTrustChanged'),
      'workspace_hooks_blocked_by_policy' ||
      'workspace_hooks_policy_requires_pretrust' =>
        tr(context, 'extensions.hookTrustPolicy'),
      'workspace_hooks_trust_store_corrupt' ||
      'workspace_hooks_config_unreadable' =>
        tr(context, 'extensions.hookTrustStore'),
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
    final unavailable = extensionScopeUnavailable(
      context,
      sessionReady: widget.host.sessionReady,
      hasScope: _scope != null,
      disconnectedIcon: ZSymbols.cloud_off,
    );
    final loaded = !_loading && !_failed && !_unsupported;
    final hasData = loaded && _snapshot.hooks.isNotEmpty;
    final enabled = _snapshot.hooks.where((hook) => hook.enabled).length;
    final pendingTrust =
        _snapshot.hooks.where((hook) => hook.needsTrust).length;
    final note = [
      tr(context, 'extensions.hooksPageNote'),
      if (loaded && _snapshot.hooksEnabled != null && !_readFailed)
        tr(
          context,
          _snapshot.hooksEnabled!
              ? 'extensions.hooksEnabledOn'
              : 'extensions.hooksEnabledOff',
        ),
    ].join('\n');
    return ZPageFrame(
      appBar: AppBar(title: Text(tr(context, 'extensions.hooks'))),
      description: unavailable == null
          ? ExtensionScopeHeader(
              scope: ExtensionScopeKind.projectUser,
              title: extensionProjectTitle(context, widget.project),
              countText: hasData
                  ? trP(context, 'extensions.hooksSummary', [
                      '${_snapshot.hooks.length}',
                      '$enabled',
                      '$pendingTrust',
                    ])
                  : null,
              note: note,
            )
          : null,
      header: unavailable == null && hasData
          ? Padding(
              padding: const EdgeInsets.fromLTRB(ZSpacing.screen, 8,
                  ZSpacing.screen, 0),
              child: SearchField(
                controller: _searchCtrl,
                hintText: tr(context, 'extensions.hooks.searchHint'),
                clearLabel: tr(context, 'extensions.search.clear'),
                onChanged: (value) => setState(() => _query = value),
                onClear: () => setState(() => _query = ''),
              ),
            )
          : null,
      child: unavailable ??
          _body(
            context,
            loaded: loaded,
            hasData: hasData,
          ),
    );
  }

  Widget _body(
    BuildContext context, {
    required bool loaded,
    required bool hasData,
  }) {
    final query = _query.trim();
    final filtered = query.isEmpty
        ? _snapshot.hooks
        : _snapshot.hooks
            .where((hook) => hookMatchesQuery(hook, query))
            .toList();
    final noMatches = hasData && query.isNotEmpty && filtered.isEmpty;
    final projectHooks = filtered.where((hook) => hook.isProject).toList();
    final userHooks = filtered.where((hook) => !hook.isProject).toList();
    final showIncomplete = loaded && (!_snapshot.complete || _readFailed);
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        if (showIncomplete) ...[
          const SizedBox(height: ZSpacing.cardGap),
          ZSettingsGroup(
            children: [
              ZSettingsRow(
                icon: ZSymbols.warning_amber,
                title: tr(context, 'extensions.hooksIncomplete'),
              ),
            ],
          ),
          const SizedBox(height: ZSpacing.cardGap),
        ],
        if (!hasData) ...[
          ZSectionLabel(text: tr(context, 'extensions.hooks')),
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
            message: tr(context, 'extensions.hooks.searchEmpty'),
          )
        else ...[
          if (projectHooks.isNotEmpty)
            _group(context, 'extensions.projectHooks', projectHooks, _scope!),
          if (userHooks.isNotEmpty)
            _group(context, 'extensions.userHooks', userHooks, _scope!),
        ],
      ],
    );
  }

  Widget _group(
    BuildContext context,
    String labelKey,
    List<HookEntry> hooks,
    Map<String, dynamic> scope,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ZSectionLabel(
          text: tr(context, labelKey),
          trailing: Text(
            trP(context, 'extensions.count', ['${hooks.length}']),
          ),
        ),
        ZSettingsGroup(
          children: [
            for (final hook in hooks) _hookRow(context, hook, scope),
          ],
        ),
      ],
    );
  }

  Widget _hookRow(
    BuildContext context,
    HookEntry hook,
    Map<String, dynamic> scope,
  ) {
    return ZSettingsRow(
      icon: ZSymbols.bolt,
      title: hook.event.isEmpty ? hook.id : hook.event,
      subtitle: _subtitle(context, hook),
      trailing: _trailing(context, hook, scope),
    );
  }

  Widget? _trailing(
    BuildContext context,
    HookEntry hook,
    Map<String, dynamic> scope,
  ) {
    if (hook.isProject && hook.needsTrust) {
      if (hook.canTrustIn(scope)) {
        final trusting = _trustPending.contains(hook.id);
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton(
              onPressed:
                  _writesBlocked || trusting ? null : () => _confirmTrust(hook),
              child: Text(
                trusting
                    ? tr(context, 'extensions.hookTrusting')
                    : tr(context, 'extensions.hookTrustButton'),
              ),
            ),
            Switch(value: hook.enabled, onChanged: null),
          ],
        );
      }
      if (!hook.hasTrustDigests) {
        return _note(context, 'extensions.hookMissingDigest');
      }
      if (!hook.canTrust) {
        return _noteText(context, _trustStatusText(context, hook));
      }
      return _note(context, 'extensions.hookIdentityMismatch');
    }
    if (hook.canToggle) {
      final disabled = _writesBlocked || _pending.isNotEmpty;
      return Switch(
        value: hook.enabled,
        onChanged: disabled ? null : (value) => _toggle(hook, value),
      );
    }
    return _noteText(context, _sourceText(context, hook));
  }

  Widget _note(BuildContext context, String key) =>
      _noteText(context, tr(context, key));

  Widget _noteText(BuildContext context, String text) => Text(
        text,
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      );

  String _subtitle(BuildContext context, HookEntry hook) {
    final parts = <String>[
      if (hook.workspaceHook != null) _trustStatusText(context, hook),
      if (hook.command.trim().isNotEmpty) _truncate(hook.command, 72),
    ];
    return parts.join(' · ');
  }

  String _trustStatusText(BuildContext context, HookEntry hook) {
    final state = hook.workspaceHook?.trustState;
    final key = switch (state) {
      'trusted_persistent' => 'extensions.hookTrust.trusted',
      'pending_trust' => 'extensions.hookTrust.pending',
      'blocked_untrusted' => 'extensions.hookTrust.blockedUntrusted',
      'blocked_policy' => 'extensions.hookTrust.blockedPolicy',
      'revoked' => 'extensions.hookTrust.revoked',
      'stale_digest' => 'extensions.hookTrust.staleDigest',
      'not_applicable' => 'extensions.hookTrust.notApplicable',
      _ => 'extensions.hookTrust.unknown',
    };
    return tr(context, key);
  }

  String _sourceText(BuildContext context, HookEntry hook) {
    return switch (hook.location?.source) {
      'plugin' => tr(context, 'extensions.followsPlugin'),
      'agents' => tr(context, 'extensions.hookSource.agents'),
      'claude' => tr(context, 'extensions.hookSource.claude'),
      _ => tr(context, 'extensions.readOnly'),
    };
  }

  String _truncate(String value, int max) {
    final text = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.length <= max) return text;
    return '${text.substring(0, max - 1)}…';
  }

  Widget _trustSheet(BuildContext sheetContext, HookEntry hook) {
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
          Text(
            tr(sheetContext, 'extensions.hookTrustTitle'),
            style: ZType.heading,
          ),
          const SizedBox(height: 2),
          Text(
            hook.event,
            style: ZType.sub.copyWith(color: ZInk.faint(sheetContext)),
          ),
          const SizedBox(height: 8),
          Text(
            tr(sheetContext, 'extensions.hookTrustBody'),
            style: ZType.sub.copyWith(color: ZInk.faint(sheetContext)),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: ZInk.tile(sheetContext),
              borderRadius: BorderRadius.circular(ZRadius.field),
            ),
            child: Text(
              _truncate(hook.command, 200),
              style: ZType.caption.copyWith(fontFamily: 'monospace'),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.of(sheetContext).pop(false),
                  child: Text(tr(sheetContext, 'common.cancel')),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  onPressed: () => Navigator.of(sheetContext).pop(true),
                  child: Text(
                    tr(sheetContext, 'extensions.hookTrustConfirm'),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
