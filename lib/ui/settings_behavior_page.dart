import 'package:flutter/material.dart';

import '../protocol/channel_client.dart';
import '../state/device_session.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/page_frame.dart';
import 'widgets/section_status.dart';
import 'widgets/settings_group.dart';

/// Behavior and tools subpage: ten writable desktop setting keys over the
/// `setting` channel plus one read-only reply-language row. Every key renders
/// unconditionally; `setting.get` answers missing / null / empty-string values
/// with the desktop schema defaults (`dynamicWorkflowMode` has no default, so
/// none of its three options is selected when the value is absent).
class SettingsBehaviorPage extends StatefulWidget {
  final DeviceSession session;

  const SettingsBehaviorPage({super.key, required this.session});

  @override
  State<SettingsBehaviorPage> createState() => _SettingsBehaviorPageState();
}

class _SettingsBehaviorPageState extends State<SettingsBehaviorPage> {
  static const _toolSearchValues = ['auto', 'local', 'off'];
  static const _workflowValues = ['disabled', 'onDemand', 'alwaysOn'];
  static const _interactionValues = ['queue', 'guide'];

  Map<String, dynamic>? _data;
  String? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_onSessionChanged);
    if (widget.session.sessionReady) _load();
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

  /// Single-key `setting.update` patch. The row keeps the old value until the
  /// desktop accepts the patch, so a rejected write visibly rolls back.
  Future<void> _update(String key, Object value) async {
    final patch = <String, dynamic>{key: value};
    try {
      await _call('update', [patch]);
      if (mounted) setState(() => _data = {...?_data, ...patch});
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(trP(context, 'deskSet.saveFailed', ['$e']))),
        );
      }
    }
  }

  String _enumValue(String key, List<String> allowed, String fallback) {
    final raw = _data?[key];
    return raw is String && allowed.contains(raw) ? raw : fallback;
  }

  bool _boolValue(String key, {required bool fallback}) {
    final raw = _data?[key];
    return raw is bool ? raw : fallback;
  }

  String get _toolSearchMode =>
      _enumValue('toolSearchMode', _toolSearchValues, 'off');

  String get _workflowMode =>
      _enumValue('dynamicWorkflowMode', _workflowValues, '');

  String get _interactionMode =>
      _enumValue('zcodeInteractionBehavior', _interactionValues, 'queue');

  void _selectEnum(
    String key,
    List<String> allowed,
    String current,
    String? next,
  ) {
    if (next == null || next == current || !allowed.contains(next)) return;
    _update(key, next);
  }

  Widget _radioOption(
    BuildContext context, {
    required String value,
    required String titleKey,
    required String hintKey,
    required String settingKey,
    required List<String> allowed,
    required String current,
  }) {
    return ZSettingsRadioRow<String>(
      value: value,
      title: tr(context, titleKey),
      footer: Text(tr(context, hintKey)),
      onChanged: (next) =>
          _selectEnum(settingKey, allowed, current, next),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ready = widget.session.sessionReady;
    return ZPageFrame(
      appBar: AppBar(
        title: Text(tr(context, 'deskSet.behavior')),
        actions: [
          IconButton(
            icon: const Icon(ZSymbols.refresh),
            tooltip: tr(context, 'common.refresh'),
            onPressed: ready ? _load : null,
          ),
        ],
      ),
      child: !ready
          ? ZEmptyState(
              icon: ZSymbols.cloud_off,
              title: tr(context, 'deskSet.notConnected'),
              hint: tr(context, 'deskSet.notConnectedHint'),
            )
          : _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? ZEmptyState(
                      icon: ZSymbols.error,
                      title: trP(context, 'deskSet.loadFailed', [_error!]),
                      actionLabel: tr(context, 'common.retry'),
                      onAction: _load,
                    )
                  : ListView(
                      padding: EdgeInsets.zero,
                      children: [
                        _searchGroup(context),
                        _subagentGroup(context),
                        _streamGroup(context),
                        _inputGroup(context),
                      ],
                    ),
    );
  }

  Widget _searchGroup(BuildContext context) {
    return RadioGroup<String>(
      groupValue: _toolSearchMode,
      onChanged: (next) => _selectEnum(
          'toolSearchMode', _toolSearchValues, _toolSearchMode, next),
      child: ZSettingsGroup(
        title: tr(context, 'deskSet.groupSearch'),
        children: [
          ZSettingsRow(
            icon: ZSymbols.manage_search,
            title: tr(context, 'deskSet.toolSearch'),
            subtitle: tr(context, 'deskSet.toolSearchScope'),
          ),
          _radioOption(
            context,
            value: 'auto',
            titleKey: 'deskSet.toolSearchAuto',
            hintKey: 'deskSet.toolSearchAutoHint',
            settingKey: 'toolSearchMode',
            allowed: _toolSearchValues,
            current: _toolSearchMode,
          ),
          _radioOption(
            context,
            value: 'local',
            titleKey: 'deskSet.toolSearchLocal',
            hintKey: 'deskSet.toolSearchLocalHint',
            settingKey: 'toolSearchMode',
            allowed: _toolSearchValues,
            current: _toolSearchMode,
          ),
          _radioOption(
            context,
            value: 'off',
            titleKey: 'deskSet.toolSearchOff',
            hintKey: 'deskSet.toolSearchOffHint',
            settingKey: 'toolSearchMode',
            allowed: _toolSearchValues,
            current: _toolSearchMode,
          ),
          ZSettingsRow(
            icon: ZSymbols.warning_amber,
            iconColor: ZInk.warningTone(context),
            title: tr(context, 'deskSet.toolSearchExperimentalTitle'),
            footer: Text(tr(context, 'deskSet.toolSearchExperimental')),
          ),
          ZSettingsSwitchRow(
            icon: ZSymbols.search,
            title: tr(context, 'deskSet.nativeSearch'),
            footer: Text(tr(context, 'deskSet.nativeSearchHint')),
            value:
                _boolValue('nativeSearchEnhancementsEnabled', fallback: true),
            onChanged: (v) => _update('nativeSearchEnhancementsEnabled', v),
          ),
          ZSettingsSwitchRow(
            icon: ZSymbols.query_stats,
            title: tr(context, 'deskSet.tokenReminder'),
            footer: Text(tr(context, 'deskSet.tokenReminderHint')),
            value: _boolValue('totalTokensReminderEnabled', fallback: false),
            onChanged: (v) => _update('totalTokensReminderEnabled', v),
          ),
        ],
      ),
    );
  }

  Widget _subagentGroup(BuildContext context) {
    return RadioGroup<String>(
      groupValue: _workflowMode.isEmpty ? null : _workflowMode,
      onChanged: (next) => _selectEnum(
          'dynamicWorkflowMode', _workflowValues, _workflowMode, next),
      child: ZSettingsGroup(
        title: tr(context, 'deskSet.groupSubagents'),
        children: [
          ZSettingsSwitchRow(
            icon: ZSymbols.smart_toy,
            title: tr(context, 'deskSet.agentBackground'),
            footer: Text(tr(context, 'deskSet.agentBackgroundHint')),
            value: _boolValue('agentAlwaysBackgroundEnabled', fallback: true),
            onChanged: (v) => _update('agentAlwaysBackgroundEnabled', v),
          ),
          ZSettingsSwitchRow(
            icon: ZSymbols.forum,
            title: tr(context, 'deskSet.askAutoContinue'),
            footer: Text(tr(context, 'deskSet.askAutoContinueHint')),
            value: _boolValue('askUserQuestionAutoResolutionEnabled',
                fallback: true),
            onChanged: (v) =>
                _update('askUserQuestionAutoResolutionEnabled', v),
          ),
          ZSettingsRow(
            icon: ZSymbols.account_tree,
            title: tr(context, 'deskSet.dynamicWorkflow'),
            subtitle: tr(context, 'deskSet.dynamicWorkflowHint'),
          ),
          _radioOption(
            context,
            value: 'disabled',
            titleKey: 'deskSet.dynamicWorkflowOff',
            hintKey: 'deskSet.dynamicWorkflowOffHint',
            settingKey: 'dynamicWorkflowMode',
            allowed: _workflowValues,
            current: _workflowMode,
          ),
          _radioOption(
            context,
            value: 'onDemand',
            titleKey: 'deskSet.dynamicWorkflowOnDemand',
            hintKey: 'deskSet.dynamicWorkflowOnDemandHint',
            settingKey: 'dynamicWorkflowMode',
            allowed: _workflowValues,
            current: _workflowMode,
          ),
          _radioOption(
            context,
            value: 'alwaysOn',
            titleKey: 'deskSet.dynamicWorkflowAlwaysOn',
            hintKey: 'deskSet.dynamicWorkflowAlwaysOnHint',
            settingKey: 'dynamicWorkflowMode',
            allowed: _workflowValues,
            current: _workflowMode,
          ),
        ],
      ),
    );
  }

  Widget _streamGroup(BuildContext context) {
    return ZSettingsGroup(
      title: tr(context, 'deskSet.groupStream'),
      children: [
        ZSettingsSwitchRow(
          icon: ZSymbols.inventory_2,
          title: tr(context, 'deskSet.modelIoRetention'),
          footer: Text(tr(context, 'deskSet.modelIoRetentionHint')),
          value: _boolValue('modelIoFullRetentionEnabled', fallback: false),
          onChanged: (v) => _update('modelIoFullRetentionEnabled', v),
        ),
        ZSettingsSwitchRow(
          icon: ZSymbols.psychology,
          title: tr(context, 'deskSet.showReasoning'),
          footer: Text(tr(context, 'deskSet.showReasoningHint')),
          value: _boolValue('messageStreamShowReasoning', fallback: true),
          onChanged: (v) => _update('messageStreamShowReasoning', v),
        ),
        ZSettingsSwitchRow(
          icon: ZSymbols.checklist,
          title: tr(context, 'deskSet.showTodos'),
          subtitle: tr(context, 'deskSet.showTodosHint'),
          value: _boolValue('messageStreamShowTodos', fallback: false),
          onChanged: (v) => _update('messageStreamShowTodos', v),
        ),
      ],
    );
  }

  Widget _inputGroup(BuildContext context) {
    return RadioGroup<String>(
      groupValue: _interactionMode,
      onChanged: (next) => _selectEnum('zcodeInteractionBehavior',
          _interactionValues, _interactionMode, next),
      child: ZSettingsGroup(
        title: tr(context, 'deskSet.groupInput'),
        children: [
          ZSettingsRow(
            icon: ZSymbols.tune,
            title: tr(context, 'deskSet.interaction'),
            subtitle: tr(context, 'deskSet.interactionHint'),
          ),
          ZSettingsRadioRow<String>(
            value: 'queue',
            title: tr(context, 'deskSet.interactionQueue'),
            footer: Text(tr(context, 'deskSet.interactionQueueHint')),
            onChanged: (next) => _selectEnum('zcodeInteractionBehavior',
                _interactionValues, _interactionMode, next),
          ),
          ZSettingsRadioRow<String>(
            value: 'guide',
            title: tr(context, 'deskSet.interactionGuide'),
            footer: Text(tr(context, 'deskSet.interactionGuideHint')),
            onChanged: (next) => _selectEnum('zcodeInteractionBehavior',
                _interactionValues, _interactionMode, next),
          ),
          ZSettingsRow(
            icon: ZSymbols.format_quote,
            title: tr(context, 'deskSet.replyLanguage'),
            footer: Text(tr(context, 'deskSet.replyLanguageLocalOnly')),
          ),
        ],
      ),
    );
  }
}
