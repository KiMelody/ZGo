import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../notifications/keepalive_controller.dart';
import '../notifications/notification_service.dart';
import '../plan/plan_account.dart';
import '../state/device_store.dart';
import '../state/quota_watch.dart';
import '../update/app_channel.dart';
import '../update/update_service.dart';
import 'about_page.dart';
import 'plan_page.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'usage_stats_page.dart';
import 'widgets/page_frame.dart';
import 'widgets/section_status.dart';
import 'widgets/settings_group.dart';

/// App settings: theme, language, native-list switch, plus links to
/// usage stats and about.
class SettingsPage extends StatefulWidget {
  final DeviceStore store;
  final ThemeController theme;
  final UiSettings ui;
  final KeepAliveController keepalive;

  /// Quota-watch controller (Android only): read for the N7 status hint
  /// under the master switch; null on hosts without the feature.
  final QuotaWatchController? quotaWatch;

  /// Plan-account controller (z.ai billing plane); null = the section is
  /// hidden (hosts / tests that don't wire the feature).
  final PlanController? plan;

  /// Notification service, injected for the permission nudge (B-04). Null on
  /// hosts without notifications — the master switch then just persists.
  final NotificationService? notifications;

  const SettingsPage({
    super.key,
    required this.store,
    required this.theme,
    required this.ui,
    required this.keepalive,
    this.quotaWatch,
    this.plan,
    this.notifications,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _checking = false;

  /// Result of the last [KeepAliveController.isRunning] query, refreshed on
  /// every toggle. Asked even while the switch is off, so the status line
  /// still resolves if the persisted setting loads after this page opens.
  Future<bool>? _keepAliveRunning;

  @override
  void initState() {
    super.initState();
    if (!widget.keepalive.supported) return;
    _keepAliveRunning = widget.keepalive.isRunning();
  }

  /// The switch owns the service lifecycle: the persisted setting is the
  /// source of truth for "should it run", the controller reports "does it".
  /// A service failure flips the persisted switch back to its old value and
  /// says so (B-06) — the setting must never keep claiming a service that
  /// did not start (or stop).
  Future<void> _setKeepAlive(bool value) async {
    final previous = widget.ui.keepAliveEnabled;
    try {
      await widget.ui.setKeepAliveEnabled(value);
      if (value) {
        await widget.keepalive.start(widget.ui.locale);
      } else {
        await widget.keepalive.stop();
      }
    } catch (e) {
      debugPrint('[settings] keepalive: $e');
      try {
        await widget.ui.setKeepAliveEnabled(previous);
      } catch (rollbackError) {
        // The same persisted write failed twice; the in-memory switch was
        // already restored by the call above, so only the disk flag lags.
        debugPrint('[settings] keepalive rollback: $rollbackError');
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(trP(context, 'tasks.opFailed', ['$e']))),
      );
    }
    if (!mounted) return;
    setState(() {
      _keepAliveRunning = widget.keepalive.isRunning();
    });
  }

  /// Master notification switch (B-04): turning it on is the user's consent,
  /// so that is the moment to ask the OS — and the moment a denial is worth
  /// saying out loud. An explicit `false` raises a one-shot prompt with a
  /// 「去设置」 action; `null` (no platform implementation / unsupported
  /// host) stays silent.
  void _setNotifications(bool value) {
    unawaited(widget.ui.setNotificationsEnabled(value));
    final service = widget.notifications;
    if (!value || service == null) return;
    unawaited(service.requestPermission(force: true).then((granted) {
      if (!mounted || granted != false) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr(context, 'notify.permissionDenied')),
          action: SnackBarAction(
            label: tr(context, 'notify.openSettings'),
            onPressed: () => unawaited(service.openAppNotificationSettings()),
          ),
        ),
      );
    }));
  }

  /// Channel-aware update entry: store builds open their store listing;
  /// the github build checks GitHub releases and offers a browser
  /// download (never an in-app APK install).
  Future<void> _checkForUpdates() async {
    if (_checking) return;
    final storeUrl = storeListingUrl;
    if (storeUrl != null) {
      await launchUrl(storeUrl, mode: LaunchMode.externalApplication);
      return;
    }
    if (appChannel == 'appstore') {
      // appStoreId is not configured yet (pre-submission build).
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'update.storePending'))));
      return;
    }
    setState(() => _checking = true);
    try {
      final info = await PackageInfo.fromPlatform();
      final update = await checkForUpdatesFromGithub(info.version);
      if (!mounted) return;
      if (!update.isNewer) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr(context, 'update.latest'))));
        return;
      }
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(
              trP(context, 'update.newVersion', [update.latestVersion])),
          content: (update.body ?? '').trim().isEmpty
              ? Text(tr(context, 'update.availableBody'))
              : SizedBox(
                  width: 420,
                  child: SingleChildScrollView(
                    child: SelectableText(update.body!,
                        style: ZType.sub),
                  ),
                ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c),
                child: Text(tr(context, 'update.later'))),
            FilledButton(
              onPressed: () {
                Navigator.pop(c);
                launchUrl(Uri.parse(update.apkUrl ?? update.releaseUrl),
                    mode: LaunchMode.externalApplication);
              },
              child: Text(tr(context, 'update.download')),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(trP(context, 'update.failed', ['$e']))));
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final ui = widget.ui;
    return AnimatedBuilder(
      // The frame lives inside the builder so the AppBar title follows a
      // live language switch (the provider does not notify on locale).
      animation: Listenable.merge([theme, ui, widget.quotaWatch, widget.plan]),
      builder: (context, _) => ZPageFrame(
        appBar: AppBar(title: Text(tr(context, 'settings.title'))),
        child: ListView(
          // All page insets come from the frame; groups own only their
          // label rhythm (design 2.2 / 2.7).
          padding: EdgeInsets.zero,
          children: [
            ZSettingsGroup(
              title: tr(context, 'settings.appearance'),
              children: [
                ZSettingsControlRow(
                  icon: ZSymbols.brightness_2,
                  title: tr(context, 'settings.theme'),
                  wrapWidth: 360,
                  control: SegmentedButton<ThemeMode>(
                    segments: [
                      ButtonSegment(
                        value: ThemeMode.dark,
                        label: Text(tr(context, 'settings.theme.dark')),
                      ),
                      ButtonSegment(
                        value: ThemeMode.light,
                        label: Text(tr(context, 'settings.theme.light')),
                      ),
                      ButtonSegment(
                        value: ThemeMode.system,
                        label: Text(tr(context, 'settings.theme.system')),
                      ),
                    ],
                    selected: {theme.mode},
                    onSelectionChanged: (s) {
                      HapticFeedback.selectionClick();
                      theme.setMode(s.first);
                    },
                    showSelectedIcon: false,
                  ),
                ),
                // Dark-only switch: in light mode the control is disabled
                // (the hint copy states the scope) but the persisted value
                // is kept so toggling back to dark restores it.
                ZSettingsSwitchRow(
                  icon: ZSymbols.dark_mode,
                  title: tr(context, 'settings.theme.oled'),
                  subtitle: tr(context, 'settings.theme.oledHint'),
                  value: theme.oledBlack,
                  onChanged: theme.mode == ThemeMode.light
                      ? null
                      : (v) {
                          HapticFeedback.selectionClick();
                          theme.setOledBlack(v);
                        },
                ),
              ],
            ),
            ZSettingsGroup(
              title: tr(context, 'settings.general'),
              children: [
                ZSettingsControlRow(
                  icon: ZSymbols.swap_horiz,
                  title: tr(context, 'settings.language'),
                  control: SegmentedButton<String>(
                    segments: [
                      ButtonSegment(
                        value: 'zh-CN',
                        label: Text(tr(context, 'settings.language.zh')),
                      ),
                      ButtonSegment(
                        value: 'en-US',
                        label: Text(tr(context, 'settings.language.en')),
                      ),
                    ],
                    selected: {ui.locale},
                    onSelectionChanged: (s) {
                      HapticFeedback.selectionClick();
                      ui.setLocale(s.first);
                    },
                    showSelectedIcon: false,
                  ),
                ),
                ZSettingsSwitchRow(
                  icon: ZSymbols.list_alt,
                  title: tr(context, 'settings.nativeList'),
                  subtitle: tr(context, 'settings.nativeListHint'),
                  value: ui.nativeListEnabled,
                  onChanged: (v) => ui.setNativeListEnabled(v),
                ),
                ZSettingsSwitchRow(
                  icon: ZSymbols.account_tree,
                  title: tr(context, 'settings.gitPanel'),
                  subtitle: tr(context, 'settings.gitPanelHint'),
                  value: ui.gitToolsPanelEnabled,
                  onChanged: (v) => ui.setGitToolsPanelEnabled(v),
                ),
              ],
            ),
            ZSettingsGroup(
              title: tr(context, 'settings.notifications'),
              children: [
                ZSettingsSwitchRow(
                  icon: ZSymbols.notifications,
                  title: tr(context, 'settings.notifications'),
                  subtitle: tr(context, 'settings.notificationsHint'),
                  value: ui.notificationsEnabled,
                  onChanged: _setNotifications,
                ),
                if (ui.notificationsEnabled) ...[
                  // Child rows keep the icon slot empty so their titles stay
                  // on the parent's axis; hierarchy comes from the dense
                  // geometry (design 4.1).
                  ZSettingsSwitchRow(
                    dense: true,
                    title: tr(context, 'settings.notify.tasks'),
                    value: ui.notifyTasksEnabled,
                    onChanged: (v) => ui.setNotifyTasksEnabled(v),
                  ),
                  ZSettingsSwitchRow(
                    dense: true,
                    title: tr(context, 'settings.notify.offPeak'),
                    value: ui.notifyOffPeakEnabled,
                    onChanged: (v) => ui.setNotifyOffPeakEnabled(v),
                  ),
                  ZSettingsSwitchRow(
                    dense: true,
                    title: tr(context, 'settings.notify.auto'),
                    value: ui.notifyAutoEnabled,
                    onChanged: (v) => ui.setNotifyAutoEnabled(v),
                  ),
                  // Android-only foreground service (see KeepAliveService.kt):
                  // iOS/ohos hosts have no equivalent, so the row is hidden.
                  if (widget.keepalive.supported)
                    ZSettingsSwitchRow(
                      dense: true,
                      title: tr(context, 'settings.keepAlive'),
                      subtitle: tr(context, 'settings.keepAliveHint'),
                      footer: ui.keepAliveEnabled
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _keepAliveStatus(context),
                                const SizedBox(height: ZListRow.gap),
                                Text(
                                  tr(context, 'settings.keepAlive.oemHint'),
                                ),
                              ],
                            )
                          : null,
                      value: ui.keepAliveEnabled,
                      onChanged: _setKeepAlive,
                    ),
                ],
              ],
            ),
            // Quota watch (Android-only persistent monitoring notice, PRD
            // 09-19): the whole section rides the keep-alive support probe.
            if (widget.keepalive.supported)
              ZSettingsGroup(
                title: tr(context, 'settings.quotaWatch.section'),
                children: [
                  ZSettingsSwitchRow(
                    icon: ZSymbols.monitor_heart,
                    title: tr(context, 'settings.quotaWatch'),
                    subtitle: tr(context, 'settings.quotaWatchHint'),
                    footer: ui.quotaWatchEnabled &&
                            widget.quotaWatch?.snapshot.phase ==
                                QuotaWatchPhase.noPlan
                        ? Text(tr(context, 'settings.quotaWatch.noPlan'))
                        : null,
                    value: ui.quotaWatchEnabled,
                    onChanged: (v) => ui.setQuotaWatchEnabled(v),
                  ),
                  if (ui.quotaWatchEnabled) ...[
                    // Direct resets ride the foreground service (R3); without
                    // it the notice only updates while the app is foregrounded.
                    if (!ui.keepAliveEnabled)
                      ZSettingsRow(
                        dense: true,
                        title: tr(
                          context,
                          'settings.quotaWatch.keepAliveGuide',
                        ),
                        onTap: () => _setKeepAlive(true),
                      ),
                    ZSettingsControlRow(
                      dense: true,
                      title: tr(context, 'settings.quotaWatch.threshold'),
                      subtitle: trP(
                        context,
                        'settings.quotaWatch.thresholdHint',
                        ['${ui.quotaWatchThreshold}'],
                      ),
                      control: SizedBox(
                        width: ZSettingsControlRow.sliderWidth,
                        child: Slider(
                          value: ui.quotaWatchThreshold.toDouble(),
                          min: 5,
                          max: 50,
                          divisions: 9,
                          label: '${ui.quotaWatchThreshold}%',
                          onChanged: (v) {
                            HapticFeedback.selectionClick();
                            ui.setQuotaWatchThreshold(v.round());
                          },
                        ),
                      ),
                    ),
                    ZSettingsControlRow(
                      dense: true,
                      title: tr(context, 'settings.quotaWatch.interval'),
                      wrapWidth: 360,
                      control: SegmentedButton<int>(
                        segments: [
                          for (final minutes in const [1, 5, 15])
                            ButtonSegment(
                              value: minutes,
                              label: Text(
                                  trP(context, 'op.minutes', ['$minutes'])),
                            ),
                        ],
                        selected: {ui.quotaWatchIntervalMinutes},
                        onSelectionChanged: (s) {
                          HapticFeedback.selectionClick();
                          ui.setQuotaWatchIntervalMinutes(s.first);
                        },
                        showSelectedIcon: false,
                      ),
                    ),
                    ZSettingsSwitchRow(
                      dense: true,
                      title:
                          tr(context, 'settings.quotaWatch.expiryReminder'),
                      subtitle: tr(
                        context,
                        'settings.quotaWatch.expiryReminderHint',
                      ),
                      value: ui.quotaWatchExpiryReminderEnabled,
                      onChanged: (v) =>
                          ui.setQuotaWatchExpiryReminderEnabled(v),
                    ),
                    // Per-type N4 leads (2026-09-20): meaningless while the
                    // reminder is off, so they ride its switch.
                    if (ui.quotaWatchExpiryReminderEnabled) ...[
                      ZSettingsControlRow(
                        dense: true,
                        title: tr(context, 'settings.quotaWatch.expiryLead5h'),
                        control: SizedBox(
                          width: ZSettingsControlRow.sliderWidth,
                          child: Slider(
                            value: ui
                                .quotaWatchExpiryLeadFiveHourMinutes
                                .toDouble(),
                            min: 5,
                            max: 60,
                            divisions: 11,
                            label: trP(context, 'op.minutes', [
                              '${ui.quotaWatchExpiryLeadFiveHourMinutes}'
                            ]),
                            onChanged: (v) {
                              HapticFeedback.selectionClick();
                              ui.setQuotaWatchExpiryLeadFiveHourMinutes(
                                  v.round());
                            },
                          ),
                        ),
                      ),
                      ZSettingsControlRow(
                        dense: true,
                        title:
                            tr(context, 'settings.quotaWatch.expiryLeadWeek'),
                        control: SizedBox(
                          width: ZSettingsControlRow.sliderWidth,
                          child: Slider(
                            value:
                                ui.quotaWatchExpiryLeadWeeklyHours.toDouble(),
                            min: 5,
                            max: 10,
                            divisions: 5,
                            label: trP(context, 'op.hours',
                                ['${ui.quotaWatchExpiryLeadWeeklyHours}']),
                            onChanged: (v) {
                              HapticFeedback.selectionClick();
                              ui.setQuotaWatchExpiryLeadWeeklyHours(v.round());
                            },
                          ),
                        ),
                      ),
                    ],
                  ],
                ],
              ),
            ZSettingsGroup(
              title: tr(context, 'settings.more'),
              children: [
                if (widget.plan != null)
                  ZSettingsRow(
                    icon: ZSymbols.card_membership,
                    title: tr(context, 'plan.section'),
                    subtitle: _planSubtitle(context),
                    trailing: ZSettingsRow.tailIcon(
                      context,
                      ZSymbols.chevron_right,
                    ),
                    onTap: () => Navigator.of(context).push(zRoute(
                      (_) => PlanPage(controller: widget.plan!),
                    )),
                  ),
                ZSettingsRow(
                  icon: ZSymbols.bar_chart,
                  title: tr(context, 'settings.usageStats'),
                  subtitle: tr(context, 'settings.usageStatsHint'),
                  trailing: ZSettingsRow.tailIcon(
                    context,
                    ZSymbols.chevron_right,
                  ),
                  onTap: () => Navigator.of(context).push(zRoute(
                    (_) => UsageStatsPage(store: widget.store, ui: widget.ui),
                  )),
                ),
                ZSettingsRow(
                  icon: ZSymbols.system_update,
                  title: tr(context, 'settings.checkUpdate'),
                  trailing: _checking
                      ? const SizedBox(
                          width: ZSectionStatus.indicatorSize,
                          height: ZSectionStatus.indicatorSize,
                          child: CircularProgressIndicator(
                            strokeWidth: ZSectionStatus.indicatorStrokeWidth,
                          ),
                        )
                      : ZSettingsRow.tailIcon(
                          context,
                          ZSymbols.chevron_right,
                        ),
                  onTap: _checkForUpdates,
                ),
                ZSettingsRow(
                  icon: ZSymbols.info,
                  title: tr(context, 'settings.about'),
                  trailing: ZSettingsRow.tailIcon(
                    context,
                    ZSymbols.chevron_right,
                  ),
                  onTap: () => Navigator.of(context).push(zRoute(
                    (_) => AboutPage(),
                  )),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Entry-row subtitle: signed-out = guide copy; signed-in = the account
  /// label plus the first bucket's remaining percentage (no data yet →
  /// the label alone).
  String _planSubtitle(BuildContext context) {
    final plan = widget.plan!;
    if (!plan.signedIn) return tr(context, 'plan.entry.hint');
    final label = plan.accountLabel ?? tr(context, 'plan.account');
    final buckets = plan.snapshot.buckets;
    final first = buckets.isEmpty ? null : buckets.first;
    final total = first?.total ?? 0;
    if (first == null || first.remaining == null || total <= 0) return label;
    final pct = ((first.remaining! / total) * 100).round();
    return trP(context, 'plan.entry.summary', [label, '$pct']);
  }

  /// Status line under the keep-alive switch: the service reports its own
  /// state, so a stale switch value never lies about a running service.
  Widget _keepAliveStatus(BuildContext context) => FutureBuilder<bool>(
        future: _keepAliveRunning,
        builder: (context, snap) => Text(
          tr(
            context,
            snap.data == true
                ? 'settings.keepAlive.running'
                : 'settings.keepAlive.stopped',
          ),
          style: snap.data == true
              ? ZType.caption.copyWith(color: ZInk.successTone(context))
              : null,
        ),
      );
}
