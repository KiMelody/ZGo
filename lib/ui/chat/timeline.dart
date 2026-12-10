/// Shared conversation timeline renderer (task 10-10-subagent-render-align
/// D1): turn grouping + the row widget suite moved VERBATIM from
/// chat_page.dart — pure relocation, zero behavior change. The main chat
/// page (and, from D3 on, the subagent detail page) render through this
/// module; page-level logic (subscription, keyboard, composer, sheets)
/// stays in chat_page.dart.
///
/// The workspace-file dispatch plumbing ([ChatPreview]) lives in
/// `chat_preview.dart` (S7 entry round) and is re-exported here — the rows
/// carry it, and the non-chat entry surfaces (task search page, Git review
/// panel) import that module directly instead of this whole stack.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../protocol/conversation.dart';
import '../../state/device_session.dart';
import '../phase_pill.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/pressable.dart';
import '../widgets/sheet_scaffold.dart';
import 'chat_preview.dart';
import 'confirm_gate.dart';
import 'copy_mappings.dart';
import 'diff_view.dart';
import 'error_detail_sheet.dart';
import 'file_read_result.dart';
import 'git_panel.dart';
import 'image_viewer_page.dart';
import 'markdown_view.dart';
import 'subagent_detail_page.dart';
import 'subagent_feed.dart';
import 'tool_row_semantics.dart';
import 'workflow_card.dart';

export 'chat_preview.dart' show ChatPreview;

/// Test counter (task 11-19 chat-scroll wave 2): how many turn-group bodies
/// were built — i.e. how often the row-identity memo missed. Unchanged
/// groups across a wire frame must not move this. Never read by production
/// code.
@visibleForTesting
int debugTurnGroupBuilds = 0;

/// One ordered part of an assistant turn: either a merged text segment
/// (kind == 'text') or a non-text row (kind == 'row').
typedef AssistantPart = ({
  String kind,
  String? text,
  Map<String, dynamic>? row,
  List<Map<String, dynamic>>? group,
  bool streaming,
});

/// Display status of one hook execution (D4, F6): the projection row carries
/// `state` (running|completed|failed) plus an optional `outcome`
/// (success|blocked|failed|cancelled|timed_out); the official labels
/// (`chat.hooks.state.*`) merge the two — the outcome wins when present.
String hookRunStatus(Map exec) {
  final state = '${exec['state'] ?? ''}';
  return switch ('${exec['outcome'] ?? ''}') {
    'success' => 'completed',
    'blocked' => 'blocked',
    'cancelled' => 'cancelled',
    'timed_out' => 'timedOut',
    'failed' => 'failed',
    _ => state,
  };
}

/// Renders one hook execution line (F6 `KVt` projection): sourceKind label +
/// display name, status dot + label, optional block reason (warning) and
/// duration. Field names are defensively read — the projection shape may
/// drift between desktop versions.
Widget _hookRunTile(BuildContext context, Map exec) {
  final source = switch ('${exec['sourceKind'] ?? ''}') {
    'user' => 'chat.hooks.source.user',
    'project' => 'chat.hooks.source.project',
    'plugin' => 'chat.hooks.source.plugin',
    _ => null,
  };
  final name =
      '${exec['displayName'] ?? exec['commandDisplay'] ?? exec['toolName'] ?? ''}'
          .trim();
  final status = hookRunStatus(exec);
  final statusKey = 'chat.hooks.state.$status';
  final blockReason = '${exec['blockReason'] ?? ''}'.trim();
  final durationMs = (exec['durationMs'] as num?)?.toInt();
  return Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          margin: const EdgeInsets.only(top: 6),
          width: 7,
          height: 7,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: switch (status) {
              'completed' => ZColors.success,
              'blocked' || 'failed' || 'timedOut' => ZColors.danger,
              'cancelled' => ZColors.neutral500,
              _ => ZColors.warning, // running
            },
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name.isEmpty
                    ? tr(context, statusKey)
                    : (source == null
                          ? '$name · ${tr(context, statusKey)}'
                          : '${tr(context, source)} · $name · '
                              '${tr(context, statusKey)}'),
                style: ZType.sub.copyWith(color: ZInk.solid(context)),
              ),
              if (blockReason.isNotEmpty)
                Text(
                  blockReason,
                  style: ZType.caption.copyWith(
                    color: ZInk.warningTone(context),
                  ),
                ),
              if (durationMs != null)
                Text(
                  '$durationMs ms',
                  style: ZType.caption.copyWith(color: ZInk.faint(context)),
                ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Read-only hook-run sheet (D4): the hookInvocation rows of one turn, each
/// listing its executions. Purely presentational — no commands, no trust
/// review (that is workspaceHookReview, a different thing).
class _HookRunsSheet extends StatelessWidget {
  final List<Map<String, dynamic>> hookRows;

  const _HookRunsSheet({required this.hookRows});

  @override
  Widget build(BuildContext context) {
    return zSheetScaffold(
      context,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(ZSymbols.webhook, size: 18, color: ZInk.muted(context)),
              const SizedBox(width: 8),
              Text(
                tr(context, 'chat.hooks.label'),
                style: ZType.title.copyWith(color: ZInk.solid(context)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final row in hookRows) ...[
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '${row['hookEventName'] ?? ''}',
                style: ZType.caption.copyWith(color: ZInk.faint(context)),
              ),
            ),
            for (final exec in (row['executions'] as List? ?? const []))
              if (exec is Map) _hookRunTile(context, exec),
          ],
        ],
      ),
    );
  }
}

/// Splits an assistant-turn group into ORDERED parts — consecutive
/// assistantText rows merge into one text segment, while reasoning/tool/
/// subagent rows stay exactly where they occurred in the stream (so
/// "thinking → tool → answer" never renders as "answer → thinking").
typedef AssistantTurnParts = ({
  List<AssistantPart> parts,
  Map<String, dynamic>? header,
  bool streaming,
});

/// turnHeader states whose footer (terminal pill + feedback row) is gated
/// behind the confirm window (see _ChatTurnGroupState).
const turnTerminalPhases = {
  'completedSuccess',
  'completedInterrupted',
  'failed',
  'error',
};

/// Full Agent-row → spawned-subagent-row index of one rows window (task
/// 11-19 R5/design D4).
///
/// The map is keyed by the Agent tool row's `rowId`; the value is the
/// `kind=='subagent'` stream row linked via parentToolCallId ↔ toolCallId
/// (live-probed 2026-09-16), which carries the childSessionId/workId the
/// drill-in chain needs.
///
/// Cost memo (design D4, review B1/B-9/B-10): callers construct it inside
/// the item builder, i.e. during layout, on every state notification for
/// every visible group. So it runs through a two-slot cache keyed by the
/// caller's rows list INSTANCE (`identical`): the main chat's `state.rows`
/// and an inline child timeline's `child.rows` each hold a slot, so the two
/// surfaces do not evict each other. A slot snapshots the ROW REFERENCES as
/// `List.of(rows)` — the row container grows in place (`row.appended` does
/// `rows.add` on the same list), so storing the live list itself would
/// validate against its own mutation and serve a stale index. Validation is
/// element-wise `identical`, tail-first (wire deltas land at the tail); a
/// mismatch rebuilds the full table once. A hit returns the SAME Map
/// instance, which is what makes the `identical` compare of
/// [ChatTurnGroup.agentSubagentByRowId] a valid invalidation key: the tables
/// are only equal when the underlying row references are (row maps are
/// immutable by contract, conversation_state replaces every touched row).
///
/// [isAgentTool] rows only; two passes, O(N) per rebuild (first subagent
/// rows — first match wins, preserving the old per-row scan's order — then
/// Agent rows resolving their `toolCallId`).
Map<int, Map<String, dynamic>> agentSubagentIndex(
  List<Map<String, dynamic>> rows,
) {
  for (var i = 0; i < _agentSubagentSlots.length; i++) {
    final slot = _agentSubagentSlots[i];
    if (!identical(slot.rows, rows)) continue;
    if (_sameRowRefs(slot.refs, rows)) {
      // Most-recently-used first — the LRU order the next miss evicts from.
      if (i > 0) {
        _agentSubagentSlots
          ..removeAt(i)
          ..insert(0, slot);
      }
      return slot.index;
    }
    // Same list instance, mutated in place: rebuild below and refresh the
    // snapshot (the stale slot must not linger behind the fresh one).
    _agentSubagentSlots.removeAt(i);
    break;
  }
  final index = _buildAgentSubagentIndex(rows);
  _agentSubagentSlots.insert(
    0,
    _AgentSubagentSlot(rows, List<Map<String, dynamic>>.of(rows), index),
  );
  if (_agentSubagentSlots.length > _kAgentSubagentIndexSlots) {
    _agentSubagentSlots.removeLast();
  }
  return index;
}

const int _kAgentSubagentIndexSlots = 2;

class _AgentSubagentSlot {
  _AgentSubagentSlot(this.rows, this.refs, this.index);

  /// The caller's rows list instance — the slot key.
  final List<Map<String, dynamic>> rows;

  /// `List.of(rows)` reference snapshot taken when [index] was built.
  final List<Map<String, dynamic>> refs;

  final Map<int, Map<String, dynamic>> index;
}

final List<_AgentSubagentSlot> _agentSubagentSlots = <_AgentSubagentSlot>[];

/// Element-wise reference compare, tail-first — same walk as the chat
/// page's grouping snapshot (`_sameRowRefs`).
bool _sameRowRefs(
  List<Map<String, dynamic>> a,
  List<Map<String, dynamic>> b,
) {
  if (a.length != b.length) return false;
  for (var i = a.length - 1; i >= 0; i--) {
    if (!identical(a[i], b[i])) return false;
  }
  return true;
}

Map<int, Map<String, dynamic>> _buildAgentSubagentIndex(
  List<Map<String, dynamic>> rows,
) {
  final byParent = <String, Map<String, dynamic>>{};
  for (final row in rows) {
    if (row['kind'] != 'subagent') continue;
    final parent = '${row['parentToolCallId'] ?? ''}';
    if (parent.isEmpty) continue;
    byParent.putIfAbsent(parent, () => row);
  }
  final index = <int, Map<String, dynamic>>{};
  if (byParent.isEmpty) return index;
  for (final row in rows) {
    if (!isAgentTool(row)) continue;
    final id = '${row['toolCallId'] ?? ''}';
    if (id.isEmpty) continue;
    final subagent = byParent[id];
    final rowId = (row['rowId'] as num?)?.toInt();
    if (subagent == null || rowId == null) continue;
    index[rowId] = subagent;
  }
  return index;
}

AssistantTurnParts assistantTurnParts(List<Map<String, dynamic>> rows) {
  final parts = <AssistantPart>[];
  Map<String, dynamic>? header;
  StringBuffer? buf;
  Map<String, dynamic>? template;
  var anyStream = false;
  var sawStreaming = false;
  final executeRun = <Map<String, dynamic>>[];

  void flushText() {
    if (template != null) {
      final raw = buf!.toString();
      final text = raw.trim();
      if (text.isNotEmpty) {
        parts.add((
          kind: 'text',
          text: text,
          row: template,
          group: null,
          streaming: anyStream,
        ));
      } else if (raw.isEmpty && !anyStream) {
        // Terminal empty text (R4/D3): a row that exists but carries no text
        // must not vanish. Keep a text part so _AssistantBubble renders the
        // chat.emptyText caption. Whitespace-only segments (e.g. the "\n"
        // separator between tool calls) stay dropped: they are separators,
        // not messages — a part would add placeholder noise to history AND a
        // trailing one would steal the feedback-row anchor (lastTextIdx).
        parts.add((
          kind: 'text',
          text: '',
          row: template,
          group: null,
          streaming: false,
        ));
      }
      buf = null;
      template = null;
      anyStream = false;
    }
  }

  void flushExecuteRun() {
    if (executeRun.isEmpty) return;
    if (executeRun.length == 1) {
      parts.add((
        kind: 'row',
        text: null,
        row: executeRun.single,
        group: null,
        streaming: false,
      ));
    } else {
      parts.add((
        kind: 'rowGroup',
        text: null,
        row: executeRun.first,
        group: List.of(executeRun),
        streaming: false,
      ));
    }
    executeRun.clear();
  }

  for (final row in rows) {
    final kind = row['kind'];
    if (kind == 'assistantText') {
      flushExecuteRun();
      template ??= row;
      buf ??= StringBuffer();
      final t = row['text'] as String? ?? '';
      if (buf!.isNotEmpty) buf!.write('\n\n');
      buf!.write(t);
      if (row['state'] == 'streaming') {
        anyStream = true;
        sawStreaming = true;
      }
    } else if (kind == 'turnHeader') {
      header = row;
    } else if (isExecuteTool(row)) {
      flushText();
      executeRun.add(row);
    } else {
      // Any non-text row — Read/Edit/Agent cards, reasoning, markers —
      // ends the pending text segment: without this flush the text
      // renders below the card and even merges across messages
      // (acceptance 2026-10-19, task 10-19-timeline-row-order-repair).
      flushText();
      flushExecuteRun();
      parts.add((
        kind: 'row',
        text: null,
        row: row,
        group: null,
        streaming: false,
      ));
    }
  }
  flushText();
  flushExecuteRun();
  return (parts: parts, header: header, streaming: sawStreaming);
}

/// Repairs the persisted-order row inversion (task
/// 10-19-timeline-row-order-repair): the desktop persists a message's tool
/// parts at call start but flushes its reasoning/text parts later, and the
/// cold-resume materialization (also forced mid-session on any subscribe
/// after large-payload event drops — running conversations included)
/// replays that persist order, so one message's rows arrive as
/// [toolCall, reasoning, assistantText] instead of the live
/// [reasoning, assistantText, toolCall]. Live-probed 2026-10-19, desktop
/// 3.15.3.8237; official web/desktop render the same inverted snapshots.
///
/// Within each run of consecutive rows sharing an `assistantResponseId`
/// (the message id, carried by reasoning/assistantText/toolCall rows),
/// rows are stable-sorted by class reasoning < assistantText < toolCall.
/// Keyless rows inside a run (subagent mirrors, timeline markers, unknown
/// kinds) inherit the preceding row's class, so attachments travel with
/// their host; keyless rows outside any run and turnHeader/userInput
/// boundaries pass through in place — cross-message and cross-turn order
/// is never touched, and canonically ordered input comes back unchanged.
List<Map<String, dynamic>> repairInvertedToolOrder(
  List<Map<String, dynamic>> rows,
) {
  if (rows.length < 2) return rows;
  final out = <Map<String, dynamic>>[];
  var run = <Map<String, dynamic>>[];
  var runKey = '';

  void flushRun() {
    if (run.isEmpty) return;
    out.addAll(_messageClassSort(run));
    run = <Map<String, dynamic>>[];
  }

  for (final row in rows) {
    final kind = row['kind'];
    if (kind == 'turnHeader' || kind == 'userInput') {
      flushRun();
      runKey = '';
      out.add(row);
      continue;
    }
    final key = '${row['assistantResponseId'] ?? ''}';
    if (key.isEmpty) {
      if (run.isEmpty) {
        // Outside any run (before the first message or right after a
        // boundary) — nothing to attach to; the next keyed row starts a
        // fresh run after it.
        out.add(row);
      } else {
        run.add(row);
      }
      continue;
    }
    if (run.isNotEmpty && key != runKey) flushRun();
    runKey = key;
    run.add(row);
  }
  flushRun();
  return out;
}

/// Stable class sort for one [repairInvertedToolOrder] message run
/// (equal keys keep input order; index tie-break makes it deterministic).
List<Map<String, dynamic>> _messageClassSort(List<Map<String, dynamic>> run) {
  if (run.length < 2) return run;
  final keys = List<int>.filled(run.length, 0);
  var prevClass = 0;
  var sorted = true;
  for (var i = 0; i < run.length; i++) {
    final kind = run[i]['kind'];
    final cls = kind == 'reasoning'
        ? 0
        : kind == 'assistantText'
        ? 1
        : kind == 'toolCall'
        ? 2
        : prevClass;
    keys[i] = cls;
    if (i > 0 && cls < keys[i - 1]) sorted = false;
    prevClass = cls;
  }
  if (sorted) return run;
  final order = List<int>.generate(run.length, (i) => i);
  order.sort(
    (a, b) => keys[a] != keys[b] ? keys[a].compareTo(keys[b]) : a - b,
  );
  return [for (final i in order) run[i]];
}

/// Groups rows into turns (like the web timeline): a user message starts
/// a new group; assistant text/reasoning/tool rows that follow belong to
/// the same turn and render as ONE message instead of many bubbles.
///
/// A new group starts only on a user message (or the first assistant row
/// after one). Consecutive assistant rows are merged into a single group
/// EVEN IF the server bumps `turnId` mid-response, so one answer never
/// splits into several bubbles each carrying its own feedback buttons.
///
/// Single pass (task 11-19 chat-scroll wave 2 step 3): the assistant-message
/// repair (10-19, [repairInvertedToolOrder]) and the turn grouping share one
/// scan — the old composition materialized the whole repaired list first
/// (a full extra O(rows) allocation per wire frame) only to partition it.
/// Flushed message runs are class-sorted exactly as before
/// ([_messageClassSort] — identity-returning when already canonical), so the
/// output is item-for-item identical; the equivalence is pinned by the
/// golden test `test/ui/chat/group_chat_rows_golden_test.dart`.
List<List<Map<String, dynamic>>> groupChatRows(List<Map<String, dynamic>> rows) {
  final groups = <List<Map<String, dynamic>>>[];
  List<Map<String, dynamic>>? current;

  void addRow(Map<String, dynamic> row) {
    final kind = row['kind'];
    // The workflow control turn's internal model prompt (task 12-04 §3.2):
    // desktop-to-model copy, never rendered — not in any group.
    if (isWorkflowLaunchPromptRow(row)) return;
    if (kind == 'timelineMarker') {
      current = null;
      groups.add([row]);
      return;
    }
    final isUser = kind == 'userInput';
    // A workflow-launch turnHeader always owns its own group: with the
    // internal prompt dropped above it would otherwise neighbour the next
    // turn's header, and `_buildGroup` keeps only the LAST header of a
    // group — the digest would vanish.
    final launchHeader = kind == 'turnHeader' && workflowLaunchOf(row) != null;
    final previousIsLaunchHeader =
        current != null &&
        current!.first['kind'] == 'turnHeader' &&
        workflowLaunchOf(current!.first) != null;
    final startsGroup =
        isUser ||
        launchHeader ||
        previousIsLaunchHeader ||
        current == null ||
        current!.first['kind'] == 'userInput';
    if (startsGroup) {
      current = [row];
      groups.add(current!);
    } else {
      current!.add(row);
    }
  }

  // Run buffer for the inverted-persisted-order repair. Boundaries
  // (turnHeader/userInput) flush and pass through in place; keyless rows
  // inside a run inherit the preceding row's class (attachments travel with
  // their host), keyless rows outside any run pass through.
  var run = <Map<String, dynamic>>[];
  var runKey = '';

  void flushRun() {
    if (run.isEmpty) return;
    for (final row in _messageClassSort(run)) {
      addRow(row);
    }
    run = <Map<String, dynamic>>[];
  }

  for (final row in rows) {
    final kind = row['kind'];
    if (kind == 'turnHeader' || kind == 'userInput') {
      flushRun();
      runKey = '';
      addRow(row);
      continue;
    }
    final key = '${row['assistantResponseId'] ?? ''}';
    if (key.isEmpty) {
      if (run.isEmpty) {
        addRow(row);
      } else {
        run.add(row);
      }
      continue;
    }
    if (run.isNotEmpty && key != runKey) flushRun();
    runKey = key;
    run.add(row);
  }
  flushRun();
  return groups;
}

/// Child-session (subagent) row view (acceptance fix): drops the
/// spawn-time `modelChange` timeline marker the desktop logs when the
/// subagent's configured model differs from the parent's. The child views
/// surface the model themselves (the detail page's AppBar subtitle /
/// [chatModelLabel]'s marker fallback), so the marker at the top of the
/// transcript reads as the model display instead of the transcript.
///
/// Also drops the workflow control turn's internal prompt row
/// ([isWorkflowLaunchPromptRow], task 12-04 R3): the inline Agent expansion
/// mounts child rows through `ChatRow` without `groupChatRows`, so the
/// grouping rule that drops it in the main chat never runs there.
List<Map<String, dynamic>> childSessionRows(
  Iterable<Map<String, dynamic>> rows,
) {
  return repairInvertedToolOrder(
    rows.where((row) {
      if (isWorkflowLaunchPromptRow(row)) return false;
      if (row['kind'] != 'timelineMarker') return true;
      final marker = row['marker'];
      return marker is! Map || marker['type'] != 'modelChange';
    }).toList(),
  );
}

/// The row's display timestamp: the first positive numeric among the
/// usual alias keys (`createdAt`/`sentAt`/`at`). Moved verbatim from
/// `_ChatPageState` — the assistant feedback row and the page's time
/// divider share it.
int? rowTimestamp(Map<String, dynamic>? row) {
  if (row == null) return null;
  for (final key in const ['createdAt', 'sentAt', 'at']) {
    final v = row[key];
    if (v is num && v > 0) return v.toInt();
  }
  return null;
}

/// Shared model label rule for the composer chip and the subagent detail
/// page's AppBar subtitle (design D4) — the official web's provider display
/// rule (`JMe` / composer `$V` semantics): a bare model id for the
/// default/official providers, `provider/model` for third-party providers.
/// Empty when [model] is empty.
///
/// Official providers: empty, `glm`, the desktop-internal `builtin` /
/// `builtin:*` family, and the coding-plan account ids
/// `account:(zai|bigmodel)-*` (the repo's [parsePlanAccess] family rule,
/// live-probed session config carries e.g. `account:zai-individual-coding-
/// plan`) — everything else is a custom provider and prefixes the id.
///
/// The `builtin` family is accepted alongside the live `account:*` ids
/// because the desktop itself canonicalizes it before labeling (asar
/// 3.17.1: `builtin:zai` → `zai-api`, `builtin:*-plan` → `account:*`), and
/// older desktops / the model-provider catalog still hand ZGo those ids.
/// Its official predicate only matches plan account ids, so treating
/// `builtin*` as a third-party provider would prefix labels the desktop
/// never shows.
String modelLabelOf(String model, String provider) {
  if (model.isEmpty) return '';
  final p = provider.trim();
  final official = p.isEmpty ||
      p == 'glm' ||
      p == 'builtin' ||
      p.startsWith('builtin:') ||
      RegExp(r'^account:(zai|bigmodel)-').hasMatch(p);
  if (official) return model;
  if (model.startsWith('$p/')) return model;
  return '$p/$model';
}

/// Display label of a stored model *value*: the `provider/model` composite
/// the wire carries, optionally with a `$level` thought-level suffix (a
/// settings change's `subagentModel.to` reads
/// `account:zai-individual-coding-plan/GLM-5.4$max`; device 2026-12-05).
/// Official `A2(...).name` (asar 4.0.0): the level is dropped (it lives in a
/// separate field the settings-change copy never renders) and the model half
/// labelled with the value's own provider — never the session's, which
/// would prefix an already-complete value a second time.
String modelValueLabelOf(String value) {
  final v = value.trim();
  final slash = v.indexOf('/');
  final provider = slash > 0 ? v.substring(0, slash) : '';
  final model = slash > 0 ? v.substring(slash + 1) : v;
  final level = model.indexOf(r'$');
  final bare = level > 0 ? model.substring(0, level) : model;
  return bare.isEmpty ? v : modelLabelOf(bare, provider);
}

/// Model label for the subagent detail page's AppBar subtitle (design D4):
/// [modelLabelOf] over the snapshot config, with the child-session
/// `modelChange` marker as the fallback model source.
String chatModelLabel(ConversationState state) {
  var model = state.currentModel;
  if (model.isEmpty) {
    // Child-session snapshots may land without config; the transcript's
    // newest `modelChange` marker still carries the model in force — the
    // desktop logs it at spawn time even when the snapshot is bare.
    for (final row in state.rows.reversed) {
      if (row['kind'] != 'timelineMarker') continue;
      final marker = row['marker'];
      if (marker is Map && '${marker['type'] ?? ''}' == 'modelChange') {
        model = '${marker['toModel'] ?? ''}';
        break;
      }
    }
  }
  return modelLabelOf(model, '${state.config?['provider'] ?? ''}');
}

/// Page-level navigation callbacks threaded down the timeline construction
/// chain (ADR-0008 rule ii): inner rows hold a [ConversationPort] plus this
/// immutable value object instead of the page's `ChatPageHost` union.
/// Built by the page that owns the host; every callback is optional, so
/// tests and read-only surfaces can omit it (the affordance disappears).
class ChatPageActions {
  const ChatPageActions({
    this.fork,
    this.askInSideChat,
    this.openSubagent,
    this.openWorkflowRun,
    this.quote,
    this.quoteEntryAllowed,
  });

  /// Message-action sheet / feedback 「分叉」: the page runs
  /// `forkAssistant` and pushes the new session on its own host.
  final void Function(
    BuildContext context,
    String sessionId,
    Map<String, dynamic> target,
  )? fork;

  /// 「在辅助对话中提问」: the page asks, creates the side session and
  /// pushes it.
  final void Function(BuildContext context, String sessionId)? askInSideChat;

  /// Drill-in to a child-session detail page (Agent tile, subagent row,
  /// goal panel, works sheet) through the page's host + shared feed.
  /// [stopControl] is the running entry's strict `{taskId, executionId}`
  /// pair (normalized by [subagentStopControlOf]); null on entries that
  /// only know the legacy work id (the detail page then falls back).
  final void Function(
    BuildContext context,
    SubagentFeed feed, {
    required String? childSessionId,
    String? title,
    String? subagentType,
    String? workId,
    String? parentSessionId,
    bool running,
    Duration? confirmWindow,
    Map<String, dynamic>? stopControl,
  })? openSubagent;

  /// Drill-in to the read-only workflow run page (design 11-03 §6). Read-only
  /// surfaces omit it; the workflow card's detail chevron then disappears.
  final OpenWorkflowRun? openWorkflowRun;

  /// 「引用此段」 of the message-action sheet (task 11-13-quote-comment-lite
  /// R1): the page opens the isolated selection view and keeps the resulting
  /// quote in its composer state. [markdown] tells the page how to render the
  /// row body inside the selection surface.
  final void Function(
    BuildContext context,
    String sessionId,
    String text, {
    required bool markdown,
  })? quote;

  /// Live capability gate of [quote] (version gate + cached probe verdict).
  /// A callback, not a bool: the sheet is built on long-press, so a probe
  /// verdict landing after page construction must be honored. Null keeps the
  /// entry visible (tests / partial renders).
  final bool Function()? quoteEntryAllowed;
}

class ChatTurnGroup extends StatefulWidget {
  final List<Map<String, dynamic>> rows;
  final ConversationPort conversation;
  final String sessionId;
  final Future<void> Function(String, Future<dynamic> Function()) onAction;
  final ConversationState state;
  final SubagentFeed feed;

  /// Workspace file-preview plumbing (markdown images, tappable file
  /// entries) — shared across all turn groups of the page.
  final ChatPreview preview;

  /// Terminal-footer confirm window (see [_ChatTurnGroupState]).
  final Duration confirmWindow;

  /// Inline edit-resend (D1): the page-level editing-row notifier + the
  /// send callback (target is derived from the user row; the command itself
  /// converges on the page).
  final ValueNotifier<String?>? editingRowId;
  final Future<void> Function(
    Map<String, dynamic> target,
    String newText,
    bool rewind,
  )? onEditSend;

  /// Page-level navigation callbacks (ADR-0008 rule ii) — fork / side-chat
  /// / subagent drill-in. Null on surfaces without a host (tests, partial
  /// renders): the corresponding affordances disappear.
  final ChatPageActions? actions;

  /// Page-shared workspace Git controller — feeds the message change
  /// capsule (D3) and the review panel it opens. Optional so tests can omit
  /// it; the capsule then never renders.
  final GitWorkspaceController? gitController;

  /// Read-only boundary (design D2): true on the subagent detail page.
  /// Hides every send-shaped affordance the turn renders — the feedback
  /// row (copy/like/dislike/fork/hooks), the user bubble's edit-resend
  /// plumbing and the file-changes 撤销 button. Pure browsing (tool
  /// drill-in, previews, diff/collapse) stays.
  final bool readOnly;

  /// Side-chat restricted-command closure (task 11-11 R5/AC6): true on the
  /// chromeless tab child. Hides the restricted entries only — the
  /// long-press sheet's edit-resend / retry / fork / side-ask, the feedback
  /// row's fork button and the user bubble's edit affordance. Browsing
  /// stays (copy/like/hooks/rewind/file changes/drill-in), which is where
  /// this differs from [readOnly].
  final bool sideChat;

  /// The task row's `lastError` meta (`TaskMetaPort.taskLastError`) — shown
  /// as the one-line preview under an errored turn's pill, and as the
  /// detail sheet behind it (task 11-08-error-detail). Null on surfaces
  /// without a task-row data source (subagent detail page, tests): the
  /// preview line simply never renders.
  final Map<String, dynamic>? lastError;

  /// Page-owned measurement handle (task 11-19 step 4): the chat page's turn
  /// navigator reads the highlighted group's RenderBox through this key
  /// instead of walking the whole element tree every scroll frame. It is
  /// mounted on the build ROOT container (Column / marker row / empty
  /// shrink), which resolves to the same RenderBox `_builtGroups()` used to
  /// find — the `turn-…` [key] contract is untouched (transcript_viewport
  /// hard-codes it for the stick/anchor chain). Null on surfaces without a
  /// navigator (detail page, inline expansion, tests).
  final GlobalKey? groupRenderKey;

  /// Agent-row → spawned-subagent-row table shared by the whole page
  /// (task 11-19 R5/design D4) — the shared instance returned by
  /// [agentSubagentIndex] for this page's rows, or null when the group holds
  /// no Agent tool row. A construct-time input, NOT a build-time lookup: a
  /// subagent row appended at the tail (`row.appended` → `rows.add`) leaves
  /// this group's OWN rows identical, so the page-level widget cache
  /// ([sameInputs]) would hand the same instance back and the group build
  /// would never run — the drill-in arrow would silently stay missing. The
  /// table's identity is therefore part of the fingerprint; the table
  /// itself is memoized by row-reference snapshot, so the item builder pays
  /// one reference walk, never a per-group row scan.
  final Map<int, Map<String, dynamic>>? agentSubagentByRowId;

  /// Session-level availability of `fork` / `rewindFiles` (task 11-24 R3):
  /// resolved by the page from [ConversationState.isActionAllowed] and
  /// carried as construct-time booleans — a build-time `state.isActionAllowed`
  /// read would leave the memoized group subtree stale on an availability
  /// flip that changes no row (chat-conventions §9 memo discipline).
  final bool forkAllowed;
  final bool rewindFilesAllowed;

  const ChatTurnGroup({
    super.key,
    required this.rows,
    required this.conversation,
    required this.sessionId,
    required this.onAction,
    required this.state,
    required this.feed,
    required this.preview,
    required this.confirmWindow,
    this.actions,
    this.editingRowId,
    this.onEditSend,
    this.gitController,
    this.readOnly = false,
    this.sideChat = false,
    this.lastError,
    this.groupRenderKey,
    this.agentSubagentByRowId,
    this.forkAllowed = true,
    this.rewindFilesAllowed = true,
  });

  /// Whether [next] carries the same rendering inputs as [prev] — the
  /// widget-instance reuse gate of the main list (task 11-19 chat-scroll
  /// wave 2 step 3) and the invalidation compare of the inner body memo.
  ///
  /// Row identity IS the content fingerprint: rows are immutable by
  /// contract (conversation_state replaces every touched row map
  /// copy-on-write; chat-conventions §9), so element-wise reference
  /// equality over the whole group means the turn is unchanged — no
  /// content deep-compare, which would betray the contract's purpose.
  /// The first/last + length shortcut is NOT enough: a mid-list row can
  /// update alone (tool progress, feedback upsert), so every index is
  /// compared (a pointer scan, tail-first because deltas land at the tail).
  ///
  /// Every plumbing field must match too: reusing an instance built for a
  /// different `lastError` / editing notifier / read-only flag / render key
  /// would pin stale behaviour on it. Callbacks are compared with `==` —
  /// Dart guarantees method tear-offs of the same receiver + method are
  /// equal closures (`identical` would make every teardown miss).
  static bool sameInputs(ChatTurnGroup prev, ChatTurnGroup next) {
    if (prev.key != next.key) return false;
    final a = prev.rows;
    final b = next.rows;
    if (a.length != b.length) return false;
    for (var i = a.length - 1; i >= 0; i--) {
      if (!identical(a[i], b[i])) return false;
    }
    return identical(prev.conversation, next.conversation) &&
        prev.sessionId == next.sessionId &&
        prev.onAction == next.onAction &&
        identical(prev.state, next.state) &&
        identical(prev.feed, next.feed) &&
        identical(prev.preview, next.preview) &&
        prev.confirmWindow == next.confirmWindow &&
        identical(prev.editingRowId, next.editingRowId) &&
        prev.onEditSend == next.onEditSend &&
        identical(prev.actions, next.actions) &&
        identical(prev.gitController, next.gitController) &&
        prev.readOnly == next.readOnly &&
        prev.sideChat == next.sideChat &&
        identical(prev.lastError, next.lastError) &&
        identical(prev.groupRenderKey, next.groupRenderKey) &&
        prev.forkAllowed == next.forkAllowed &&
        prev.rewindFilesAllowed == next.rewindFilesAllowed &&
        // Shared table instance (see [agentSubagentByRowId]): identical ⇔ the
        // tree-referenced rows are unchanged, since the table is rebuilt
        // exactly when its row-reference snapshot fails.
        identical(prev.agentSubagentByRowId, next.agentSubagentByRowId);
  }

  @override
  State<ChatTurnGroup> createState() => _ChatTurnGroupState();
}

/// One turn group: user bubble (if any) → turn header (已工作 N + pill,
/// rendered at the TOP of the turn) → ordered assistant parts →
/// file-changes card (always-visible rounded bar with 撤销).
class _ChatTurnGroupState extends State<ChatTurnGroup> {
  bool _showChanges = true;

  /// Memoized build root (task 11-19 chat-scroll wave 2 step 2). When the
  /// group's row instances are unchanged, [build] hands the framework the
  /// previously built subtree root — `identical` widget → Flutter skips the
  /// whole subtree update, markdown parses included. The legitimacy is the
  /// row-instance-immutability contract (chat-conventions §9); see
  /// [ChatTurnGroup.sameInputs].
  ///
  /// Invalidation paths: [didUpdateWidget] (any input change, compared
  /// through [ChatTurnGroup.sameInputs]); the internal state flips below
  /// (expansion toggle, terminal confirm) because those change what the
  /// cached subtree renders. Theme / locale / text-scale are NOT this
  /// memo's business: this State registers no inherited dependency (the
  /// cached children carry their own), so a flip marks those child elements
  /// dirty directly — an identical parent widget does not stop
  /// [InheritedWidget] notifications. Asserted by the theme flip case in
  /// `test/ui/chat/timeline_group_memo_test.dart`.
  Widget? _memoBody;

  /// Non-row [ConversationState] inputs the subtree reads: [_UserBubble]'s
  /// rewind-disabled flag (`isRunning`), the long-press/diff affordances
  /// (`sawRowActions`), and — only for groups that read the workflow mirror
  /// ([groupReadsWorkflowRuns]: a workflow tool row, or a row carrying
  /// `workflowLaunch`, whose launch digest renders the run card) — the live
  /// mirror family (`workflowRuns`; the card dispatches on it and its build
  /// reads it). Compared per build so a state-only frame
  /// (control/config patch) cannot leave a stale subtree on screen.
  bool? _memoIsRunning;
  bool? _memoSawRowActions;
  WorkflowRuns? _memoWorkflowRuns;
  bool _memoHasWorkflowRows = false;

  /// Terminal-footer gate (F) — the hold window itself; the footer's
  /// business flag stays in [_terminalConfirmed].
  late final ConfirmGate _terminalGate = ConfirmGate(
    window: widget.confirmWindow,
    onConfirmed: () {
      if (mounted && turnTerminalPhases.contains(_headerPhase ?? '')) {
        setState(() {
          _memoBody = null; // the footer/pill render set changed
          _terminalConfirmed = true;
        });
      }
    },
  );

  /// Whether the turn's terminal footer (terminal phase pill + feedback
  /// row) may render — see [_reconcileTerminal].
  bool _terminalConfirmed = false;

  @override
  void initState() {
    super.initState();
    // A terminal phase observed on the FIRST build (history / snapshot) has
    // no running predecessor to protect — render its footer immediately.
    _terminalConfirmed =
        turnTerminalPhases.contains(_headerPhase ?? '');
  }

  @override
  void didUpdateWidget(ChatTurnGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    _reconcileTerminal();
    // Any input change invalidates the cached subtree. `_reconcileTerminal`
    // may already have cleared it through its own setState — clearing twice
    // is a no-op.
    if (!ChatTurnGroup.sameInputs(oldWidget, widget)) _memoBody = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Fires once, right after mount: this State's own build registers no
    // inherited dependency (on a hit it returns the cached root without
    // constructing children; on a miss the children — not this State — take
    // the Theme / UiSettings / text-scale deps). Theme / locale / text-scale
    // freshness therefore does NOT ride this clear: those flips mark the
    // dependent leaf elements dirty directly, and the identical-parent
    // shortcut does not suppress [InheritedWidget] notifications. Keep the
    // clear as an invariant guard for any inherited read this State may add
    // later (theme flip case in test/ui/chat/timeline_group_memo_test.dart).
    _memoBody = null;
  }

  @override
  void dispose() {
    _terminalGate.dispose();
    super.dispose();
  }

  String? get _headerPhase {
    for (final row in widget.rows) {
      if (row['kind'] == 'turnHeader') return row['state'] as String? ?? '';
    }
    return null;
  }

  /// Whether the feedback row stays hidden: the turn has a header and is
  /// either still running or inside the terminal confirm window. Headerless
  /// groups keep the legacy not-streaming behavior (no header → no gate).
  bool get _feedbackLocked {
    final phase = _headerPhase;
    if (phase == null) return false;
    if (phase == 'running') return true;
    if (turnTerminalPhases.contains(phase)) return !_terminalConfirmed;
    return false;
  }

  /// Terminal-footer gate (F): a turnHeader going terminal mid-session must
  /// persist for [widget.confirmWindow] before the phase pill and feedback
  /// row render. Bridge degradations replay a finished turn as terminal for
  /// a few seconds while the session lives on, which flashed 「已结束」+
  /// feedback buttons on a running conversation (user report 2026-09-16).
  /// The window anchors once — repeated terminal frames don't postpone it.
  void _reconcileTerminal() {
    final terminal = turnTerminalPhases.contains(_headerPhase ?? '');
    if (!terminal) {
      _terminalGate.observe(false);
      if (_terminalConfirmed) {
        setState(() {
          _memoBody = null; // footer/pill render set shrank back
          _terminalConfirmed = false;
        });
      }
      return;
    }
    // First-frame terminal (history / snapshot) was preset in initState —
    // arm nothing, same as the old `_terminalConfirmed ||` guard did.
    if (_terminalConfirmed) return;
    _terminalGate.observe(true);
  }

  @override
  Widget build(BuildContext context) {
    final isRunning = widget.state.isRunning;
    final sawRowActions = widget.state.sawRowActions;
    final workflowRuns = widget.state.workflowRuns;
    final cached = _memoBody;
    if (cached != null &&
        isRunning == _memoIsRunning &&
        sawRowActions == _memoSawRowActions &&
        (!_memoHasWorkflowRows ||
            identical(workflowRuns, _memoWorkflowRuns))) {
      return cached;
    }
    _memoIsRunning = isRunning;
    _memoSawRowActions = sawRowActions;
    _memoWorkflowRuns = workflowRuns;
    _memoHasWorkflowRows = groupReadsWorkflowRuns(widget.rows);
    debugTurnGroupBuilds++;
    return _memoBody = _buildGroup(context);
  }

  Widget _buildGroup(BuildContext context) {
    final rows = widget.rows;
    final conversation = widget.conversation;
    final sessionId = widget.sessionId;
    final onAction = widget.onAction;
    // single timeline marker
    if (rows.length == 1 && rows.first['kind'] == 'timelineMarker') {
      return _withRenderKey(_TimelineMarkerWidget(row: rows.first));
    }
    final first = rows.first;
    final isUserTurn = first['kind'] == 'userInput';

    // The header row moves out of the stream so it renders at the top;
    // for user turns the bubble itself is rendered separately below.
    // hookInvocation rows likewise never render inline (D4: the official UI
    // lifts them into the footer's hooks entry).
    Map<String, dynamic>? header;
    final bodyRows = <Map<String, dynamic>>[];
    for (var i = 0; i < rows.length; i++) {
      if (isUserTurn && i == 0) continue;
      final row = rows[i];
      if (row['kind'] == 'turnHeader') {
        header = row;
      } else if (row['kind'] != 'hookInvocation') {
        bodyRows.add(row);
      }
    }

    final children = <Widget>[];

    // Hook-invocation rows (D4, F6): delivered in the V4 rows stream, the
    // official UI lifts them out of the stream into the turn footer's hooks
    // entry — same lift site as the turnHeader above, so the parts split
    // ([assistantTurnParts]) stays untouched.
    final hookRows = [
      for (final row in rows)
        if (row['kind'] == 'hookInvocation') row,
    ];

    if (isUserTurn) {
      children.add(
        ChatRow(
          key: ValueKey('row-${first['rowId']}'),
          row: first,
          conversation: conversation,
          sessionId: sessionId,
          onAction: onAction,
          state: widget.state,
          preview: widget.preview,
          feed: widget.feed,
          editingRowId: widget.editingRowId,
          onEditSend: widget.onEditSend,
          actions: widget.actions,
          readOnly: widget.readOnly,
          sideChat: widget.sideChat,
          forkAllowed: widget.forkAllowed,
          rewindFilesAllowed: widget.rewindFilesAllowed,
        ),
      );
    }
    if (header != null) {
      // A workflow control turn (task 12-04 §3.3): the official timeline
      // shows neither the worked-duration header nor its terminal pill
      // (controlOnly turns have no work state) — only the settings change
      // and the launch digest card. The digest mounts at the header layer
      // for the same SliverList row-count reason as _TurnErrorLine above.
      final launch = workflowLaunchOf(header);
      if (launch != null) {
        children.add(
          _WorkflowLaunchDigest(
            row: header,
            launch: launch,
            state: widget.state,
            readOnly: widget.readOnly,
            actions: widget.actions,
          ),
        );
      } else {
        children.add(
          _TurnHeader(
            row: header,
            hasChanges: header['fileChanges'] is Map,
            expanded: _showChanges,
            onToggle: () => setState(() {
              _memoBody = null; // the change-capsule expansion changed
              _showChanges = !_showChanges;
            }),
            terminalConfirmed: _terminalConfirmed,
          ),
        );
        // The task row's one-line error preview (task 11-08 变体 A): directly
        // under the errored turn's pill, danger plain text, no frame. Gated
        // by the SAME confirm window as the pill — a bridge-replay terminal
        // frame flashing a stale error preview into a running conversation
        // is the exact flash the window exists to prevent, and an error line
        // without its pill would read as a different turn's error.
        //
        // It renders at the header layer, NOT as a stream row: injecting a
        // row would perturb the SliverList's row count / height estimates
        // that the prepend anchor chain measures against (chat-conventions
        // §9).
        final lastError = widget.lastError;
        final errorPreview = errorMessageOf(lastError);
        final phase = header['state'];
        if (errorPreview != null &&
            (phase == 'failed' || phase == 'error') &&
            _terminalConfirmed) {
          children.add(
            _TurnErrorLine(message: errorPreview, error: lastError!),
          );
        }
      }
    }

    // assistant parts in original order (reasoning → text → tool → text …);
    // feedback buttons appear only on the LAST text segment.
    final parts = assistantTurnParts(bodyRows);
    var lastTextIdx = -1;
    for (var i = 0; i < parts.parts.length; i++) {
      if (parts.parts[i].kind == 'text') lastTextIdx = i;
    }
    for (var i = 0; i < parts.parts.length; i++) {
      final p = parts.parts[i];
      if (p.kind == 'text') {
        children.add(
          ChatRow(
            key: p.row == null ? null : ValueKey('row-${p.row!['rowId']}'),
            row: {
              ...?p.row,
              'kind': 'assistantText',
              'text': p.text,
              if (p.streaming) 'state': 'streaming',
            },
            showFeedback: i == lastTextIdx,
            hookRows: i == lastTextIdx ? hookRows : const [],
            conversation: conversation,
            sessionId: sessionId,
            onAction: onAction,
            state: widget.state,
            preview: widget.preview,
            feed: widget.feed,
            turnFeedbackLocked: _feedbackLocked,
            actions: widget.actions,
            readOnly: widget.readOnly,
            sideChat: widget.sideChat,
            forkAllowed: widget.forkAllowed,
            rewindFilesAllowed: widget.rewindFilesAllowed,
          ),
        );
      } else if (p.kind == 'rowGroup') {
        children.add(
          ToolGroupCard(
            key: ValueKey(
              'row-${(p.group ?? [if (p.row != null) p.row!]).first['rowId']}',
            ),
            rows: p.group ?? [if (p.row != null) p.row!],
            conversation: conversation,
            sessionId: sessionId,
            onAction: onAction,
            state: widget.state,
            preview: widget.preview,
            feed: widget.feed,
            actions: widget.actions,
            readOnly: widget.readOnly,
            subagentByRowId: widget.agentSubagentByRowId,
          ),
        );
      } else {
        children.add(
          ChatRow(
            key: ValueKey('row-${p.row!['rowId']}'),
            row: p.row!,
            showFeedback: false,
            conversation: conversation,
            sessionId: sessionId,
            onAction: onAction,
            state: widget.state,
            preview: widget.preview,
            feed: widget.feed,
            // Ungrouped single tool row (often a lone Agent call): its
            // drill-in arrow needs the same shared lookup as the grouped
            // card — missing it would silently drop the arrow here.
            subagentRow: widget.agentSubagentByRowId?[
                (p.row!['rowId'] as num?)?.toInt()],
            actions: widget.actions,
            readOnly: widget.readOnly,
            sideChat: widget.sideChat,
            forkAllowed: widget.forkAllowed,
            rewindFilesAllowed: widget.rewindFilesAllowed,
          ),
        );
      }
    }

    // Message-level change capsule (D3), adjacent to and above the
    // file-changes card. Workspace-level git summary wins over the turn's
    // own fileChanges (design decision 3); neither → nothing renders.
    final gitController = widget.gitController;
    final headerRow = header;
    if (gitController != null && headerRow != null) {
      children.add(
        AnimatedBuilder(
          animation: gitController,
          builder: (context, _) {
            final stats = gitController.workspaceStats;
            return ChangeCapsule(
              gitWorktree: stats.fileCount > 0 ? stats : null,
              activeTask: statsFromFileChanges(headerRow['fileChanges']),
              onOpen: () => showGitReviewPanel(
                context,
                gitController,
                preview: widget.preview,
              ),
            );
          },
        ),
      );
    }

    // File-changes card at the end of the turn.
    final fileChanges = header?['fileChanges'];
    if (fileChanges is Map && _showChanges) {
      children.add(
        _FileChangesBar(
          changes: fileChanges.cast<String, dynamic>(),
          conversation: conversation,
          sessionId: sessionId,
          row: header!,
          onAction: onAction,
          readOnly: widget.readOnly,
          // Resolved against the turnHeader row itself (the wire hangs
          // canRewindFiles on it); the bar stays dumb.
          rewindAllowed:
              rowActionAllowed(widget.state, header, 'canRewindFiles'),
          rewindFilesAllowed: widget.rewindFilesAllowed,
        ),
      );
    }
    if (children.isEmpty) return _withRenderKey(const SizedBox.shrink());
    return _withRenderKey(Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ));
  }

  /// Mounts the page's measurement [ChatTurnGroup.groupRenderKey] on the
  /// build root. Every branch gets it (marker row / empty shrink / body
  /// Column) so the key exists for every group the page registers.
  Widget _withRenderKey(Widget child) {
    final key = widget.groupRenderKey;
    return key == null ? child : KeyedSubtree(key: key, child: child);
  }
}

/// Three-state row-level command availability, read off the desktop's
/// per-row `actions` patch (research/row-actions-push.md is the wire
/// authority):
///
/// - `true`  — the row's `actions` map carries `key: true`: allow, render
///   as today;
/// - `false` — the row has an `actions` map without that key (the desktop
///   only ever writes `literal(true)`, and an empty map normalizes away),
///   OR the row has no `actions` member at all in a conversation that has
///   shown the surface ([ConversationState.sawRowActions]): the desktop
///   said unavailable — tighten (hide the entry);
/// - `null`  — no `actions` member and the conversation never showed the
///   surface (older desktop, capability gate never armed): fall back to the
///   pre-existing rendering, so old desktops keep every entry.
///
/// Callers tighten only on `== false`; `null` and `true` render as before.
bool? rowActionAllowed(
  ConversationState state,
  Map<String, dynamic> row,
  String key,
) {
  final actions = row['actions'];
  if (actions is Map) return actions[key] == true;
  return state.sawRowActions ? false : null;
}

class ChatRow extends StatelessWidget {
  final Map<String, dynamic> row;
  final ConversationPort conversation;
  final String sessionId;
  final Future<void> Function(String, Future<dynamic> Function()) onAction;
  final ConversationState state;
  final bool showFeedback;

  /// Shared child-session subscription pool (Agent tile expansion).
  final SubagentFeed? feed;

  /// Workspace file-preview plumbing (markdown images, tappable entries).
  final ChatPreview preview;

  /// Whether the turn's feedback row stays hidden (running turn or terminal
  /// confirm window — see [_ChatTurnGroupState._feedbackLocked]).
  final bool turnFeedbackLocked;

  /// Hook-invocation rows of the turn (D4) — rendered as the hooks entry on
  /// the last text segment's feedback row; empty elsewhere.
  final List<Map<String, dynamic>> hookRows;

  /// Agent tool row only: the spawned `kind=='subagent'` row matching this
  /// row's `toolCallId`, resolved by the caller through the shared
  /// [agentSubagentIndex] table (task 11-19 R5/design D4). A construct-time
  /// input because the page-level group-widget memo skips the whole subtree
  /// update otherwise — the appended row leaves the Agent's own group rows
  /// identical. Null for every non-agent row.
  final Map<String, dynamic>? subagentRow;

  /// Inline edit-resend plumbing (D1) — user rows only; see
  /// [ChatTurnGroup].
  final ValueNotifier<String?>? editingRowId;
  final Future<void> Function(
    Map<String, dynamic> target,
    String newText,
    bool rewind,
  )? onEditSend;

  /// Page-level navigation callbacks (ADR-0008 rule ii) — fork /
  /// side-chat / subagent drill-in; null hides those affordances.
  final ChatPageActions? actions;

  /// Read-only boundary (design D2): masks [showFeedback] (the whole
  /// feedback row — copy/like/dislike/fork/hooks — stays unrendered) and
  /// nulls the user bubble's edit-resend plumbing.
  final bool readOnly;

  /// Side-chat restricted-command closure (task 11-11 R5/AC6): drops the
  /// long-press sheet's edit-resend / retry / fork / side-ask entries, the
  /// feedback row's fork button and the user bubble's edit affordance.
  /// Everything else (copy/like/hooks/rewind/file changes) stays.
  final bool sideChat;

  /// Session-level `availability.fork.allowed` (task 11-24 R3), resolved by
  /// [ChatTurnGroup] at construct time. False hides the fork entries exactly
  /// like an unavailable row-level `canFork` (official 4.0.0 reads
  /// `availability.fork.allowed` on the row's fork action).
  final bool forkAllowed;

  /// Session-level `availability.rewindFiles.allowed` (task 11-24 R3),
  /// resolved by [ChatTurnGroup] at construct time. False hides the
  /// file-change card's 撤销 exactly like an unavailable row-level
  /// `canRewindFiles`.
  final bool rewindFilesAllowed;

  const ChatRow({
    super.key,
    required this.row,
    required this.conversation,
    required this.sessionId,
    required this.onAction,
    required this.state,
    required this.preview,
    this.showFeedback = true,
    this.hookRows = const [],
    this.feed,
    this.subagentRow,
    this.turnFeedbackLocked = false,
    this.editingRowId,
    this.onEditSend,
    this.actions,
    this.readOnly = false,
    this.sideChat = false,
    this.forkAllowed = true,
    this.rewindFilesAllowed = true,
  });

  Map<String, dynamic> get _target => {
    'rowId': row['rowId'],
    if (row['entityId'] != null) 'entityId': row['entityId'],
  };

  void _showActions(BuildContext context) {
    final kind = row['kind'];
    if (kind != 'userInput' && kind != 'assistantText') return;
    HapticFeedback.mediumImpact();
    // The row's own element outlives the sheet — the fork flow navigates and
    // snacks after the command round-trip, when the sheet context is gone.
    final rowContext = context;
    final quoteText = row['text'] is String ? row['text'] as String : '';
    showZSheet(
      context,
      isScrollControlled: true,
      builder: (context) => zSheetScaffold(
        context,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Selection quote entry (task 11-13 R1). Reachable on every
            // long-pressable surface EXCEPT readOnly (gated in ChatRow.build
            // before this sheet can open); available in side chats too — the
            // composer there owns its own quote chips.
            if (actions?.quote != null &&
                quoteText.trim().isNotEmpty &&
                (actions!.quoteEntryAllowed?.call() ?? true))
              ListTile(
                leading: const Icon(ZSymbols.format_quote, size: 20),
                title: Text(tr(context, 'chat.selections.quote')),
                onTap: () {
                  Navigator.pop(context);
                  actions!.quote!(
                    rowContext,
                    sessionId,
                    quoteText,
                    markdown: kind == 'assistantText',
                  );
                },
              ),
            if (!sideChat &&
                kind == 'userInput' &&
                rowActionAllowed(state, row, 'canEdit') != false)
              ListTile(
                leading: const Icon(ZSymbols.edit, size: 20),
                title: Text(tr(context, 'chat.action.editResend')),
                onTap: () {
                  Navigator.pop(context);
                  // Inline edit (D1): the card replaces the bubble in place;
                  // the old dialog is retired.
                  editingRowId?.value = '${row['rowId']}';
                },
              ),
            if (!sideChat)
              ListTile(
                leading: const Icon(ZSymbols.replay, size: 20),
                title: Text(tr(context, 'chat.action.retry')),
                onTap: () {
                  Navigator.pop(context);
                  onAction(
                    tr(context, 'chat.action.retry.failed'),
                    () => conversation.conversationCommands
                        .retryTurn(sessionId, _target),
                  );
                },
              ),
            if (!sideChat &&
                actions?.fork != null &&
                forkAllowed &&
                rowActionAllowed(state, row, 'canFork') != false)
              ListTile(
                leading: const Icon(ZSymbols.fork_right, size: 20),
                title: Text(tr(context, 'chat.action.fork')),
                onTap: () {
                  Navigator.pop(context);
                  actions!.fork!(rowContext, sessionId, _target);
                },
              ),
            if (!sideChat && actions?.askInSideChat != null)
              ListTile(
                leading: const Icon(ZSymbols.forum, size: 20),
                title: Text(tr(context, 'chat.selections.askInSideChat')),
                onTap: () {
                  Navigator.pop(context);
                  actions!.askInSideChat!(rowContext, sessionId);
                },
              ),
            // Dead entry on desktops that push row actions: this sheet only
            // opens for user/assistant rows, but applyFileRewind addresses a
            // turnHeader target — the host rejects the click outright
            // (research/row-actions-push.md, target shape). The live entry
            // is the file-changes card's undo. Hide it once the row-actions
            // surface is established; a desktop that never showed it keeps
            // the pre-existing rendering.
            if (!state.sawRowActions && rewindFilesAllowed)
              ListTile(
                leading: const Icon(ZSymbols.history, size: 20),
                title: Text(tr(context, 'chat.action.rewind')),
                onTap: () {
                  Navigator.pop(context);
                  _confirmRewind(context);
                },
              ),
            ListTile(
              leading: const Icon(ZSymbols.difference, size: 20),
              title: Text(tr(context, 'chat.action.fileChanges')),
              onTap: () {
                Navigator.pop(context);
                _showFileChanges(context);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmRewind(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr(context, 'chat.action.rewind.title')),
        content: Text(tr(context, 'chat.action.rewind.body')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr(context, 'devices.add.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: ZColors.danger),
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr(context, 'chat.action.rewind.confirm')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await onAction(
      tr(context, 'chat.action.rewind.failed'),
      () => conversation.conversationCommands.applyFileRewind(sessionId, _target),
    );
  }

  Future<void> _showFileChanges(BuildContext context) async {
    try {
      final changes = await conversation.conversationCommands.fileChanges(sessionId, target: _target);
      if (!context.mounted) return;
      // Defensive parse → tappable file rows (design §4.4); anything not
      // file-row-shaped falls back to the raw JSON sheet (never worse than
      // before).
      final entries = parseFileChanges(changes);
      // Embedded/dual-pane contract: sheets stay on the local navigator
      // (chat-conventions §6 — root-navigator sheets render off-pane).
      showZSheet(
        context,
        useRootNavigator: false,
        builder: (context) => entries == null
            ? JsonSheet(
                title: tr(context, 'chat.action.fileChanges'),
                data: changes,
              )
            : _FileChangesSheet(
                title: tr(context, 'chat.action.fileChanges'),
                entries: entries,
                preview: preview,
              ),
      );
    } catch (e) {
      debugPrint('[chat] fileChanges: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              trP(context, 'chat.action.fileChanges.failed', [
                commandErrorCopy('$e', localeOf(context)) ?? '$e',
              ]),
            ),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final widget_ = switch (row['kind']) {
      'userInput' => _UserBubble(
        row: row,
        conversation: conversation,
        sessionId: sessionId,
        // Read-only boundary (D2) and the side-chat closure (R5/AC6): null
        // plumbing keeps the legacy static bubble (no edit affordance, no
        // inline edit card).
        editingRowId: readOnly || sideChat ? null : editingRowId,
        // The page callback carries the target; the bubble passes it on.
        onEditSend: readOnly || sideChat || onEditSend == null
            ? null
            : (newText, rewind) => onEditSend!(_target, newText, rewind),
        // Row-level availability, resolved here so the bubble stays dumb
        // (no ConversationState). `false` hides the mini edit affordance;
        // `null` / `true` keep it.
        editAllowed: rowActionAllowed(state, row, 'canEdit'),
        rewindRunning: state.isRunning,
      ),
      'assistantText' => _AssistantBubble(
        row: row,
        conversation: conversation,
        sessionId: sessionId,
        state: state,
        preview: preview,
        // Read-only boundary (D2): the feedback row — copy included — is
        // not rendered at all, so masking showFeedback (not just the
        // buttons) is exactly the required shape.
        showFeedback: showFeedback && !readOnly,
        hookRows: hookRows,
        turnFeedbackLocked: turnFeedbackLocked,
        actions: actions,
        sideChat: sideChat,
        forkAllowed: forkAllowed,
      ),
      'reasoning' => _ReasoningTile(
        text: row['text'] as String? ?? '',
        streaming: row['state'] == 'streaming',
      ),
      'toolCall' => _ToolCallTile(
        row: row,
        state: state,
        preview: preview,
        conversation: conversation,
        sessionId: sessionId,
        // Agent rows drill into the subagent's child-session detail page.
        // Resolved upstream (shared row-reference index) so the appended
        // subagent row reaches the already-cached group subtree.
        subagent: subagentRow,
        feed: feed,
        actions: actions,
        readOnly: readOnly,
      ),
      // turnHeader rows are lifted out of the stream by ChatTurnGroup
      'turnHeader' => const SizedBox.shrink(),
      'subagent' => _SubagentTile(
        row: row,
        sessionId: sessionId,
        feed: feed,
        actions: actions,
      ),
      'timelineMarker' => _TimelineMarkerWidget(row: row),
      // Desktop-produced artifact card (task 11-24-alignment-core-gaps R2):
      // pdf/pptx/docx/xlsx/image/html/md/text; only `current` types with a
      // preview surface open.
      'artifact' => _ArtifactRow(
        row: row,
        conversation: conversation,
        sessionId: sessionId,
      ),
      // Unknown kinds must never disappear silently (R4/D3): protocol drift
      // otherwise leaves unexplained gaps in long conversations.
      _ => _UnsupportedRow(row: row),
    };
    final kind = row['kind'];
    if (kind != 'userInput' && kind != 'assistantText') return widget_;
    // Read-only boundary (D2): the long-press sheet is all send-shaped
    // actions (edit-resend/fork/side-ask/rewind/file changes) — suppressed
    // wholesale on the subagent detail page.
    if (readOnly) return widget_;
    return GestureDetector(
      onLongPress: () => _showActions(context),
      child: widget_,
    );
  }
}

/// Single caption line in the weakest ink — the shared shape of both
/// structural placeholders (unknown kind, terminal empty text). Quiet enough
/// to stay out of the reading flow, visible enough to explain a gap.
class _PlaceholderLine extends StatelessWidget {
  final String text;

  const _PlaceholderLine(this.text);

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: ZType.caption.copyWith(color: ZInk.ghost(context)),
    );
  }
}

/// Fallback for an unknown `kind` (R4/D3): a visible caption placeholder
/// instead of the former `SizedBox.shrink()`. The kind value is an internal
/// protocol term — it only reaches debugPrint, never the screen.
class _UnsupportedRow extends StatelessWidget {
  final Map<String, dynamic> row;

  const _UnsupportedRow({required this.row});

  @override
  Widget build(BuildContext context) {
    debugPrint('[chat] unsupported row kind=${row['kind']}');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: _PlaceholderLine(tr(context, 'chat.unsupportedRow')),
    );
  }
}

class _UserBubble extends StatefulWidget {
  final Map<String, dynamic> row;
  final ConversationPort conversation;
  final String sessionId;

  /// Inline edit-resend (D1): the page-level editing notifier + send
  /// callback. Null (non-chat callers) keeps the legacy static bubble.
  final ValueNotifier<String?>? editingRowId;
  final Future<void> Function(String newText, bool rewind)? onEditSend;

  /// Whether the conversation is running — the rewind toggle's disabled
  /// state (official 09: 「对话 + 文件重置」运行中置灰).
  final bool rewindRunning;

  /// Row-level `canEdit` verdict, resolved by [ChatRow] so this bubble
  /// stays free of [ConversationState]: `false` hides the mini edit
  /// affordance, `null` / `true` keep the existing gating.
  final bool? editAllowed;

  const _UserBubble({
    required this.row,
    required this.conversation,
    required this.sessionId,
    this.editingRowId,
    this.onEditSend,
    this.rewindRunning = false,
    this.editAllowed,
  });

  @override
  State<_UserBubble> createState() => _UserBubbleState();
}

class _UserBubbleState extends State<_UserBubble> {
  bool _expanded = false;

  static const _collapsedLines = 14;

  @override
  Widget build(BuildContext context) {
    final editing = widget.editingRowId;
    if (editing != null && widget.onEditSend != null) {
      // ValueListenableBuilder keeps the flip surgical: only this bubble
      // swaps bubble↔card, the rest of the list never rebuilds (the
      // turn-group key stays stable so the TextField's element survives
      // streaming rebuilds — no focus loss).
      return ValueListenableBuilder<String?>(
        valueListenable: editing,
        builder: (context, editingRowId, _) {
          if (editingRowId == '${widget.row['rowId']}') {
            return _InlineEditCard(
              initialText: widget.row['text'] as String? ?? '',
              rewindDisabled: widget.rewindRunning,
              onCancel: () => editing.value = null,
              onSend: widget.onEditSend!,
            );
          }
          return _bubble(context);
        },
      );
    }
    return _bubble(context);
  }

  Widget _bubble(BuildContext context) {
    final text = widget.row['text'] as String? ?? '';
    final attachments = widget.row['attachments'];
    final longText = '\n'.allMatches(text).length >= _collapsedLines;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: Container(
            margin: const EdgeInsets.only(left: 56, top: 8, bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: ZInk.card(context),
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(ZRadius.tile),
                topRight: Radius.circular(ZRadius.tile),
                bottomLeft: Radius.circular(ZRadius.tile),
                bottomRight: Radius.circular(ZRadius.mini),
              ),
              // Mock ruling 09-19 (10-05 closeout D4): the light bubble is
              // a white card on the #f8f8f8 page, separated by the official
              // --color-card-border (10% black) — the weaker 8% tile
              // hairline read as too little contrast. Dark keeps the bare
              // darkCard surface (zero dark delta).
              border: ZInk.isDark(context)
                  ? null
                  : Border.all(color: ZInk.cardBorder(context)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (attachments is List)
                  for (final a in attachments)
                    if (a is Map)
                      _AttachmentView(
                        attachment: a.cast<String, dynamic>(),
                        conversation: widget.conversation,
                        sessionId: widget.sessionId,
                      ),
                if (text.isNotEmpty)
                  // Plain Text on purpose (M0, quote-comment-lite): the
                  // bubble's SelectableText installed a long-press selection
                  // recognizer that won the arena against the row's
                  // actions sheet, so a real-device long-press on the glyphs
                  // never reached the sheet. Selection moved to the isolated
                  // quote view; the bubble keeps its full-copy button below.
                  // The non-scrollable clip still caps collapsed long texts
                  // inside the unbounded ListView (a maxLines cap would
                  // inflate short bubbles to the full line budget).
                  longText && !_expanded
                      ? ConstrainedBox(
                          constraints: const BoxConstraints(
                            maxHeight: _collapsedLines * 21.0,
                          ),
                          child: SingleChildScrollView(
                            physics: const NeverScrollableScrollPhysics(),
                            child: Text(
                              text,
                              style: ZType.body,
                            ),
                          ),
                        )
                      : Text(
                          text,
                          style: ZType.body,
                        ),
                if (longText)
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      minimumSize: Size.zero,
                    ),
                    onPressed: () {
                      HapticFeedback.lightImpact();
                      setState(() => _expanded = !_expanded);
                    },
                    child: Text(
                      _expanded
                          ? tr(context, 'chat.collapse')
                          : tr(context, 'chat.expand'),
                      style: ZType.caption,
                    ),
                  ),
              ],
            ),
          ),
        ),
        // copy / edit affordances sit OUTSIDE the bubble, bottom-right
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _MiniAction(
              icon: ZSymbols.content_copy,
              tooltip: tr(context, 'chat.copy'),
              onTap: () {
                Clipboard.setData(ClipboardData(text: text));
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(tr(context, 'chat.copied')),
                    duration: const Duration(seconds: 1),
                  ),
                );
              },
            ),
            if (widget.editingRowId != null &&
                widget.onEditSend != null &&
                widget.editAllowed != false)
              _MiniAction(
                icon: ZSymbols.edit,
                tooltip: tr(context, 'chat.action.editResend'),
                onTap: () =>
                    widget.editingRowId!.value = '${widget.row['rowId']}',
              ),
          ],
        ),
      ],
    );
  }
}

/// Inline edit-resend card (D1, official 09 shoot): the user bubble becomes
/// an edit area with a `取消` / `对话 + 文件重置`（rewind direct-send, greyed
/// while running）/ `发送` action row — both action buttons send immediately,
/// there is no toggle state. Holds its own controller; the send actions ride
/// the page callback ([_ChatPageState._sendUserEdit]) — the card never
/// touches conversation commands. Replaces the bubble INSIDE its turn group, so
/// the Scaffold Column structure is untouched (keyboard contract §8-1) and
/// the stable `turn-<rowId>` key keeps this State alive across rebuilds.
class _InlineEditCard extends StatefulWidget {
  final String initialText;

  /// True while the conversation runs — the rewind direct-send greys out
  /// (official) while the preserve send stays available.
  final bool rewindDisabled;
  final VoidCallback onCancel;
  final Future<void> Function(String newText, bool rewind) onSend;

  const _InlineEditCard({
    required this.initialText,
    required this.rewindDisabled,
    required this.onCancel,
    required this.onSend,
  });

  @override
  State<_InlineEditCard> createState() => _InlineEditCardState();
}

class _InlineEditCardState extends State<_InlineEditCard> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialText,
  );
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    // Live send-button enablement while typing.
    _controller.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _send(bool rewind) async {
    final text = _controller.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await widget.onSend(text, rewind);
    } finally {
      // The page closes the editor on success (notifier → null); on failure
      // the edit state stays so the user can retry — just un-busy.
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final textEmpty = _controller.text.trim().isEmpty;
    return Container(
      // No 56dp gutter: the editor is an edit surface (like the bottom
      // composer), not a chat bubble — full width keeps cancel / reset /
      // send on one line at 360dp. The gutter belongs to _UserBubble.
      margin: const EdgeInsets.only(top: 8, bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: ZInk.card(context),
        borderRadius: BorderRadius.circular(ZRadius.tile),
        border: Border.all(color: ZInk.cardBorder(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const ValueKey('inline-edit-input'),
            controller: _controller,
            autofocus: true,
            minLines: 1,
            maxLines: 8,
            style: ZType.body,
            enabled: !_sending,
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextButton(
                onPressed: _sending ? null : widget.onCancel,
                child: Text(tr(context, 'common.cancel')),
              ),
              // The two send actions wrap to a second line on narrow screens
              // / long locales (en 'Chat + file reset').
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      // OutlinedButton must carry the shape explicitly: its
                      // M3 default (stadium) is not on the radius ladder.
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius:
                                BorderRadius.circular(ZRadius.field),
                          ),
                        ),
                        // Running turns refuse the rewind direct-send
                        // (official grey state).
                        onPressed:
                            widget.rewindDisabled || _sending || textEmpty
                            ? null
                            : () => _send(true),
                        child: Text(tr(context, 'chat.action.rewindToggle')),
                      ),
                      FilledButton(
                        onPressed: textEmpty || _sending
                            ? null
                            : () => _send(false),
                        child: Text(tr(context, 'chat.action.editSend')),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _MiniAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _MiniAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(icon, size: 14, color: ZInk.ghost(context)),
      tooltip: tooltip,
      onPressed: onTap,
      visualDensity: VisualDensity.compact,
    );
  }
}

class _AttachmentView extends StatefulWidget {
  final Map<String, dynamic> attachment;
  final ConversationPort conversation;
  final String sessionId;

  const _AttachmentView({
    required this.attachment,
    required this.conversation,
    required this.sessionId,
  });

  @override
  State<_AttachmentView> createState() => _AttachmentViewState();
}

class _AttachmentViewState extends State<_AttachmentView> {
  Uint8List? _imageBytes;
  bool _failed = false;

  /// Re-entry guard of the non-image preview read: the card stays inert
  /// while `attachmentRead` is in flight.
  bool _opening = false;

  String get _mime => '${widget.attachment['mime'] ?? ''}'.toLowerCase();

  bool get _isImage => _mime.startsWith('image/');

  String get _ref => '${widget.attachment['ref'] ?? ''}';

  /// Non-image attachments open through the attachment read only when the
  /// ref exists and the extension/mime has a preview surface (R1) — video,
  /// audio and archive formats keep their inert card even without a suffix.
  bool get _dispatchable =>
      _ref.isNotEmpty &&
      !_mime.startsWith('video/') &&
      !_mime.startsWith('audio/') &&
      ChatPreview.dispatchable('${widget.attachment['fileName'] ?? ''}');

  /// Wire size when known (`size` on attachment rows, `sizeBytes` on the
  /// artifact shape) — the pre-flight cap check.
  int? get _knownSize {
    final size = widget.attachment['size'] ?? widget.attachment['sizeBytes'];
    return size is num ? size.toInt() : null;
  }

  @override
  void initState() {
    super.initState();
    if (_isImage) _load();
  }

  Future<void> _load() async {
    final ref = widget.attachment['ref'] as String?;
    if (ref == null) return;
    try {
      final res = await widget.conversation.conversationCommands.attachmentRead(
        widget.sessionId,
        ref: ref,
      );
      if (mounted) setState(() => _imageBytes = res.bytes);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  /// Pulls the whole attachment and hands it to the in-memory dispatch
  /// (R1): over-cap payloads never reach a preview page.
  Future<void> _openPreview() async {
    if (_opening) return;
    final fileName = '${widget.attachment['fileName'] ?? ''}';
    final known = _knownSize;
    if (known != null && known > previewReadCapBytes) {
      _toast(tr(context, 'chat.preview.tooLarge'));
      return;
    }
    setState(() => _opening = true);
    try {
      final res = await widget.conversation.conversationCommands.attachmentRead(
        widget.sessionId,
        ref: _ref,
      );
      if (!mounted) return;
      setState(() => _opening = false);
      if (res.bytes.length > previewReadCapBytes) {
        _toast(tr(context, 'chat.preview.tooLarge'));
        return;
      }
      await openAttachmentBytes(
        context,
        fileName: fileName,
        bytes: res.bytes,
        mimeType: res.mediaType ?? widget.attachment['mime'] as String?,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _opening = false);
      _toast(trP(context, 'chat.attach.openFailed', [fileName]));
    }
  }

  void _toast(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final fileName = '${widget.attachment['fileName'] ?? ''}';
    if (!_isImage) {
      final card = Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: ZInk.tile(context),
          borderRadius: BorderRadius.circular(ZRadius.field),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_opening)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 1.5),
              )
            else
              Icon(
                ZSymbols.insert_drive_file,
                size: 16,
                color: ZInk.muted(context),
              ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                fileName,
                style: ZType.sub.copyWith(color: ZInk.soft(context)),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      );
      if (!_dispatchable) return card;
      return InkWell(
        onTap: _opening ? null : _openPreview,
        borderRadius: BorderRadius.circular(ZRadius.field),
        child: card,
      );
    }
    if (_failed) {
      return Text(
        trP(context, 'chat.attach.loadFailed', [fileName]),
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      );
    }
    if (_imageBytes == null) {
      return const Padding(
        padding: EdgeInsets.all(12),
        child: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 1.5),
        ),
      );
    }
    return Padding(
      // Gallery rhythm: consecutive image attachments in one bubble need a
      // clear seam (user feedback: 6px read as "glued together").
      padding: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        onTap: () => Navigator.of(context).push(
          zRoute((_) =>
              ImageViewerPage(bytes: _imageBytes!, fileName: fileName)),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(ZRadius.field),
          // Decode at the painted width (220dp × dpr), not the file's full
          // resolution: phone screenshots are 2000px+ wide and the bubble
          // paid for the oversized decode whenever the image cache missed.
          child: Image.memory(
            _imageBytes!,
            width: 220,
            fit: BoxFit.cover,
            cacheWidth: (220 * MediaQuery.devicePixelRatioOf(context)).round(),
          ),
        ),
      ),
    );
  }
}

/// Artifact types with a preview surface (R2). The office containers
/// (pptx/docx/xlsx) have no page in this app and stay card-only.
const _previewableArtifactTypes = {'image', 'pdf', 'html', 'md', 'text'};

/// Artifact row (task 11-24-alignment-core-gaps R2): the artifact the
/// desktop produced (pdf/pptx/docx/xlsx/image/html/md/text) renders as a
/// card with its display name, type and size. Only `current` rows whose
/// type has a preview surface open; the read path is the same
/// `attachmentRead` + [openAttachmentBytes] pair the attachment card uses
/// (`ref` alone — artifact rows carry no `target`/`attachmentIndex`).
class _ArtifactRow extends StatefulWidget {
  final Map<String, dynamic> row;
  final ConversationPort conversation;
  final String sessionId;

  const _ArtifactRow({
    required this.row,
    required this.conversation,
    required this.sessionId,
  });

  @override
  State<_ArtifactRow> createState() => _ArtifactRowState();
}

class _ArtifactRowState extends State<_ArtifactRow> {
  /// Re-entry guard while `attachmentRead` is in flight.
  bool _opening = false;

  String get _displayName {
    for (final key in const ['displayName', 'logicalArtifactKey', 'ref']) {
      final value = '${widget.row[key] ?? ''}'.trim();
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  String get _artifactType => '${widget.row['artifactType'] ?? ''}';

  String get _ref => '${widget.row['ref'] ?? ''}';

  String? get _mimeType => widget.row['mimeType'] as String?;

  int? get _sizeBytes => (widget.row['sizeBytes'] as num?)?.toInt();

  /// `state` is the single literal `current` on the 4.0.0 wire; anything
  /// else is a future value — keep the card, drop the tap.
  bool get _openable =>
      '${widget.row['state'] ?? 'current'}' == 'current' &&
      _ref.isNotEmpty &&
      _previewableArtifactTypes.contains(_artifactType);

  String? _effectiveArtifactMime(String? responseMediaType) {
    final resMime = responseMediaType?.trim() ?? '';
    if (resMime.isNotEmpty &&
        !resMime.toLowerCase().startsWith('application/octet-stream')) {
      return resMime;
    }
    final rowMime = _mimeType?.trim() ?? '';
    if (rowMime.isNotEmpty &&
        !rowMime.toLowerCase().startsWith('application/octet-stream')) {
      return rowMime;
    }
    return switch (_artifactType) {
      'pdf' => 'application/pdf',
      'image' => 'image/png',
      'html' => 'text/html',
      'md' => 'text/markdown',
      'text' => 'text/plain',
      _ => null,
    };
  }

  /// Pulls the artifact bytes and hands them to the in-memory dispatch;
  /// same cap gate as the attachment card.
  Future<void> _open() async {
    if (!_openable || _opening) return;
    final known = _sizeBytes;
    if (known != null && known > previewReadCapBytes) {
      _toast(tr(context, 'chat.preview.tooLarge'));
      return;
    }
    setState(() => _opening = true);
    try {
      final res = await widget.conversation.conversationCommands.attachmentRead(
        widget.sessionId,
        ref: _ref,
      );
      if (!mounted) return;
      setState(() => _opening = false);
      if (res.bytes.length > previewReadCapBytes) {
        _toast(tr(context, 'chat.preview.tooLarge'));
        return;
      }
      await openAttachmentBytes(
        context,
        fileName: _displayName,
        bytes: res.bytes,
        mimeType: _effectiveArtifactMime(res.mediaType),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _opening = false);
      _toast(trP(context, 'chat.artifact.openFailed', [_displayName]));
    }
  }

  void _toast(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final meta = [
      if (_artifactType.isNotEmpty) _artifactType,
      if (_sizeBytes != null) _formatBytes(_sizeBytes!),
    ].join(' · ');
    final icon = switch (_artifactType) {
      'image' => ZSymbols.image,
      'pdf' || 'html' || 'md' || 'text' => ZSymbols.description,
      _ => ZSymbols.insert_drive_file,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: ZTile.seam),
      child: Material(
        color: ZInk.tile(context),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZRadius.tile),
        ),
        child: InkWell(
          onTap: !_openable || _opening ? null : _open,
          child: Padding(
            padding: const EdgeInsets.all(ZTile.headPadding),
            child: Row(
              children: [
                Icon(icon, size: ZTile.iconSize, color: ZInk.muted(context)),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.body.copyWith(color: ZInk.solid(context)),
                      ),
                      if (meta.isNotEmpty)
                        Text(
                          meta,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ZType.caption
                              .copyWith(color: ZInk.muted(context)),
                        ),
                    ],
                  ),
                ),
                if (_opening) ...[
                  const SizedBox(width: 8),
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 1.5),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Human byte size of an artifact card: B under 1 KiB, one decimal for
/// KB/MB (artifact sizes are metadata, not a live counter).
String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
  return '${(kb / 1024).toStringAsFixed(1)} MB';
}

/// Full-width assistant markdown (no bubble); feedback row (copy / like /
/// dislike / fork) hangs off the last text segment of a turn.
class _AssistantBubble extends StatelessWidget {
  final Map<String, dynamic> row;
  final ConversationPort conversation;
  final String sessionId;
  final ConversationState state;
  final bool showFeedback;

  /// Hook-invocation rows of this turn (D4) — non-empty renders the hooks
  /// entry beside the fork button (official `SVt(rows)` shape: rows →
  /// per-turn extraction, empty → no button).
  final List<Map<String, dynamic>> hookRows;

  /// Workspace file-preview plumbing (markdown images + link dispatch).
  final ChatPreview preview;

  /// Whether the turn's feedback row stays hidden; while the turn runs or
  /// the confirm window holds, the copy/like/dislike/fork row is replaced
  /// by the in-progress spinner (a blip back to running must not flash the
  /// feedback UI, see ChatTurnGroup).
  final bool turnFeedbackLocked;

  /// Page-level navigation callbacks (ADR-0008 rule ii); null hides the
  /// fork entry.
  final ChatPageActions? actions;

  /// Side-chat closure (task 11-11 R5/AC6): the feedback row's fork button
  /// is a restricted command there; copy/like/hooks stay (unlike [readOnly]).
  final bool sideChat;

  /// Session-level `availability.fork.allowed` (task 11-24 R3), resolved by
  /// [ChatRow] at construct time — see [ChatRow.forkAllowed].
  final bool forkAllowed;

  const _AssistantBubble({
    required this.row,
    required this.conversation,
    required this.sessionId,
    required this.state,
    required this.preview,
    this.showFeedback = true,
    this.hookRows = const [],
    this.turnFeedbackLocked = false,
    this.actions,
    this.sideChat = false,
    this.forkAllowed = true,
  });

  void _setFeedback(BuildContext context, String? value) {
    if (sessionId.isEmpty) return;
    // Optimistic: update the icon instantly; server row.upserted confirms.
    state.optimisticRowUpdate(row['rowId'] as num?, {'feedback': value});
    // Fire-and-forget but never unhandled (task 11-13 reconciliation): a
    // degraded-window timeout suspends instead of throwing a plain error,
    // and the sentinel must surface the pending notice. No optimistic
    // rollback: the ledger may still deliver it and the server snapshot is
    // the truth.
    unawaited(
      conversation.conversationCommands
          .setAssistantFeedback(sessionId, {
            'rowId': row['rowId'],
            if (row['entityId'] != null) 'entityId': row['entityId'],
          }, value)
          // then<void> (not catchError): the future's reified type varies
          // with the transport (test fakes may hand back Future<Map>), and
          // catchError's handler must return that exact type.
          .then<void>(
            (_) {},
            onError: (Object e, StackTrace stack) {
              debugPrint('[chat] setAssistantFeedback: $e');
              if (e is CommandSuspendedException && context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(tr(context, 'chat.suspend.pending'))),
                );
              }
            },
          ),
    );
  }

  /// Read-only hook run sheet (D4). Local navigator per the embedded/dual-
  /// pane contract (chat-conventions §6).
  void _showHookRuns(BuildContext context) {
    showZSheet(
      context,
      isScrollControlled: true,
      useRootNavigator: false,
      builder: (context) => _HookRunsSheet(hookRows: hookRows),
    );
  }

  @override
  Widget build(BuildContext context) {
    final text = row['text'] as String? ?? '';
    final streaming = row['state'] == 'streaming';
    final inProgress = streaming || turnFeedbackLocked;
    final feedback = row['feedback'] as String?;
    final timestamp = rowTimestamp(row);
    return Container(
      // Right margin moved out of the bubble (10-14 batch add-on): fenced
      // code blocks inside the markdown must span the full column (aligned
      // with the reasoning/tool cards), so prose keeps the 24dp wrap inset
      // via [AppMarkdown.proseRightInset] instead of this margin.
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Terminal empty text (R4/D3): an assistant row that carries no text
          // would render as an invisible AppMarkdown(''). Show a caption
          // placeholder instead so the turn stays legible. Streaming rows and
          // the feedback-locked transient (turn just ended, feedback UI owns
          // the row) keep the legacy empty markdown — see PRD non-goals.
          if (text.isEmpty && !inProgress)
            _PlaceholderLine(tr(context, 'chat.emptyText'))
          else
            AppMarkdown(
              text,
              // M0 (quote-comment-lite): plain Text + Text code bodies, so the
              // row's long-press action sheet stays reachable on the glyphs
              // (a SelectableText here owned the long-press arena). Free
              // selection lives in the isolated quote view; copy stays on the
              // feedback row and the code-block header. Applies to the
              // subagent detail page and inline expansion too (same shared
              // row) — the recorded, accepted trade-off.
              selectable: false,
              proseRightInset: 24,
              imageResolver: preview.resolveImage,
              onLinkTap: (href) => preview.openLink(context, href),
            ),
          if (showFeedback)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (inProgress)
                  const Padding(
                    padding: EdgeInsets.only(top: 6),
                    child: SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.5),
                    ),
                  )
                else ...[
                  _CopyFeedbackButton(text: text),
                  _FeedbackButton(
                    icon: ZSymbols.thumb_up_alt,
                    tooltip: tr(context, 'chat.feedback.like'),
                    active: feedback == 'like',
                    onTap: () =>
                        _setFeedback(context, feedback == 'like' ? null : 'like'),
                  ),
                  _FeedbackButton(
                    icon: ZSymbols.thumb_down_alt,
                    tooltip: tr(context, 'chat.feedback.dislike'),
                    active: feedback == 'dislike',
                    onTap: () =>
                        _setFeedback(context, feedback == 'dislike' ? null : 'dislike'),
                  ),
                  if (!sideChat &&
                      actions?.fork != null &&
                      forkAllowed &&
                      rowActionAllowed(state, row, 'canFork') != false)
                    _FeedbackButton(
                      icon: ZSymbols.fork_right,
                      tooltip: tr(context, 'chat.feedback.fork'),
                      active: false,
                      onTap: () => actions!.fork!(context, sessionId, {
                        'rowId': row['rowId'],
                        if (row['entityId'] != null)
                          'entityId': row['entityId'],
                      }),
                    ),
                  if (hookRows.isNotEmpty)
                    _FeedbackButton(
                      icon: ZSymbols.webhook,
                      tooltip: tr(context, 'chat.feedback.hooks'),
                      active: false,
                      onTap: () => _showHookRuns(context),
                    ),
                ],
                const Spacer(),
                if (timestamp != null && !inProgress)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Text(
                      _formatClock(timestamp),
                      style: ZType.caption.copyWith(color: ZInk.ghost(context)),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  static String _formatClock(int ms) {
    final time = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}';
  }
}

class _FeedbackButton extends StatelessWidget {
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  /// TalkBack name for the glyph. IconButton hangs the tooltip off the
  /// button node's semantics data, so one string covers both the long-press
  /// bubble and the screen reader.
  final String tooltip;

  const _FeedbackButton({
    required this.icon,
    required this.active,
    required this.onTap,
    required this.tooltip,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(
        icon,
        size: 15,
        color: active ? ZInk.accent(context) : ZInk.ghost(context),
      ),
      tooltip: tooltip,
      onPressed: onTap,
      visualDensity: VisualDensity.compact,
    );
  }
}

/// Assistant-copy button with the official web feedback: tap hard-switches
/// copy → check (no transition, no toast) and reverts after 1200ms
/// (measured on official 3.14.4 web, task 10-05
/// evidence/web-copy-morph-findings.md). Re-tapping during the morph just
/// restarts the window.
class _CopyFeedbackButton extends StatefulWidget {
  final String text;

  const _CopyFeedbackButton({required this.text});

  @override
  State<_CopyFeedbackButton> createState() => _CopyFeedbackButtonState();
}

class _CopyFeedbackButtonState extends State<_CopyFeedbackButton> {
  bool _copied = false;
  Timer? _revertTimer;

  @override
  void dispose() {
    _revertTimer?.cancel();
    super.dispose();
  }

  void _copy() {
    Clipboard.setData(ClipboardData(text: widget.text));
    _revertTimer?.cancel();
    _revertTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
    setState(() => _copied = true);
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(
        _copied ? ZSymbols.check : ZSymbols.content_copy,
        size: 15,
        color: ZInk.ghost(context),
      ),
      tooltip: tr(context, 'chat.copyCode'),
      onPressed: _copy,
      visualDensity: VisualDensity.compact,
    );
  }
}

/// Collapsible "思考过程" strip.
class _ReasoningTile extends StatelessWidget {
  final String text;
  final bool streaming;

  const _ReasoningTile({required this.text, this.streaming = false});

  @override
  Widget build(BuildContext context) {
    return Padding(
      // Turn-part rhythm: reasoning/tool/subagent blocks need a seam
      // between neighbours (0px margins read as glued together).
      padding: const EdgeInsets.only(bottom: ZTile.seam),
      child: Material(
        color: ZInk.tile(context),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZRadius.tile),
        ),
        child: ZPressHighlight(
          pressColor: ZInk.inset,
          child: ExpansionTile(
            dense: true,
            minTileHeight: ZTile.headHeight,
            onExpansionChanged: (_) => HapticFeedback.lightImpact(),
            tilePadding: ZTile.head,
            title: Row(
              children: [
                Icon(
                  ZSymbols.psychology,
                  size: ZTile.iconSize,
                  color: streaming ? ZInk.accentBright(context) : ZInk.faint(context),
                ),
                const SizedBox(width: 8),
                Text(
                  streaming
                      ? tr(context, 'chat.reasoning.thinking')
                      : tr(context, 'chat.reasoning'),
                  style: ZType.sub.copyWith(color: ZInk.muted(context)),
                ),
              ],
            ),
            children: [
              Padding(
                padding: ZTile.body,
                child: AppMarkdown(text, bodyStyle: ZType.sub),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Tool summary: icon + "已写入 file +N" / "终端 · cmd" /
/// "探索 · N 文件", expandable to input/output/diff. The diff body lives
/// INSIDE the expansion (collapsed by default — long agent dumps must not
/// flood the chat); the live progress row stays always visible.
class _ToolCallTile extends StatefulWidget {
  final Map<String, dynamic> row;

  /// Conversation state: the workflow tool-card dispatch joins the row's
  /// display payload against the session's live `workflowRuns` mirror.
  final ConversationState state;

  /// Agent rows only: the conversation role + sessionId + [subagent] wire
  /// the tile's drill-in chevron to the child-session detail page.
  final ConversationPort? conversation;
  final String? sessionId;
  final Map<String, dynamic>? subagent;

  /// Page-level navigation callbacks (ADR-0008 rule ii) — the drill-in
  /// chevron rides [ChatPageActions.openSubagent].
  final ChatPageActions? actions;

  /// Agent rows only: the shared child-session pool backing the inline
  /// transcript in the expansion (see [_AgentChildTimeline]).
  final SubagentFeed? feed;

  /// Workspace file-preview plumbing (tappable file names).
  final ChatPreview preview;

  /// Read-only boundary (D2): the workflow card must not inherit the host
  /// page's run-detail drill-in (the inline child transcript renders the
  /// parent's `actions` while readOnly). Other actions — the subagent
  /// drill-in chain — stay available.
  final bool readOnly;

  const _ToolCallTile({
    required this.row,
    required this.state,
    required this.preview,
    this.conversation,
    this.sessionId,
    this.subagent,
    this.feed,
    this.actions,
    this.readOnly = false,
  });

  @override
  State<_ToolCallTile> createState() => _ToolCallTileState();
}

class _ToolCallTileState extends State<_ToolCallTile> {
  /// Whether the ExpansionTile is open — the inline child transcript mounts
  /// only while expanded so its pooled subscription follows the expansion.
  bool _expanded = false;

  /// Decoded node_repl image bytes, by their base64 payload: `Image.memory`
  /// and the fullscreen viewer share ONE decode of a source. Two
  /// `base64Decode` calls also produce two `MemoryImage` identities the
  /// image cache cannot merge, so every rebuild decoded twice. Bounded by
  /// this row's images — the state dies with the row.
  final Map<String, Uint8List> _imageBytes = {};

  /// Pretty-printed `_kv` bodies by label (input/output/error): the JSON
  /// `jsonDecode` + 2-space re-indent is O(text) on every rebuild while a
  /// row streams, and each label only shows its latest value anyway. Keyed
  /// by label (not by body) so a growing output cannot accumulate prefixes.
  final Map<String, ({String raw, String pretty})> _prettyByLabel = {};

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    // Workflow family dispatch (design 11-03 §3): only rows with a workflow
    // display or a live mirror run take the card; every other tool row —
    // including workflow-named rows from an old desktop with neither source —
    // keeps the bare rendering path below unchanged.
    if (hasWorkflowCard(widget.state, row)) {
      return WorkflowToolCard(
        row: row,
        state: widget.state,
        openWorkflowRun:
            widget.readOnly ? null : widget.actions?.openWorkflowRun,
      );
    }
    final status = row['status'] as String? ?? '';
    final inputText = row['inputText'] as String? ?? '';
    final output = row['output'];
    final outputText = output is Map ? output['text'] as String? ?? '' : '';
    final error = row['error'];
    final progress = row['progress'];
    // Running Bash rows only: tail-line window of the live output. The
    // runtime strips it on settle (incremental `clearSettledOutputPreviews`)
    // and on backgrounded rows, so its presence is the running signal.
    final outputPreview = row['outputPreview'];
    final display = row['display'];
    final diff = extractDiff(row);

    // Icon glyph comes from the module ([toolRowSemantics]); only the tint
    // stays here because it is theme-dependent.
    final color = switch (status) {
      'running' || 'inputStreaming' || 'pendingApproval' => ZInk.accentBright(context),
      'success' => ZInk.successTone(context),
      'error' => ZInk.dangerTone(context),
      'cancelled' => ZInk.warningTone(context),
      _ => ZInk.faint(context),
    };

    final images =
        display is Map &&
            display['kind'] == 'node_repl_images' &&
            display['images'] is List
        ? display['images'] as List
        : const [];

    final summary = toolRowSemantics(
      row,
      locale: localeOf(context),
      diff: diff,
    );

    final agentPrompt = isAgentTool(row) ? promptOf(inputText) : null;
    final childSessionId = widget.subagent?['childSessionId'] as String?;
    final canOpen = widget.actions?.openSubagent != null &&
        widget.feed != null &&
        (childSessionId ?? '').isNotEmpty;

    // Tool row: bold-ish first line (已写入 <file> / 终端 · cmd /
    // 探索 · N 文件) with +/- counts right-aligned; second line = directory
    // path (write/edit) or the tool name. Previewable file names render as
    // a tappable span that dispatches into the preview surfaces (§4.4).
    final filePath = diff?.filePath ?? toolFilePath(inputText);
    final title = Row(
      children: [
        Expanded(
          child: _titleText(context, summary, filePath),
        ),
        if (summary.additions > 0)
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Text(
              '+${summary.additions}',
              style: ZType.caption.copyWith(color: ZInk.successTone(context)),
            ),
          ),
        if (summary.deletions > 0)
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Text(
              '-${summary.deletions}',
              style: ZType.caption.copyWith(color: ZInk.dangerTone(context)),
            ),
          ),
        if (canOpen)
          // chat.toolCall.agent.openInSidePane: on mobile the
          // drill-in affordance opens the child-session detail page. A
          // dedicated hit area keeps the header tap expanding the tile.
          Padding(
            padding: const EdgeInsets.only(left: 6),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => widget.actions!.openSubagent!(
                context,
                widget.feed!,
                childSessionId: childSessionId,
                title: widget.subagent?['summaryText'] as String?,
                subagentType: widget.subagent?['subagentType'] as String?,
                workId: widget.subagent?['workId'] as String?,
                parentSessionId: widget.sessionId,
                running: '${widget.subagent?['status'] ?? ''}' == 'running' ||
                    status == 'running' ||
                    status == 'pending',
                stopControl: widget.subagent == null
                    ? null
                    : subagentStopControlOf(widget.subagent!),
              ),
              child: Icon(
                ZSymbols.chevron_right,
                size: 18,
                color: ZInk.faint(context),
              ),
            ),
          ),
      ],
    );
    final subtitle = summary.subtitle == null
        ? null
        : Text(
            summary.subtitle!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: ZType.caption.copyWith(
              color: ZInk.faint(context),
              fontFamily: 'monospace',
            ),
          );

    return Padding(
      // Turn-part rhythm: seam between neighbouring blocks (see _ReasoningTile).
      padding: const EdgeInsets.only(bottom: ZTile.seam),
      child: Material(
        color: ZInk.tile(context),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZRadius.tile),
        ),
        child: ZPressHighlight(
          pressColor: ZInk.inset,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ListTile's defaults (40px leading box + 16px gap) would push the
              // title 36px further right than the other two tiles' headers.
              ListTileTheme.merge(
                horizontalTitleGap: 8,
                minLeadingWidth: ZTile.iconSize,
                child: ExpansionTile(
                  dense: true,
                  minTileHeight: ZTile.headHeight,
                  onExpansionChanged: (value) {
                    HapticFeedback.lightImpact();
                    setState(() => _expanded = value);
                  },
                  tilePadding: ZTile.head,
                  leading: Icon(summary.icon, size: ZTile.iconSize, color: color),
                  title: title,
                  subtitle: subtitle,
                  // The body is skipped while collapsed (task 11-19 step 3):
                  // the SDK builds ExpansionTile children even offstage, so
                  // extractDiff/_kv/DiffView/decode work ran for invisible
                  // content on every streaming rebuild.
                  children: _expanded
                      ? [
                    // File edits show only the diff: the raw input/output JSON
                    // of a write/edit call is noise the web omits too.
                    // Agent rows expand to the dispatched prompt (web
                    // chat.toolCall.agent.prompt) instead of the raw JSON.
                    if (agentPrompt != null)
                      _kv(
                        context,
                        tr(context, 'chat.tool.agent.prompt'),
                        agentPrompt,
                      )
                    else if (diff == null && inputText.isNotEmpty)
                      _kv(
                        context,
                        tr(context, 'chat.tool.input'),
                        inputText,
                        openPath: toolFilePath(inputText),
                      ),
                    // Bash tail preview (3.17.2 `outputPreview`, mock A3): the
                    // running row's last lines, directly under the input block
                    // (design §2 position) and above the live progress row
                    // outside the expansion. Mutually exclusive with the full
                    // output by direct condition swap — no AnimatedSwitcher:
                    // the runtime strips `outputPreview` on settle, so the
                    // preview condition stops matching in the same upsert that
                    // makes the output kv non-empty.
                    if (diff == null &&
                        outputText.isEmpty &&
                        outputPreview is Map)
                      Padding(
                        padding: ZTile.body,
                        child: _BashOutputPreview(preview: outputPreview),
                      ),
                    if (diff == null && outputText.isNotEmpty)
                      _kv(
                        context,
                        tr(context, 'chat.tool.output'),
                        outputText,
                        openPath: toolFilePath(outputText),
                      ),
                    if (error is Map)
                      _kv(
                        context,
                        tr(context, 'chat.tool.error'),
                        '${error['code'] ?? ''} ${error['message'] ?? ''}',
                      ),
                    // Diff/images live INSIDE the expansion so a collapsed
                    // tool call shows only the "已写入 file +N" summary line.
                    if (diff != null)
                      Padding(
                        padding: ZTile.body,
                        child: DiffView(diff: diff),
                      ),
                    for (final image in images)
                      if (image is Map && image['base64'] is String)
                        _toolImage(context, image['base64'] as String),
                    // Inline child transcript (web childToolCalls):
                    // mounted only while expanded so the pooled child
                    // subscription follows the expansion.
                    if (_expanded &&
                        widget.feed != null &&
                        widget.conversation != null &&
                        (childSessionId ?? '').isNotEmpty)
                      _AgentChildTimeline(
                        feed: widget.feed!,
                        childSessionId: childSessionId!,
                        conversation: widget.conversation!,
                        preview: widget.preview,
                        actions: widget.actions,
                      ),
                  ]
                      : const <Widget>[],
                ),
              ),
              // Live progress stays visible while collapsed.
              if (progress is Map) _ProgressRow(progress: progress),
            ],
          ),
        ),
      ),
    );
  }

  /// One node_repl image: the tap target and the inline painting share the
  /// single decoded byte buffer cached in [_imageBytes] (see the field docs).
  Widget _toolImage(BuildContext context, String base64) {
    final bytes = _imageBytes.putIfAbsent(base64, () => base64Decode(base64));
    return Padding(
      padding: ZTile.body,
      child: InkWell(
        onTap: () => Navigator.of(context).push(
          zRoute((_) => ImageViewerPage(bytes: bytes)),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(ZRadius.field),
          // Same floor/cap as markdown images: a decode -pending or tiny
          // intrinsic image still owns a real tap box; big screenshots stay
          // tile-sized.
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48, maxHeight: 320),
            child: Image.memory(
              bytes,
              fit: BoxFit.contain,
              width: double.infinity,
              errorBuilder: (context, error, stackTrace) =>
                  const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
  }

  /// The summary first line: plain text, or — when the row's file is
  /// previewable (raster image / html, the PRD's dispatch set) — the file
  /// name segment wrapped in a tappable span dispatching into the preview
  /// surfaces (design §4.4 工具行入口). Non-previewable rows keep the
  /// plain title (no dead links).
  Widget _titleText(
    BuildContext context,
    ToolRowSemantics summary,
    String? filePath,
  ) {
    final style = ZType.body.copyWith(
      fontWeight: FontWeight.w500,
      color: ZInk.solid(context),
    );
    final title = summary.title;
    if (filePath == null || !ChatPreview.dispatchable(filePath)) {
      return Text(title,
          maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    }
    final base = filePath.split(RegExp(r'[\\/]')).last;
    final i = title.indexOf(base);
    if (i < 0) {
      return Text(title,
          maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    }
    return Text.rich(
      TextSpan(
        style: style,
        children: [
          TextSpan(text: title.substring(0, i)),
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: InkWell(
              onTap: () => widget.preview.open(context, filePath),
              child: Text(
                base,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style.copyWith(color: ZInk.accentText(context)),
              ),
            ),
          ),
          TextSpan(text: title.substring(i + base.length)),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }

  /// Pretty-print JSON when possible (structured view), cached per label.
  /// The cache key is the label, not the body: `input`/`output`/`error` each
  /// render their latest value, and a streaming output must not leave one
  /// entry per prefix behind.
  String _prettyJson(String label, String value) {
    final cached = _prettyByLabel[label];
    if (cached != null && cached.raw == value) return cached.pretty;
    var display = value;
    try {
      final decoded = jsonDecode(value);
      display = const JsonEncoder.withIndent('  ').convert(decoded);
    } catch (_) {}
    _prettyByLabel[label] = (raw: value, pretty: display);
    return display;
  }

  Widget _kv(BuildContext context, String label, String value,
      {String? openPath}) {
    final display = _prettyJson(label, value);
    final tappable = openPath != null && ChatPreview.dispatchable(openPath);
    final openBase =
        tappable ? openPath.split(RegExp(r'[\\/]')).last : null;
    return Padding(
      padding: ZTile.body,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: ZType.caption.copyWith(color: ZInk.faint(context)),
          ),
          if (tappable)
            // Expansion-entry variant of the §4.4 dispatch: the input kv's
            // path, rendered as an explicit open affordance above the raw
            // JSON (kept selectable below).
            InkWell(
              onTap: () => widget.preview.open(context, openPath),
              // Vertical padding lifts the 12px affordance to a ≥28px hit
              // area (dense-micro exception tier, design-tokens §6).
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                    children: [
                    Tooltip(
                      message: tr(context, 'chat.preview.openFile'),
                      child: Icon(
                        ZSymbols.open_in_new,
                        size: 12,
                        color: ZInk.accent(context),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        openBase!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.caption.copyWith(
                          fontFamily: 'monospace',
                          color: ZInk.accentText(context),
                        ),
                      ),
                    ),
                    const SizedBox(width: 1),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 2),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: ZInk.codeBlockBg(context),
              borderRadius: BorderRadius.circular(ZRadius.field),
            ),
            child: SelectableText(
              display.length > 4000
                  ? '${display.substring(0, 4000)}…'
                  : display,
              style: ZType.caption.copyWith(
                fontFamily: 'monospace',
                color: ZInk.solid(context),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Inline child-session transcript inside an expanded Agent tile: holds a
/// pooled child subscription for the mount duration ([SubagentFeed.acquire]
/// on init, [SubagentFeed.release] on dispose) and renders the simplified
/// timeline (same row renderer as the detail page) plus the 「输出」preview
/// = the child's last assistantText.
class _AgentChildTimeline extends StatefulWidget {
  final SubagentFeed feed;
  final String childSessionId;

  /// Shared-renderer plumbing (design D6): the inline rows render through
  /// the main-chat [ChatRow] — same boxes, same tokens — flat (no turn
  /// grouping; the nested expansion mirrors the child window like the
  /// official inline childToolCalls).
  final ConversationPort conversation;
  final ChatPreview preview;
  final ChatPageActions? actions;

  const _AgentChildTimeline({
    required this.feed,
    required this.childSessionId,
    required this.conversation,
    required this.preview,
    this.actions,
  });

  @override
  State<_AgentChildTimeline> createState() => _AgentChildTimelineState();
}

class _AgentChildTimelineState extends State<_AgentChildTimeline> {
  @override
  void initState() {
    super.initState();
    widget.feed.acquire(widget.childSessionId);
  }

  @override
  void didUpdateWidget(_AgentChildTimeline oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.childSessionId != widget.childSessionId) {
      oldWidget.feed.release(oldWidget.childSessionId);
      widget.feed.acquire(widget.childSessionId);
    }
  }

  @override
  void dispose() {
    widget.feed.release(widget.childSessionId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final feed = widget.feed;
    return AnimatedBuilder(
      animation: Listenable.merge([feed, feed.childState(widget.childSessionId)]),
      builder: (context, _) {
        final child = feed.childState(widget.childSessionId);
        if (child == null || !child.ready) {
          // Snapshot not in yet (subscribe ack → snapshot lands in well
          // under a second live) — a hairline spinner beats a blank body.
          return const Padding(
            padding: ZTile.body,
            child: SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(strokeWidth: 1.5),
            ),
          );
        }
        String? output;
        for (final row in child.rows.reversed) {
          if (row['kind'] == 'assistantText') {
            output = row['text'] as String? ?? '';
            break;
          }
        }
        // Window view only (60 = snapshot tail window / rowsRange page):
        // the detail page's loadOlder prepends older rows into the
        // pooled state, but the inline timeline stays at the window —
        // official parity (the web's inline childToolCalls shows only
        // the parent-window mirror rows; live-certified 2026-10-08).
        // childSessionRows drops the spawn-time modelChange marker — the
        // model lives in the detail page's subtitle / label fallback, not
        // in the transcript.
        final window = childSessionRows(
          child.rows.length > 60
              ? child.rows.skip(child.rows.length - 60)
              : child.rows,
        );
        // Nested Agent rows drill in too (design D4 construction point 3):
        // the table rides the CHILD rows list instance, so this surface and
        // the main chat hold one cache slot each instead of evicting.
        final subagentByRowId = agentSubagentIndex(child.rows);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (output != null && output.trim().isNotEmpty)
              Padding(
                padding: ZTile.body,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr(context, 'chat.tool.output'),
                      style:
                          ZType.caption.copyWith(color: ZInk.faint(context)),
                    ),
                    const SizedBox(height: 2),
                    AppMarkdown(
                      output.length > 600
                          ? '${output.substring(0, 600)}…'
                          : output,
                      bodyStyle: ZType.sub,
                    ),
                  ],
                ),
              ),
            for (final row in window)
              ChatRow(
                row: row,
                conversation: widget.conversation,
                sessionId: widget.childSessionId,
                // Read-only inline rows: everything send-shaped is gated
                // off inside ChatRow; nothing here dispatches writes.
                onAction: (label, action) async {
                  await action();
                },
                state: child,
                preview: widget.preview,
                feed: widget.feed,
                subagentRow:
                    subagentByRowId[(row['rowId'] as num?)?.toInt()],
                actions: widget.actions,
                readOnly: true,
              ),
          ],
        );
      },
    );
  }
}

/// Strips the escape noise a Bash `outputPreview.text` carries: the runtime
/// does not sanitize (`zcode.cjs` has zero `stripAnsi`), while a terminal's
/// surviving glyphs are what a user expects to read.
///
/// - CSI sequences (colors, cursor moves, erases: `ESC [ params final`) are
///   dropped wholesale — the payload only ever needs the visible text.
/// - CRLF normalizes to LF, then each line keeps the segment after its last
///   `\r`: a carriage return redraws the physical line, so the last segment
///   is what the terminal leaves on screen (`10%` → `100%`).
String sanitizeTerminalPreview(String text) {
  var out = text.replaceAll(RegExp(r'\x1B\[[0-9;?]*[@-~]'), '');
  out = out.replaceAll('\r\n', '\n');
  if (!out.contains('\r')) return out;
  return out
      .split('\n')
      .map((line) {
        final i = line.lastIndexOf('\r');
        return i < 0 ? line : line.substring(i + 1);
      })
      .join('\n');
}

/// The visible tail line of an `outputPreview` map (last non-blank line
/// after sanitization), or null when the payload carries no text — the group
/// card's tail hint is data-driven, never a placeholder.
String? outputPreviewTailLine(Object? preview) {
  if (preview is! Map) return null;
  final raw = preview['text'];
  if (raw is! String) return null;
  final lines = sanitizeTerminalPreview(raw)
      .split('\n')
      .where((line) => line.trim().isNotEmpty);
  return lines.isEmpty ? null : lines.last.trim();
}

/// Live progress line for a running tool row (design 11-04 §2, mock C1).
///
/// The 3.17.2 wire dropped `bytes` in favour of `{fraction, total, message}`
/// and every field is independently optional (message-only / total-only are
/// legal shapes). Each segment therefore renders on its own — the 0.0 KB
/// default the old hard-coded `bytes ?? 0` produced is exactly the misleading
/// readout R1 removes.
class _ProgressRow extends StatelessWidget {
  final Map progress;

  const _ProgressRow({required this.progress});

  @override
  Widget build(BuildContext context) {
    final message = (progress['message'] as String? ?? '').trim();
    final fraction = (progress['fraction'] as num?)?.toDouble();
    final total = (progress['total'] as num?)?.toInt();
    // Legacy desktop shape (`{bytes, previewLine}`): both segments keep the
    // pre-3.17.2 rendering, joined into the same single caption line.
    final legacy = <String>[
      if ((progress['previewLine'] as String? ?? '').isNotEmpty)
        progress['previewLine'] as String,
      if (progress.containsKey('bytes') && progress['bytes'] is num)
        '${((progress['bytes'] as num).toInt() / 1024).toStringAsFixed(1)} KB',
    ].join(' · ');

    // Nothing to say (e.g. only `updatedAt`): no row at all, not a blank one.
    if (message.isEmpty &&
        legacy.isEmpty &&
        fraction == null &&
        total == null) {
      return const SizedBox.shrink();
    }

    final caption = ZType.caption.copyWith(color: ZInk.faint(context));
    return Padding(
      padding: ZTile.body,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 2),
            child: SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(strokeWidth: 1.5),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // Wire copy stays verbatim (message is model-authored text —
                // never translated, single line elided).
                if (message.isNotEmpty)
                  Text(
                    message,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: caption,
                  ),
                if (legacy.isNotEmpty)
                  Text(
                    legacy,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: caption,
                  ),
                if (fraction != null || total != null)
                  Padding(
                    padding: EdgeInsets.only(
                      top: message.isEmpty && legacy.isEmpty ? 0 : 4,
                    ),
                    child: Row(
                      children: [
                        if (fraction != null)
                          Expanded(
                            child: ClipRRect(
                              borderRadius:
                                  BorderRadius.circular(ZRadius.mini),
                              child: LinearProgressIndicator(
                                value: fraction.clamp(0.0, 1.0),
                                minHeight: ZSpacing.progressBar,
                                backgroundColor: ZInk.barTrack(context),
                                valueColor: AlwaysStoppedAnimation(
                                  ZInk.accentBright(context),
                                ),
                              ),
                            ),
                          ),
                        if (fraction != null) const SizedBox(width: 8),
                        if (fraction != null)
                          Text(
                            '${(fraction * 100).round()}%',
                            style: ZType.sub.copyWith(
                              fontWeight: FontWeight.w600,
                              color: ZInk.soft(context),
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        if (total != null) const SizedBox(width: 8),
                        if (total != null)
                          Text(
                            trP(context, 'chat.tool.progress.total', ['$total']),
                            style: caption,
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Bash tail preview (`row.outputPreview`, mock A3): the last lines of a
/// running command's output, bottom-anchored so the newest line never moves
/// as older ones scroll away.
///
/// Mounted only while the tool card is expanded ([_ToolCallTileState]) — the
/// density-first decision of the 11-04 mock: collapsed cards keep the running
/// pill alone. The window shows [collapsedLines] by default; its own footer
/// toggle lifts it to [expandedLines] without touching the card expansion
/// (the toggle lives in the card body, so no bubbling is involved).
class _BashOutputPreview extends StatefulWidget {
  final Map preview;

  const _BashOutputPreview({required this.preview});

  @override
  State<_BashOutputPreview> createState() => _BashOutputPreviewState();
}

class _BashOutputPreviewState extends State<_BashOutputPreview> {
  static const int collapsedLines = 2;
  static const int expandedLines = 5;

  bool _expanded = false;

  /// Sanitized, blank-trimmed lines of the last input (task 11-19 step 3):
  /// a running Bash row upserts its tail line once a second, and the regex
  /// strip + CR redraw normalization is the most expensive part of that
  /// rebuild. Keyed by string equality — a growing tail always differs.
  String? _lastRaw;
  List<String> _lastLines = const [];

  List<String> _linesOf(Object? raw) {
    final text = raw is String ? raw : '';
    if (_lastRaw == text) return _lastLines;
    final lines = sanitizeTerminalPreview(text).split('\n').toList();
    // Trailing blank lines carry no signal and would eat the window.
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    _lastRaw = text;
    _lastLines = lines;
    return lines;
  }

  @override
  Widget build(BuildContext context) {
    final lines = _linesOf(widget.preview['text']);
    if (lines.isEmpty) return const SizedBox.shrink();

    final total = (widget.preview['totalLines'] as num?)?.toInt();
    final maxLines = _expanded ? expandedLines : collapsedLines;
    final shown = lines.length <= maxLines
        ? lines
        : lines.sublist(lines.length - maxLines);
    final canExpand = lines.length > collapsedLines;

    final lineStyle = ZType.caption.copyWith(
      fontFamily: 'monospace',
      color: ZInk.solid(context),
    );
    // Window height is fixed at the tier's line box (caption 11 × 1.4) times
    // the visible rows — the same discipline as the mock: a streaming run
    // must not resize the card on every ~1s upsert. Bottom-anchored, so the
    // newest line keeps its place while older ones scroll out of the window.
    // The user's text scale multiplies the box (an enlarged caption would
    // otherwise clip inside a fixed window).
    final lineHeight = MediaQuery.textScalerOf(context).scale(
      (ZType.caption.fontSize ?? 0) * (ZType.caption.height ?? 1),
    );
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: ZInk.codeBlockBg(context),
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: lineHeight * maxLines,
            child: Align(
              alignment: Alignment.bottomLeft,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final line in shown)
                    Text(
                      line,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: lineStyle,
                    ),
                ],
              ),
            ),
          ),
          if (canExpand || total != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Container(
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(color: ZInk.divider(context)),
                  ),
                ),
                child: Semantics(
                  button: canExpand,
                  expanded: canExpand ? _expanded : null,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(ZRadius.mini),
                    onTap: canExpand
                        ? () => setState(() => _expanded = !_expanded)
                        : null,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 5),
                      child: Row(
                        children: [
                          if (canExpand) ...[
                            Text(
                              trP(
                                context,
                                _expanded
                                    ? 'chat.tool.preview.collapse'
                                    : 'chat.tool.preview.expand',
                                ['$expandedLines'],
                              ),
                              style: ZType.caption.copyWith(
                                color: ZInk.faint(context),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Icon(
                              _expanded
                                  ? ZSymbols.keyboard_arrow_up
                                  : ZSymbols.keyboard_arrow_down,
                              size: 12,
                              color: ZInk.faint(context),
                            ),
                          ],
                          const Spacer(),
                          if (total != null)
                            Text(
                              trP(
                                context,
                                'chat.tool.preview.totalLines',
                                ['$total'],
                              ),
                              style: ZType.caption.copyWith(
                                color: ZInk.faint(context),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Turn footer: "已工作 N 分 N 秒" + chevron (expands file changes) and the
/// phase pill on the right.
/// Turn header at the TOP of a turn: 「已工作 N 分 N 秒」灰字 +
/// chevron (toggles the file-changes card), status pill on the right.
class _TurnHeader extends StatefulWidget {
  final Map<String, dynamic> row;
  final bool hasChanges;
  final bool expanded;
  final VoidCallback onToggle;

  /// Whether the terminal phase pill may render (see ChatTurnGroup's
  /// confirm window); a running pill is never gated.
  final bool terminalConfirmed;

  const _TurnHeader({
    required this.row,
    required this.hasChanges,
    required this.expanded,
    required this.onToggle,
    this.terminalConfirmed = true,
  });

  @override
  State<_TurnHeader> createState() => _TurnHeaderState();
}

/// Stateful for the running-turn elapsed ticker: the official web keeps the
/// running duration alive with a local 1s clock (`setInterval`), the wire
/// only refreshes `activeMs` on upserts — a quiet stretch (thinking / long
/// tool) would otherwise freeze the readout on all three surfaces.
class _TurnHeaderState extends State<_TurnHeader> {
  Timer? _ticker;

  /// Test seam (design D1): assertions inject a controlled clock and drive
  /// the ticker via `tester.pump` — fast tests see ~0ms of real wall-clock
  /// delta, so a wall-clock assertion would be flaky by construction.
  @visibleForTesting
  DateTime Function() clock = DateTime.now;

  /// Test seam: the arming state the elapsed tests assert on (terminal
  /// upsert / unmount must both have canceled the ticker).
  @visibleForTesting
  bool get tickerArmed => _ticker != null;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(_TurnHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  /// Armed only while running WITH a wire `startedAt` (the local recompute's
  /// base); a terminal upsert disarms via didUpdateWidget, the ListView
  /// recycling the header disarms via dispose. Ticks rebuild only this
  /// small header — a screen normally holds exactly one running header.
  void _syncTicker() {
    final armed =
        widget.row['state'] == 'running' && widget.row['startedAt'] is num;
    if (armed && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!armed && _ticker != null) {
      _ticker!.cancel();
      _ticker = null;
    }
  }

  /// Duration source (design D1, the official RX chain with one deliberate
  /// deviation): terminal turns keep `activeMs` (endedAt − startedAt
  /// fallback, official-same). A running turn recomputes locally and takes
  /// the MAX with the wire value — the official bundle is pure priority,
  /// but our wire DOES carry activeMs while running (frozen-readout report
  /// 2026-10-14), so priority alone would refreeze; the max also keeps the
  /// readout monotonic against device/desktop clock skew. Missing
  /// startedAt falls back to the wire value (pre-ticker behavior).
  int? _elapsedMs() {
    final row = widget.row;
    final activeMs = (row['activeMs'] as num?)?.toInt();
    final startedAt = (row['startedAt'] as num?)?.toInt();
    final endedAt = (row['endedAt'] as num?)?.toInt();
    if (row['state'] != 'running') {
      if (activeMs != null) return activeMs;
      if (endedAt != null && startedAt != null) return endedAt - startedAt;
      return null;
    }
    if (startedAt == null) return activeMs;
    final live = math.max(0, clock().millisecondsSinceEpoch - startedAt);
    return math.max(activeMs ?? 0, live);
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final phase = row['state'] as String? ?? '';
    final duration = _fmtDuration(context, _elapsedMs());

    final phaseKey = switch (phase) {
      'running' => 'phase.running',
      'completedSuccess' => 'phase.completedSuccess',
      'completedInterrupted' => 'phase.completedInterrupted',
      'failed' || 'error' => 'phase.error',
      _ => null,
    };
    // Terminal pill only after the confirm window held (a blip back to
    // running inside the window must not flash 「已结束」).
    final showPill = phaseKey != null &&
        (widget.terminalConfirmed || !turnTerminalPhases.contains(phase));

    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 4),
      child: Row(
        children: [
          if (duration.isNotEmpty)
            Text(
              trP(context, 'chat.turn.worked', [duration]),
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
          if (widget.hasChanges)
            InkWell(
              onTap: () {
                HapticFeedback.lightImpact();
                widget.onToggle();
              },
              child: SizedBox(
                width: zTouchWidth,
                height: zTouchHeight,
                child: Center(
                  child: Icon(
                    widget.expanded
                        ? ZSymbols.keyboard_arrow_up
                        : ZSymbols.keyboard_arrow_down,
                    size: 16,
                    color: ZInk.ghost(context),
                  ),
                ),
              ),
            ),
          const Spacer(),
          if (showPill) PhasePill(label: tr(context, phaseKey), phase: phase),
        ],
      ),
    );
  }

  static String _fmtDuration(BuildContext context, int? ms) {
    if (ms == null || ms < 0) return '';
    final s = (ms / 1000).round();
    if (s < 60) return trP(context, 'chat.time.secOnly', ['$s']);
    return trP(context, 'chat.time.minSec', ['${s ~/ 60}', '${s % 60}']);
  }
}

/// One-line error preview under an errored turn's pill (task 11-08 变体 A,
/// mock 定稿): danger text + a danger error glyph, no frame, no fill.
///
/// The visual is one 12px line, the HIT AREA is a full touch target — a
/// 12px text line alone would sit far below the ≥44×48 floor (spec
/// interaction-patterns §2). The box grows around the line; only the glyph
/// and the text paint, so the preview still reads as a plain line inside the
/// turn's flow.
class _TurnErrorLine extends StatelessWidget {
  /// The preview text (already known non-blank by the caller).
  final String message;

  /// Full detail behind the line — the sheet renders all present fields.
  final Map<String, dynamic> error;

  const _TurnErrorLine({required this.message, required this.error});

  @override
  Widget build(BuildContext context) {
    final danger = ZInk.dangerTone(context);
    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: zTouchHeight),
        child: InkWell(
          onTap: () => showErrorDetailSheet(context, error: error),
          borderRadius: BorderRadius.circular(ZRadius.mini),
          child: Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Row(
              children: [
                Icon(ZSymbols.error, size: 12, color: danger),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    message,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.sub.copyWith(color: danger),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The digest of a workflow control turn (task 12-04 §3.4): the run summary
/// card (shared with the tool-row card), optionally headed by a settings
/// change band; a concurrency-only change renders the band alone.
///
/// Mounted at the header layer by [_buildGroup] instead of as a stream row —
/// injecting a row would perturb the SliverList's row count / height
/// estimates the prepend anchor chain measures (chat-conventions §9).
class _WorkflowLaunchDigest extends StatelessWidget {
  /// The control turn's turnHeader row (carries `workflowLaunch`).
  final Map<String, dynamic> row;
  final Map<String, dynamic> launch;
  final ConversationState state;
  final bool readOnly;
  final ChatPageActions? actions;

  const _WorkflowLaunchDigest({
    required this.row,
    required this.launch,
    required this.state,
    required this.readOnly,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final amend = launch['amend'];
    final hasPredecessor =
        amend is Map && '${amend['predecessorRunId'] ?? ''}'.trim().isNotEmpty;
    final band = amend is Map
        ? _WorkflowSettingsChangeBar(
            amend: amend.cast<String, dynamic>(),
            at: row['startedAt'],
            attached: hasPredecessor,
          )
        : null;
    // amend without a predecessor means only the concurrency changed: the
    // run keeps its own card earlier in the timeline, so this turn renders
    // the settings change alone (official `rowOnly`).
    final hasCard = amend is! Map || hasPredecessor;
    return Padding(
      padding: EdgeInsets.only(
        top: 10,
        bottom: hasCard ? 0 : 4,
      ),
      child: hasCard
          ? WorkflowToolCard(
              row: row,
              state: state,
              launchDigest: true,
              headerBand: hasPredecessor ? band : null,
              // Read-only surfaces keep the card and the band (pure display)
              // but never the run drill-in (chat-conventions §13).
              openWorkflowRun: readOnly ? null : actions?.openWorkflowRun,
            )
          : band,
    );
  }
}

/// Builds the settings-change items of a workflow control turn's `amend`
/// (task 12-04 §3.6; official `PNn`): model first, concurrency second. At
/// most one of each — the wire carries the fields that changed only.
///
/// Takes [BuildContext] (resolves copy through tr/trP); not a pure function.
List<String> _settingsChangeItems(
  BuildContext context,
  Map<String, dynamic> amend,
) {
  final items = <String>[];
  final model = amend['subagentModel'];
  if (model is Map) {
    final to = '${model['to'] ?? ''}'.trim();
    items.add(
      to.isEmpty
          ? tr(context, 'chat.workflowCard.settingsChange.modelSession')
          : trP(context, 'chat.workflowCard.settingsChange.model', [
              modelValueLabelOf(to),
            ]),
    );
  }
  final limit = amend['maxConcurrency'];
  if (limit is Map) {
    final to = '${limit['to'] ?? ''}'.trim();
    final ceiling = '${amend['ceiling'] ?? ''}'.trim();
    items.add(
      to.isEmpty || to == ceiling
          ? tr(context, 'chat.workflowCard.settingsChange.limitDefault')
          : trP(context, 'chat.workflowCard.settingsChange.limit', [to]),
    );
  }
  return items;
}

/// The settings-change band of a workflow control turn (user-final shape
/// 2026-12-05, mock 5-d/5-e): brand-tinted knowledge strip in two forms —
/// the card head when attached to the launch digest, the standalone strip on
/// a concurrency-only change. Same content either way.
class _WorkflowSettingsChangeBar extends StatelessWidget {
  final Map<String, dynamic> amend;

  /// The turnHeader's `startedAt` (ms); a non-numeric value drops the clock.
  final Object? at;

  /// True when mounted as the launch card's head (no corner radius of its
  /// own — the card's clipped Material supplies the top corners).
  final bool attached;

  const _WorkflowSettingsChangeBar({
    required this.amend,
    required this.at,
    required this.attached,
  });

  @override
  Widget build(BuildContext context) {
    final items = _settingsChangeItems(context, amend);
    final kind = items.isEmpty
        ? tr(context, 'chat.workflowCard.settingsChange.kind')
        : tr(context, 'chat.workflowCard.settingsChange.kindLabel');
    final separator = tr(
      context,
      'chat.workflowCard.settingsChange.separator',
    );
    final atMs = at is num ? (at as num).toInt() : null;

    final content = Row(
      children: [
        Icon(
          ZSymbols.tune,
          size: ZTile.iconSize,
          color: ZInk.accentText(context),
        ),
        const SizedBox(width: 8),
        Expanded(
          // Wrap keeps each item whole: a break lands between items, never
          // inside one (a long single item still wraps within itself).
          child: Wrap(
            spacing: 0,
            runSpacing: 0,
            children: [
              Text(
                kind,
                style: ZType.sub.copyWith(
                  fontWeight: FontWeight.w500,
                  color: ZInk.accentText(context),
                ),
              ),
              for (var i = 0; i < items.length; i++)
                Text(
                  '${items[i]}${i == items.length - 1 ? '' : separator}',
                  style: ZType.sub.copyWith(color: ZInk.soft(context)),
                ),
            ],
          ),
        ),
        if (atMs != null) ...[
          const SizedBox(width: 12),
          Text(
            _AssistantBubble._formatClock(atMs),
            style: ZType.caption.copyWith(
              color: ZInk.faint(context),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ],
    );

    if (attached) {
      // Card head: horizontal ZTile.headPadding / vertical 8, square corners
      // (the card's own clip rounds the top); the head row below keeps an 8
      // gap so the two never read as one glued cell.
      return Container(
        padding: const EdgeInsets.symmetric(
          horizontal: ZTile.headPadding,
          vertical: 8,
        ),
        color: ZInk.accent(context).withValues(alpha: 0.10),
        child: content,
      );
    }
    // Standalone strip: tile radius, head-height floor, content centred.
    return Container(
      constraints: const BoxConstraints(minHeight: ZTile.headHeight),
      padding: const EdgeInsets.symmetric(
        horizontal: ZTile.headPadding,
        vertical: 6,
      ),
      decoration: BoxDecoration(
        color: ZInk.accent(context).withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(ZRadius.tile),
      ),
      child: Center(child: content),
    );
  }
}

/// "N 个文件已更改 +8 -12" card with a 撤销 (rewind) button.
class _FileChangesBar extends StatelessWidget {
  final Map<String, dynamic> changes;
  final ConversationPort conversation;
  final String sessionId;
  final Map<String, dynamic> row;
  final Future<void> Function(String, Future<dynamic> Function()) onAction;

  /// Read-only boundary (design D2): hides the 撤销 button — a write
  /// command against the session; the bar itself (file count / ± counters)
  /// stays.
  final bool readOnly;

  /// Row-level `canRewindFiles` verdict for this turn's header row,
  /// resolved by the caller so the bar stays dumb: `false` hides the 撤销
  /// button, `null` / `true` keep the existing gating. A running turn's
  /// header carries no `actions` member, which lands in the tighten branch
  /// only once the conversation has shown the surface.
  final bool? rewindAllowed;

  /// Session-level `availability.rewindFiles.allowed` (task 11-24 R3),
  /// resolved by [ChatTurnGroup] at construct time for the same memo
  /// reason as [rewindAllowed]. False hides 撤销 alongside the row gate.
  final bool rewindFilesAllowed;

  const _FileChangesBar({
    required this.changes,
    required this.conversation,
    required this.sessionId,
    required this.row,
    required this.onAction,
    this.readOnly = false,
    this.rewindAllowed,
    this.rewindFilesAllowed = true,
  });

  @override
  Widget build(BuildContext context) {
    final adds = (changes['additions'] as num?)?.toInt() ?? 0;
    final dels = (changes['deletions'] as num?)?.toInt() ?? 0;
    final files = (changes['files'] as num?)?.toInt() ?? 0;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text.rich(
              TextSpan(
                text: trP(context, 'chat.files.changed', ['$files']),
                style: ZType.sub.copyWith(color: ZInk.soft(context)),
                children: [
                  if (adds > 0)
                    TextSpan(
                      text: '  +$adds',
                      style: TextStyle(color: ZInk.successTone(context)),
                    ),
                  if (dels > 0)
                    TextSpan(
                      text: '  -$dels',
                      style: TextStyle(color: ZInk.dangerTone(context)),
                    ),
                ],
              ),
            ),
          ),
          if (!readOnly && rewindAllowed != false && rewindFilesAllowed)
            TextButton(
              onPressed: () => _rewindWithPreview(context),
              child: Text(
                tr(context, 'chat.files.undo'),
                style: ZType.sub,
              ),
            ),
        ],
      ),
    );
  }

  /// Web rewind precheck: conversationFileRewindPreviewV4 runs before any
  /// write. The dialog reports what the desktop returned; a preview that
  /// reports unrewritable files (or errors) blocks the rewind entirely.
  Future<void> _rewindWithPreview(BuildContext context) async {
    final target = {
      'rowId': row['rowId'],
      if (row['entityId'] != null) 'entityId': row['entityId'],
    };
    final action = onAction(
      tr(context, 'chat.action.rewind.failed'),
      () async {
        final preview = await conversation.conversationCommands.fileRewindPreview(sessionId,
            target: target);
        if (!context.mounted) return null;
        final ok = await _showPreviewDialog(context, preview);
        if (ok != true) return null;
        return conversation.conversationCommands.applyFileRewind(sessionId, target);
      },
    );
    await action;
  }

  Future<bool?> _showPreviewDialog(
    BuildContext context,
    dynamic preview,
  ) {
    final files = _previewFiles(preview);
    final blocked = preview == null ||
        (preview is Map && preview['error'] != null) ||
        (preview is Map &&
            (preview['canRewind'] == false ||
                preview['rewritable'] == false));
    return showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogCtx) => AlertDialog(
        title: Text(
          tr(dialogCtx,
              blocked ? 'chat.rewind.unsafeTitle' : 'chat.rewind.safeTitle'),
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: files.isEmpty && !blocked
              ? Text(tr(dialogCtx, 'chat.rewind.checking'),
                  style: ZType.body.copyWith(color: ZInk.soft(dialogCtx)))
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (blocked)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          tr(dialogCtx, 'chat.rewind.cannotApply'),
                          style: ZType.body.copyWith(
                              color: ZInk.dangerTone(dialogCtx)),
                        ),
                      ),
                    for (final f in files.take(12))
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          f,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ZType.sub.copyWith(color: ZInk.soft(dialogCtx)),
                        ),
                      ),
                    if (files.length > 12)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '+${files.length - 12}',
                          style: ZType.sub.copyWith(
                              color: ZInk.muted(dialogCtx),
                          ),
                        ),
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: Text(tr(dialogCtx, 'common.cancel')),
          ),
          if (!blocked)
            FilledButton(
              onPressed: () => Navigator.pop(dialogCtx, true),
              child: Text(tr(dialogCtx, 'chat.rewind.confirm')),
            ),
        ],
      ),
    );
  }

  /// Best-effort file list extraction from the preview payload — field
  /// names beyond the confirmed endpoint are not guessed further; an empty
  /// list simply renders the text-only dialog.
  static List<String> _previewFiles(dynamic preview) {
    if (preview is! Map) return const [];
    for (final key in const ['files', 'rewritableFiles', 'entries']) {
      final v = preview[key];
      if (v is List) {
        return [
          for (final e in v)
            e is Map
                ? '${e['path'] ?? e['filePath'] ?? e['name'] ?? ''}'
                : '$e',
        ].where((f) => f.isNotEmpty).toList();
      }
    }
    return const [];
  }
}

/// Centered timeline capsules (model switches, compaction, forks...).
class _TimelineMarkerWidget extends StatelessWidget {
  final Map<String, dynamic> row;

  const _TimelineMarkerWidget({required this.row});

  @override
  Widget build(BuildContext context) {
    final marker = row['marker'];
    if (marker is! Map) return const SizedBox.shrink();
    final type = '${marker['type'] ?? ''}';
    // The compact chip's fill stays on the brand tint base while its 11-12px
    // text deepens: 10% of the lifted #0066DD behind #0052B4 reads 5.52:1 on
    // the light page; a deep-tinted fill would darken the chip itself.
    final compactChip = type == 'compact';

    final (icon, text, color) = switch (type) {
      'compact' => (
        ZSymbols.compress,
        trP(context, 'chat.marker.compact', [
          '${marker['status'] ?? ''}',
          if (marker['tokensBefore'] != null)
            trP(context, 'chat.marker.tokens', [
              '${marker['tokensBefore']}',
              '${marker['tokensAfter'] ?? '?'}',
            ])
          else
            '',
        ]),
        ZInk.accentText(context),
      ),
      'forkNotice' => (
        ZSymbols.fork_right,
        tr(context, 'chat.marker.forkNotice'),
        ZInk.faint(context),
      ),
      'forkCreated' => (
        ZSymbols.fork_right,
        tr(context, 'chat.marker.forkCreated'),
        ZInk.faint(context),
      ),
      'modelChange' => (
        ZSymbols.swap_horiz,
        trP(context, 'chat.marker.modelChange', [
          '${marker['fromModel'] ?? ''}',
          '${marker['toModel'] ?? ''}',
        ]),
        ZInk.warningTone(context),
      ),
      'goalSet' => (
        ZSymbols.flag,
        trP(context, 'chat.marker.goalSet', ['${marker['objective'] ?? ''}']),
        ZInk.successTone(context),
      ),
      'goalVerify' => (
        ZSymbols.fact_check,
        trP(context, 'chat.marker.goalVerify', [
          '${marker['iteration'] ?? '?'}',
          '${marker['outcome'] ?? ''}',
        ]),
        ZInk.successTone(context),
      ),
      'retryNotice' => (
        ZSymbols.refresh,
        trP(context, 'chat.marker.retryNotice', [
          '${marker['attempt'] ?? '?'}',
          '${marker['reasonCode'] ?? ''}',
        ]),
        ZInk.warningTone(context),
      ),
      'checkpointRestored' => (
        ZSymbols.restore,
        tr(context, 'chat.marker.checkpointRestored'),
        ZInk.faint(context),
      ),
      _ => (ZSymbols.info, type, ZInk.faint(context)),
    };

    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: compactChip
              ? ZInk.accentSoft(context, alpha: 0.1)
              : color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(ZRadius.pill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                text,
                style: ZType.caption.copyWith(color: color),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Localized status word for `kind=='subagent'` captions (raw server
/// statuses are English; user-facing copy follows the chat phase words).
String _subagentStatusWord(BuildContext context, String status) {
  return switch (status) {
    'running' || 'pending' => tr(context, 'chat.subagent.status.running'),
    'error' || 'failed' => tr(context, 'chat.subagent.status.failed'),
    'success' => tr(context, 'chat.subagent.status.success'),
    _ => status,
  };
}

class _SubagentTile extends StatelessWidget {
  final Map<String, dynamic> row;
  final String sessionId;

  /// Terminal-hysteresis view over the raw row status (a replayed running
  /// report within the window keeps the terminal caption).
  final SubagentFeed? feed;

  /// Page-level navigation callbacks (ADR-0008 rule ii); the tile itself
  /// needs no conversation role — its whole tap is the drill-in.
  final ChatPageActions? actions;

  const _SubagentTile({
    required this.row,
    required this.sessionId,
    this.feed,
    this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final rawStatus = '${row['status'] ?? ''}';
    final status = feed?.effectiveStatus(
          '${row['childSessionId'] ?? ''}',
          rawStatus,
        ) ??
        rawStatus;
    final pooledFeed = feed;
    final VoidCallback? open = pooledFeed == null || actions?.openSubagent == null
        ? null
        : () => actions!.openSubagent!(
              context,
              pooledFeed,
              childSessionId: row['childSessionId'] as String?,
              subagentType: row['subagentType'] as String?,
              workId: row['workId'] as String?,
              parentSessionId: sessionId,
              running: status == 'running',
              stopControl: subagentStopControlOf(row),
            );
    return Padding(
      padding: const EdgeInsets.only(bottom: ZTile.seam),
      child: Material(
        color: ZInk.tile(context),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZRadius.tile),
        ),
        child: ZPressHighlight(
          pressColor: ZInk.inset,
          enabled: open != null,
          child: InkWell(
            // Whole tile opens the read-only child-session detail page.
            onTap: open,
            child: Padding(
              padding: const EdgeInsets.all(ZTile.headPadding),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: ZTile.headHeight),
                child: Row(
                  children: [
                    Icon(ZSymbols.smart_toy,
                        size: ZTile.iconSize, color: ZInk.muted(context)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            trP(context, 'chat.subagent', [
                              '${row['subagentType'] ?? ''}',
                            ]),
                            style: ZType.sub.copyWith(color: ZInk.soft(context)),
                          ),
                          Text(
                            '${_subagentStatusWord(context, status)}  ${row['summaryText'] ?? ''}',
                            style:
                                ZType.caption.copyWith(color: ZInk.faint(context)),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    Icon(ZSymbols.chevron_right,
                        size: ZTile.iconSize, color: ZInk.ghost(context)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the read-only subagent child-session detail page (works bar row,
/// subagent stream tile, goal panel running tile). [feed] is the chat
/// page's shared child-subscription pool — the page joins it instead of
/// opening a private subscription. [confirmWindow] rides along where the
/// caller knows the chat page's terminal-footer window; callers that don't
/// (the drill-in points inside this module) omit it and the detail page
/// falls back to the chat default.
void openSubagentDetail(
  BuildContext context,
  ChatPageHost host, {
  required SubagentFeed feed,
  required String? childSessionId,
  String? title,
  String? subagentType,
  String? workId,
  String? parentSessionId,
  bool running = false,
  Duration? confirmWindow,
  Map<String, dynamic>? stopControl,
}) {
  final sid = childSessionId ?? '';
  if (sid.isEmpty) return;
  Navigator.of(context).push(
    zRoute(
      (_) => SubagentDetailPage(
        host: host,
        feed: feed,
        childSessionId: sid,
        title: title,
        subagentType: subagentType,
        workId: workId,
        parentSessionId: parentSessionId,
        running: running,
        confirmWindow: confirmWindow,
        stopControl: stopControl,
      ),
    ),
  );
}

/// Collapsed run of consecutive execute-family tool rows:
/// 「终端 · N 个命令」 — a two-layer collapse (design 11-04 §2 / mock B2).
///
/// - ① collapsed: header only.
/// - ② the header's tail hint: the last RUNNING row's `outputPreview` tail
///   line, mono and muted — the smallest "still moving" evidence a folded
///   terminal run can give without a second data row.
/// - ③ the command detail: every row, with the tail line sunk under the last
///   running row (same datum, one place — never shown twice).
///
/// Switches: the header only does ①⇄② (and ③→① 全收起); the tail row is the
/// ②→③ entry; the tail strip under the last running row goes ③→②. Neither
/// bubbles into the other, same as the mock's independent handlers.
class ToolGroupCard extends StatefulWidget {
  final List<Map<String, dynamic>> rows;
  final ConversationPort conversation;
  final String sessionId;
  final Future<void> Function(String, Future<dynamic> Function()) onAction;
  final ConversationState state;
  final SubagentFeed? feed;

  /// Workspace file-preview plumbing (tappable file entries).
  final ChatPreview preview;

  /// Page-level navigation callbacks (ADR-0008 rule ii) — forwarded to
  /// the expanded rows.
  final ChatPageActions? actions;

  /// Read-only boundary (design D2) — forwarded to the expanded rows.
  final bool readOnly;

  /// Shared agent-row → spawned-subagent-row table (task 11-19 R5/design D4)
  /// — forwarded to every expanded tool row so a grouped Agent call keeps
  /// its drill-in arrow. Null when the turn holds no Agent row.
  final Map<int, Map<String, dynamic>>? subagentByRowId;

  const ToolGroupCard({
    super.key,
    required this.rows,
    required this.conversation,
    required this.sessionId,
    required this.onAction,
    required this.state,
    required this.preview,
    this.actions,
    this.feed,
    this.readOnly = false,
    this.subagentByRowId,
  });

  @override
  State<ToolGroupCard> createState() => _ToolGroupCardState();
}

class _ToolGroupCardState extends State<ToolGroupCard> {
  /// Which layer is mounted: 0 collapsed, 1 tail hint, 2 command detail.
  int _layer = 0;

  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    final n = rows.length;
    var failed = 0;
    var stopped = 0;
    var lastCmd = '';
    var lastRunning = -1;
    for (var i = 0; i < n; i++) {
      final r = rows[i];
      final st = '${r['status'] ?? ''}';
      if (st == 'failed') failed += 1;
      if (st == 'stopped' || st == 'denied') stopped += 1;
      final input = r['inputText'] as String? ?? '';
      if (lastCmd.isEmpty && input.isNotEmpty) {
        lastCmd = input.split('\n').first;
      }
      // Single vocabulary source (protocol layer) — the local synthetic
      // `pending` and the approval gate are in-flight there too.
      if (activeToolCallStatuses.contains(st)) lastRunning = i;
    }
    // Data-driven visibility (mock B2 note): the tail hint exists only while
    // the last running row carries a preview. When the group settles the hint
    // is gone and the card falls back to ① on its own.
    final tailLine = lastRunning < 0
        ? null
        : outputPreviewTailLine(rows[lastRunning]['outputPreview']);
    final layer = _layer == 1 && tailLine == null ? 0 : _layer;
    final bits = [
      trP(context, 'chat.tool.group.count', ['$n']),
      if (failed > 0) trP(context, 'chat.tool.group.failed', ['$failed']),
      if (stopped > 0) trP(context, 'chat.tool.group.stopped', ['$stopped']),
    ].join(' · ');
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            button: true,
            expanded: layer != 0,
            child: ZPressHighlight(
              borderRadius: BorderRadius.circular(ZRadius.field),
              pressColor: ZInk.inset,
              child: InkWell(
                borderRadius: BorderRadius.circular(ZRadius.field),
                onTap: () {
                  HapticFeedback.lightImpact();
                  // Head owns ①⇄② only (③ goes straight back to ① — 全收起).
                  // Without a tail hint the detail is the only layer worth
                  // showing, so ① opens it directly.
                  setState(() {
                    _layer = switch (layer) {
                      0 => tailLine == null ? 2 : 1,
                      1 => 0,
                      _ => 0,
                    };
                  });
                },
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: zTouchHeight),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    child: Row(
                      children: [
                        Icon(ZSymbols.terminal,
                            size: 14, color: ZInk.muted(context)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '${tr(context, 'chat.tool.group.terminal')} · $bits'
                            '${lastCmd.isEmpty ? '' : '  ·  $lastCmd'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ZType.sub.copyWith(color: ZInk.soft(context)),
                          ),
                        ),
                        Icon(
                          layer == 0
                              ? ZSymbols.keyboard_arrow_down
                              : ZSymbols.keyboard_arrow_up,
                          size: 16,
                          color: ZInk.ghost(context),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Layer ②: the tail hint. It is its own affordance — tapping it
          // enters the detail; the head above is untouched by that tap.
          if (layer == 1 && tailLine != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(30, 0, 8, 10),
              child: Semantics(
                button: true,
                expanded: false,
                child: InkWell(
                  borderRadius: BorderRadius.circular(ZRadius.mini),
                  onTap: () {
                    HapticFeedback.lightImpact();
                    setState(() => _layer = 2);
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 4, vertical: 2),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            tailLine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ZType.caption.copyWith(
                              fontFamily: 'monospace',
                              color: ZInk.faint(context),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(ZSymbols.chevron_right,
                            size: 14, color: ZInk.ghost(context)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          // Layer ③: the command detail. The tail line sinks under the last
          // running row (one datum, one place) and that strip is the way back
          // to ②.
          if (layer == 2)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Column(
                children: [
                  for (var i = 0; i < n; i++) ...[
                    ChatRow(
                      row: rows[i],
                      showFeedback: false,
                      conversation: widget.conversation,
                      sessionId: widget.sessionId,
                      onAction: widget.onAction,
                      state: widget.state,
                      preview: widget.preview,
                      feed: widget.feed,
                      subagentRow: widget.subagentByRowId?[
                          (rows[i]['rowId'] as num?)?.toInt()],
                      actions: widget.actions,
                      readOnly: widget.readOnly,
                    ),
                    if (i == lastRunning && tailLine != null)
                      Padding(
                        // Text starts where the row titles start (8 + 18).
                        padding: const EdgeInsets.fromLTRB(18, 0, 4, 6),
                        child: Semantics(
                          button: true,
                          expanded: true,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(ZRadius.mini),
                            onTap: () {
                              HapticFeedback.lightImpact();
                              setState(() => _layer = 1);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 4, vertical: 2),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      tailLine,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: ZType.caption.copyWith(
                                        fontFamily: 'monospace',
                                        color: ZInk.faint(context),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Icon(ZSymbols.keyboard_arrow_up,
                                      size: 12, color: ZInk.ghost(context)),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class JsonSheet extends StatelessWidget {
  final String title;
  final Object? data;

  const JsonSheet({super.key, required this.title, required this.data});

  @override
  Widget build(BuildContext context) {
    const encoder = JsonEncoder.withIndent('  ');
    return SafeArea(
      // Height cap so the sheet never grows past a readable strip even when
      // opened scroll-controlled (like _UsageSheet's 0.85 idiom, tighter).
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.7,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: ZSpacing.screen, vertical: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: ZType.heading,
              ),
              const SizedBox(height: 12),
              Flexible(
                child: SingleChildScrollView(
                  child: SelectableText(
                    data == null
                        ? tr(context, 'chat.json.empty')
                        : encoder.convert(data),
                    style: ZType.caption.copyWith(fontFamily: 'monospace'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One parsed file-changes entry: the workspace path plus optional
/// added/removed line counts (absent when the payload only named files).
typedef FileChangeEntry = ({String path, int? added, int? removed});

/// Defensive parse of the `conversationFileChangesV4` payload into tappable
/// file rows (design §4.4 变更文件列表): a `files`/`changes`/`entries` list
/// (or a bare list) of maps — path from `path`/`file`/`filePath`, counts
/// from `additions`/`added` and `deletions`/`removed` — or plain path
/// strings. Null when the payload is not file-row-shaped (an empty list,
/// missing paths, foreign entry types): the caller falls back to the raw
/// [JsonSheet], which is never worse than the previous behavior.
List<FileChangeEntry>? parseFileChanges(Object? data) {
  List? list;
  if (data is List) {
    list = data;
  } else if (data is Map) {
    for (final key in const ['files', 'changes', 'entries']) {
      if (data[key] is List) {
        list = data[key] as List;
        break;
      }
    }
  }
  if (list == null || list.isEmpty) return null;
  final rows = <FileChangeEntry>[];
  for (final entry in list) {
    if (entry is String && entry.isNotEmpty) {
      rows.add((path: entry, added: null, removed: null));
      continue;
    }
    if (entry is! Map) return null;
    String path = '';
    for (final key in const ['path', 'file', 'filePath']) {
      final v = entry[key];
      if (v is String && v.isNotEmpty) {
        path = v;
        break;
      }
    }
    if (path.isEmpty) return null;
    int? count(Object? v) => v is num ? v.toInt() : null;
    rows.add((
      path: path,
      added: count(entry['additions'] ?? entry['added']),
      removed: count(entry['deletions'] ?? entry['removed']),
    ));
  }
  return rows;
}

/// File-changes sheet (design §4.4): the file rows parsed by
/// [parseFileChanges] as tappable entries — basename + directory, +/- line
/// counts, tap dispatches into the preview surfaces. Tapping pushes the
/// preview over the sheet, so browsing several files keeps the list open.
class _FileChangesSheet extends StatelessWidget {
  final String title;
  final List<FileChangeEntry> entries;
  final ChatPreview preview;

  const _FileChangesSheet({
    required this.title,
    required this.entries,
    required this.preview,
  });

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.7,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: ZSpacing.screen, vertical: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: ZType.heading,
              ),
              const SizedBox(height: 12),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final entry in entries)
                        InkWell(
                          onTap: () => preview.open(context, entry.path),
                          borderRadius:
                              BorderRadius.circular(ZRadius.field),
                          child: Padding(
                            // 13+13 padding + 18px line ≈ 44: zTouch floor
                            // for sheet rows (mention_sheet ListTile).
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 13),
                            child: Row(
                              children: [
                                Icon(
                                  ZSymbols.insert_drive_file,
                                  size: 16,
                                  color: ZInk.muted(context),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    entry.path,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: ZType.sub
                                        .copyWith(color: ZInk.solid(context)),
                                  ),
                                ),
                                if (entry.added != null && entry.added! > 0)
                                  Padding(
                                    padding: const EdgeInsets.only(left: 8),
                                    child: Text(
                                      '+${entry.added}',
                                      style: ZType.caption.copyWith(
                                          color: ZInk.successTone(context)),
                                    ),
                                  ),
                                if (entry.removed != null && entry.removed! > 0)
                                  Padding(
                                    padding: const EdgeInsets.only(left: 4),
                                    child: Text(
                                      '-${entry.removed}',
                                      style: ZType.caption.copyWith(
                                          color: ZInk.dangerTone(context)),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
