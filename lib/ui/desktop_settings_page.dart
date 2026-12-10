import 'package:flutter/material.dart';

import '../protocol/channel_client.dart';
import '../state/device_session.dart';
import 'settings_behavior_page.dart';
import 'settings_personalization_page.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/page_frame.dart';
import 'widgets/section_status.dart';
import 'widgets/settings_group.dart';

/// Desktop settings hub (decision Q4=A). Two navigation rows open the
/// behavior-and-tools and personalization subpages; the auto-archive keys
/// (taskAutoArchiveEnabled / taskAutoArchiveOlderThanDays) stay on this page.
/// The interaction-behavior and reasoning switches moved into the subpage.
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
    widget.session.addListener(_onSessionChanged);
    _loading = widget.session.sessionReady;
    if (_loading) _load();
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSessionChanged);
    super.dispose();
  }

  /// Reconnect auto-load: a page opened while disconnected fetches once the
  /// link comes back. A successful load (`_data != null`) is never repeated.
  void _onSessionChanged() {
    if (!mounted) return;
    if (widget.session.sessionReady && _data == null && !_loading) {
      _load();
    } else {
      setState(() {});
    }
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
      child: !widget.session.sessionReady
          ? ZEmptyState(
              icon: ZSymbols.cloud_off,
              title: tr(context, 'deskSet.notConnected'),
              hint: tr(context, 'deskSet.notConnectedHint'),
            )
          : _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? ZEmptyState(
                      icon: ZSymbols.cloud_off,
                      title: trP(context, 'deskSet.loadFailed', [_error!]),
                      actionLabel: tr(context, 'common.retry'),
                      onAction: _load,
                    )
                  : ListView(
                      padding: EdgeInsets.zero,
                      children: [
                        _hubGroup(context),
                        _autoArchiveCard(context),
                      ],
                    ),
    );
  }

  /// Navigation hub: the two subpages own their own reads and writes.
  Widget _hubGroup(BuildContext context) {
    return ZSettingsGroup(
      title: tr(context, 'deskSet.title'),
      children: [
        ZSettingsRow(
          icon: ZSymbols.tune,
          title: tr(context, 'deskSet.behavior'),
          subtitle: tr(context, 'deskSet.behaviorSubtitle'),
          trailing: ZSettingsRow.tailIcon(context, ZSymbols.chevron_right),
          onTap: _openBehavior,
        ),
        ZSettingsRow(
          icon: ZSymbols.person,
          title: tr(context, 'deskSet.personalization'),
          subtitle: tr(context, 'deskSet.personalizationSubtitle'),
          trailing: ZSettingsRow.tailIcon(context, ZSymbols.chevron_right),
          onTap: _openPersonalization,
        ),
      ],
    );
  }

  void _openBehavior() {
    Navigator.of(context).push(
      zRoute((_) => SettingsBehaviorPage(session: widget.session)),
    );
  }

  void _openPersonalization() {
    Navigator.of(context).push(
      zRoute((_) => SettingsPersonalizationPage(session: widget.session)),
    );
  }

  Widget _autoArchiveCard(BuildContext context) {
    final enabled = _data?['taskAutoArchiveEnabled'] == true;
    final days = (_data?['taskAutoArchiveOlderThanDays'] as num?)?.toInt() ?? 7;
    return ZSettingsGroup(
      title: tr(context, 'tasks.title'),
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
}
