import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../protocol/conversation.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/pressable.dart';
import '../widgets/sheet_scaffold.dart';
import 'copy_mappings.dart';
import 'subagent_feed.dart';

/// Web 目标面板 (chat.statusPanel.* / goalBanner.*): the active
/// goal's summary + elapsed + iteration progress, the plan's process list
/// (completed items collapsed), and running subagents with elapsed time.
///
/// Data comes straight from the conversation snapshot: `goal`
/// ({summaryTitle, objective, timeUsedSeconds, status, iterations:[{items:
/// [{content, status}]}]}), `subagents` ({running:[{title, startedAt}]}),
/// `plan` ({items:[{content, status}]}).
///
/// Running agent tiles share the chat page's [SubagentFeed]: the pooled
/// child-session subscription streams a live action tail into the tile, and
/// a replayed running entry within the terminal hysteresis window stays off
/// the panel (see [_GoalPanelState]).
///
/// The panel carries no card chrome: it renders inside the goal status pill's
/// bottom sheet, which supplies the outer margin.
class GoalPanel extends StatefulWidget {
  final ConversationState state;
  final Future<void> Function(String sessionId) onPauseGoal;
  final Future<void> Function(String sessionId) onResumeGoal;

  /// Optional: invoked when a running subagent tile is tapped — the chat
  /// page opens the read-only child-session detail page from it.
  final void Function(Map<String, dynamic> agent)? onOpenAgent;

  /// Shared child-session pool + terminal hysteresis (chat page owned).
  final SubagentFeed? feed;

  const GoalPanel({
    super.key,
    required this.state,
    required this.onPauseGoal,
    required this.onResumeGoal,
    this.onOpenAgent,
    this.feed,
  });

  @override
  State<GoalPanel> createState() => _GoalPanelState();
}

/// `timeUsedSeconds` → 「19 分 46 秒」/「19m 46s」. Shared by the panel header,
/// the agent tiles and the goal pill's elapsed copy.
String goalDurationText(BuildContext context, int seconds) {
  final m = seconds ~/ 60;
  final s = seconds % 60;
  if (m <= 0) return trP(context, 'chat.time.secOnly', ['$s']);
  return trP(context, 'chat.time.minSec', ['$m', '$s']);
}

/// `state.plan.items` as typed maps — the todo pill and the step sheet
/// source. The goal panel's own list prefers `goal.iterations.last.items`
/// and falls back to these (see [_GoalPanelState._processItems]).
List<Map<String, dynamic>> planItems(ConversationState state) {
  final plan = state.plan;
  final items = plan == null ? null : plan['items'];
  return items is List
      ? items.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList()
      : const [];
}

/// Lexicon key of the todo pill's main label: any in-progress item means
/// running; all completed means completed; anything else is pending.
String planStepsLabelKey(List<Map<String, dynamic>> items) {
  if (items.any((item) => item['status'] == 'inProgress')) {
    return 'chat.capsule.todo.running';
  }
  if (items.isNotEmpty &&
      items.every((item) => item['status'] == 'completed')) {
    return 'chat.capsule.todo.completed';
  }
  return 'chat.capsule.todo.pending';
}

class _GoalPanelState extends State<GoalPanel> {
  bool _showCompleted = false;
  bool _busy = false;

  /// childSessionIds this panel currently holds in the pooled subscription.
  final Set<String> _held = {};

  @override
  void dispose() {
    final feed = widget.feed;
    if (feed != null) {
      for (final id in _held) {
        feed.release(id);
      }
    }
    _held.clear();
    super.dispose();
  }

  /// Reconciles pooled subscriptions with the running agent tiles shown.
  void _syncSubscriptions(List<Map<String, dynamic>> shown) {
    final feed = widget.feed;
    if (feed == null) return;
    final wanted = {
      for (final a in shown)
        if ((a['childSessionId'] as String? ?? '').isNotEmpty)
          a['childSessionId'] as String,
    };
    for (final id in wanted.difference(_held)) {
      feed.acquire(id);
      _held.add(id);
    }
    for (final id in _held.difference(wanted)) {
      feed.release(id);
      _held.remove(id);
    }
  }

  Map<String, dynamic>? get _goal =>
      (widget.state.snapshot?['goal'] as Map?)?.cast<String, dynamic>();

  Map<String, dynamic>? get _subagents =>
      (widget.state.snapshot?['subagents'] as Map?)?.cast<String, dynamic>();

  /// Running agents as the hysteresis view sees them: a replayed running
  /// entry within the window of an observed terminal is dropped.
  List<Map<String, dynamic>> get _runningAgents {
    final list = _subagents?['running'];
    final all = list is List
        ? list.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList()
        : const <Map<String, dynamic>>[];
    final feed = widget.feed;
    return all.where((a) {
      final effective = feed?.effectiveStatus(
            '${a['childSessionId'] ?? ''}',
            '${a['status'] ?? 'running'}',
          ) ??
          'running';
      return !subagentTerminalStatuses.contains(effective);
    }).toList();
  }

  /// Latest iteration's process items (falls back to plan.items).
  List<Map<String, dynamic>> _processItems(Map<String, dynamic> goal) {
    final iterations = goal['iterations'];
    if (iterations is List && iterations.isNotEmpty) {
      final last = (iterations.last as Map?)?.cast<String, dynamic>();
      final items = last?['items'];
      if (items is List) {
        return items.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList();
      }
    }
    return planItems(widget.state);
  }

  Future<void> _togglePause(String sessionId, bool paused) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await (paused ? widget.onResumeGoal(sessionId) : widget.onPauseGoal(sessionId));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([widget.state, widget.feed]),
      builder: (context, _) => _buildPanel(context),
    );
  }

  Widget _buildPanel(BuildContext context) {
    final goal = _goal;
    if (goal == null) return const SizedBox.shrink();
    final sessionId = widget.state.snapshot?['sessionId'] as String? ?? '';
    final title = '${goal['summaryTitle'] ?? goal['objective'] ?? ''}'.trim();
    if (title.isEmpty) {
      // Empty-title exit can still hold subscriptions from the previous
      // build — release them (check P2, 2026-09-17).
      _syncSubscriptions(const []);
      return const SizedBox.shrink();
    }
    final runningAgents = _runningAgents;
    _syncSubscriptions(runningAgents);

    final status = '${goal['status'] ?? 'active'}';
    final paused = status == 'paused';
    final used = (goal['timeUsedSeconds'] as num?)?.toInt() ?? 0;
    final items = _processItems(goal);
    final done = items.where((i) => i['status'] == 'completed').length;
    final total = items.length;
    final titleSource = '${goal['summaryTitle'] ?? ''}'.trim();
    final objective = '${goal['objective'] ?? ''}'.trim();

    // No card chrome of its own: the sheet supplies the outer margin and the
    // panel keeps only its content column (design §6).
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── header: 目标 · elapsed · pause/resume
        Row(
          children: [
            Text(tr(context, 'goalPanel.title'),
                style: ZType.bodyStrong),
            const SizedBox(width: 8),
            if (used > 0)
              Text(goalDurationText(context, used),
                  style: ZType.caption.copyWith(color: ZInk.muted(context))),
            const Spacer(),
            Builder(
              builder: (context) {
                // availability gate (task 11-24 R3): the official web passes
                // onPauseGoal/onResumeGoal only when the matching
                // `availability.{pauseGoal,resumeGoal}.allowed` is true.
                final pauseToggleEnabled = !_busy &&
                    widget.state.isActionAllowed(
                      paused ? 'resumeGoal' : 'pauseGoal',
                    );
                return InkWell(
                  onTap: pauseToggleEnabled
                      ? () => _togglePause(sessionId, paused)
                      : null,
                  child: Icon(
                    paused ? ZSymbols.play_arrow : ZSymbols.pause,
                    size: 16,
                    color: pauseToggleEnabled
                        ? ZInk.muted(context)
                        : ZInk.ghost(context),
                  ),
                );
              },
            ),
          ],
        ),
        const SizedBox(height: 6),
        // ── goal summary + progress
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(ZSymbols.track_changes,
                size: 14, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(title,
                  style: ZType.sub.copyWith(color: ZInk.soft(context))),
            ),
            Text('$done/$total',
                style: ZType.caption.copyWith(color: ZInk.muted(context))),
          ],
        ),
        // ── the original objective when the short title replaced it
        if (titleSource.isNotEmpty &&
            objective.isNotEmpty &&
            objective != titleSource)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 8),
            padding:
                const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
            decoration: BoxDecoration(
              color: ZInk.tile(context),
              borderRadius: BorderRadius.circular(ZRadius.field),
            ),
            child: Text(objective,
                style: ZType.sub.copyWith(color: ZInk.soft(context))),
          ),
        // ── process list
        if (items.isNotEmpty) ...[
          const SizedBox(height: 8),
          ZPressRow(
            // Fold row on the panel's tile fill.
            pressColor: ZInk.inset,
            onTap: () =>
                setState(() => _showCompleted = !_showCompleted),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Icon(
                    _showCompleted
                        ? ZSymbols.keyboard_arrow_down
                        : ZSymbols.keyboard_arrow_right,
                    size: 14,
                    color: ZInk.ghost(context),
                  ),
                  const SizedBox(width: 4),
                  Text(
                      trP(context, 'goalPanel.completedN', ['$done']),
                      style: ZType.caption.copyWith(
                          color: ZInk.muted(context),
                      )),
                ],
              ),
            ),
          ),
          for (final item in items)
            if (_showCompleted || item['status'] != 'completed')
              _PlanStepTile(item: item),
        ],
        // ── running subagents
        if (runningAgents.isNotEmpty) ...[
          Divider(height: 16, color: ZInk.divider(context)),
          Row(
            children: [
              Text(tr(context, 'goalPanel.agents'),
                  style: ZType.caption.copyWith(color: ZInk.muted(context))),
              const SizedBox(width: 6),
              Text(trP(context, 'goalPanel.agentsRunning',
                  ['${runningAgents.length}']),
                  style: ZType.caption.copyWith(color: ZInk.muted(context))),
            ],
          ),
          const SizedBox(height: 4),
          for (final a in runningAgents)
            Padding(
              padding:
                  const EdgeInsets.symmetric(vertical: 3, horizontal: 4),
              child: ZPressRow(
                // Agent link row on the panel's tile fill.
                pressColor: ZInk.inset,
                onTap: widget.onOpenAgent == null
                    ? null
                    : () => widget.onOpenAgent!(a),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 10,
                      height: 10,
                      child: CircularProgressIndicator(strokeWidth: 1.5),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(_agentTileLabel(context, a),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ZType.sub.copyWith(color: ZInk.soft(context))),
                    ),
                    _AgentElapsed(startedAt: a['startedAt'] as num?),
                  ],
                ),
              ),
            ),
        ],
      ],
    );
  }

  /// Tile label: `title · live action` when the pooled child session has a
  /// last toolCall to report (works-bar); bare title otherwise.
  String _agentTileLabel(BuildContext context, Map<String, dynamic> agent) {
    final title = '${agent['title'] ?? agent['subagentType'] ?? ''}';
    final action = subagentActionText(
      context,
      widget.feed?.childState('${agent['childSessionId'] ?? ''}'),
    );
    return action == null ? title : '$title · $action';
  }
}

/// One plan step row shared by the goal panel's list and the step sheet:
/// completed → check_circle (success tone, strike-through), in progress →
/// chevron_right, other → hollow circle. The step text ellipsizes at two
/// lines and completed items use [ZInk.soft] (they moved onto the sheet's
/// surface, so the old faint tone no longer met the 4.5:1 floor).
class _PlanStepTile extends StatelessWidget {
  final Map<String, dynamic> item;

  const _PlanStepTile({super.key, required this.item});

  @override
  Widget build(BuildContext context) {
    final completed = item['status'] == 'completed';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _stepIcon(context, '${item['status'] ?? ''}'),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${item['content'] ?? item['id'] ?? ''}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: ZType.sub.copyWith(
                color: ZInk.soft(context),
                decoration: completed
                    ? TextDecoration.lineThrough
                    : TextDecoration.none,
              ),
            ),
          ),
        ],
      ),
    );
  }

  static Widget _stepIcon(BuildContext context, String status) {
    switch (status) {
      case 'completed':
        return Icon(ZSymbols.check_circle,
            size: 13, color: ZInk.successTone(context));
      case 'inProgress':
        return Icon(ZSymbols.chevron_right,
            size: 13, color: ZInk.muted(context));
      default:
        return Icon(ZSymbols.circle, size: 13, color: ZInk.ghost(context));
    }
  }
}

/// The todo pill's step sheet: the pill's own label plus `完成数/总数` as the
/// title row, then one [_PlanStepTile] per `plan.items` entry. The sheet
/// follows the conversation while open and reveals the first in-progress
/// step after the first frame.
Future<void> showPlanStepsSheet(
  BuildContext context, {
  required ConversationState state,
}) {
  return showZSheet<void>(
    context,
    useRootNavigator: false,
    isScrollControlled: true,
    builder: (sheetCtx) => zSheetScaffold(
      sheetCtx,
      child: _PlanStepsSheet(state: state),
    ),
  );
}

class _PlanStepsSheet extends StatefulWidget {
  final ConversationState state;

  const _PlanStepsSheet({required this.state});

  @override
  State<_PlanStepsSheet> createState() => _PlanStepsSheetState();
}

class _PlanStepsSheetState extends State<_PlanStepsSheet> {
  final GlobalKey _firstRunning = GlobalKey();
  bool _revealScheduled = false;

  /// Scrolls the first in-progress step into view once, after the frame that
  /// laid the sheet out. The first build always marks the reveal as done —
  /// even with no in-progress step — so a step that turns in-progress later
  /// never scrolls (design §6: only once, right after opening).
  void _scheduleReveal(bool hasRunning) {
    if (_revealScheduled) return;
    _revealScheduled = true;
    if (!hasRunning) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _firstRunning.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(ctx, alignment: 0.5, duration: Duration.zero);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.state,
      builder: (context, _) {
        final items = planItems(widget.state);
        final done =
            items.where((item) => item['status'] == 'completed').length;
        final firstRunning =
            items.indexWhere((item) => item['status'] == 'inProgress');
        _scheduleReveal(firstRunning >= 0);
        return Padding(
          padding: const EdgeInsets.fromLTRB(ZSpacing.screen, 0,
              ZSpacing.screen, ZSpacing.screen),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      tr(context, planStepsLabelKey(items)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ZType.heading.copyWith(color: ZInk.solid(context)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text('$done/${items.length}',
                      style: ZType.sub.copyWith(color: ZInk.muted(context))),
                ],
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < items.length; i++)
                _PlanStepTile(
                  key: i == firstRunning ? _firstRunning : null,
                  item: items[i],
                ),
            ],
          ),
        );
      },
    );
  }
}

class _AgentElapsed extends StatefulWidget {
  final num? startedAt;
  const _AgentElapsed({this.startedAt});

  @override
  State<_AgentElapsed> createState() => _AgentElapsedState();
}

class _AgentElapsedState extends State<_AgentElapsed> {
  DateTime? _now;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _now = DateTime.now();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final started = widget.startedAt?.toInt();
    if (started == null) return const SizedBox.shrink();
    final secs =
        max(0, (_now?.millisecondsSinceEpoch ?? 0) - started) ~/ 1000;
    return Text(
        trP(context, 'goalPanel.ranFor', [
          goalDurationText(context, secs),
        ]),
        style: ZType.caption.copyWith(color: ZInk.faint(context)));
  }
}
