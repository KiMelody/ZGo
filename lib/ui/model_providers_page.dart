import 'package:flutter/material.dart';

import '../protocol/channel_client.dart';
import '../protocol/desktop_capabilities.dart' show ProviderRoute;
import '../protocol/id.dart';
import '../state/device_session.dart';
import 'provider_settings_page.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/dropdown_field.dart';
import 'widgets/sheet_scaffold.dart';

/// Model settings entry: routes on the desktop version (PRD 09-28
/// providers-revival). ≥3.14 serves the provider-settings channel — the
/// revived management page; older desktops keep the legacy `model-provider`
/// page verbatim (≤3.12.2) or its "channel unavailable" fallback
/// (3.12.3–3.13). The runtime new-channel probe only fires when the link
/// carries no usable `app_version` AND the legacy channel probe has landed
/// with a "gone" verdict — a version-less link to a 3.14 desktop still
/// reaches the new page.
class ModelProvidersPage extends StatefulWidget {
  final DeviceSession session;
  const ModelProvidersPage({super.key, required this.session});

  @override
  State<ModelProvidersPage> createState() => _ModelProvidersPageState();
}

class _ModelProvidersPageState extends State<ModelProvidersPage> {
  /// null = still deciding (unknown version, probing the new channel).
  bool? _useNewChannel;

  @override
  void initState() {
    super.initState();
    _decide();
  }

  Future<void> _decide() async {
    final session = widget.session;
    final caps = session.capabilities;
    if (mounted) setState(() => _useNewChannel = null);
    switch (caps.providerRoute) {
      case ProviderRoute.providerSettings:
        if (mounted) setState(() => _useNewChannel = true);
        return;
      // Known pre-3.14 version: the new channel cannot exist — legacy page
      // (which carries its own unavailable fallback) with zero added calls.
      case ProviderRoute.legacy:
        if (mounted) setState(() => _useNewChannel = false);
        return;
      case ProviderRoute.unknown:
        break;
    }
    // Unknown version: the cached legacy-channel verdict is trusted only
    // once it has actually landed. An absent verdict means the probe never
    // ran (or is still in flight) — await it once (in-flight dedup makes
    // the wait free) before deciding, instead of silently assuming legacy.
    if (caps.providerVerdict == null) {
      await session.probeModelProvider();
      if (!mounted) return;
    }
    if (caps.providerVerdict != false) {
      if (mounted) setState(() => _useNewChannel = false);
      return;
    }
    bool available = false;
    try {
      await session.callChannel(Channels.providerSettings, 'getView');
      available = true;
    } catch (_) {
      available = false;
    }
    if (mounted) setState(() => _useNewChannel = available);
  }

  @override
  Widget build(BuildContext context) {
    final route = _useNewChannel;
    if (route == null) {
      return Scaffold(
        appBar: AppBar(title: Text(tr(context, 'providers.title'))),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    return route
        ? ProviderSettingsPage(session: widget.session)
        : _LegacyModelProvidersPage(session: widget.session);
  }
}

/// Legacy `model-provider` management of one device (getAll/save/delete),
/// restyled with the app tokens. Frozen regression baseline
/// (≤3.12.2): the wire shapes and the form below must not change — the
/// 3.14 provider-settings path lives in provider_settings_page.dart.
class _LegacyModelProvidersPage extends StatefulWidget {
  final DeviceSession session;
  const _LegacyModelProvidersPage({required this.session});

  @override
  State<_LegacyModelProvidersPage> createState() =>
      _LegacyModelProvidersPageState();
}

class _LegacyModelProvidersPageState extends State<_LegacyModelProvidersPage> {
  List<Map<String, dynamic>> _providers = const [];
  bool _loading = true;
  String? _error;

  /// Load failed with a channel-level error (channel missing on the
  /// desktop / RPC timeout) — gets the dedicated "channel unavailable"
  /// view instead of a raw error string, so it cannot read as "no
  /// providers configured".
  bool _channelUnavailable = false;

  /// `model-provider.onDidChangeProviderRegistry` pushes
  /// registry revisions — reload the list whenever the desktop changes it.
  void Function()? _cancelRegistryListener;

  @override
  void initState() {
    super.initState();
    _load();
    _listenRegistry();
  }

  void _listenRegistry() {
    // Managed listen: survives bridge rebuilds (re-attached by the
    // session); idles silently while no bridge is open.
    _cancelRegistryListener = widget.session.listenChannel(
      Channels.modelProvider,
      'onDidChangeProviderRegistry',
      (_) => _load(),
    );
  }

  @override
  void dispose() {
    _cancelRegistryListener?.call();
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
      _channelUnavailable = false;
    });
    try {
      final res =
          await widget.session.callChannel('model-provider', 'getAll');
      if (mounted) {
        setState(() {
          _providers = res is List
              ? res
                  .whereType<Map>()
                  .map((e) => e.cast<String, dynamic>())
                  .toList()
              : const [];
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _channelUnavailable = isChannelLevelError(e);
          _loading = false;
        });
      }
    }
  }

  /// Same shape as the automations unavailable view: icon + reason + retry, so a
  /// dead desktop channel reads as "channel unavailable" instead of an
  /// empty provider list.
  Widget _channelUnavailableView(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(ZSpacing.emptyState),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(ZSymbols.cloud_off, size: 44, color: ZInk.ghost(context)),
            const SizedBox(height: 16),
            Text(
              tr(context, 'providers.channelUnavailable.title'),
              style: ZType.heading.copyWith(color: ZInk.solid(context)),
            ),
            const SizedBox(height: 8),
            Text(
              tr(context, 'providers.channelUnavailable.body'),
              textAlign: TextAlign.center,
              style: ZType.body.copyWith(color: ZInk.faint(context)),
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: _load,
              child: Text(tr(context, 'tasks.retry')),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _save(Map<String, dynamic> provider) async {
    await widget.session.callChannel('model-provider', 'save', [
      {
        ...provider,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
    ]);
  }

  Future<void> _toggle(Map<String, dynamic> provider, bool enabled) async {
    try {
      await _save({...provider, 'enabled': enabled});
      await _load();
    } catch (e) {
      if (!mounted) return;
      _toast(trP(context, 'providers.toggleFailed', ['$e']));
    }
  }

  Future<void> _delete(Map<String, dynamic> provider) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr(context, 'providers.deleteTitle')),
        content: Text(trP(context, 'providers.deleteBody',
            ['${provider['name']}'])),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr(context, 'devices.add.cancel'))),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
                foregroundColor: Theme.of(context).colorScheme.onError),
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr(context, 'devices.delete.confirm')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await widget.session
          .callChannel('model-provider', 'delete', [
        {'id': provider['id']}
      ]);
    } on ChannelRpcError {
      // Fallback: try alternate parameter shape.
      try {
        await widget.session
            .callChannel('model-provider', 'delete', ['${provider['id']}']);
      } catch (e2) {
        if (!mounted) return;
        _toast(trP(context, 'providers.deleteFailed', ['$e2']));
        return;
      }
    } catch (e) {
      if (!mounted) return;
      _toast(trP(context, 'providers.deleteFailed', ['$e']));
      return;
    }
    await _load();
  }

  void _toast(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _showAddSheet() async {
    final added = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      builder: (context) => zSheetScaffold(
        context,
        child: _AddProviderSheet(session: widget.session),
      ),
    );
    if (added == null) return;
    try {
      await _save(added);
      await _load();
      if (!mounted) return;
      _toast(tr(context, 'providers.added'));
    } catch (e) {
      if (!mounted) return;
      _toast(trP(context, 'providers.addFailed', ['$e']));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(tr(context, 'providers.title')),
        actions: [
          IconButton(icon: const Icon(ZSymbols.refresh), onPressed: _load),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showAddSheet,
        icon: const Icon(ZSymbols.add),
        label: Text(tr(context, 'providers.add')),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? _channelUnavailable
                  ? _channelUnavailableView(context)
                  : Center(
                      child: Text(
                          trP(context, 'providers.loadFailed', [_error!])))
              : Center(
                  child: ConstrainedBox(
                    constraints:
                        const BoxConstraints(maxWidth: zContentMaxWidth),
                    child: RefreshIndicator(
                      onRefresh: _load,
                      child: ListView.separated(
                        padding: zScreenPadding(context, bottom: 16),
                        itemCount: _providers.length,
                        separatorBuilder: (context, index) =>
                            const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final p = _providers[index];
                          final enabled = p['enabled'] == true;
                          final endpoints = p['endpoints'];
                          final baseUrl = endpoints is Map
                              ? '${endpoints['baseURL'] ?? ''}'
                              : '';
                          final models =
                              p['models'] is List ? p['models'] as List : [];
                          final disabledReason =
                              p['systemDisabledReason'] as String?;
                          return Card(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 10),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '${p['name'] ?? p['id']}',
                                          style: ZType.bodyStrong,
                                        ),
                                        const SizedBox(height: 3),
                                        Text(
                                          [
                                            '${p['apiFormat'] ?? ''}',
                                            if (models.isNotEmpty)
                                              trP(context, 'providers.modelsCount',
                                                  ['${models.length}']),
                                            baseUrl,
                                            if (!enabled &&
                                                disabledReason != null)
                                              trP(context, 'providers.disabled',
                                                  [disabledReason]),
                                          ]
                                              .where((s) => s.isNotEmpty)
                                              .join(' · '),
                                          style: ZType.caption.copyWith(
                                              color: ZInk.faint(context),
                                          ),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ],
                                    ),
                                  ),
                                  Switch(
                                    value: enabled,
                                    onChanged: (v) => _toggle(p, v),
                                  ),
                                  IconButton(
                                    icon: Icon(ZSymbols.delete,
                                        size: 18, color: ZInk.faint(context)),
                                    onPressed: () => _delete(p),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
    );
  }
}

class _AddProviderSheet extends StatefulWidget {
  final DeviceSession session;
  const _AddProviderSheet({required this.session});

  @override
  State<_AddProviderSheet> createState() => _AddProviderSheetState();
}

class _AddProviderSheetState extends State<_AddProviderSheet> {
  final _nameController = TextEditingController();
  final _baseUrlController = TextEditingController();
  final _apiKeyController = TextEditingController();
  final _modelsController = TextEditingController();
  String _apiFormat = 'anthropic-messages';
  List<String> _suggestions = const [];
  bool _fetchingModels = false;

  static const _formats = [
    'anthropic-messages',
    'openai-chat',
    'gemini',
  ];

  /// `model-provider.getEndpointSuggestions` (preset endpoints)
  /// and `getModelsByEndpoint` (fills the model list automatically).
  Future<dynamic> _call(String method, List<Object?> args) =>
      widget.session.callChannel('model-provider', method, args);

  Future<void> _suggestEndpoints() async {
    try {
      final res = await _call('getEndpointSuggestions', []);
      final list = res is Map ? res['suggestions'] : res;
      if (mounted) {
        setState(() => _suggestions = [
              for (final s0 in (list as List? ?? const [])) '$s0',
            ]);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _suggestions = const []);
      }
    }
  }

  Future<void> _fetchModels(String endpoint) async {
    setState(() => _fetchingModels = true);
    try {
      final res = await _call('getModelsByEndpoint', [endpoint]);
      final ids = <String>[];
      if (res is List) {
        for (final m in res) {
          ids.add(m is Map ? '${m['id'] ?? m['modelId'] ?? ''}' : '$m');
        }
      } else if (res is Map && res['models'] is List) {
        for (final m in res['models'] as List) {
          ids.add(m is Map ? '${m['id'] ?? m['modelId'] ?? ''}' : '$m');
        }
      }
      if (mounted) {
        setState(() {
          _modelsController.text = ids.where((i) => i.isNotEmpty).join(', ');
          _fetchingModels = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _fetchingModels = false);
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _modelsController.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _nameController.text.trim();
    final baseUrl = _baseUrlController.text.trim();
    if (name.isEmpty || baseUrl.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final modelIds = _modelsController.text
        .split(RegExp(r'[,\n]'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final kind = _apiFormat.startsWith('anthropic')
        ? 'anthropic'
        : _apiFormat.startsWith('openai')
            ? 'openai'
            : 'gemini';
    Navigator.pop(context, {
      'id': 'custom:${generateUuid()}',
      'name': name,
      'enabled': true,
      'endpoints': {
        'baseURL': baseUrl,
        'paths': {kind: '/v1/messages'},
      },
      'apiFormat': _apiFormat,
      'source': 'custom',
      if (_apiKeyController.text.trim().isNotEmpty)
        'apiKey': _apiKeyController.text.trim(),
      'defaultKind': kind,
      'models': [
        for (var i = 0; i < modelIds.length; i++)
          {
            'id': modelIds[i],
            'kinds': [kind],
            'defaultKind': kind,
            'modalities': {
              'input': ['text'],
              'output': ['text'],
            },
            'priority': 100 + i,
          },
      ],
      'createdAt': now,
      'updatedAt': now,
    });
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(ZSpacing.screen, 20, ZSpacing.screen,
          20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr(context, 'providers.addTitle'),
              style:
                  ZType.heading),
          const SizedBox(height: 16),
          TextField(
            controller: _nameController,
            decoration: InputDecoration(
                labelText: tr(context, 'providers.name'),
                hintText: tr(context, 'providers.nameHint')),
          ),
          const SizedBox(height: 10),
          DropdownField<String>(
            value: _apiFormat,
            decoration: InputDecoration(
                labelText: tr(context, 'providers.apiFormat')),
            items: [
              for (final f in _formats)
                DropdownMenuItem(value: f, child: Text(f)),
            ],
            onChanged: (v) => setState(() => _apiFormat = v ?? _apiFormat),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _baseUrlController,
            decoration: InputDecoration(
              labelText: tr(context, 'providers.baseUrl'),
              hintText: 'https://api.example.com/api/anthropic',
              suffixIcon: IconButton(
                icon: const Icon(ZSymbols.auto_awesome, size: 18),
                tooltip: tr(context, 'providers.suggest'),
                onPressed: _suggestEndpoints,
              ),
            ),
          ),
          if (_suggestions.isNotEmpty)
            SizedBox(
              height: 38,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final s0 in _suggestions)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ActionChip(
                        label: Text(s0,
                            style: ZType.caption),
                        onPressed: () {
                          _baseUrlController.text = s0;
                          _fetchModels(s0);
                        },
                      ),
                    ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          TextField(
            controller: _apiKeyController,
            obscureText: true,
            decoration: InputDecoration(
                labelText: tr(context, 'providers.apiKey')),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _modelsController,
            maxLines: 2,
            decoration: InputDecoration(
              labelText: tr(context, 'providers.models'),
              hintText: tr(context, 'providers.modelsHint'),
              suffixIcon: _fetchingModels
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: SizedBox(
                          width: 16,
                          height: 16,
                          child:
                              CircularProgressIndicator(strokeWidth: 2)),
                    )
                  : null,
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _submit,
              child: Text(tr(context, 'devices.rename.save')),
            ),
          ),
        ],
      ),
    );
  }
}
