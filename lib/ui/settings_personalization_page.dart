import 'dart:convert';

import 'package:flutter/material.dart';

import '../protocol/channel_client.dart';
import '../protocol/method_probe.dart';
import '../state/device_session.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/page_frame.dart';
import 'widgets/section_status.dart';
import 'widgets/settings_group.dart';

/// Personalization subpage (decision Q1=B): view and edit the desktop user
/// instructions over `setting.getUserInstructions` /
/// `setting.saveUserInstructions`. The first read doubles as the capability
/// probe: a missing-method rejection degrades to the local-only notice, any
/// other failure gets the load-failed / retry state. A missing save method is
/// treated as an ordinary save failure (no extra probe).
class SettingsPersonalizationPage extends StatefulWidget {
  final DeviceSession session;

  const SettingsPersonalizationPage({super.key, required this.session});

  @override
  State<SettingsPersonalizationPage> createState() =>
      _SettingsPersonalizationPageState();
}

class _SettingsPersonalizationPageState
    extends State<SettingsPersonalizationPage> {
  /// Desktop-side cap (`saveUserInstructions` rejects above 102400 bytes).
  static const int maxBytes = 102400;

  final TextEditingController _controller = TextEditingController();
  String _baseline = '';
  String? _error;
  bool _loading = false;
  bool _loaded = false;
  bool _missingMethod = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onDraftChanged);
    widget.session.addListener(_onSessionChanged);
    if (widget.session.sessionReady) _load();
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSessionChanged);
    _controller.removeListener(_onDraftChanged);
    _controller.dispose();
    super.dispose();
  }

  /// Reconnect auto-load: only before the first successful read/probe, so a
  /// late session notification can never overwrite the current draft.
  void _onSessionChanged() {
    if (!mounted) return;
    if (widget.session.sessionReady && !_loaded && !_loading) {
      _load();
    } else {
      setState(() {});
    }
  }

  void _onDraftChanged() {
    if (mounted) setState(() {});
  }

  Future<dynamic> _call(String method, [List<Object?> args = const []]) =>
      widget.session.callChannel(Channels.setting, method, args);

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
      _missingMethod = false;
    });
    try {
      final res = await _call('getUserInstructions');
      if (!mounted) return;
      final content = res is Map
          ? '${res['content'] ?? ''}'
          : (res is String ? res : '');
      setState(() {
        _baseline = content;
        _controller.text = content;
        _loaded = true;
        _loading = false;
      });
    } on ChannelRpcError catch (e) {
      if (!mounted) return;
      if (MethodProbe.missingMethod(e.message)) {
        setState(() {
          _missingMethod = true;
          _loaded = true;
          _loading = false;
        });
      } else {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    }
  }

  int get _bytes => utf8.encode(_controller.text).length;

  bool get _overLimit => _bytes > maxBytes;

  bool get _dirty => _controller.text != _baseline;

  String _kb(int bytes) => (bytes / 1024).toStringAsFixed(1);

  Future<void> _save() async {
    if (_saving || _overLimit || !_dirty) return;
    setState(() => _saving = true);
    final text = _controller.text;
    try {
      await _call('saveUserInstructions', [text]);
      if (!mounted) return;
      setState(() {
        _baseline = text;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr(context, 'deskSet.personalizationSaved'))),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(tr(context, 'deskSet.personalizationSaveFailed'))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = widget.session.sessionReady;
    return ZPageFrame(
      appBar: AppBar(title: Text(tr(context, 'deskSet.personalization'))),
      child: !ready
          ? ZEmptyState(
              icon: ZSymbols.cloud_off,
              title: tr(context, 'deskSet.notConnected'),
              hint: tr(context, 'deskSet.notConnectedHint'),
            )
          : _loading
              ? const Center(child: CircularProgressIndicator())
              : _missingMethod
                  ? _localOnly(context)
                  : _error != null
                      ? ZEmptyState(
                          icon: ZSymbols.error,
                          title:
                              tr(context, 'deskSet.personalizationLoadFailed'),
                          actionLabel: tr(context, 'common.retry'),
                          onAction: _load,
                        )
                      : _editor(context),
    );
  }

  Widget _localOnly(BuildContext context) {
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        ZSettingsCard(
          child: Text(
            tr(context, 'deskSet.personalizationLocalOnly'),
            style: ZType.body.copyWith(color: ZInk.muted(context)),
          ),
        ),
      ],
    );
  }

  Widget _editor(BuildContext context) {
    final bytes = _bytes;
    final over = _overLimit;
    final dirty = _dirty;
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        Text(
          tr(context, 'deskSet.personalizationHint'),
          style: ZType.sub.copyWith(color: ZInk.muted(context)),
        ),
        const SizedBox(height: ZSpacing.cardGap),
        ZSettingsCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _controller,
                minLines: 10,
                maxLines: null,
                keyboardType: TextInputType.multiline,
                textAlignVertical: TextAlignVertical.top,
                decoration: InputDecoration(
                  hintText: tr(context, 'deskSet.personalizationPlaceholder'),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(ZRadius.field),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 2,
                      children: [
                        Text(
                          trP(context, 'deskSet.personalizationSize',
                              [_kb(bytes)]),
                          style: ZType.caption.copyWith(
                            color: over
                                ? ZInk.warningTone(context)
                                : ZInk.faint(context),
                          ),
                        ),
                        if (dirty)
                          Text(
                            tr(context, 'deskSet.personalizationUnsaved'),
                            style: ZType.caption.copyWith(
                              color: ZInk.warningTone(context),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: dirty && !over && !_saving ? _save : null,
                    child: Text(tr(context, 'deskSet.personalizationSave')),
                  ),
                ],
              ),
              if (over) ...[
                const SizedBox(height: 4),
                Text(
                  tr(context, 'deskSet.personalizationOverLimit'),
                  style: ZType.caption
                      .copyWith(color: ZInk.warningTone(context)),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
