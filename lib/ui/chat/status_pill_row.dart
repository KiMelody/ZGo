import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../protocol/conversation.dart';
import '../../state/device_session.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/sheet_scaffold.dart';
import 'confirm_gate.dart';
import 'git_panel.dart';
import 'goal_panel.dart';
import 'subagent_feed.dart';
import 'timeline.dart';

/// Everything one status pill paints.
///
/// [id] drives the label-hiding rules (`goal` never hides its label; the
/// other three may), [secondary] is already a styled span so the Git pill can
/// carry its two-tone `+N -M` counts. [semanticsLabel] is the screen-reader
/// name and stays complete even after the visible label is hidden.
class StatusPillSpec {
  final String id;
  final IconData icon;
  final Color? iconColor;
  final String label;
  final InlineSpan? secondary;
  final String semanticsLabel;
  final String? tooltip;
  final VoidCallback? onTap;

  const StatusPillSpec({
    required this.id,
    required this.icon,
    required this.label,
    required this.semanticsLabel,
    this.iconColor,
    this.secondary,
    this.tooltip,
    this.onTap,
  });
}

/// Largest width of one pill (the official `max-w-64`, 256dp).
const double _pillMaxWidth = 256;

/// Narrowest width a conceding goal keeps (icon + about four CJK glyphs).
const double _goalMinWidth = 96;

/// Pure label-hiding rule for one pill row.
///
/// Both width lists are layout widths: the natural content width already
/// raised to the 44dp touch floor. The returned [goalMaxWidth] is the goal
/// pill's layout cap (never below 44dp); it is null when no goal pill exists.
///
/// Order (design 4.2): first a non-goal pill wider than 256dp hides its own
/// label; then the goal concedes down to 96dp; then labels hide one at a time
/// in activity → git → todo order, stopping as soon as the row fits. While
/// the one-at-a-time pass runs, the goal stays at its conceded width instead
/// of growing back. If every label is hidden and the goal still does not fit,
/// the goal is re-capped from the available width (it may drop below 96dp).
({Set<String> hidden, double? goalMaxWidth}) statusPillHiddenLabels({
  required List<StatusPillSpec> pills,
  required List<double> fullWidths,
  required List<double> compactWidths,
  required double available,
  required double gap,
}) {
  final hidden = <String>{};
  final goalIndex = pills.indexWhere((p) => p.id == 'goal');
  final layoutFull = [
    for (final width in fullWidths) math.max(zTouchWidth, width),
  ];
  final layoutCompact = [
    for (final width in compactWidths) math.max(zTouchWidth, width),
  ];
  final gaps = gap * math.max(0, pills.length - 1);

  double otherWidths() {
    var sum = 0.0;
    for (var i = 0; i < pills.length; i++) {
      if (i == goalIndex) continue;
      sum += hidden.contains(pills[i].id)
          ? layoutCompact[i]
          : math.min(layoutFull[i], _pillMaxWidth);
    }
    return sum;
  }

  // A pill that alone exceeds the cap hides its own label; the goal is
  // exempt (its title truncates inside the cap instead).
  for (var i = 0; i < pills.length; i++) {
    if (i == goalIndex) continue;
    if (layoutFull[i] > _pillMaxWidth) hidden.add(pills[i].id);
  }

  if (goalIndex < 0) {
    if (otherWidths() + gaps > available) {
      for (final id in const ['activity', 'git', 'todo']) {
        if (!pills.any((p) => p.id == id)) continue;
        hidden.add(id);
        if (otherWidths() + gaps <= available) break;
      }
    }
    return (hidden: hidden, goalMaxWidth: null);
  }

  final desiredGoalWidth = math.min(layoutFull[goalIndex], _pillMaxWidth);
  if (desiredGoalWidth + otherWidths() + gaps <= available) {
    return (hidden: hidden, goalMaxWidth: desiredGoalWidth);
  }

  // Let the goal concede first. A goal already narrower than the 96dp floor
  // does not concede any further.
  var goalWidth = desiredGoalWidth;
  if (desiredGoalWidth > _goalMinWidth) {
    goalWidth = math.max(
      _goalMinWidth,
      available - otherWidths() - gaps,
    );
    goalWidth = math.min(goalWidth, desiredGoalWidth);
  }
  if (goalWidth + otherWidths() + gaps <= available) {
    return (
      hidden: hidden,
      goalMaxWidth: math.max(zTouchWidth, goalWidth),
    );
  }

  for (final id in const ['activity', 'git', 'todo']) {
    if (!pills.any((p) => p.id == id)) continue;
    hidden.add(id);
    if (goalWidth + otherWidths() + gaps <= available) {
      return (
        hidden: hidden,
        goalMaxWidth: math.max(zTouchWidth, goalWidth),
      );
    }
  }

  // Every non-goal label is hidden and the row still does not fit: re-cap
  // the goal from the available width, which may go below the 96dp floor.
  final remaining = available - gaps - otherWidths();
  return (
    hidden: hidden,
    goalMaxWidth: math.max(
      zTouchWidth,
      math.min(desiredGoalWidth, remaining),
    ),
  );
}

/// A centered row of status pills above the composer.
///
/// Only layout and the label-hiding rule live here; it does not know
/// conversation data. Pills keep their full [StatusPillSpec.semanticsLabel]
/// when the visible label is hidden. Empty lists render no height at all.
class StatusPillRow extends StatelessWidget {
  final List<StatusPillSpec> pills;

  const StatusPillRow({super.key, required this.pills});

  @override
  Widget build(BuildContext context) {
    if (pills.isEmpty) return const SizedBox.shrink();

    // Merge the ambient default style exactly like Text.build does, including
    // the system bold-text and letter/word-spacing overrides it applies on
    // top of `defaultTextStyle.style.merge(style)`; otherwise the measured
    // width drifts from the painted width and the pill's inner Row overflows
    // for users who enabled either setting.
    final defaultStyle = DefaultTextStyle.of(context).style;
    var labelStyle =
        defaultStyle.merge(ZType.body.copyWith(color: ZInk.soft(context)));
    var secondaryStyle = defaultStyle.merge(ZType.sub.copyWith(
      color: ZInk.soft(context),
      fontFeatures: const [FontFeature.tabularFigures()],
    ));
    if (MediaQuery.boldTextOf(context)) {
      const bold = TextStyle(fontWeight: FontWeight.bold);
      labelStyle = labelStyle.merge(bold);
      secondaryStyle = secondaryStyle.merge(bold);
    }
    final letterSpacing = MediaQuery.maybeLetterSpacingOverrideOf(context);
    final wordSpacing = MediaQuery.maybeWordSpacingOverrideOf(context);
    if (letterSpacing != null || wordSpacing != null) {
      final spacing = TextStyle(
        letterSpacing: letterSpacing,
        wordSpacing: wordSpacing,
      );
      labelStyle = labelStyle.merge(spacing);
      secondaryStyle = secondaryStyle.merge(spacing);
    }
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.maybeLocaleOf(context);

    // Same style merge, text scaler, direction and locale a Text would use,
    // so the measured width matches the painted width.
    double measure(InlineSpan span) {
      final painter = TextPainter(
        text: span,
        textDirection: textDirection,
        textScaler: textScaler,
        locale: locale,
        maxLines: 1,
      )..layout();
      return painter.width;
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final available = math.max(0.0, constraints.maxWidth - 24);
        final narrow = available < 640;
        final gap = narrow ? 4.0 : 8.0;
        final innerGap = narrow ? 4.0 : 6.0;

        final fullContent = <double>[];
        final compactContent = <double>[];
        for (final spec in pills) {
          final labelWidth = spec.label.isEmpty
              ? 0.0
              : measure(TextSpan(text: spec.label, style: labelStyle));
          final hasSecondary = spec.secondary != null;
          final secondaryWidth = hasSecondary
              ? measure(TextSpan(
                  style: secondaryStyle,
                  children: [spec.secondary!],
                ))
              : 0.0;
          fullContent.add(
            // left 8 + right 10 padding, 16dp icon.
            34 +
                (spec.label.isEmpty ? 0.0 : innerGap + labelWidth) +
                (hasSecondary ? innerGap + secondaryWidth : 0.0),
          );
          compactContent.add(
            34 + (hasSecondary ? innerGap + secondaryWidth : 0.0),
          );
        }
        final fullWidths = [
          for (final width in fullContent) math.max(zTouchWidth, width),
        ];
        final compactWidths = [
          for (final width in compactContent) math.max(zTouchWidth, width),
        ];

        final hiddenWidths = statusPillHiddenLabels(
          pills: pills,
          fullWidths: fullWidths,
          compactWidths: compactWidths,
          available: available,
          gap: gap,
        );
        final goalIndex = pills.indexWhere((p) => p.id == 'goal');

        // When the goal cap is narrower than the goal without its title but
        // still carrying the secondary copy, the secondary copy gives way to
        // the title (design 4.2 step 4). The hidden set is unchanged.
        var goalShowsSecondary = true;
        if (goalIndex >= 0 && hiddenWidths.goalMaxWidth != null) {
          goalShowsSecondary =
              hiddenWidths.goalMaxWidth! >= compactWidths[goalIndex];
        }

        final children = <Widget>[];
        for (var i = 0; i < pills.length; i++) {
          if (i > 0) children.add(SizedBox(width: gap));
          final spec = pills[i];
          final hidden = hiddenWidths.hidden.contains(spec.id);
          final limit = spec.id == 'goal' && hiddenWidths.goalMaxWidth != null
              ? hiddenWidths.goalMaxWidth!
              : hidden
                  ? compactWidths[i]
                  : math.min(fullWidths[i], _pillMaxWidth);
          children.add(_StatusPill(
            spec: spec,
            maxWidth: limit,
            labelVisible: !hidden && spec.label.isNotEmpty,
            showSecondary: i == goalIndex ? goalShowsSecondary : true,
            innerGap: innerGap,
            labelStyle: labelStyle,
            secondaryStyle: secondaryStyle,
          ));
        }

        // The row rides the transcript as its tail item: its gutter sits on
        // top, under the newest group, and the list's own bottom padding
        // closes the band.
        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: SizedBox(
            height: zTouchHeight,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: available),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: children,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _StatusPill extends StatelessWidget {
  final StatusPillSpec spec;
  final double maxWidth;
  final bool labelVisible;
  final bool showSecondary;
  final double innerGap;
  final TextStyle labelStyle;
  final TextStyle secondaryStyle;

  const _StatusPill({
    required this.spec,
    required this.maxWidth,
    required this.labelVisible,
    required this.showSecondary,
    required this.innerGap,
    required this.labelStyle,
    required this.secondaryStyle,
  });

  @override
  Widget build(BuildContext context) {
    final secondary = spec.secondary;
    final secondaryVisible = showSecondary && secondary != null;

    final visual = Container(
      height: 32,
      padding: const EdgeInsets.only(left: 8, right: 10),
      decoration: BoxDecoration(
        color: ZInk.inset(context),
        borderRadius: BorderRadius.circular(ZRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            spec.icon,
            size: 16,
            color: spec.iconColor ?? ZInk.soft(context),
          ),
          if (labelVisible) ...[
            SizedBox(width: innerGap),
            Flexible(
              child: Text(
                spec.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: labelStyle,
              ),
            ),
          ],
          if (secondaryVisible) ...[
            SizedBox(width: innerGap),
            Text.rich(
              TextSpan(style: secondaryStyle, children: [secondary]),
              maxLines: 1,
            ),
          ],
        ],
      ),
    );

    Widget child = ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: zTouchWidth,
        minHeight: zTouchHeight,
        maxWidth: math.max(zTouchWidth, maxWidth),
      ),
      child: Center(child: visual),
    );
    if (spec.onTap != null) {
      child = InkWell(
        onTap: spec.onTap,
        borderRadius: BorderRadius.circular(ZRadius.pill),
        child: child,
      );
    }
    final tooltip = spec.tooltip;
    if (tooltip != null && tooltip.isNotEmpty) {
      child = Tooltip(
        message: tooltip,
        excludeFromSemantics: true,
        child: child,
      );
    }
    // One semantics node per pill: the node carries the complete label,
    // the button flag and the tap action (the InkWell's semantics are
    // excluded, so this node must own the action for screen readers) and
    // the tooltip copy. The inner text is excluded so it is never read a
    // second time after the label.
    return Semantics(
      label: spec.semanticsLabel,
      excludeSemantics: true,
      button: spec.onTap == null ? null : true,
      onTap: spec.onTap,
      tooltip: tooltip == null || tooltip.isEmpty ? null : tooltip,
      child: child,
    );
  }
}

// ---------------------------------------------------------------------------
// Status pills — data derivation and the sheets
// ---------------------------------------------------------------------------

/// Visibility of the background-activity pill and its destroy-confirm
/// window (design §5). Owned by the chat page, not by [ChatStatusPills]: the
/// strip has two alternative mount points, so opening or closing the keyboard
/// rebuilds the pills' State and would otherwise restart the window.
///
/// [reconcile] runs inside the pills' builder and only writes fields; the
/// notification happens when the window elapses.
class BackgroundActivityGate extends ChangeNotifier {
  BackgroundActivityGate({required this.window});

  /// How long the pill survives after the running count reaches zero.
  final Duration window;

  /// Fires at the end of the window; the still-zero re-check runs there.
  late final ConfirmGate _destroyGate = ConfirmGate(
    window: window,
    onConfirmed: _onConfirmed,
  );

  bool _visible = false;

  /// The total seen by the latest [reconcile]; the callback re-checks it
  /// instead of reading conversation data.
  int _lastTotal = 0;

  /// Whether the activity pill should render. Written during build, so this
  /// is a plain field read, never a setState.
  bool get visible => _visible;

  /// Derives visibility from the current running total: anything running
  /// shows the pill immediately; zero starts the destroy window, but only
  /// once the pill was actually visible (an initial empty view must not arm
  /// it).
  void reconcile(int total) {
    _lastTotal = total;
    if (total > 0) {
      _destroyGate.observe(false);
      _visible = true;
      return;
    }
    if (_visible) _destroyGate.observe(true);
  }

  void _onConfirmed() {
    if (_lastTotal != 0) return;
    _visible = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _destroyGate.dispose();
    super.dispose();
  }
}

/// Official activity-pill tooltip pick: more than one non-empty kind → mixed;
/// else the single present kind. Zero kinds fall back to the agent copy,
/// matching the composer entry this pill replaced (it shows during the
/// destroy window, after every kind reached zero).
String _activityTooltip(
  BuildContext context,
  ({int bash, int workflow, int subagent}) counts,
) {
  final kinds = [
    counts.bash > 0,
    counts.workflow > 0,
    counts.subagent > 0,
  ].where((present) => present).length;
  if (kinds > 1) return tr(context, 'chat.bgSheet.tooltipMixed');
  if (counts.bash > 0) return tr(context, 'chat.bgSheet.tooltipTerminal');
  if (counts.workflow > 0) return tr(context, 'chat.bgSheet.tooltipWorkflow');
  return tr(context, 'chat.bgSheet.tooltipAgent');
}

/// Derives the goal / todo / git / activity pills from the conversation state
/// and the shared Git controller, and opens their bottom sheets (design §5
/// and §6). Activity visibility itself lives in [BackgroundActivityGate],
/// which the page owns across keyboard rebuilds.
class ChatStatusPills extends StatefulWidget {
  final ConversationState state;

  /// Pause / resume fallback when the host page passes no wrapper.
  final ConversationPort conversation;

  /// Pooled child-session view: the goal sheet's running-agent tiles.
  final SubagentFeed? feed;

  /// Shared workspace Git view (change pill + Git sheet).
  final GitWorkspaceController git;

  /// Forwarded to the Git review panel.
  final ChatPreview? preview;

  /// Chat-page navigation hooks (goal sheet agent drill-in).
  final ChatPageActions? actions;

  /// Page-owned visibility and destroy window of the activity pill; see
  /// [BackgroundActivityGate].
  final BackgroundActivityGate activity;

  /// Running background-work counts by kind, evaluated on every rebuild.
  final ({int bash, int workflow, int subagent}) Function() runningWorkCounts;

  /// Completed-but-unseen background activities (R4): the pill keeps
  /// showing while either something runs or this count is positive, and
  /// its copy distinguishes the three shapes (running only / completed
  /// only / both). The page owns the local read watermark.
  final int unreadCompletedCount;

  /// Unseen failed and stopped ended activities (activity-ended-rows R1/R2):
  /// the page computes them across terminal tasks, workflow runs and
  /// subagents, and adds them to the pill's visibility total.
  final ({int failed, int stopped}) unreadEnded;

  /// Opens the background-task sheet; null keeps the activity pill inert.
  final VoidCallback? onOpenBackgroundWorks;

  /// Side conversations keep the goal pill visible but inert (design §8).
  final bool sideChat;

  /// Under the keyboard the row renders no height: as transcript content it
  /// would otherwise spend the shrunk viewport. The widget stays mounted and
  /// keeps reconciling [activity], so the destroy window keeps its timing
  /// while nothing is painted.
  final bool suppressed;

  /// Page-owned wrappers: a suspended command becomes a notice there.
  final Future<void> Function(String sessionId)? onPauseGoal;
  final Future<void> Function(String sessionId)? onResumeGoal;

  const ChatStatusPills({
    super.key,
    required this.state,
    required this.conversation,
    required this.git,
    this.feed,
    this.preview,
    this.actions,
    required this.activity,
    required this.runningWorkCounts,
    this.unreadCompletedCount = 0,
    this.unreadEnded = (failed: 0, stopped: 0),
    this.onOpenBackgroundWorks,
    this.sideChat = false,
    this.suppressed = false,
    this.onPauseGoal,
    this.onResumeGoal,
  });

  @override
  State<ChatStatusPills> createState() => _ChatStatusPillsState();
}

class _ChatStatusPillsState extends State<ChatStatusPills> {
  /// Settings object discovered through the provider, listened to so a Git
  /// switch flip re-renders this mid-tree widget live (pushed routes are not
  /// rebuilt by the app root, unlike the home subtree).
  UiSettings? _settings;

  /// Guards the one-shot `ensureLoaded` (the switch off must issue no read).
  bool _loadRequested = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ui = UiSettingsProvider.of(context);
    if (!identical(ui, _settings)) {
      _settings?.removeListener(_onSettingsChanged);
      _settings = ui;
      _settings?.addListener(_onSettingsChanged);
    }
  }

  void _onSettingsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _settings?.removeListener(_onSettingsChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final gitEnabled = _settings?.gitToolsPanelEnabled ?? true;
    if (gitEnabled && !_loadRequested) {
      _loadRequested = true;
      // The trigger waits for the frame end: `reload` notifies its listeners
      // synchronously up front, and notifying during build trips a framework
      // assertion — the old pills row is still listening while the keyboard
      // swap rebuilds it. Read the controller into a local so the callback
      // never touches `widget` or `context`.
      final git = widget.git;
      WidgetsBinding.instance.addPostFrameCallback((_) => git.ensureLoaded());
    }
    // Follows the conversation, the pooled subagent view, the shared Git
    // controller and the page-owned activity gate (design §5 补充说明,
    // 重建来源).
    return AnimatedBuilder(
      animation: Listenable.merge(
        [widget.state, widget.feed, widget.git, widget.activity],
      ),
      // `_pills` runs before the suppression check: it is what reconciles
      // the activity gate.
      builder: (context, _) {
        final pills = _pills(context, gitEnabled);
        return StatusPillRow(pills: widget.suppressed ? const [] : pills);
      },
    );
  }

  List<StatusPillSpec> _pills(BuildContext context, bool gitEnabled) {
    final counts = widget.runningWorkCounts();
    final total = counts.bash + counts.workflow + counts.subagent;
    final ended = widget.unreadEnded;
    // The pill's visibility window covers running work, the unseen
    // completed activities (R4) AND the unseen ended failures/stops
    // (activity-ended-rows R1): any of them keeps it up, the page-owned gate
    // decides when it dies after every source drops to zero.
    widget.activity.reconcile(
      total + widget.unreadCompletedCount + ended.failed + ended.stopped,
    );
    final pills = <StatusPillSpec>[];
    final goal = _goalPill(context);
    if (goal != null) pills.add(goal);
    final todo = _todoPill(context);
    if (todo != null) pills.add(todo);
    if (gitEnabled) {
      final git = _gitPill(context);
      if (git != null) pills.add(git);
    }
    if (widget.activity.visible) {
      pills.add(_activityPill(context, counts, total));
    }
    return pills;
  }

  /// Goal pill (design §5): hidden when the goal or its title is empty; the
  /// elapsed copy only while active, the state copy for the other terminal
  /// states, the success check for a verified goal.
  StatusPillSpec? _goalPill(BuildContext context) {
    final goal = widget.state.goal;
    if (goal == null) return null;
    final title = '${goal['summaryTitle'] ?? goal['objective'] ?? ''}'.trim();
    if (title.isEmpty) return null;
    final status = '${goal['status'] ?? 'active'}';
    final verified = status == 'verified';
    final used = (goal['timeUsedSeconds'] as num?)?.toInt() ?? 0;
    String? secondary;
    if (status == 'active') {
      if (used > 0) {
        secondary = trP(context, 'chat.capsule.goal.elapsed',
            [goalDurationText(context, used)]);
      }
    } else {
      final key = switch (status) {
        'paused' => 'chat.capsule.goal.paused',
        'verifying' => 'chat.capsule.goal.verifying',
        'notSatisfied' => 'chat.capsule.goal.notSatisfied',
        'failed' => 'chat.capsule.goal.failed',
        _ => null,
      };
      if (key != null) secondary = tr(context, key);
    }
    return StatusPillSpec(
      id: 'goal',
      icon: verified ? ZSymbols.check_circle : ZSymbols.flag,
      iconColor: verified ? ZInk.successTone(context) : null,
      label: title,
      secondary: secondary == null ? null : TextSpan(text: secondary),
      semanticsLabel: secondary == null ? title : '$title $secondary',
      onTap: widget.sideChat ? null : () => _openGoalSheet(context),
    );
  }

  /// Todo pill (design §5): `plan.items` only — the goal iterations stay the
  /// goal sheet's own list.
  StatusPillSpec? _todoPill(BuildContext context) {
    final items = planItems(widget.state);
    if (items.isEmpty) return null;
    final done = items.where((item) => item['status'] == 'completed').length;
    final complete = done == items.length;
    final label = tr(context, planStepsLabelKey(items));
    final progress = '$done/${items.length}';
    return StatusPillSpec(
      id: 'todo',
      icon: complete ? ZSymbols.check_circle : ZSymbols.checklist,
      iconColor: complete ? ZInk.successTone(context) : null,
      label: label,
      secondary: TextSpan(text: progress),
      semanticsLabel: '$label $progress',
      onTap: () => showPlanStepsSheet(context, state: widget.state),
    );
  }

  /// Change pill (design §5): the same judgment order as before — a read
  /// error wins, then a missing Git install, then the non-repository verdict
  /// (no pill), then the workspace stats.
  StatusPillSpec? _gitPill(BuildContext context) {
    final state = gitPillState(context, widget.git);
    if (state == null) return null;
    final label = switch (state.kind) {
      'error' => tr(context, 'git.error.title'),
      'unavailable' => tr(context, 'git.empty.gitUnavailableTitle'),
      'changes' => trP(context, 'chat.files.changed', ['${state.fileCount}']),
      _ => tr(context, 'chat.statusPanel.clean'),
    };
    final statsText = state.stats?.toPlainText() ?? '';
    return StatusPillSpec(
      id: 'git',
      icon: state.kind == 'error' ? ZSymbols.error : ZSymbols.account_tree,
      label: label,
      secondary: state.stats,
      semanticsLabel: statsText.isEmpty ? label : '$label $statsText',
      onTap: () => showGitStatusSheet(
        context,
        controller: widget.git,
        preview: widget.preview,
      ),
    );
  }

  /// Activity pill (R4, activity-ended-rows §5.2): five copy shapes. With
  /// something running the running copy wins (a mixed line when completed
  /// activities are unseen too); otherwise an unseen failure outranks
  /// unseen completions (official order), a lone stop reads `活跃` +
  /// `已停止`, and the completed count is the fallback. Visible copy,
  /// semantics label and tooltip share the branch so TalkBack and
  /// long-press never disagree.
  StatusPillSpec _activityPill(
    BuildContext context,
    ({int bash, int workflow, int subagent}) counts,
    int total,
  ) {
    final unread = widget.unreadCompletedCount;
    final ended = widget.unreadEnded;
    if (total > 0 && unread > 0) {
      return StatusPillSpec(
        id: 'activity',
        icon: ZSymbols.smart_toy,
        label: trP(context, 'chat.capsule.activity.mixed', [
          '$total',
          '$unread',
        ]),
        semanticsLabel: trP(context, 'chat.bgSheet.ariaMixed', [
          '$total',
          '$unread',
        ]),
        tooltip: tr(context, 'chat.bgSheet.tooltipMixedKinds'),
        onTap: widget.onOpenBackgroundWorks,
      );
    }
    if (total == 0 && ended.failed > 0) {
      return StatusPillSpec(
        id: 'activity',
        icon: ZSymbols.smart_toy,
        label: trP(context, 'chat.capsule.activity.failed', [
          '${ended.failed}',
        ]),
        semanticsLabel: trP(context, 'chat.bgSheet.ariaFailed', [
          '${ended.failed}',
        ]),
        tooltip: tr(context, 'chat.bgSheet.tooltipFailed'),
        onTap: widget.onOpenBackgroundWorks,
      );
    }
    if (unread > 0) {
      return StatusPillSpec(
        id: 'activity',
        icon: ZSymbols.smart_toy,
        label: trP(context, 'chat.capsule.activity.completed', ['$unread']),
        semanticsLabel:
            trP(context, 'chat.bgSheet.ariaCompleted', ['$unread']),
        tooltip: tr(context, 'chat.bgSheet.tooltipCompleted'),
        onTap: widget.onOpenBackgroundWorks,
      );
    }
    if (total == 0 && ended.stopped > 0) {
      return StatusPillSpec(
        id: 'activity',
        icon: ZSymbols.smart_toy,
        label: tr(context, 'chat.capsule.activityLabel'),
        secondary: TextSpan(text: tr(context, 'chat.capsule.activity.stopped')),
        semanticsLabel: tr(context, 'chat.bgSheet.ariaStopped'),
        tooltip: tr(context, 'chat.bgSheet.tooltipStopped'),
        onTap: widget.onOpenBackgroundWorks,
      );
    }
    final aria = trP(context, 'chat.bgSheet.aria', [
      '${counts.bash}',
      '${counts.workflow}',
      '${counts.subagent}',
      '$total',
    ]);
    return StatusPillSpec(
      id: 'activity',
      icon: ZSymbols.smart_toy,
      label: tr(context, 'chat.capsule.activity.running'),
      secondary: TextSpan(text: '$total'),
      semanticsLabel: aria,
      tooltip: _activityTooltip(context, counts),
      onTap: widget.onOpenBackgroundWorks,
    );
  }

  /// Goal sheet (design §6): the panel supplies the header, the title row,
  /// the original-text block, the step list and the running agents; the
  /// sheet supplies the outer margin. [GoalPanel] follows the conversation
  /// while the sheet is open.
  Future<void> _openGoalSheet(BuildContext context) {
    return showZSheet<void>(
      context,
      useRootNavigator: false,
      isScrollControlled: true,
      builder: (sheetCtx) => zSheetScaffold(
        sheetCtx,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(ZSpacing.screen, 0,
              ZSpacing.screen, ZSpacing.screen),
          child: GoalPanel(
            state: widget.state,
            feed: widget.feed,
            onPauseGoal: (sid) =>
                widget.onPauseGoal?.call(sid) ??
                widget.conversation.conversationCommands.pauseGoal(sid),
            onResumeGoal: (sid) =>
                widget.onResumeGoal?.call(sid) ??
                widget.conversation.conversationCommands.resumeGoal(sid),
            onOpenAgent: _openAgent(sheetCtx),
          ),
        ),
      ),
    );
  }

  /// Agent drill-in of the goal sheet — the same wiring the inline panel had
  /// before its removal. Uses the sheet's own context: the pills row's State
  /// is rebuilt when the keyboard opens or closes, while the sheet stays up.
  void Function(Map<String, dynamic>)? _openAgent(BuildContext context) {
    final feed = widget.feed;
    final open = widget.actions?.openSubagent;
    if (feed == null || open == null) return null;
    return (agent) => open(
          context,
          feed,
          childSessionId: agent['childSessionId'] as String?,
          title: agent['title'] as String?,
          subagentType: agent['subagentType'] as String?,
          workId: agent['agentId'] as String?,
          parentSessionId: widget.state.snapshot?['sessionId'] as String?,
          running: true,
          stopControl: subagentStopControlOf(agent),
        );
  }
}
