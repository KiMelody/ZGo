import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../protocol/conversation.dart';
import '../protocol/off_peak.dart';
import '../state/device_session.dart';
import '../state/device_store.dart';
import 'chat/chat_page.dart';
import 'model_option_field.dart';
import 'remote_page.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/device_bar.dart';
import 'widgets/device_name.dart';
import 'widgets/device_status.dart';
import 'widgets/page_frame.dart';
import 'widgets/section_status.dart';

/// Off-peak tasks (闲时任务) of one device: free queued runs executed in
/// compute-rich windows (Coding Plan only, monthly quota). Results open
/// the native chat page; the WebView stays as fallback.
class OffPeakPage extends StatefulWidget {
  final DeviceStore store;
  final DeviceSessionHub hub;
  final Device device;

  /// Test seam: overrides the hub-resolved device session.
  final OffPeakHost? hostOverride;
  const OffPeakPage({
    super.key,
    required this.store,
    required this.hub,
    required this.device,
    this.hostOverride,
  });

  @override
  State<OffPeakPage> createState() => _OffPeakPageState();
}

class _OffPeakPageState extends State<OffPeakPage>
    with SingleTickerProviderStateMixin {
  OffPeakHost? get _session =>
      widget.hostOverride ?? widget.hub.sessionOf(widget.device.id);

  List<OffPeakTask> _tasks = const [];
  OffPeakStatus? _status;
  bool _loading = true;
  String? _error;
  bool _busy = false;

  /// WebView handover in flight (B-01): the native link is being suspended
  /// for the remote page, so the result button shows its progress.
  bool _handoverBusy = false;
  Timer? _refresh;
  late final TabController _tabs =
      TabController(length: 2, vsync: this, initialIndex: 0);
  bool _bannerDismissed = false;

  @override
  void initState() {
    super.initState();
    _load();
    // Queue position (排队位置) moves server-side; poll while visible.
    _refresh = Timer.periodic(const Duration(seconds: 30), (_) => _load());
  }

  @override
  void dispose() {
    _refresh?.cancel();
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final session = _session;
    if (session == null || session.status != DeviceStatus.connected) {
      if (mounted) {
        setState(() {
          _loading = session != null &&
              session.status == DeviceStatus.connecting;
          _error = null;
        });
      }
      return;
    }
    try {
      final tasks = await session.offPeak.list();
      final status = await session.offPeak.status();
      if (!mounted) return;
      setState(() {
        _tasks = tasks;
        _status = status;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _runOp(Future<void> Function() op) async {
    if (_busy) return;
    _busy = true;
    try {
      await op();
    } on OffPeakError catch (e) {
      if (mounted) _toast(_offPeakErrorText(context, e));
    } catch (e) {
      if (mounted) _toast(trP(context, 'op.err.other', ['$e']));
    } finally {
      _busy = false;
    }
  }

  void _toast(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// Error copy for the three known error states.
  String _offPeakErrorText(BuildContext context, OffPeakError e) =>
      switch (e.kind) {
        OffPeakError.codingPlanOnly => tr(context, 'op.err.codingPlanOnly'),
        OffPeakError.quota => tr(context, 'op.err.quota'),
        OffPeakError.unavailable => tr(context, 'op.err.unavailable'),
        _ => trP(context, 'op.err.other', [e.message]),
      };

  /// Desktop availability payload's `allowedModels` (plain names).
  List<String> get _allowedModels {
    final allowed = _status?.raw['allowedModels'];
    return allowed is List
        ? [for (final v in allowed) if (v is String) v]
        : const <String>[];
  }

  /// Desktop availability payload's `allowedModelConfigs` raw list, each
  /// entry carrying `{model?, reasoning: {levels[], defaultLevel?}}`.
  List<Map<String, dynamic>> get _allowedModelConfigs {
    final configs = _status?.raw['allowedModelConfigs'];
    return configs is List
        ? [for (final c in configs) if (c is Map) c.cast<String, dynamic>()]
        : const <Map<String, dynamic>>[];
  }

  Future<void> _showAddSheet() async {
    await _showSheet();
  }

  Future<void> _showSheet({OffPeakTask? editing}) async {
    final session = _session;
    if (session == null || session.status != DeviceStatus.connected) {
      _toast(tr(context, 'op.unavailable.title'));
      return;
    }
    // Model options come from the availability payload's
    // allowedModels (prepareWorkspace stays the fallback); thought options
    // come from allowedModelConfigs[].reasoning.
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (c) => OffPeakSheet(
        session: session,
        editing: editing,
        loadOptions: session.prepareWorkspace,
        allowedModels: _allowedModels.isEmpty ? null : _allowedModels,
        allowedModelConfigs: _allowedModelConfigs,
      ),
    );
    await _load();
  }

  /// Result tap: native chat page deep-linked to the produced session (the
  /// protocol link stays live); WebView fallback when no link exists.
  ///
  /// B-01: the WebView leg suspends the native link first. That wait is
  /// visible through [_handoverBusy] (the result button spins, taps are
  /// swallowed) and a failed suspend only toasts — the push is skipped so a
  /// WebView that cannot pair is never opened.
  Future<void> _openResult(OffPeakTask task) async {
    final sessionId = task.sessionId ?? task.conversationId;
    if (sessionId == null) return;
    await widget.store.touch(widget.device.id);
    final deviceSession = widget.hub.sessionOf(widget.device.id);
    if (!mounted) return;
    if (deviceSession != null) {
      await Navigator.of(context).push(zRoute(
        (_) => ChatPage(
          host: deviceSession,
          sessionId: sessionId,
          title: task.title.isEmpty
              ? tr(context, 'op.viewResult')
              : task.title,
          offPeakHost: deviceSession,
          // Already stacked on the off-peak page: the card's action pops
          // back to it (design D2).
          onOpenOffPeak: () => Navigator.of(context).maybePop(),
        ),
      ));
      return;
    }
    if (_handoverBusy) return;
    var ready = false;
    setState(() => _handoverBusy = true);
    try {
      await widget.hub.suspend(widget.device.id);
      ready = true;
    } catch (_) {
      if (mounted) _toast(tr(context, 'remote.handoverFailed'));
    } finally {
      if (mounted) setState(() => _handoverBusy = false);
    }
    if (!ready || !mounted) return;
    await Navigator.of(context).push(zRoute(
      (_) => RemotePage(
        device: widget.device,
        targetSessionId: sessionId,
        targetTitle: task.title.isEmpty ? null : task.title,
      ),
    ));
    widget.hub.scheduleResume(widget.device);
  }

  @override
  Widget build(BuildContext context) {
    // The frame itself reacts to the hub and the tabs: the read-only device
    // bar's status line and the add FAB must track connection/tab changes,
    // not only the content subtree.
    return AnimatedBuilder(
      animation: Listenable.merge([widget.hub, _tabs]),
      builder: (context, _) {
        final session = _session;
        // A host override that is not the real session carries no connection
        // stage or running count, so the bar shows the name alone instead of
        // a guessed status line.
        final meta = session is DeviceSession
            ? deviceStatusMeta(context, session)
            : null;
        return ZPageFrame(
          appBar: AppBar(
            title: Text(tr(context, 'op.title')),
            actions: [
              IconButton(
                tooltip: tr(context, 'tasks.retry'),
                icon: const Icon(ZSymbols.refresh),
                onPressed: _load,
              ),
            ],
          ),
          description: Text(tr(context, 'op.subtitle'),
              style: ZType.caption.copyWith(color: ZInk.faint(context))),
          deviceBar: ZDeviceBar(
            devices: [
              ZDeviceChoice(
                id: widget.device.id,
                label: deviceDisplayName(context, widget.device.label),
                statusLabel: meta?.$1,
                statusTone: meta?.$2,
              ),
            ],
            selectedId: widget.device.id,
            // null = read-only bar: this page is tied to one device.
            onChanged: null,
            emptyLabel: tr(context, 'sched.noDevices'),
          ),
          // Two-pane layout: 设置 / 历史, now below the device context
          // (description → deviceBar → TabBar → content) and outside the
          // AppBar.
          header: TabBar(
            controller: _tabs,
            onTap: (_) => HapticFeedback.selectionClick(),
            tabs: [
              Tab(text: tr(context, 'op.tab.settings')),
              Tab(text: tr(context, 'op.tab.history')),
            ],
          ),
          floatingActionButton: _tabs.index == 0
              ? FloatingActionButton.extended(
                  heroTag: 'offpeak-add',
                  onPressed: _showAddSheet,
                  icon: const Icon(ZSymbols.add),
                  label: Text(tr(context, 'op.add')),
                )
              : null,
          child: Builder(
            builder: (context) {
              if (session == null ||
                  session.status == DeviceStatus.disconnected ||
                  session.status == DeviceStatus.error) {
                return ZEmptyState(
                  icon: ZSymbols.cloud_off,
                  title: tr(context, 'op.unavailable.title'),
                  hint: tr(context, 'op.unavailable.body'),
                  actionLabel: tr(context, 'tasks.retry'),
                  onAction: () => widget.hub.ensure(widget.device),
                );
              }
              if (_loading && _tasks.isEmpty) {
                // Landscape leaves ~60dp above the FAB while the loading
                // column is ~72dp: scroll instead of overflowing.
                return LayoutBuilder(
                  builder: (context, constraints) => SingleChildScrollView(
                    child: ConstrainedBox(
                      constraints:
                          BoxConstraints(minHeight: constraints.maxHeight),
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const CircularProgressIndicator(),
                            const SizedBox(height: 16),
                            Text(tr(context, 'op.loading'),
                                style: ZType.body
                                    .copyWith(color: ZInk.faint(context))),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              }
              final view = _tabs.index == 0
                  ? _settingsView(context)
                  : _historyView(context);
              return RefreshIndicator(onRefresh: _load, child: view);
            },
          ),
        );
      },
    );
  }

  /// 设置 tab: subscriber banner, quota header and the active queue. Blocks
  /// (banner / quota / failure line / cards / empty state) are one card step
  /// (8) apart, whatever subset renders.
  Widget _settingsView(BuildContext context) {
    final active = _tasks.where((t) => !t.terminal).toList();
    final quota = _quotaHeader(context);
    final blocks = <Widget>[
      if ((_status?.entitled ?? true) && active.isEmpty && !_bannerDismissed)
        _newTaskBanner(context),
      if (quota != null) quota,
      if (_error != null && _tasks.isEmpty)
        Text(trP(context, 'op.loadFailed', [_error!]),
            style: ZType.sub.copyWith(color: ZInk.dangerTone(context))),
      if (active.isNotEmpty)
        for (final t in active) _taskCard(t)
      else
        ZSectionStatus.empty(message: tr(context, 'op.empty')),
    ];
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        for (var i = 0; i < blocks.length; i++) ...[
          if (i != 0) const SizedBox(height: 8),
          blocks[i],
        ],
      ],
    );
  }

  /// 历史 tab: 指令 / 时长 / 时间 rows, each deletable.
  Widget _historyView(BuildContext context) {
    final history = _tasks.where((t) => t.terminal).toList();
    if (history.isEmpty) {
      return ListView(
        padding: EdgeInsets.zero,
        children: [
          ZSectionStatus.empty(message: tr(context, 'op.history.empty')),
        ],
      );
    }
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        for (final t in history) ...[
          _taskCard(t, historyRow: true),
          const SizedBox(height: 8),
        ],
      ],
    );
  }

  /// Subscriber banner above the queue until the first task exists
  /// (newTask.bannerText).
  Widget _newTaskBanner(BuildContext context) {
    return Card(
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(ZSpacing.card, 6, 4, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(tr(context, 'op.banner'),
                    style: ZType.caption.copyWith(
                        height: 1.5,
                        color: ZInk.soft(context),
                    )),
              ),
            ),
            IconButton(
              tooltip: tr(context, 'common.close'),
              visualDensity: VisualDensity.compact,
              icon: const Icon(ZSymbols.close, size: 16),
              onPressed: () => setState(() => _bannerDismissed = true),
            ),
          ],
        ),
      ),
    );
  }

  /// 额度余量 + 最早可用 (page header).
  Widget? _quotaHeader(BuildContext context) {
    final status = _status;
    if (status == null) return null;
    // ≥3.14 desktops answer the take-a-number probes → four-state header;
    // legacy desktops keep the quota/earliest/locked header verbatim.
    if (status.takeNumberSemantics) return _takeNumberHeader(context, status);
    if (!status.entitled) {
      final text = switch (status.reason) {
        OffPeakError.codingPlanOnly => tr(context, 'op.err.codingPlanOnly'),
        OffPeakError.quota => tr(context, 'op.err.quota'),
        _ => tr(context, 'op.err.unavailable'),
      };
      // 额度耗尽: limitReachedAt line with the remaining wait.
      final remainingMs =
          status.reason == OffPeakError.quota
              ? status.quotaResetRemainingMs(
                  DateTime.now().millisecondsSinceEpoch)
              : null;
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(ZSpacing.card),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(ZSymbols.lock,
                      size: 18, color: ZInk.dangerTone(context)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(text,
                        style: ZType.body.copyWith(color: ZInk.soft(context))),
                  ),
                ],
              ),
              if (remainingMs != null && remainingMs > 0) ...[
                const SizedBox(height: 6),
                Text(
                  trP(context, 'op.limitReachedAt',
                      [formatRemaining(context, remainingMs)]),
                  style: ZType.sub.copyWith(color: ZInk.muted(context)),
                ),
              ],
            ],
          ),
        ),
      );
    }
    final parts = <String>[
      if (status.quotaRemainingMinutes != null)
        trP(context, 'op.quota',
            [formatMinutes(context, status.quotaRemainingMinutes!)]),
      if (status.earliestAvailableAt != null)
        trP(context, 'op.earliest',
            [relativeTime(context, status.earliestAvailableAt!)]),
    ];
    if (parts.isEmpty) return null;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(ZSpacing.card),
        child: Row(
          children: [
            Icon(ZSymbols.bolt, size: 18, color: ZInk.accent(context)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(parts.join(' · '),
                  style:
                      ZType.body.copyWith(color: ZInk.soft(context))),
            ),
          ],
        ),
      ),
    );
  }

  /// 3.14 take-a-number header, four states per the approved mock
  /// (tool/design/offpeak-3-14-header-mock.html). Priority:
  /// availabilityError (S4) > gate (S3) > availability (S2/S1). Rendered
  /// once per load — the countdown never ticks while the page stays open.
  Widget _takeNumberHeader(BuildContext context, OffPeakStatus status) {
    if (status.availabilityError) {
      return _takeNumberCard(context, ZSymbols.more_horiz, ZInk.muted(context),
          tr(context, 'op.take.unavailable'));
    }
    if (status.supported != true) {
      return _takeNumberCard(context, ZSymbols.lock,
          ZInk.dangerTone(context), tr(context, 'op.take.planOnly'));
    }
    if (status.canTakeNumber != true) {
      final remainingMs = (status.nextTakeAtMs ?? 0) -
          DateTime.now().millisecondsSinceEpoch;
      return _takeNumberCardSpans(
        context,
        ZSymbols.pending,
        ZInk.warningTone(context),
        _emphasizedSubstitution(
            'op.take.limitReached', formatTakeRemaining(context, remainingMs)),
      );
    }
    return _takeNumberCardSpans(
        context,
        ZSymbols.check_circle,
        ZInk.successTone(context),
        _emphasizedHead(tr(context, 'op.take.available')));
  }

  /// S1: bolds the segment before the first ` · ` separator (mock S1 bold
  /// head). A translation without the separator degrades to plain text.
  List<InlineSpan> _emphasizedHead(String text) {
    final i = text.indexOf(' · ');
    if (i <= 0) return [TextSpan(text: text)];
    return [
      TextSpan(
          text: text.substring(0, i),
          style: ZType.bodyStrong.copyWith(color: ZInk.soft(context))),
      TextSpan(text: text.substring(i)),
    ];
  }

  /// S2: bolds the substituted {time} value (mock bold duration). The marker
  /// split degrades to plain text if a translation drops the placeholder.
  List<InlineSpan> _emphasizedSubstitution(String key, String value) {
    const marker = '\u0001';
    final template = trP(context, key, [marker]);
    final i = template.indexOf(marker);
    if (i < 0) return [TextSpan(text: trP(context, key, [value]))];
    return [
      TextSpan(text: template.substring(0, i)),
      TextSpan(
          text: value,
          style: ZType.bodyStrong.copyWith(color: ZInk.soft(context))),
      TextSpan(text: template.substring(i + marker.length)),
    ];
  }

  Widget _takeNumberCard(
      BuildContext context, IconData icon, Color color, String text) {
    return _takeNumberCardSpans(
        context, icon, color, [TextSpan(text: text)]);
  }

  Widget _takeNumberCardSpans(BuildContext context, IconData icon,
      Color color, List<InlineSpan> spans) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(ZSpacing.card),
        child: Row(
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 10),
            Expanded(
              child: Text.rich(
                TextSpan(
                  style: ZType.body.copyWith(color: ZInk.soft(context)),
                  children: spans,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _taskCard(OffPeakTask task, {bool historyRow = false}) {
    final (statusLabel, statusColor) = _statusVisual(task);
    final canViewResult = task.completed && task.sessionId != null;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Container(
                width: 8,
                height: 8,
                decoration:
                    BoxDecoration(color: statusColor, shape: BoxShape.circle),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          task.title.isEmpty ? task.prompt : task.title,
                          style: ZType.bodyStrong,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 排队/暂停位置徽标: official idle-task pill — moon/pause
                      // icon + violet-600 text on a violet-50 solid pill
                      // (`rounded-[8px] bg-idle-task-surface py-0.5 pl-1 pr-2
                      // text-idle-task`, renderer @316072410 / colors
                      // @318674634).
                      if (task.paused && task.queuePosition != null)
                        _queueBadge(
                            context,
                            ZSymbols.pause,
                            trP(context, 'op.badge.paused',
                                ['${task.queuePosition}'])),
                      if (task.queued && task.queuePosition != null)
                        _queueBadge(
                            context,
                            ZSymbols.dark_mode,
                            trP(context, 'op.queue',
                                ['${task.queuePosition}'])),
                      Text(statusLabel,
                          style: ZType.caption.copyWith(
                              fontWeight: FontWeight.w500,
                              color: statusColor,
                          )),
                    ],
                  ),
                  if (task.prompt.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        task.prompt,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.sub.copyWith(color: ZInk.muted(context)),
                      ),
                    ),
                  const SizedBox(height: 6),
                  Text(
                    [
                      if (task.createdAt != null)
                        relativeTime(context, task.createdAt!),
                      if (task.durationMs != null)
                        trP(context, 'op.duration', [
                          formatMinutes(context, task.durationMs! ~/ 60000)
                        ]),
                    ].join(' · '),
                    style:
                        ZType.caption.copyWith(color: ZInk.ghost(context)),
                  ),
                  if (task.failed && task.error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        task.error!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.caption
                            .copyWith(color: ZInk.dangerTone(context)),
                      ),
                    ),
                  if (canViewResult)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: FilledButton.tonalIcon(
                        // B-01: the fallback leg suspends the native link
                        // first; while that runs the button shows the wait
                        // and refuses a second tap.
                        onPressed:
                            _handoverBusy ? null : () => _openResult(task),
                        icon: _handoverBusy
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(ZSymbols.open_in_new, size: 16),
                        label: Text(tr(context, 'op.viewResult')),
                        style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact),
                      ),
                    ),
                ],
              ),
            ),
            PopupMenuButton<String>(
              onSelected: (v) => _menuAction(task, v),
              itemBuilder: (c) => [
                // Desktop supports editing queued/paused runs (offpeak-edit).
                if (!task.terminal)
                  PopupMenuItem(
                    value: 'edit',
                    child: Row(
                      children: [
                        const Icon(ZSymbols.edit, size: 18),
                        const SizedBox(width: 8),
                        Text(tr(context, 'op.edit.menu')),
                      ],
                    ),
                  ),
                if (task.running || task.queued)
                  PopupMenuItem(
                    value: 'pause',
                    child: Row(
                      children: [
                        const Icon(ZSymbols.pause_circle, size: 18),
                        const SizedBox(width: 8),
                        Text(tr(context, 'tasks.pause')),
                      ],
                    ),
                  ),
                if (task.paused)
                  PopupMenuItem(
                    value: 'resume',
                    child: Row(
                      children: [
                        const Icon(ZSymbols.play_circle, size: 18),
                        const SizedBox(width: 8),
                        Text(tr(context, 'tasks.resume')),
                      ],
                    ),
                  ),
                if (!task.terminal)
                  PopupMenuItem(
                    value: 'cancel',
                    child: Row(
                      children: [
                        const Icon(ZSymbols.stop_circle, size: 18),
                        const SizedBox(width: 8),
                        Text(tr(context, 'op.cancel')),
                      ],
                    ),
                  ),
                if (task.terminal)
                  PopupMenuItem(
                    value: historyRow ? 'history-delete' : 'delete',
                    child: Row(
                      children: [
                        const Icon(ZSymbols.delete, size: 18),
                        const SizedBox(width: 8),
                        Text(
                            tr(
                                context,
                                historyRow
                                    ? 'op.history.delete'
                                    : 'devices.menu.delete'),
                            style: TextStyle(
                                color: Theme.of(c).colorScheme.error)),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Official idle-task queue pill (off-peak row badge): moon/pause icon in
  /// `--color-idle-task` (violet-600) over a `--color-idle-task-surface`
  /// (violet-50) 8px-radius solid pill. The value pair is theme-independent
  /// (the CSS defines each token once, @318663380/318663558).
  Widget _queueBadge(BuildContext context, IconData icon, String label) {
    return Container(
      margin: const EdgeInsets.only(right: 8),
      padding: const EdgeInsets.only(left: 4, right: 8, top: 2, bottom: 2),
      decoration: BoxDecoration(
        color: ZColors.violet50,
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 20,
            height: 20,
            child: Icon(icon, size: 16, color: ZColors.violet600),
          ),
          Text(
            label,
            style: ZType.caption.copyWith(
              fontWeight: FontWeight.w500,
              color: ZColors.violet600,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _menuAction(OffPeakTask task, String action) async {
    final session = _session;
    if (session == null) return;
    switch (action) {
      case 'edit':
        final s = _session;
        if (s == null || s.status != DeviceStatus.connected) return;
        await _showSheet(editing: task);
        return;
      case 'pause':
        // Hint toasts accompany pause/continue.
        await _runOp(() async {
          await session.offPeak.pause(task.id);
          if (mounted) _toast(tr(context, 'op.pauseHint'));
        });
      case 'resume':
        await _runOp(() async {
          await session.offPeak.resume(task.id);
          if (mounted) _toast(tr(context, 'op.continueHint'));
        });
      case 'cancel':
        // Confirm: 已修改的文件会保留.
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(tr(context, 'op.cancel.title')),
            content: Text(trP(context, 'op.cancel.body',
                [task.title.isEmpty ? task.prompt : task.title])),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: Text(tr(context, 'devices.add.cancel'))),
              FilledButton(
                style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(c).colorScheme.error,
                    foregroundColor: Theme.of(c).colorScheme.onError),
                onPressed: () => Navigator.pop(c, true),
                child: Text(tr(context, 'op.cancel.confirm')),
              ),
            ],
          ),
        );
        if (confirmed == true) {
          await _runOp(() => session.offPeak.cancel(task.id));
        }
      case 'delete':
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(tr(context, 'op.deleteTitle')),
            content: Text(tr(context, 'op.deleteBody')),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: Text(tr(context, 'devices.add.cancel'))),
              FilledButton(
                style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(c).colorScheme.error,
                    foregroundColor: Theme.of(c).colorScheme.onError),
                onPressed: () => Navigator.pop(c, true),
                child: Text(tr(context, 'op.delete.confirm')),
              ),
            ],
          ),
        );
        if (confirmed == true) {
          await _runOp(() => session.offPeak.remove(task.id));
        }
      case 'history-delete':
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(tr(context, 'op.deleteTitle')),
            content: Text(tr(context, 'op.deleteBody')),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: Text(tr(context, 'devices.add.cancel'))),
              FilledButton(
                style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(c).colorScheme.error,
                    foregroundColor: Theme.of(c).colorScheme.onError),
                onPressed: () => Navigator.pop(c, true),
                child: Text(tr(context, 'op.history.delete')),
              ),
            ],
          ),
        );
        if (confirmed == true) {
          await _runOp(() => session.offPeak.deleteHistory(task.id));
        }
    }
    await _load();
  }

  (String, Color) _statusVisual(OffPeakTask task) => switch (task.status) {
        'queued' => (tr(context, 'op.status.queued'), ZInk.accent(context)),
        'running' => (tr(context, 'op.status.running'), ZInk.successTone(context)),
        'paused' => (tr(context, 'op.status.paused'), ZColors.neutral500),
        'completed' =>
          (tr(context, 'op.status.completed'), ZInk.successTone(context)),
        'failed' => (tr(context, 'op.status.failed'), ZInk.dangerTone(context)),
        'cancelled' => (tr(context, 'op.status.cancelled'), ZColors.neutral500),
        _ => (task.status, ZColors.neutral400),
      };

}

/// Create/Edit form (bottom sheet): 标题 → 指令 → 模型 → 思考等级 →
/// 时间选项 → 权限模式, plus quick templates that prefill title + prompt.
///
/// [editing] turns the sheet into the desktop's offpeak-edit mode: fields
/// prefill from the task and submit routes through OffPeakPort.update.
///
/// 保持唤醒 (keepAwake) is a local preference: it keeps the native
/// connection alive so results (and later notifications) arrive — it is
/// not part of the off-peak-run wire schema.
class OffPeakSheet extends StatefulWidget {
  final OffPeakHost session;

  /// Non-null: edit this existing run instead of creating a new one.
  final OffPeakTask? editing;

  /// prepareWorkspace loader (the full device session): fallback source for
  /// the model selector options.
  final Future<WorkspacePrep> Function()? loadOptions;

  /// Desktop off-peak availability payload's `allowedModels`: the
  /// option source for the model selector (plain model names, first is the
  /// default — no unspecified choice, matching the desktop form).
  final List<String>? allowedModels;

  /// Desktop `allowedModelConfigs` entries: `{model?, reasoning:
  /// {levels, defaultLevel}}` — drives the thought-level selector.
  final List<Map<String, dynamic>> allowedModelConfigs;
  const OffPeakSheet({
    super.key,
    required this.session,
    this.editing,
    this.loadOptions,
    this.allowedModels,
    this.allowedModelConfigs = const [],
  });

  @override
  State<OffPeakSheet> createState() => _OffPeakSheetState();
}

class _OffPeakSheetState extends State<OffPeakSheet> {
  late final TextEditingController _title;
  late final TextEditingController _prompt;
  String? _model;
  String? _thought;
  DateTime? _earliest;
  bool _keepAwake = true;
  String _permission = 'build';
  bool _submitting = false;

  /// A task's stored model kept selectable when absent from today's list.
  String? _modelExtraValue;

  /// Snapshot of the pristine form (discard confirmation compares here).
  late final Map<String, Object?> _pristine;
  bool get _dirty =>
      _pristine['title'] != _title.text.trim() ||
      _pristine['prompt'] != _prompt.text.trim() ||
      _pristine['model'] != _effectiveModel ||
      _pristine['thought'] != _thought ||
      _pristine['earliest'] != null ||
      _pristine['permission'] != _permission;

  /// The one-time hint toast fires on the first non-full-access
  /// submit (desktop behavior).
  bool _fullAccessHintShown = false;

  static const _templateKeys = ['tpl.ci', 'tpl.docs', 'tpl.standup'];

  @override
  void initState() {
    super.initState();
    final e = widget.editing;
    _title = TextEditingController(text: e?.title ?? '');
    _prompt = TextEditingController(text: e?.prompt ?? '');
    _model = (e?.model == null || (e?.model ?? '').isEmpty) ? null : e!.model;
    if (_model != null &&
        widget.allowedModels != null &&
        !widget.allowedModels!.contains(_model)) {
      // Keep showing a stored model that left today's allowlist.
      _modelExtraValue = _model;
    }
    _thought = e?.raw['thoughtLevel'] as String?;
    _permission = e?.permissionMode ?? 'build';
    _pristine = {
      'title': _title.text.trim(),
      'prompt': _prompt.text.trim(),
      'model': _effectiveModel,
      'thought': _thought,
      'earliest': null,
      'permission': _permission,
    };
  }

  @override
  void dispose() {
    _title.dispose();
    _prompt.dispose();
    super.dispose();
  }

  /// Effective selection sent on the wire.
  String? get _effectiveModel => _model ?? _modelExtraValue;

  /// Thought levels for the selected model — matching allowedModelConfig's
  /// reasoning block, else one global entry when exactly one exists.
  List<String> get _thoughtLevels {
    final configs = widget.allowedModelConfigs;
    if (configs.isEmpty) return const [];
    var scope = const <Map<String, dynamic>>[];
    final model = _effectiveModel;
    if (model != null && model.isNotEmpty) {
      scope = [
        for (final c in configs)
          if ('${c['model'] ?? ''}' == model) c.cast<String, dynamic>(),
      ];
    }
    if (scope.isEmpty && configs.length == 1) scope = configs;
    for (final c in scope) {
      final reasoning = c['reasoning'];
      if (reasoning is! Map) continue;
      final levels = reasoning['levels'];
      if (levels is! List || levels.isEmpty) continue;
      return [for (final l in levels) '$l'];
    }
    return const [];
  }

  Future<void> _pickEarliest() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _earliest ?? DateTime.now().add(const Duration(hours: 1)),
      firstDate: DateTime.now(),
      lastDate: DateTime.now().add(const Duration(days: 30)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(
          _earliest ?? DateTime.now().add(const Duration(hours: 1))),
    );
    if (time == null || !mounted) return;
    setState(() {
      _earliest =
          DateTime(date.year, date.month, date.day, time.hour, time.minute);
    });
  }

  /// Discard confirmation shown over dirty sheets.
  Future<bool> _confirmDiscard() async {
    if (!_dirty) return true;
    final discard = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr(context, 'op.discard.title')),
        content: Text(tr(context, 'op.discard.body')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: Text(tr(context, 'devices.add.cancel'))),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: Theme.of(c).colorScheme.error,
                foregroundColor: Theme.of(c).colorScheme.onError),
            onPressed: () => Navigator.pop(c, true),
            child: Text(tr(context, 'op.discard.confirm')),
          ),
        ],
      ),
    );
    return discard == true;
  }

  Future<void> _submit() async {
    if (_submitting) return;
    if (_prompt.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'op.err.prompt'))));
      return;
    }
    setState(() => _submitting = true);
    try {
      final e = widget.editing;
      if (e != null) {
        await widget.session.offPeak.update(
          e.id,
          OffPeakUpdateInput(
            title: _title.text,
            prompt: _prompt.text,
            permissionMode: _permission,
            model: _effectiveModel,
            thoughtLevel: _thought,
          ),
        );
        if (!mounted) return;
        Navigator.pop(context);
        return;
      }
      final scope = widget.session.offPeakScope;
      final workspacePath = '${scope['workspacePath'] ?? ''}';
      if (workspacePath.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr(context, 'op.err.noWorkspace'))));
        return;
      }
      if (_permission != 'yolo' && !_fullAccessHintShown) {
        _fullAccessHintShown = true;
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr(context, 'op.fullAccessHint'))));
      }
      await widget.session.offPeak.submit(OffPeakSubmitInput(
        prompt: _prompt.text,
        workspacePath: workspacePath,
        workspaceIdentity: scope['workspaceIdentity'] as String?,
        permissionMode: _permission,
        model: _effectiveModel,
        thoughtLevel: _thought,
        earliestAtMs: _earliest?.millisecondsSinceEpoch,
        title: _title.text.trim().isEmpty ? null : _title.text.trim(),
      ));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'op.created'))));
      Navigator.pop(context);
    } on OffPeakError catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(_errorText(context, err))));
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(trP(context, 'op.err.other', ['$err']))));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  String _errorText(BuildContext context, OffPeakError e) => switch (e.kind) {
        OffPeakError.codingPlanOnly => tr(context, 'op.err.codingPlanOnly'),
        OffPeakError.quota => tr(context, 'op.err.quota'),
        OffPeakError.unavailable => tr(context, 'op.err.unavailable'),
        _ => trP(context, 'op.err.other', [e.message]),
      };

  @override
  Widget build(BuildContext context) {
    final editing = widget.editing != null;
    final thoughts = _thoughtLevels;
    return PopScope<Object?>(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || _submitting) return;
        final ok = await _confirmDiscard();
        if (ok && mounted) Navigator.pop(this.context);
      },
      child: Padding(
        padding: EdgeInsets.fromLTRB(ZSpacing.screen, 20, ZSpacing.screen,
            20 + MediaQuery.of(context).viewInsets.bottom),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(editing ? tr(context, 'op.edit') : tr(context, 'op.add'),
                  style: ZType.heading),
              const SizedBox(height: 4),
              Text(
                  editing
                      ? tr(context, 'op.edit.hint')
                      : tr(context, 'op.hint'),
                  style: ZType.caption.copyWith(color: ZInk.muted(context))),
              const SizedBox(height: 16),
              if (!editing)
                Wrap(
                  spacing: 8,
                  children: [
                    for (final key in _templateKeys)
                      ActionChip(
                        label: Text(tr(context, 'op.$key.title'),
                            style: ZType.sub),
                        onPressed: () => setState(() {
                          _title.text = tr(context, 'op.$key.title');
                          _prompt.text = tr(context, 'op.$key.prompt');
                        }),
                      ),
                  ],
                ),
              const SizedBox(height: 16),
              TextField(
                controller: _title,
                decoration: InputDecoration(
                    labelText: tr(context, 'op.name'),
                    hintText: tr(context, 'op.name.hint')),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _prompt,
                maxLines: 3,
                decoration: InputDecoration(
                    labelText: tr(context, 'op.prompt'),
                    hintText: tr(context, 'op.prompt.hint')),
              ),
              const SizedBox(height: 10),
              ModelOptionField(
                loadOptions: widget.loadOptions,
                // Null keeps the prepareWorkspace fallback alive when no
                // allowlist arrived from the availability payload.
                directValues: (widget.allowedModels == null &&
                        _modelExtraValue == null)
                    ? null
                    : [
                        ...?widget.allowedModels,
                        if (_modelExtraValue != null &&
                            !(widget.allowedModels ?? const [])
                                .contains(_modelExtraValue))
                          _modelExtraValue!,
                      ],
                optionId: 'model',
                labelText: tr(context, 'op.model'),
                // Desktop off-peak form: no unspecified choice — first
                // allowed model is the default.
                noneLabel: null,
                defaultToFirst: !editing && _modelExtraValue == null,
                value: _effectiveModel,
                onChanged: (v) => setState(() {
                  _model = v;
                  _modelExtraValue = null;
                  if (!thoughts.contains(_thought)) _thought = null;
                }),
              ),
              const SizedBox(height: 10),
              ModelOptionField(
                loadOptions: thoughts.isEmpty ? widget.loadOptions : null,
                directValues: thoughts.isEmpty ? null : thoughts,
                optionId: 'thought_level',
                labelText: tr(context, 'op.thought'),
                noneLabel: tr(context, 'op.thought.default'),
                value: _thought,
                onChanged: (v) => setState(() => _thought = v),
              ),
              const SizedBox(height: 10),
              InkWell(
                onTap: _pickEarliest,
                borderRadius: BorderRadius.circular(ZRadius.field),
                child: InputDecorator(
                  decoration: InputDecoration(
                    labelText: tr(context, 'op.earliestAt'),
                    suffixIcon: const Icon(ZSymbols.event, size: 18),
                  ),
                  child: Text(
                    _earliest == null
                        ? tr(context, 'op.earliest.any')
                        : _fmt(_earliest!),
                    style: ZType.body.copyWith(
                        color: _earliest == null
                            ? ZInk.ghost(context)
                            : ZInk.soft(context),
                    ),
                  ),
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(tr(context, 'op.keepAwake'),
                    style: ZType.body),
                subtitle: Text(tr(context, 'op.keepAwakeHint'),
                    style:
                        ZType.caption.copyWith(color: ZInk.faint(context))),
                value: _keepAwake,
                onChanged: (v) => setState(() => _keepAwake = v),
              ),
              DropdownButtonFormField<String>(
                initialValue: _permission,
                decoration:
                    InputDecoration(labelText: tr(context, 'op.permission')),
                items: [
                  for (final m in const ['build', 'plan', 'yolo'])
                    DropdownMenuItem(
                        value: m,
                        child: Text(tr(context, 'op.permission.$m'))),
                ],
                onChanged: (v) =>
                    setState(() => _permission = v ?? _permission),
              ),
              const SizedBox(height: 6),
              Text(
                tr(context, 'op.permissionWarning'),
                style: ZType.caption.copyWith(
                    height: 1.5,
                    color: ZInk.faint(context),
                ),
              ),
              if (editing) ...[
                const SizedBox(height: 6),
                // 峰时警示 — edit-mode notice.
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(ZSymbols.warning_amber,
                        size: 14, color: ZInk.warningTone(context)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(tr(context, 'op.peakWarning'),
                          style: ZType.caption.copyWith(
                              height: 1.5,
                              color: ZInk.faint(context),
                          )),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _submit,
                  child: _submitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(editing
                          ? tr(context, 'op.edit.save')
                          : tr(context, 'op.submit')),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _fmt(DateTime t) =>
      '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

/// 额度重置剩余等待: ms → 「2 小时 30 分钟后」/「40 分钟后」.
String formatRemaining(BuildContext context, int ms) {
  if (ms < 60 * 60000) {
    return trP(context, 'op.remaining.min',
        ['${(ms / 60000).clamp(1, 59).round()}']);
  }
  final hours = ms ~/ 3600000;
  final minutes = ((ms % 3600000) / 60000).round();
  return minutes == 0
      ? trP(context, 'op.hours', ['$hours'])
      : trP(context, 'op.remaining.hoursMin', ['$hours', '$minutes']);
}

/// 3.14 取号等待: four tiers — {hours} 小时 {minutes} 分钟 /
/// {hours} 小时 / {minutes} 分钟 / 不到 1 分钟.
String formatTakeRemaining(BuildContext context, int ms) {
  if (ms < 60000) return tr(context, 'op.take.remaining.lessThanMinute');
  if (ms < 3600000) {
    return trP(context, 'op.take.remaining.minutes',
        ['${(ms / 60000).round().clamp(1, 59)}']);
  }
  final hours = ms ~/ 3600000;
  final minutes = ((ms % 3600000) / 60000).round();
  return minutes == 0
      ? trP(context, 'op.take.remaining.hours', ['$hours'])
      : trP(context, 'op.take.remaining.hoursMinutes', ['$hours', '$minutes']);
}

/// 90 → 90 分钟; 5400 → 1.5 小时.
String formatMinutes(BuildContext context, int minutes) {
  if (minutes < 60) return trP(context, 'op.minutes', ['$minutes']);
  return trP(context, 'op.hours', [(minutes / 60).toStringAsFixed(1)]);
}
