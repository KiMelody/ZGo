import 'dart:async';

import 'package:flutter/material.dart';

import '../../protocol/extension_catalog.dart';
import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/page_frame.dart';
import '../widgets/section_status.dart';
import '../widgets/settings_group.dart';
import 'extension_scope.dart';

/// Global output-style page. The list has no arguments on the wire; selecting
/// a non-current row writes only its `styleId` to the desktop user
/// configuration and then re-reads the list.
class ExtensionStylesPage extends StatefulWidget {
  final ExtensionCatalogHost host;

  const ExtensionStylesPage({super.key, required this.host});

  @override
  State<ExtensionStylesPage> createState() => _ExtensionStylesPageState();
}

class _ExtensionStylesPageState extends State<ExtensionStylesPage> {
  int _generation = 0;
  String? _signature;

  bool _loading = false;
  bool _failed = false;
  bool _unsupported = false;
  bool _pending = false;
  List<OutputStyleEntry> _styles = const [];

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
    final signature = '${host.sessionReady}';
    if (signature == _signature) return;
    _signature = signature;
    final generation = ++_generation;
    if (!host.sessionReady) {
      setState(_clear);
      return;
    }
    setState(() {
      _clear();
      _loading = true;
    });
    _load(generation, host);
  }

  void _clear() {
    _loading = false;
    _failed = false;
    _unsupported = false;
    _pending = false;
    _styles = const [];
  }

  bool _still(int generation) => mounted && generation == _generation;

  Future<void> _load(int generation, ExtensionCatalogHost host) async {
    try {
      final styles = await host.extensionCatalogPort.outputStyles();
      if (!_still(generation)) return;
      setState(() {
        _styles = styles;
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
    if (!mounted || !host.sessionReady) return;
    final generation = ++_generation;
    setState(() {
      _clear();
      _loading = true;
    });
    _load(generation, host);
  }

  /// Selecting a non-current row writes its id, follows it locally and then
  /// re-reads. While the write is in flight the whole group is disabled, so a
  /// second tap cannot queue another write.
  Future<void> _select(OutputStyleEntry style) async {
    if (_pending || style.id == _currentId) return;
    final host = widget.host;
    if (!host.sessionReady) return;
    final generation = _generation;
    setState(() => _pending = true);
    try {
      await host.extensionCatalogPort.setActiveStyle(styleId: style.id);
      if (!_still(generation)) return;
      setState(() {
        _styles = [
          for (final item in _styles) _withEnabled(item, item.id == style.id),
        ];
      });
      try {
        final styles = await host.extensionCatalogPort.outputStyles();
        if (!_still(generation)) return;
        setState(() => _styles = styles);
      } catch (_) {
        // The write already succeeded; keep the locally followed selection.
      }
    } catch (_) {
      if (!_still(generation)) return;
      if (!mounted) return;
      _toast(trP(context, 'extensions.toggleFailed', [
        style.name.isEmpty ? style.id : style.name,
      ]));
    } finally {
      if (mounted) setState(() => _pending = false);
    }
  }

  OutputStyleEntry _withEnabled(OutputStyleEntry style, bool enabled) =>
      OutputStyleEntry(
        id: style.id,
        name: style.name,
        description: style.description,
        content: style.content,
        enabled: enabled,
        isBuiltIn: style.isBuiltIn,
      );

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// The first enabled entry is the displayed current item, even if the
  /// desktop ever returns more than one; no corrective write is sent.
  String? get _currentId {
    for (final style in _styles) {
      if (style.enabled) return style.id;
    }
    return null;
  }

  String? get _currentName {
    final current = _currentId;
    if (current == null) return null;
    for (final style in _styles) {
      if (style.id == current) {
        return style.name.isEmpty ? style.id : style.name;
      }
    }
    return current;
  }

  @override
  Widget build(BuildContext context) {
    final unavailable = widget.host.sessionReady
        ? null
        : ZEmptyState(
            icon: ZSymbols.palette,
            title: tr(context, 'extensions.notConnected'),
            hint: tr(context, 'extensions.notConnectedHint'),
          );
    final hasData =
        !_loading && !_failed && !_unsupported && _styles.isNotEmpty;
    final current = _currentName;
    return ZPageFrame(
      appBar: AppBar(title: Text(tr(context, 'extensions.styles'))),
      description: unavailable == null
          ? ExtensionScopeHeader(
              scope: ExtensionScopeKind.global,
              title: tr(context, 'extensions.globalNote'),
              countText: hasData
                  ? current == null
                      ? trP(context, 'extensions.count', ['${_styles.length}'])
                      : trP(context, 'extensions.stylesPageSummary',
                          ['${_styles.length}', current])
                  : null,
              note: tr(context, 'extensions.stylesPageNote'),
            )
          : null,
      child: unavailable ??
          _body(context, hasData: hasData, currentId: _currentId),
    );
  }

  Widget _body(
    BuildContext context, {
    required bool hasData,
    required String? currentId,
  }) {
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        ZSectionLabel(
          text: tr(context, 'extensions.availableStyles'),
          trailing: hasData
              ? Text(trP(context, 'extensions.count', ['${_styles.length}']))
              : null,
        ),
        ZSettingsGroup(
          children: hasData
              ? [
                  for (final style in _styles)
                    _styleRow(context, style, currentId),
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
      ],
    );
  }

  Widget _styleRow(
    BuildContext context,
    OutputStyleEntry style,
    String? currentId,
  ) {
    final current = style.id == currentId;
    final subtitle = style.description.isNotEmpty
        ? style.description
        : tr(context,
            style.isBuiltIn ? 'extensions.builtIn' : 'extensions.custom');
    return ZSettingsRow(
      icon: ZSymbols.palette,
      title: style.name.isEmpty ? style.id : style.name,
      subtitle: subtitle,
      trailing: current
          ? Icon(
              ZSymbols.check,
              size: ZSettingsRow.trailingIconSize,
              color: ZInk.accent(context),
            )
          : null,
      onTap: _pending || current ? null : () => _select(style),
    );
  }
}
