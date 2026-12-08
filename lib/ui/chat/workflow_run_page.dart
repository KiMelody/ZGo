// Workflow run detail page (design 11-03 §4, controls 11-24 §3).
//
// Data priority: the live session mirror (`ConversationState.workflowRuns`)
// wins for status/progress/phases/nodes/actors/questions/artifacts/reports;
// the `get_workflow_run` tool display is the fallback snapshot (rich actor
// fields, logs, health, full result) and becomes the only source when the
// run was evicted from the mirror. With an injected [ConversationPort] the
// page also backfills a missing mirror run and a run without artifacts
// through the R2 reads, and renders cancel / resume / settings controls for
// the statuses the official run pane allows. Without a port (null
// conversation or sessionId) the page stays read-only, exactly as before.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../protocol/conversation_commands.dart';
import '../../protocol/conversation_state.dart';
import '../../protocol/conversation_transport.dart';
import '../../protocol/workflow_run_display.dart';
import '../../state/device_session.dart';
import '../model_option_field.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/pressable.dart';
import '../widgets/sheet_scaffold.dart';
import 'timeline.dart';
import 'workflow_card.dart';

String? _nonEmpty(String? value) {
  final trimmed = (value ?? '').trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// One workflow run, opened from a chat tool card (or the management
/// sheet). [display] is the raw tool payload when the entry point had one
/// (create/resume/get); [title] is the already-resolved run name and
/// [workStartedAt]/[workEndedAt] the parent background-work bounds when
/// known.
class WorkflowRunPage extends StatefulWidget {
  final ConversationState state;
  final String runId;
  final Map<String, dynamic>? display;
  final String? title;
  final int? workStartedAt;
  final int? workEndedAt;

  /// Live conversation port for the R1 controls (cancel / resume / settings)
  /// and the R2 fallback reads. Null — or a null/empty [sessionId] — keeps
  /// the page strictly read-only (the pre-control behavior, preserved for
  /// surfaces that carry no port).
  final ConversationPort? conversation;

  /// Session the run belongs to; controls and fallback reads address it.
  final String? sessionId;

  /// Subagent-model candidates loaded when the settings sheet opens (the
  /// chat page reads them from [WorkspaceContextPort.modelProviderCatalog]).
  /// Null or failing/empty answers fall back to manual text input.
  final Future<List<String>> Function()? loadAvailableModels;

  /// Run summary handed to a replacement page when the successor run is not
  /// in the session mirror yet (task 12-04 §2.2). The mirror keeps priority
  /// once its entry arrives; null renders the existing fallback chain.
  final Map<String, dynamic>? initialRun;

  /// Test seam (task 12-04 header concurrency R3): source of "now" for the
  /// cooldown estimate (first-seen stamp and expiry). Production reads the
  /// wall clock; tests inject a fixed instant so nothing here depends on
  /// real time.
  @visibleForTesting
  final DateTime Function()? clock;

  const WorkflowRunPage({
    super.key,
    required this.state,
    required this.runId,
    this.display,
    this.title,
    this.workStartedAt,
    this.workEndedAt,
    this.conversation,
    this.sessionId,
    this.loadAvailableModels,
    this.initialRun,
    this.clock,
  });

  @override
  State<WorkflowRunPage> createState() => _WorkflowRunPageState();
}

class _WorkflowRunPageState extends State<WorkflowRunPage> {
  ConversationState get state => widget.state;
  String get runId => widget.runId;
  Map<String, dynamic>? get display => widget.display;
  String? get title => widget.title;
  int? get workStartedAt => widget.workStartedAt;
  int? get workEndedAt => widget.workEndedAt;

  ConversationPort? get _conversation => widget.conversation;

  String get _sessionId => widget.sessionId ?? '';

  /// R2 fallback run fetched when the session mirror does not contain this
  /// run (older than the subscription window / paged out). Null when the
  /// mirror holds it or the read answered nothing.
  Map<String, dynamic>? _fallbackRunRaw;

  /// R2 fallback artifact list; mirror entries keep priority and these fill
  /// the ids the run snapshot did not carry.
  List<Map<String, dynamic>> _fallbackArtifacts = const [];

  /// Local reentrancy guards of the R1 controls (one control at a time) plus
  /// their mounted checks after every await.
  bool _busy = false;

  /// First-seen stamps of the run's `concurrency` map instances (task 12-04
  /// R3). Keyed by object identity: the mirror shallow-merges, so a patch
  /// without `concurrency` keeps the instance (and its stamp), while any
  /// replacement starts a new cooldown estimate.
  final Expando<int> _cooldownFirstSeen = Expando<int>();

  /// 1s ticker while a cooldown hint is on screen (the official page refreshes
  /// the clock every second and drops the hint once the estimate passes).
  Timer? _cooldownTicker;

  /// Test seam (chat-conventions §15 discipline): armed only while the
  /// header renders a cooldown hint; unmounting cancels it.
  @visibleForTesting
  bool get cooldownTickerArmed => _cooldownTicker != null;

  @override
  void initState() {
    super.initState();
    // The caller may hand the successor run over when the mirror has not
    // carried it yet (task 12-04 §2.2): the page renders its header
    // immediately and the mirror takes over once its entry arrives.
    _fallbackRunRaw = widget.initialRun;
    _scheduleFallbackReads();
  }

  /// R2 fallback reads (design 11-24 §3.2): mirror without the target run →
  /// fetch the run summaries; mirror run without artifacts → fetch the
  /// artifact list. Failures degrade silently (the transport answers an
  /// empty list), so the mirror surface never breaks.
  void _scheduleFallbackReads() {
    final conversation = _conversation;
    final sessionId = _sessionId;
    if (conversation == null || sessionId.isEmpty) return;
    final mirror = state.workflowRuns.byRunId(runId);
    // A handed-over `initialRun` already paid this list read (the
    // replacement page's pre-read) — do not repeat it.
    if (mirror == null && _fallbackRunRaw == null) {
      unawaited(_loadFallbackRun(conversation, sessionId));
    }
    if (mirror == null || mirror.artifacts.isEmpty) {
      unawaited(_loadFallbackArtifacts(conversation, sessionId));
    }
  }

  Future<void> _loadFallbackRun(
    ConversationPort conversation,
    String sessionId,
  ) async {
    final runs = await conversation.fetchWorkflowRuns(sessionId, limit: 64);
    if (!mounted) return;
    for (final raw in runs) {
      if ('${raw['runId'] ?? ''}' != runId) continue;
      setState(() => _fallbackRunRaw = raw);
      return;
    }
  }

  Future<void> _loadFallbackArtifacts(
    ConversationPort conversation,
    String sessionId,
  ) async {
    final artifacts = await conversation.fetchWorkflowRunArtifacts(
      sessionId,
      runId: runId,
    );
    if (!mounted || artifacts.isEmpty) return;
    setState(() => _fallbackArtifacts = artifacts);
  }

  /// Mirror first, R2 fallback second. A mirror run carries live status and
  /// deltas; the fetched summary only backfills a run the mirror lacks.
  WorkflowRun? _effectiveRun() {
    final mirror = state.workflowRuns.byRunId(runId);
    if (mirror != null) return mirror;
    final raw = _fallbackRunRaw;
    return raw == null ? null : WorkflowRun(raw);
  }

  /// Artifacts by `id`: the mirror's live snapshot wins, the RPC fills the
  /// members only it carries (`versions` / `sourcePath` / `description`) and
  /// contributes artifacts the run snapshot did not list. The V4 artifact
  /// schema keeps `bytes` in the last `versions` entry, so the merged map is
  /// normalized to the top-level member [WorkflowArtifact.bytes] reads.
  List<WorkflowArtifact> _artifactsOf(WorkflowViewData data) {
    final mirror = data.artifacts.map((a) => a.raw).toList();
    final rpc = _fallbackArtifacts;
    if (rpc.isEmpty) return data.artifacts;
    // Copy the mirror maps: the state layer's raw run maps must not gain
    // members from a page-local merge.
    final byId = <String, Map<String, dynamic>>{
      for (final raw in mirror)
        if ('${raw['id'] ?? ''}'.isNotEmpty)
          '${raw['id']}': Map<String, dynamic>.of(raw),
    };
    final merged = <Map<String, dynamic>>[...byId.values];
    for (final raw in rpc) {
      final id = '${raw['id'] ?? ''}';
      if (id.isEmpty) continue;
      final existing = byId[id];
      if (existing == null) {
        final copy = Map<String, dynamic>.of(raw);
        merged.add(copy);
        byId[id] = copy;
        continue;
      }
      for (final key in const [
        'kind',
        'title',
        'description',
        'contentType',
        'sourcePath',
        'versions',
        'itemCount',
        'version',
        'primary',
      ]) {
        if (existing[key] == null && raw[key] != null) {
          existing[key] = raw[key];
        }
      }
    }
    return [for (final raw in merged) WorkflowArtifact(_withBytes(raw))];
  }

  /// `bytes ?? versions?.last?['bytes']` — the official web read
  /// (`f4`) of the V4 artifact size.
  Map<String, dynamic> _withBytes(Map<String, dynamic> raw) {
    if (raw['bytes'] is num) return raw;
    final versions = raw['versions'];
    if (versions is! List || versions.isEmpty) return raw;
    final last = versions.last;
    if (last is! Map || last['bytes'] is! num) return raw;
    return Map<String, dynamic>.from(raw)..['bytes'] = last['bytes'];
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        state,
        if (_conversation != null) _conversation!,
      ]),
      builder: (context, _) {
        // Re-read the mirror on every notification: a `workflowRun.updated`
        // delta must repaint status/phases/nodes/actors without re-opening
        // the page; a capability flip on the port hides a control in place.
        final run = _effectiveRun();
        final snapshot = WorkflowRunDisplay.tryParse(display);
        final baseData = WorkflowViewData(run: run, display: snapshot);
        final data = WorkflowViewData(
          run: run,
          display: snapshot,
          artifactsOverride: _artifactsOf(baseData),
        );

        if (data.run == null && !data.hasSnapshot) {
          _syncCooldownTicker(false);
          return Scaffold(
            appBar: AppBar(
              title: Text(
                _pageTitle(context, data),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(ZSpacing.emptyState),
                child: Text(
                  tr(context, 'chat.workflowDetail.notInSession'),
                  textAlign: TextAlign.center,
                  style: ZType.sub.copyWith(color: ZInk.faint(context)),
                ),
              ),
            ),
          );
        }

        return Scaffold(
          appBar: AppBar(
            title: Text(
              _pageTitle(context, data),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            actions: _appBarActions(context, data),
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: zContentMaxWidth),
              child: ListView(
                padding: zScreenPadding(context, bottom: 32),
                children: [
                  if (data.isDisplayOnly) _snapshotBanner(context, data),
                  _statusHeader(context, data),
                  if ((data.run?.supersededBy ?? '').isNotEmpty) ...[
                    _successorEntry(context, data.run!.supersededBy!),
                  ],
                  ..._progressSection(context, data),
                  ..._questionsSection(context, data),
                  ..._phasesSection(context, data),
                  ..._agentsSection(context, data),
                  ..._resultSection(context, data),
                  ..._artifactsSection(context, data),
                  ..._reportsSection(context, data),
                  ..._logsSection(context, data),
                  ..._healthSection(context, data),
                  if (data.truncated)
                    _caption(
                      context,
                      tr(context, 'chat.workflowDetail.truncated'),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ---------------------------------------------------------------- header

  String _pageTitle(BuildContext context, WorkflowViewData data) {
    final given = _nonEmpty(title);
    if (given != null) return given;
    final label = _nonEmpty(data.display?.label);
    if (label != null) return label;
    return tr(context, 'chat.workflowDetail.titleFallback');
  }

  /// Snapshot-only badge: the mirror no longer holds the run (evicted or
  /// predating this session), so the whole page is a tool snapshot.
  Widget _snapshotBanner(BuildContext context, WorkflowViewData data) {
    final tone = ZInk.warningTone(context);
    final parts = <String>[
      tr(context, 'chat.workflowDetail.snapshotOnly'),
      if (data.generatedAt != null)
        trP(context, 'chat.workflowDetail.snapshotAge', [
          relativeTime(context, data.generatedAt!),
        ]),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: ZTile.seam),
      child: _NoticeStrip(
        icon: ZSymbols.history,
        fill: tone,
        foreground: tone,
        text: parts.join(' · '),
      ),
    );
  }

  Widget _statusHeader(BuildContext context, WorkflowViewData data) {
    final chips = <Widget>[
      if (data.status.isNotEmpty)
        _chip(
          context,
          _statusLabel(context, data.status),
          _statusColor(context, data.status),
        ),
      if (data.stopReason != null)
        _chip(
          context,
          _stopReasonLabel(context, data.stopReason!),
          ZInk.warningTone(context),
        ),
      if (data.resumable)
        _chip(
          context,
          tr(context, 'chat.workflowDetail.resumable'),
          ZInk.successTone(context),
        ),
      if (data.possiblyInterrupted)
        _chip(
          context,
          tr(context, 'chat.workflowDetail.possiblyInterrupted'),
          ZInk.warningTone(context),
        ),
    ];
    final run = data.run;
    if (run != null) {
      final concurrency = _concurrencyChip(context, run);
      if (concurrency != null) chips.add(concurrency);
    } else {
      _syncCooldownTicker(false);
    }
    final elapsedMs = _elapsedMs(data);
    final spentTokens = run != null && run.spentTokens > 0
        ? run.spentTokens
        : (data.display?.usage?.spentTokens ?? 0);
    final meta = <String>[
      if (elapsedMs != null)
        trP(context, 'chat.turn.worked', [
          _formatDuration(context, elapsedMs),
        ]),
      if (spentTokens > 0)
        trP(context, 'chat.workflowCard.tokens', [
          compactTokens(context, spentTokens),
        ]),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: ZTile.seam),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (chips.isNotEmpty)
            Wrap(spacing: 6, runSpacing: 6, children: chips),
          if (meta.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              meta.join(' · '),
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
          ],
        ],
      ),
    );
  }

  Widget _chip(BuildContext context, String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(ZRadius.pill),
      ),
      child: Text(
        text,
        style: ZType.caption.copyWith(
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- controls

  /// Live R1 controls (design 11-24 §3.1, moved to the AppBar per §3.4.1):
  /// settings on a not-completed, not-superseded run, cancel on a running run,
  /// resume on a resumable / stopped-not-superseded run — each additionally
  /// gated by its capability flag so a desktop refusing a command never shows
  /// a dead entry. A port-less page renders nothing here (the historical
  /// read-only surface).
  List<Widget> _appBarActions(
    BuildContext context,
    WorkflowViewData data,
  ) {
    final conversation = _conversation;
    final sessionId = _sessionId;
    if (conversation == null || sessionId.isEmpty) return const [];
    final run = data.run;
    // Controls require a run object — the mirror's live entry, or the one
    // the R2 list read backfilled. A display-only snapshot without either
    // shows no controls: the official predicates read the run object, and
    // a cancel/resume/amend on a run the session does not know would answer
    // not_found.
    final canCancel = run != null &&
        data.status == 'running' &&
        conversation.workflowCancelSupported;
    final canResume = run != null &&
        (run.resumable ||
            (data.status == 'stopped' && run.stopReason != 'superseded')) &&
        conversation.workflowResumeSupported;
    final canConfigure = run != null &&
        data.status != 'completed' &&
        run.supersededBy == null &&
        conversation.workflowAmendSettingsSupported;
    return [
      if (canConfigure)
        IconButton(
          tooltip: tr(context, 'chat.workflowRun.settings'),
          onPressed: _busy ? null : _openSettings,
          icon: const Icon(ZSymbols.tune),
        ),
      if (canCancel)
        IconButton(
          tooltip: tr(context, 'chat.workflowRun.cancel'),
          onPressed: _busy ? null : _confirmCancel,
          icon: Icon(ZSymbols.stop_circle, color: ZInk.dangerTone(context)),
        ),
      if (canResume)
        IconButton(
          tooltip: tr(context, 'chat.workflowRun.resume'),
          onPressed: _busy ? null : _resume,
          icon: const Icon(ZSymbols.play_arrow),
        ),
    ];
  }

  /// Opens the page of [target] run in place (task 12-04 §2.1/§2.2). Safe to
  /// call unguarded: a blank/current target or an unmounted State returns.
  ///
  /// The new page carries only run-independent parameters — `display`,
  /// `workStartedAt` and `workEndedAt` describe the OLD run and must go over
  /// as explicit nulls, or the successor page would render the old run's
  /// phases, logs and elapsed time.
  ///
  /// When the mirror does not carry [target] yet, the run list is read once
  /// (events and command acks travel separate channels — the successor may
  /// not be mirrored at ack time) and its entry becomes `initialRun`, so the
  /// page renders immediately instead of flashing the "not in session"
  /// empty state. Port-less pages (test-only) skip the read and still
  /// replace.
  Future<void> _openRun(String target, {String? title}) async {
    if (!mounted) return;
    final trimmed = target.trim();
    if (trimmed.isEmpty || trimmed == runId) return;
    Map<String, dynamic>? initialRun;
    String? resolvedTitle = title;
    final conversation = _conversation;
    final sessionId = _sessionId;
    if (conversation != null && sessionId.isNotEmpty) {
      if (state.workflowRuns.byRunId(trimmed) == null) {
        final runs = await conversation.fetchWorkflowRuns(sessionId, limit: 64);
        if (!mounted) return;
        for (final raw in runs) {
          if ('${raw['runId'] ?? ''}' == trimmed) {
            initialRun = raw;
            break;
          }
        }
      }
    }
    // Mirror first (its entry may have arrived during the read), the
    // pre-read summary second; workflowRunName's step 3 then reads the
    // launch turnHeader's `name`.
    var toolCallId =
        '${state.workflowRuns.byRunId(trimmed)?.raw['toolCallId'] ?? ''}'.trim();
    if (toolCallId.isEmpty) {
      toolCallId = '${initialRun?['toolCallId'] ?? ''}'.trim();
    }
    resolvedTitle ??= workflowRunName(
      rows: state.rows,
      runId: trimmed,
      toolCallId: toolCallId.isEmpty ? null : toolCallId,
    );
    Navigator.of(context).pushReplacement(
      zRoute(
        (_) => WorkflowRunPage(
          state: state,
          runId: trimmed,
          title: resolvedTitle,
          conversation: conversation,
          sessionId: widget.sessionId,
          loadAvailableModels: widget.loadAvailableModels,
          initialRun: initialRun,
          // Explicit nulls: the old run's snapshot and work bounds.
          display: null,
          workStartedAt: null,
          workEndedAt: null,
        ),
      ),
    );
  }

  /// Successor entry under the status header (task 12-04 §2.4, mock 2-a):
  /// one tappable line, name resolved by [_openRun]. A plain Icon inside
  /// [ZPressRow] — no IconButton/ButtonStyleButton (the page tests count
  /// those). Pure navigation, so it works on port-less read-only pages too.
  Widget _successorEntry(BuildContext context, String supersededBy) {
    return Padding(
      padding: const EdgeInsets.only(bottom: ZTile.seam),
      child: Semantics(
        label: tr(context, 'chat.workflowRun.openSuccessor'),
        button: true,
        // One node owns the row (the row's copy is excluded from it) and the
        // tap action, so the screen reader reads the label once and can
        // activate the entry.
        onTap: () => _openRun(supersededBy),
        excludeSemantics: true,
        child: ZPressRow(
          onTap: () => _openRun(supersededBy),
          child: SizedBox(
            height: zTouchHeight,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    tr(context, 'chat.workflowRun.openSuccessor'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.body.copyWith(
                      color: ZInk.accentText(context),
                    ),
                  ),
                ),
                Icon(
                  ZSymbols.chevron_right,
                  size: 18,
                  color: ZInk.faint(context),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Cancel with the stop-confirm dialog (official run pane stop hint:
  /// "You can resume later; finished steps are kept."). `workId` is the
  /// run's `runId` (official 4.0.0 convention, design §3.1 R-05).
  Future<void> _confirmCancel() async {
    final conversation = _conversation;
    final sessionId = _sessionId;
    final run = _effectiveRun();
    if (conversation == null || sessionId.isEmpty || run == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr(dialogContext, 'chat.workflowRun.cancelConfirmTitle')),
        content: Text(tr(dialogContext, 'chat.workflowRun.cancelConfirmBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr(dialogContext, 'common.cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr(dialogContext, 'chat.workflowRun.cancel')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _busy) return;
    setState(() => _busy = true);
    try {
      final ack = await conversation.cancelWorkflowRun(
        sessionId,
        workId: run.runId,
      );
      if (!mounted) return;
      _reportRejection(ack, 'cancel');
    } catch (e) {
      if (!mounted) return;
      _toast(trP(context, 'chat.workflowRun.actionFailed', ['$e']));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Resume a stopped run. The page sends no `name`: the official front end
  /// passes the run name, but it only rides the resume's tracking record —
  /// the resume itself does not depend on it, and this page has no
  /// authoritative name for a mirror-only run (the card `title` is a display
  /// label and may be a fallback). A successful ack carries the new `runId`;
  /// the caller stays on this run — the mirror delta repaints it.
  Future<void> _resume() async {
    final conversation = _conversation;
    final sessionId = _sessionId;
    final run = _effectiveRun();
    if (conversation == null || sessionId.isEmpty || run == null || _busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      final ack = await conversation.resumeWorkflowRun(
        sessionId,
        workId: run.runId,
      );
      if (!mounted) return;
      _reportRejection(ack, 'resume');
    } catch (e) {
      if (!mounted) return;
      _toast(trP(context, 'chat.workflowRun.actionFailed', ['$e']));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Settings sheet (official `DNn`/`ONn` popover equivalent): max
  /// concurrency (minimum 1) and an optional subagent model. The model list
  /// loads lazily from [WorkflowRunPage.loadAvailableModels]; an empty or
  /// failing answer (or no loader) degrades to manual text input prefilled
  /// with the run's stored model without its `$level` suffix. Initial values
  /// follow the official `V8t`: the run's stored model (trimmed, the level
  /// dropped for comparison, empty = session model) and the first positive
  /// intent among `concurrency.limit`, `concurrencyCeiling`,
  /// `concurrency.ceiling` — never `cap`, which is the throttled effective
  /// limit and would silently lower the bound when only the model changes.
  /// The sheet diffs against those initials (`U8t`): only changed fields
  /// reach the port, and an unchanged draft sends nothing.
  Future<void> _openSettings() async {
    final run = _effectiveRun();
    if (run == null || _busy) return;
    final currentLimit = _positiveInt(run.concurrency?['limit']) ??
        _positiveInt(run.raw['concurrencyCeiling']) ??
        _positiveInt(run.concurrency?['ceiling']);
    final result = await showZSheet<_WorkflowSettingsResult>(
      context,
      useRootNavigator: false,
      isScrollControlled: true,
      builder: (sheetContext) => _WorkflowSettingsSheet(
        initialLimit: currentLimit,
        initialModel: run.subagentModel,
        status: run.status,
        loadModels: widget.loadAvailableModels,
      ),
    );
    if (result == null || !mounted || _busy) return;
    setState(() => _busy = true);
    try {
      final ack = await _conversation!.amendWorkflowRunSettings(
        _sessionId,
        workId: run.runId,
        maxConcurrency: result.maxConcurrency,
        subagentModel: result.subagentModel,
        useSessionModel: result.useSessionModel,
      );
      if (!mounted) return;
      if (_reportRejection(ack, 'settings')) return;
      // R1 (task 12-04 §2.3): the ack carries the run to display after the
      // command. A different runId means the desktop stopped the old run and
      // launched a successor — swap the page in place. An equal id (a
      // concurrency-only change) or a missing/blank id keeps the page.
      final ackResult = ack['result'];
      if (ackResult is Map) {
        final target = '${ackResult['runId'] ?? ''}'.trim();
        if (target.isNotEmpty && target != runId) {
          await _openRun(target, title: widget.title);
        }
      }
    } catch (e) {
      if (!mounted) return;
      _toast(trP(context, 'chat.workflowRun.actionFailed', ['$e']));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Official `unr` / `J8t` rejection classification: accepted / noop pass
  /// silently (the effect arrives through mirror deltas); a rejected ack
  /// resolves to an official copy key by `reasonCode` — capability-unsupported
  /// first, then the action's rejection prefix with a known suffix, otherwise
  /// the action's `generic` copy carrying the original code. `start_failed`
  /// carries the ack `message` (falling back to the code). Transport
  /// exceptions keep the `actionFailed` surface at the call site.
  ///
  /// Returns true when the ack was rejected or capability-unsupported — the
  /// settings path uses it to skip the successor-run read.
  bool _reportRejection(Map<String, dynamic> ack, String action) {
    if (!isCapabilityUnsupportedAck(ack) && !ackRejected(ack)) return false;
    const prefixes = {
      'cancel': 'fault.command.backgroundWorkCancelRejected.',
      'resume': 'fault.command.workflowRunResumeRejected.',
      'settings': 'fault.command.workflowRunSettingsRejected.',
    };
    const knownSuffixes = {
      'cancel': {'not_found', 'not_running', 'cancel_not_supported'},
      'resume': {
        'not_found',
        'not_resumable',
        'superseded',
        'already_running',
        'script_missing',
        'script_mismatch',
        'compile_failed',
      },
      'settings': {
        'not_found',
        'not_configurable',
        'unchanged',
        'script_missing',
        'model_unavailable',
        'compile_failed',
        'missing_boundaries',
        'start_failed',
      },
    };
    final reasonCode = ack['reasonCode'];
    var reason = 'generic';
    if (reasonCode == commandCapabilityUnsupportedReasonCode) {
      reason = 'unsupported';
    } else if (reasonCode is String &&
        reasonCode.startsWith(prefixes[action]!)) {
      final suffix = reasonCode.substring(prefixes[action]!.length);
      if (knownSuffixes[action]!.contains(suffix)) reason = suffix;
    }
    final code = '${ack['reasonCode'] ?? ack['status']}';
    final key = 'chat.workflowRun.rejection.$action.$reason';
    final arg = reason == 'start_failed'
        ? '${ack['message'] ?? code}'
        : code;
    _toast(trP(context, key, [arg]));
    return true;
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  int? _positiveInt(Object? value) {
    final n = value is num ? value.toInt() : null;
    return n != null && n > 0 ? n : null;
  }

  /// Elapsed time: the caller's work bounds first; the snapshot's phase
  /// windows (earliest `enteredAt` → latest `exitedAt`) are the fallback for
  /// chat-entry pages that carry no work timestamps (PRD R2.1). A span that
  /// is not positive renders nothing.
  int? _elapsedMs(WorkflowViewData data) {
    if (workStartedAt != null && workEndedAt != null) {
      final span = workEndedAt! - workStartedAt!;
      return span > 0 ? span : null;
    }
    final phases = data.display?.phases;
    if (phases == null || phases.isEmpty) return null;
    int? start;
    int? end;
    for (final phase in phases) {
      final enteredAt = phase.enteredAt;
      final exitedAt = phase.exitedAt;
      if (enteredAt != null && (start == null || enteredAt < start)) {
        start = enteredAt;
      }
      if (exitedAt != null && (end == null || exitedAt > end)) {
        end = exitedAt;
      }
    }
    if (start == null || end == null || end <= start) return null;
    return end - start;
  }

  /// Header concurrency chip (official `dkn` / `ukn`, task 12-04 R2): only
  /// while the run may still take settings (pending / running / errored, or
  /// stopped without a successor) and only when the effective cap sits below
  /// the configured bound or the bound itself is non-default. Everything
  /// reads the run object — the snapshot's health concurrency is rendered in
  /// [_healthSection] instead. R3 appends the estimated cooldown end and
  /// drives the 1s ticker that drops it once the estimate passes.
  Widget? _concurrencyChip(BuildContext context, WorkflowRun run) {
    if (!_configurableStatus(run)) {
      _syncCooldownTicker(false);
      return null;
    }
    final raw = run.raw['concurrency'];
    if (raw is! Map) {
      _syncCooldownTicker(false);
      return null;
    }
    final concurrency = raw.cast<String, dynamic>();
    final ceiling = _positiveInt(concurrency['ceiling']);
    final limit = _positiveInt(concurrency['limit']);
    final cap = _positiveInt(concurrency['cap']);
    final bound = limit ?? ceiling;
    if (cap == null || bound == null) {
      _syncCooldownTicker(false);
      return null;
    }
    final shown = cap < bound ? cap : bound;
    // No hint when nothing is throttled and the bound is the default.
    if (shown >= bound && bound == ceiling) {
      _syncCooldownTicker(false);
      return null;
    }
    final text = trP(context, 'chat.workflowRun.concurrencyLabel', ['$shown']);
    final cooldownMs = _positiveInt(concurrency['cooldownMs']);
    final end = cooldownMs == null ? null : _cooldownEnd(raw, cooldownMs);
    final cooldown = end != null && end.isAfter(_now())
        ? trP(context, 'chat.workflowRun.concurrencyCooldown', [
            _clockLabel(end),
          ])
        : null;
    _syncCooldownTicker(cooldown != null);
    return _chip(
      context,
      cooldown == null ? text : '$text · $cooldown',
      ZInk.warningTone(context),
    );
  }

  /// Official `pU`: settings can still be amended on pending / running /
  /// errored runs, and on stopped runs that were not superseded.
  bool _configurableStatus(WorkflowRun run) {
    switch (run.status) {
      case 'pending':
      case 'running':
      case 'errored':
        return true;
      case 'stopped':
        return run.supersededBy == null && run.stopReason != 'superseded';
    }
    return false;
  }

  /// Estimated cooldown end: the first local sighting of this `concurrency`
  /// map instance + `cooldownMs` (official `firstSeen` WeakMap, R3). Keyed on
  /// [WorkflowRun.raw]'s member identity — the `concurrency` getter casts a
  /// fresh view on every call and would never match.
  DateTime _cooldownEnd(Map<dynamic, dynamic> rawConcurrency, int ms) {
    final seen = _cooldownFirstSeen[rawConcurrency] ??=
        _now().millisecondsSinceEpoch;
    return DateTime.fromMillisecondsSinceEpoch(seen + ms);
  }

  DateTime _now() => (widget.clock ?? DateTime.now)();

  /// 1s ticker only while a cooldown hint is on screen (chat-conventions §15
  /// discipline): armed on the first hint, disarmed when the estimate passes
  /// or the chip disappears, canceled in [dispose].
  void _syncCooldownTicker(bool armed) {
    if (armed && _cooldownTicker == null) {
      _cooldownTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!armed && _cooldownTicker != null) {
      _cooldownTicker!.cancel();
      _cooldownTicker = null;
    }
  }

  /// 24-hour `hh:mm` of the cooldown end, zero-padded, no seconds — the
  /// wall-clock spelling shared by the task list and the scheduled pages.
  String _clockLabel(DateTime at) {
    final local = at.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  // -------------------------------------------------------------- progress

  List<Widget> _progressSection(
    BuildContext context,
    WorkflowViewData data,
  ) {
    final out = <Widget>[];
    if (data.hasProgress) {
      final total = data.nodesTotal;
      final settled = data.nodesSettled;
      final ratio = total <= 0
          ? 0.0
          : (settled / total).clamp(0.0, 1.0).toDouble();
      final color = settled >= total
          ? ZInk.successTone(context)
          : ZInk.usageBlue(context);
      out.add(_sectionTitle(context, 'chat.workflowDetail.progress'));
      out.add(
        ClipRRect(
          borderRadius: BorderRadius.circular(ZRadius.mini),
          child: Stack(
            children: [
              Container(
                height: ZSpacing.progressBar,
                color: ZInk.barTrack(context),
              ),
              FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: ratio,
                child: Container(
                  height: ZSpacing.progressBar,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      );
      out.add(
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            trP(context, 'chat.workflowCard.steps', ['$settled', '$total']),
            style: ZType.caption.copyWith(color: ZInk.faint(context)),
          ),
        ),
      );
      return out;
    }

    // Snapshot-only runs have no mirror nodes; the official counters are
    // the progress line instead of a fake bar.
    final snapshot = data.display;
    if (snapshot == null) return out;
    final labels = [
      for (final part in workflowSummary(snapshot))
        _summaryLabel(context, part),
    ];
    if (labels.isEmpty) return out;
    out.add(_sectionTitle(context, 'chat.workflowDetail.progress'));
    out.add(
      Text(
        labels.join(' · '),
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      ),
    );
    return out;
  }

  // ------------------------------------------------------------- questions

  List<Widget> _questionsSection(
    BuildContext context,
    WorkflowViewData data,
  ) {
    final questions = data.pendingQuestions;
    if (questions.isEmpty) {
      // No mirror: the snapshot's health flag is the only "are they known"
      // signal. A known-empty list renders nothing.
      if (data.run == null && data.health?.pendingQuestionsKnown == false) {
        return [
          _sectionTitle(context, 'chat.workflowDetail.section.questions'),
          _caption(
            context,
            tr(context, 'chat.workflowDetail.questionsUnknown'),
          ),
        ];
      }
      return const [];
    }
    return [
      _sectionTitle(context, 'chat.workflowDetail.section.questions'),
      for (final question in questions)
        _questionCard(context, question, data.actors),
      // Strictly read-only: answering needs the desktop or the main chat.
      _caption(context, tr(context, 'chat.workflowDetail.questionReadonly')),
    ];
  }

  Widget _questionCard(
    BuildContext context,
    WorkflowQuestion question,
    List<WorkflowActorView> actors,
  ) {
    final actor =
        _actorNameFor(actors, question.actorSiteId, question.actorOrdinal) ??
        _nonEmpty(question.actorName);
    final contextText = _nonEmpty(question.context);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (actor != null)
            Text(
              actor,
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
          if (_nonEmpty(question.question) != null)
            Padding(
              padding: EdgeInsets.only(top: actor == null ? 0 : 2),
              child: Text(
                question.question,
                style: ZType.body.copyWith(color: ZInk.solid(context)),
              ),
            ),
          if (contextText != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                contextText,
                style: ZType.sub.copyWith(color: ZInk.muted(context)),
              ),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- phases

  List<Widget> _phasesSection(BuildContext context, WorkflowViewData data) {
    final phases = data.phases;
    final known = {for (final phase in phases) phase.name};
    final unphased = [
      for (final node in data.nodes)
        if (node.phaseName == null || !known.contains(node.phaseName)) node,
    ];
    if (phases.isEmpty && unphased.isEmpty) {
      return [
        _sectionTitle(context, 'chat.workflowDetail.section.phases'),
        _caption(context, tr(context, 'chat.workflowDetail.noPhases')),
      ];
    }
    return [
      _sectionTitle(context, 'chat.workflowDetail.section.phases'),
      for (final phase in phases)
        _phaseTile(
          context,
          tileKey: ValueKey('phase-${phase.name}'),
          title: phase.name,
          meta: _phaseMeta(context, phase),
          nodes: [
            for (final node in data.nodes)
              if (node.phaseName == phase.name) node,
          ],
          actors: data.actors,
        ),
      if (unphased.isNotEmpty)
        _phaseTile(
          context,
          tileKey: const ValueKey('phase-unphased'),
          title: tr(context, 'chat.workflowDetail.unphased'),
          meta: const [],
          nodes: unphased,
          actors: data.actors,
        ),
    ];
  }

  List<String> _phaseMeta(
    BuildContext context,
    WorkflowPhaseView phase,
  ) {
    return [
      if (phase.state.isNotEmpty) _phaseStateLabel(context, phase.state),
      if (phase.rounds > 0)
        trP(context, 'chat.workflowDetail.phaseRounds', ['${phase.rounds}']),
      if (phase.nodesSettled > 0)
        trP(context, 'chat.workflowDetail.phaseSettled', [
          '${phase.nodesSettled}',
        ]),
      if (phase.nodesRunning > 0)
        trP(context, 'chat.workflowDetail.phaseRunning', [
          '${phase.nodesRunning}',
        ]),
    ];
  }

  Widget _phaseTile(
    BuildContext context, {
    required Key tileKey,
    required String title,
    required List<String> meta,
    required List<WorkflowNode> nodes,
    required List<WorkflowActorView> actors,
  }) {
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          style: ZType.sub.copyWith(
            color: ZInk.soft(context),
            fontWeight: FontWeight.w600,
          ),
        ),
        if (meta.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Text(
              meta.join(' · '),
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
          ),
      ],
    );
    // Display-only phases carry no nodes: a plain row beats an
    // ExpansionTile that expands into nothing.
    if (nodes.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: header,
      );
    }
    return ExpansionTile(
      key: tileKey,
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(
        left: ZTile.headPadding,
        bottom: 6,
      ),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      shape: const Border(),
      collapsedShape: const Border(),
      title: header,
      children: [
        for (final node in nodes) _nodeRow(context, node, actors),
      ],
    );
  }

  Widget _nodeRow(
    BuildContext context,
    WorkflowNode node,
    List<WorkflowActorView> actors,
  ) {
    final head = <String>[
      if (node.kind != null) _nodeKindLabel(context, node.kind!),
      if (node.phase.isNotEmpty) _nodePhaseLabel(context, node.phase),
      if (node.outcome != null) _outcomeLabel(context, node.outcome!),
    ];
    final actor = _actorNameFor(actors, node.actorSiteId, node.actorOrdinal);
    final meta = <String>[
      if (actor != null) actor,
      if (node.turn != null)
        trP(context, 'chat.workflowDetail.nodeTurn', ['${node.turn}']),
      if (node.toolCalls != null)
        trP(context, 'chat.workflowDetail.nodeToolCalls', [
          '${node.toolCalls}',
        ]),
      if (node.lastToolName != null)
        trP(context, 'chat.workflowDetail.nodeLastTool', [
          node.lastToolTarget == null
              ? node.lastToolName!
              : '${node.lastToolName!} · ${node.lastToolTarget!}',
        ]),
    ];
    final instructions = _nonEmpty(node.instructionsHead);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (head.isNotEmpty)
            Text(
              head.join(' · '),
              style: ZType.sub.copyWith(color: ZInk.soft(context)),
            ),
          if (instructions != null)
            Text(
              instructions,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.caption.copyWith(color: ZInk.muted(context)),
            ),
          if (meta.isNotEmpty)
            Text(
              meta.join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- agents

  List<Widget> _agentsSection(BuildContext context, WorkflowViewData data) {
    final actors = data.actors;
    if (actors.isEmpty) {
      return [
        _sectionTitle(context, 'chat.workflowDetail.section.agents'),
        _caption(context, tr(context, 'chat.workflowDetail.noAgents')),
      ];
    }
    return [
      _sectionTitle(context, 'chat.workflowDetail.section.agents'),
      for (final actor in actors) _agentRow(context, actor),
    ];
  }

  Widget _agentRow(BuildContext context, WorkflowActorView actor) {
    final name =
        actor.name ?? '${actor.siteId}#${actor.ordinal}';
    final stateLabel = actor.status.isEmpty
        ? ''
        : _agentStateLabel(context, actor.status);
    final instructions = _nonEmpty(actor.instructionsHead);
    final lastTool = actor.lastTool;
    final waitCause = actor.waitCause == null
        ? null
        : _waitCauseLabel(context, actor.waitCause!, actor.retryAfterMs);
    final meta = <String>[
      if (actor.phaseName != null) actor.phaseName!,
      if (actor.stepsSettled > 0 || actor.stepsFailed > 0)
        trP(context, 'chat.workflowDetail.agentSteps', [
          '${actor.stepsSettled}',
          '${actor.stepsFailed}',
        ]),
      if (actor.tokens > 0)
        trP(context, 'chat.workflowCard.tokens', [
          compactTokens(context, actor.tokens),
        ]),
      if (actor.toolCalls != null)
        trP(context, 'chat.workflowDetail.agentTools', [
          '${actor.toolCalls}',
        ]),
      if (waitCause != null) waitCause,
      if (actor.parkedOn != null)
        trP(context, 'chat.workflowDetail.agentParkedOn', [
          actor.parkedOn!,
        ]),
      if (lastTool != null && lastTool.name.isNotEmpty)
        lastTool.target == null
            ? lastTool.name
            : '${lastTool.name} · ${lastTool.target!}',
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ZType.sub.copyWith(color: ZInk.soft(context)),
                ),
              ),
              if (stateLabel.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(
                    stateLabel,
                    style: ZType.caption.copyWith(
                      color: _statusColor(context, actor.status),
                    ),
                  ),
                ),
            ],
          ),
          if (actor.model != null)
            Text(
              actor.model!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
          if (instructions != null)
            Text(
              instructions,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.caption.copyWith(color: ZInk.muted(context)),
            ),
          if (meta.isNotEmpty)
            Text(
              meta.join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ result/error

  List<Widget> _resultSection(BuildContext context, WorkflowViewData data) {
    final result = _nonEmpty(data.result);
    final error = _nonEmpty(data.error);
    final out = <Widget>[];
    if (result != null) {
      out.add(_sectionTitle(context, 'chat.workflowDetail.section.result'));
      out.add(
        Text(
          result,
          style: ZType.sub.copyWith(color: ZInk.soft(context)),
        ),
      );
    }
    if (error != null) {
      out.add(_sectionTitle(context, 'chat.workflowDetail.section.error'));
      out.add(
        Text(
          error,
          style: ZType.sub.copyWith(color: ZInk.dangerTone(context)),
        ),
      );
    }
    if (result == null && error == null) {
      out.add(_sectionTitle(context, 'chat.workflowDetail.section.result'));
      out.add(_caption(context, tr(context, 'chat.workflowDetail.noResult')));
    }
    return out;
  }

  // ------------------------------------------------------------- artifacts

  List<Widget> _artifactsSection(
    BuildContext context,
    WorkflowViewData data,
  ) {
    if (data.artifacts.isEmpty) return const [];
    return [
      _sectionTitle(context, 'chat.workflowDetail.section.artifacts'),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final artifact in data.artifacts)
            _artifactChip(context, artifact),
        ],
      ),
    ];
  }

  /// Display-only chip: artifacts are never opened from this page (no
  /// artifact RPC), so there is deliberately no tap target.
  Widget _artifactChip(BuildContext context, WorkflowArtifact artifact) {
    final label =
        _nonEmpty(artifact.title) ??
        _nonEmpty(artifact.id) ??
        artifact.kind;
    final meta = <String>[
      if (artifact.itemCount != null)
        trP(context, 'chat.workflowDetail.artifactItems', [
          '${artifact.itemCount}',
        ]),
      if (artifact.bytes != null)
        trP(context, 'chat.workflowDetail.artifactBytes', [
          '${artifact.bytes}',
        ]),
      if (artifact.version > 0)
        trP(context, 'chat.workflowDetail.artifactVersion', [
          '${artifact.version}',
        ]),
    ];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.pill),
        border: Border.all(
          color: artifact.primary
              ? ZInk.successTone(context)
              : ZInk.hairline(context),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: ZType.caption.copyWith(
              color: ZInk.soft(context),
              fontWeight: FontWeight.w500,
            ),
          ),
          if (meta.isNotEmpty)
            Text(
              meta.join(' · '),
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
        ],
      ),
    );
  }

  // --------------------------------------------------------------- reports

  List<Widget> _reportsSection(BuildContext context, WorkflowViewData data) {
    final reports = [
      for (final report in data.reports)
        if (_nonEmpty(report.preview) != null ||
            _nonEmpty(report.artifactId) != null)
          report,
    ];
    if (reports.isEmpty) return const [];
    return [
      _sectionTitle(context, 'chat.workflowDetail.section.reports'),
      for (final report in reports)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_nonEmpty(report.preview) != null)
                Text(
                  report.preview,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: ZType.sub.copyWith(color: ZInk.soft(context)),
                ),
              if (_nonEmpty(report.artifactId) != null)
                Text(
                  report.artifactId!,
                  style: ZType.caption.copyWith(color: ZInk.faint(context)),
                ),
            ],
          ),
        ),
    ];
  }

  // ------------------------------------------------------------------ logs

  List<Widget> _logsSection(BuildContext context, WorkflowViewData data) {
    // Logs exist only in the `get_workflow_run` snapshot; a mirror-only run
    // renders no empty log section.
    final logs = [
      for (final log in data.logTail)
        if (log.message.trim().isNotEmpty) log,
    ];
    if (logs.isEmpty) return const [];
    return [
      _sectionTitle(context, 'chat.workflowDetail.section.logs'),
      for (final log in logs)
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Text(
            log.message,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: ZType.caption.copyWith(
              color: ZInk.muted(context),
              fontFamily: 'monospace',
            ),
          ),
        ),
    ];
  }

  // ---------------------------------------------------------------- health

  List<Widget> _healthSection(BuildContext context, WorkflowViewData data) {
    final health = data.health;
    if (health == null) return const [];
    final snapshot = health.concurrency;
    final parts = <String>[
      if (health.stalledSince != null)
        trP(context, 'chat.workflowDetail.health.stalled', [
          relativeTime(context, health.stalledSince!),
        ]),
      if (snapshot != null && snapshot.cap > 0)
        trP(context, 'chat.workflowDetail.health.concurrency', [
          '${snapshot.effective}/${snapshot.cap}',
        ]),
      if (health.consecutiveFailures > 0)
        trP(context, 'chat.workflowDetail.health.failures', [
          '${health.consecutiveFailures}',
        ]),
      if (health.cachedSteps > 0)
        trP(context, 'chat.workflowDetail.health.cached', [
          '${health.cachedSteps}',
        ]),
      if ((health.leftoverRunning ?? 0) > 0)
        trP(context, 'chat.workflowDetail.health.leftover', [
          '${health.leftoverRunning}',
        ]),
    ];
    if (parts.isEmpty) return const [];
    return [
      _sectionTitle(context, 'chat.workflowDetail.section.health'),
      Text(
        parts.join(' · '),
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      ),
    ];
  }

  // ------------------------------------------------------------------ copy

  Widget _sectionTitle(BuildContext context, String key) {
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 6),
      child: Text(
        tr(context, key),
        style: ZType.heading.copyWith(color: ZInk.soft(context)),
      ),
    );
  }

  Widget _caption(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 6),
      child: Text(
        text,
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      ),
    );
  }

  String _formatDuration(BuildContext context, int ms) {
    final seconds = (ms / 1000).round();
    if (seconds < 60) {
      return trP(context, 'chat.time.secOnly', ['$seconds']);
    }
    return trP(context, 'chat.time.minSec', [
      '${seconds ~/ 60}',
      '${seconds % 60}',
    ]);
  }

  String _statusLabel(BuildContext context, String status) {
    const known = {
      'pending',
      'running',
      'completed',
      'errored',
      'stopped',
      'superseded',
    };
    if (!known.contains(status)) return status;
    return tr(context, 'chat.workflowCard.status.$status');
  }

  String _stopReasonLabel(BuildContext context, String reason) {
    const known = {
      'user',
      'model',
      'provider',
      'interrupted',
      'superseded',
    };
    if (!known.contains(reason)) return reason;
    return tr(context, 'chat.workflowDetail.stopReason.$reason');
  }

  String _phaseStateLabel(BuildContext context, String state) {
    return switch (state) {
      'done' => tr(context, 'chat.workflowDetail.phaseState.done'),
      'current' => tr(context, 'chat.workflowDetail.phaseState.current'),
      'ahead' => tr(context, 'chat.workflowDetail.phaseState.ahead'),
      'unfinished' =>
        tr(context, 'chat.workflowDetail.phaseState.unfinished'),
      _ => state,
    };
  }

  String _agentStateLabel(BuildContext context, String state) {
    final normalized = switch (state) {
      'running' => 'executing',
      'completed' => 'done',
      _ => state,
    };
    const known = {
      'idle',
      'executing',
      'waiting',
      'parked',
      'done',
      'failed',
      'unfinished',
    };
    if (!known.contains(normalized)) return normalized;
    return tr(context, 'chat.workflowDetail.agentState.$normalized');
  }

  String _nodeKindLabel(BuildContext context, String kind) {
    return switch (kind) {
      'ask' => tr(context, 'chat.workflowDetail.nodeKind.ask'),
      'world-read' => tr(context, 'chat.workflowDetail.nodeKind.worldRead'),
      _ => kind,
    };
  }

  String _nodePhaseLabel(BuildContext context, String phase) {
    const known = {
      'queued',
      'dispatched',
      'executing',
      'waiting',
      'repairing',
      'nudged',
      'settled',
    };
    if (!known.contains(phase)) return phase;
    return tr(context, 'chat.workflowDetail.nodePhase.$phase');
  }

  String _outcomeLabel(BuildContext context, String outcome) {
    const known = {'ok', 'failed', 'cancelled'};
    if (!known.contains(outcome)) return outcome;
    return tr(context, 'chat.workflowDetail.outcome.$outcome');
  }

  String? _waitCauseLabel(
    BuildContext context,
    String cause,
    int? retryAfterMs,
  ) {
    if (cause == 'slot') {
      return tr(context, 'chat.workflowDetail.agentWaitingSlot');
    }
    if (cause == 'backoff') {
      if (retryAfterMs == null) return cause;
      final seconds = (retryAfterMs / 1000).ceil();
      return trP(context, 'chat.workflowDetail.agentBackoff', [
        '${seconds < 0 ? 0 : seconds}',
      ]);
    }
    return cause;
  }

  String? _actorNameFor(
    List<WorkflowActorView> actors,
    String? siteId,
    int? ordinal,
  ) {
    if (siteId == null) return null;
    for (final actor in actors) {
      if (actor.siteId != siteId) continue;
      if (ordinal != null && actor.ordinal != ordinal) continue;
      return actor.name ?? '${actor.siteId}#${actor.ordinal}';
    }
    return null;
  }

  Color _statusColor(BuildContext context, String status) {
    return switch (status) {
      'completed' || 'done' => ZInk.successTone(context),
      'errored' || 'failed' => ZInk.dangerTone(context),
      'stopped' || 'superseded' || 'unfinished' =>
        ZInk.warningTone(context),
      'running' || 'executing' => ZInk.accentBrightText(context),
      'waiting' || 'parked' => ZInk.warningTone(context),
      _ => ZInk.faint(context),
    };
  }

  String _summaryLabel(BuildContext context, WorkflowSummaryPart part) {
    final value = '${part.value}';
    return switch (part.kind) {
      WorkflowSummaryKind.nodesProgress => trP(
        context,
        'chat.workflowCard.steps',
        [value, '${part.total ?? 0}'],
      ),
      WorkflowSummaryKind.nodesObserved => trP(
        context,
        'chat.workflowCard.nodesObserved',
        [value],
      ),
      WorkflowSummaryKind.nodesCompleted => trP(
        context,
        'chat.workflowCard.nodesCompleted',
        [value],
      ),
      WorkflowSummaryKind.nodesRunning => trP(
        context,
        'chat.workflowCard.nodesRunning',
        [value],
      ),
      WorkflowSummaryKind.nodesFailed => trP(
        context,
        'chat.workflowCard.nodesFailed',
        [value],
      ),
      WorkflowSummaryKind.agentsRunning => trP(
        context,
        'chat.workflowCard.agentsWorking',
        [value],
      ),
      WorkflowSummaryKind.agents => trP(
        context,
        'chat.workflowCard.agents',
        [value],
      ),
      WorkflowSummaryKind.tokens => trP(
        context,
        'chat.workflowCard.tokens',
        [compactTokens(context, part.value)],
      ),
      WorkflowSummaryKind.artifacts => trP(
        context,
        'chat.workflowCard.artifacts',
        [value],
      ),
      WorkflowSummaryKind.questions => trP(
        context,
        'chat.workflowCard.questions',
        [value],
      ),
    };
  }

  @override
  void dispose() {
    _cooldownTicker?.cancel();
    super.dispose();
  }
}

/// Result of the R1 settings sheet: the diff against the official `V8t`
/// initials (`U8t`). Only changed fields are non-null, and the sheet itself
/// refuses to pop without at least one change: `maxConcurrency` rides
/// `maxConcurrency`, a concrete model rides `subagentModel`, and the
/// session-model choice rides `useSessionModel` (the wire's explicit
/// `subagentModel: null`).
class _WorkflowSettingsResult {
  final int? maxConcurrency;
  final String? subagentModel;
  final bool useSessionModel;

  const _WorkflowSettingsResult({
    this.maxConcurrency,
    this.subagentModel,
    this.useSessionModel = false,
  });
}

/// Settings sheet of the R1 amend command (official `ONn`): max concurrency
/// with a minimum of 1, and a subagent model picked from the lazily loaded
/// catalog. The model field is a [ModelOptionField] whose list sheet lists the
/// run's current model first when it has one, even if the catalog lacks it,
/// followed by the cleaned catalog deduped by its value without the `$level`
/// suffix (the run's model may carry a level the catalog never does, and one
/// model must stay one row), with the prefill and the selected row likewise
/// unleveled. When the cleaned catalog is empty, the load fails, or no loader
/// is provided, the model field degrades to manual text input prefilled with
/// the run's current model without its level. The catalog is cleaned before
/// use (trimmed, blank entries dropped, duplicates removed in arrival order)
/// because the selected option must stay unique in the list sheet, while the
/// desktop catalog may repeat entries and carry blank ones. Saving diffs the
/// draft against the initials (`U8t`): only changed fields reach the port, the
/// Save button stays disabled while nothing changed, and the official `G8t`
/// consequence line explains what the change will do.
class _WorkflowSettingsSheet extends StatefulWidget {
  final int? initialLimit;
  final String? initialModel;

  /// The run's wire status, feeding the consequence line (`G8t`).
  final String status;
  final Future<List<String>> Function()? loadModels;

  const _WorkflowSettingsSheet({
    required this.initialLimit,
    required this.initialModel,
    required this.status,
    required this.loadModels,
  });

  @override
  State<_WorkflowSettingsSheet> createState() => _WorkflowSettingsSheetState();
}

class _WorkflowSettingsSheetState extends State<_WorkflowSettingsSheet> {
  late final TextEditingController _limitController = TextEditingController(
    text: widget.initialLimit == null ? '' : '${widget.initialLimit}',
  );
  late final TextEditingController _modelController = TextEditingController(
    text: _withoutLevel(widget.initialModel ?? ''),
  );

  List<String> _models = const [];
  bool _loading = true;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    _loadModels();
  }

  Future<void> _loadModels() async {
    final loader = widget.loadModels;
    if (loader == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final models = await loader();
      if (!mounted) return;
      // The list sheet requires the selected option to stay unique, while
      // the desktop catalog can repeat entries and carry blank ones (the
      // built-in provider page saves the model list verbatim). Trim each
      // entry, drop blanks, and dedupe in arrival order before the list
      // reaches the sheet; a list emptied this way degrades to manual
      // input like a genuinely empty catalog.
      final seen = <String>{};
      final cleaned = <String>[];
      for (final model in models) {
        final trimmed = model.trim();
        if (trimmed.isEmpty) continue;
        if (seen.add(trimmed)) cleaned.add(trimmed);
      }
      setState(() {
        _models = cleaned;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _limitController.dispose();
    _modelController.dispose();
    super.dispose();
  }

  int? get _limit => int.tryParse(_limitController.text.trim());

  /// Official `U8t` diff against the `V8t` initials: null when nothing
  /// changed (Save stays disabled and no command ships), otherwise only the
  /// changed fields. The session-model choice rides `useSessionModel` (the
  /// wire's explicit `subagentModel: null`); an omitted model keeps the
  /// run's current one.
  _WorkflowSettingsResult? get _diff {
    final limit = _limit;
    final initialLimit = widget.initialLimit;
    final model = _modelController.text.trim();
    final initialModel = _withoutLevel(widget.initialModel ?? '');
    final limitChanged = limit != null && limit != initialLimit;
    final modelChanged = _withoutLevel(model) != initialModel;
    if (!limitChanged && !modelChanged) return null;
    return _WorkflowSettingsResult(
      maxConcurrency: limitChanged ? limit : null,
      subagentModel: modelChanged && model.isNotEmpty ? model : null,
      useSessionModel: modelChanged && model.isEmpty,
    );
  }

  /// Official `G8t`: the consequence line follows the draft diff and the
  /// run status; no diff renders nothing.
  String? get _consequenceKey {
    final diff = _diff;
    if (diff == null) return null;
    if (widget.status == 'running' &&
        diff.maxConcurrency != null &&
        diff.subagentModel == null &&
        !diff.useSessionModel) {
      return 'chat.workflowRun.consequence.concurrencyLive';
    }
    switch (widget.status) {
      case 'pending':
        return 'chat.workflowRun.consequence.pending';
      case 'stopped':
        return 'chat.workflowRun.consequence.stopped';
      case 'errored':
        return 'chat.workflowRun.consequence.errored';
      default:
        return 'chat.workflowRun.consequence.running';
    }
  }

  void _step(int delta) {
    final current = _limit ?? 1;
    final next = (current + delta) < 1 ? 1 : current + delta;
    _limitController.text = '$next';
    setState(() => _validationError = null);
  }

  /// Composite `provider/model` split on the first slash (the model half may
  /// keep its own slashes; a slash-less value carries no provider).
  (String provider, String model) _splitModelValue(String value) {
    final idx = value.indexOf('/');
    if (idx <= 0) return ('', value);
    return (value.substring(0, idx), value.substring(idx + 1));
  }

  /// The value trimmed and minus its `$level` thought suffix. The wire's
  /// run model may carry a level (seen on a real device, 2026-12-05:
  /// `account:zai-individual-coding-plan/GLM-5.4$max`) while the catalog
  /// values never do, so comparisons, option values and the collapsed label
  /// all drop it — official `A2(...).name` splits the level into its own
  /// field. [ModelOptionField] matches the stored value against option
  /// values by exact string equality, so the controller text must equal the
  /// option value. The split rule matches [modelValueLabelOf].
  String _withoutLevel(String value) {
    final (provider, model) = _splitModelValue(value.trim());
    final level = model.indexOf(r'$');
    if (level <= 0) return provider.isEmpty ? model : '$provider/$model';
    final bare = model.substring(0, level);
    return provider.isEmpty ? bare : '$provider/$bare';
  }

  /// Main list row: the model name alone (the provider rides the subtitle).
  String _modelNameOf(String value) =>
      _splitModelValue(_withoutLevel(value)).$2;

  /// Provider subtitle for third-party providers only; official providers
  /// (empty, `glm`, `builtin*`, plan account ids) make [modelLabelOf] echo
  /// the bare model, so its result tells them apart.
  String? _modelProviderOf(String value) {
    final (provider, model) = _splitModelValue(_withoutLevel(value));
    if (provider.isEmpty || modelLabelOf(model, provider) == model) {
      return null;
    }
    return provider;
  }

  /// Collapsed-field label: [modelValueLabelOf]'s official/third-party rule,
  /// which also drops the level suffix.
  String _modelLabelOfValue(String value) => modelValueLabelOf(value);

  void _apply() {
    final limit = _limit;
    final raw = _limitController.text.trim();
    // An empty bound is only legal when the run has none either (nothing to
    // change); an existing bound cannot be cleared to "default" from here.
    final invalidLimit = limit == null
        ? raw.isNotEmpty || widget.initialLimit != null
        : limit < 1;
    if (invalidLimit) {
      setState(
        () => _validationError =
            tr(context, 'chat.workflowRun.concurrencyMin'),
      );
      return;
    }
    final diff = _diff;
    if (diff == null) return;
    Navigator.of(context).pop(diff);
  }

  @override
  Widget build(BuildContext context) {
    // The selector lists the run's current model first (it may be absent
    // from the catalog) followed by the catalog, each keyed by its value
    // without the level suffix: the wire's run model can carry one while the
    // catalog never does, and one model must stay one row (official
    // `A2(...).name` drops the level). An empty catalog (or a failed load /
    // missing loader) forces the manual branch regardless of whether the
    // run already carries a model.
    final current = _withoutLevel(widget.initialModel ?? '');
    final seen = <String>{current};
    final values = <String>[if (current.isNotEmpty) current];
    for (final m in _models) {
      final bare = _withoutLevel(m);
      if (seen.add(bare)) values.add(bare);
    }
    final typed = _modelController.text.trim();
    final consequenceKey = _consequenceKey;
    return zSheetScaffold(
      context,
      maxHeightFactor: 0.8,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          ZSpacing.screen,
          20,
          ZSpacing.screen,
          20,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr(context, 'chat.workflowRun.settingsTitle'),
              style: ZType.heading.copyWith(color: ZInk.solid(context)),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _limitController,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: tr(context, 'chat.workflowRun.maxConcurrency'),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip:
                          tr(context, 'chat.workflowRun.concurrencyDown'),
                      onPressed: () => _step(-1),
                      icon:
                          const Icon(ZSymbols.remove_circle, size: 20),
                    ),
                    IconButton(
                      tooltip: tr(context, 'chat.workflowRun.concurrencyUp'),
                      onPressed: () => _step(1),
                      icon: const Icon(ZSymbols.add_circle, size: 20),
                    ),
                  ],
                ),
              ),
              onChanged: (_) => setState(() => _validationError = null),
            ),
            if (_validationError != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  _validationError!,
                  style: ZType.caption.copyWith(
                    color: ZInk.dangerTone(context),
                  ),
                ),
              ),
            const SizedBox(height: 10),
            if (_loading)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  tr(context, 'chat.workflowRun.modelLoading'),
                  style: ZType.caption.copyWith(color: ZInk.faint(context)),
                ),
              )
            else if (_models.isEmpty)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tr(context, 'chat.workflowRun.modelManual'),
                    style: ZType.caption.copyWith(color: ZInk.faint(context)),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: _modelController,
                    decoration: InputDecoration(
                      labelText:
                          tr(context, 'chat.workflowRun.subagentModel'),
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ],
              )
            else
              ModelOptionField(
                loadOptions: null,
                optionId: 'model',
                labelText: tr(context, 'chat.workflowRun.subagentModel'),
                noneLabel: tr(context, 'chat.workflowRun.modelSession'),
                value: typed.isEmpty ? null : typed,
                directOptions: [
                  for (final value in values)
                    if (_modelNameOf(value).isEmpty)
                      (
                        value: value,
                        name: value,
                        subtitle: null,
                        label: value,
                      )
                    else
                      (
                        value: value,
                        name: _modelNameOf(value),
                        subtitle: _modelProviderOf(value),
                        label: _modelLabelOfValue(value),
                      ),
                ],
                onChanged: (value) {
                  setState(() => _modelController.text = value ?? '');
                },
              ),
            const SizedBox(height: 10),
            if (consequenceKey == null) const SizedBox(height: 6),
            if (consequenceKey != null) ...[
              _NoticeStrip(
                icon: consequenceKey ==
                        'chat.workflowRun.consequence.concurrencyLive'
                    ? ZSymbols.check
                    : ZSymbols.replay,
                fill: consequenceKey == 'chat.workflowRun.consequence.running'
                    ? ZInk.warningTone(context)
                    : ZInk.accent(context),
                foreground:
                    consequenceKey == 'chat.workflowRun.consequence.running'
                        ? ZInk.warningTone(context)
                        : ZInk.accentText(context),
                text: tr(context, consequenceKey),
              ),
              const SizedBox(height: 16),
            ],
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _diff == null ? null : _apply,
                child: Text(tr(context, 'common.save')),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Tinted one-line notice shared by the snapshot banner and the settings
/// sheet's consequence strip (design 11-24 §3.4.2): 10% semantic fill,
/// [ZRadius.field] corners, a [ZTile.iconSize] glyph, a 6dp gap and
/// [ZType.caption] copy. Callers own their own outer spacing.
class _NoticeStrip extends StatelessWidget {
  final IconData icon;
  final Color fill;
  final Color foreground;
  final String text;

  const _NoticeStrip({
    required this.icon,
    required this.fill,
    required this.foreground,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: fill.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Row(
        children: [
          Icon(icon, size: ZTile.iconSize, color: foreground),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: ZType.caption.copyWith(color: foreground),
            ),
          ),
        ],
      ),
    );
  }
}
