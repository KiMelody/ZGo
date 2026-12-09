import 'package:flutter/material.dart';

import '../protocol/channel_client.dart';
import '../state/device_session.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/page_frame.dart';
import 'widgets/settings_group.dart';

/// Desktop settings reachable over the remote bridge
/// (setting channel `get` / `update`). Only keys confirmed in the web
/// client source are rendered — mobile-meaningful subset:
/// 交互行为 (zcodeInteractionBehavior)、任务自动归档
/// (taskAutoArchiveEnabled / taskAutoArchiveOlderThanDays) and
/// 显示思考过程 (messageStreamShowReasoning, desktop schema default true).
class DesktopSettingsPage extends StatefulWidget {
  final DeviceSession session;
  const DesktopSettingsPage({super.key, required this.session});

  @override
  State<DesktopSettingsPage> createState() => _DesktopSettingsPageState();
}

class _DesktopSettingsPageState extends State<DesktopSettingsPage> {
  Map<String, dynamic>? _data;
  String? _error;
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<dynamic> _call(String method, [List<Object?> args = const []]) =>
      widget.session.callChannel(Channels.setting, method, args);

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await _call('get');
      if (mounted) {
        setState(() {
          _data = res is Map ? res.cast<String, dynamic>() : {};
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

  Future<void> _update(Map<String, dynamic> patch) async {
    setState(() => _saving = true);
    try {
      await _call('update', [patch]);
      if (mounted) {
        setState(() {
          _data = {...?_data, ...patch};
          _saving = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(trP(context, 'deskSet.saveFailed', ['$e']))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ZPageFrame(
      appBar: AppBar(
        title: Text(tr(context, 'deskSet.title')),
        actions: [
          if (_saving)
            const Padding(
              padding: EdgeInsets.all(14),
              child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else
            IconButton(
                icon: const Icon(ZSymbols.refresh),
                tooltip: tr(context, 'common.refresh'),
                onPressed: _load),
        ],
      ),
      child: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(ZSpacing.emptyState),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(ZSymbols.cloud_off,
                            size: 44, color: ZInk.ghost(context)),
                        const SizedBox(height: 16),
                        Text(
                            trP(context, 'deskSet.loadFailed', [_error!]),
                            textAlign: TextAlign.center,
                            style: ZType.body
                                .copyWith(color: ZInk.faint(context))),
                        const SizedBox(height: 20),
                        FilledButton(
                          onPressed: _load,
                          child: Text(tr(context, 'common.retry')),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView(
                  padding: EdgeInsets.zero,
                  children: [
                    _interactionCard(context),
                    const SizedBox(height: ZSpacing.cardGap),
                    _autoArchiveCard(context),
                    const SizedBox(height: ZSpacing.cardGap),
                    _showReasoningCard(context),
                  ],
                ),
    );
  }

  /// zcodeInteractionBehavior: queue | guide (⌘/Ctrl+Enter semantics on
  /// web; here the follow-up default when a turn is running).
  Widget _interactionCard(BuildContext context) {
    final value = '${_data?['zcodeInteractionBehavior'] ?? 'queue'}';
    final current = value == 'guide' ? 'guide' : 'queue';
    void select(String? sel) {
      if (sel != null && sel != current) {
        _update({'zcodeInteractionBehavior': sel});
      }
    }

    return RadioGroup<String>(
      groupValue: current,
      onChanged: select,
      child: ZSettingsGroup(
        title: tr(context, 'deskSet.interaction'),
        children: [
          for (final (v, label, hint) in [
            (
              'queue',
              tr(context, 'deskSet.interactionQueue'),
              tr(context, 'deskSet.interactionQueueHint'),
            ),
            (
              'guide',
              tr(context, 'deskSet.interactionGuide'),
              tr(context, 'deskSet.interactionGuideHint'),
            ),
          ])
            ZSettingsRadioRow<String>(
              value: v,
              title: label,
              subtitle: hint,
              onChanged: (sel) => select(sel),
            ),
        ],
      ),
    );
  }

  Widget _autoArchiveCard(BuildContext context) {
    final enabled = _data?['taskAutoArchiveEnabled'] == true;
    final days = (_data?['taskAutoArchiveOlderThanDays'] as num?)?.toInt() ?? 7;
    return ZSettingsGroup(
      children: [
        ZSettingsSwitchRow(
          title: tr(context, 'deskSet.autoArchive'),
          subtitle: tr(context, 'deskSet.autoArchiveHint'),
          value: enabled,
          onChanged: (v) => _update({'taskAutoArchiveEnabled': v}),
        ),
        if (enabled)
          ZSettingsControlRow(
            title: tr(context, 'deskSet.autoArchiveRetention'),
            // Four chips are ~321dp wide at 1.0x en-US; inside the inline
            // Row the Wrap gets unbounded width and never compresses, so
            // medium widths would overflow and squeeze the title to zero.
            // Always wrap instead.
            wrapWidth: double.infinity,
            control: Wrap(
              spacing: 8,
              children: [
                for (final d in const [3, 7, 14, 30])
                  ChoiceChip(
                    label: Text(
                      trP(context, 'deskSet.autoArchiveDays', ['$d']),
                      style: ZType.caption,
                    ),
                    selected: days == d,
                    onSelected: (_) =>
                        _update({'taskAutoArchiveOlderThanDays': d}),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  /// messageStreamShowReasoning: desktop schema `boolean().default(true)`,
  /// so a missing key renders as on. The sibling migration marker
  /// (`messageStreamShowReasoningMigrationInitialized`) is desktop-owned and
  /// never written from here.
  Widget _showReasoningCard(BuildContext context) {
    final showReasoning = _data?['messageStreamShowReasoning'] != false;
    return ZSettingsGroup(
      children: [
        ZSettingsSwitchRow(
          title: tr(context, 'deskSet.showReasoning'),
          subtitle: tr(context, 'deskSet.showReasoningHint'),
          value: showReasoning,
          onChanged: (v) => _update({'messageStreamShowReasoning': v}),
        ),
      ],
    );
  }
}
