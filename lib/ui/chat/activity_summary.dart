import 'package:flutter/foundation.dart';

import '../../protocol/conversation_state.dart';

/// Unseen ended failures and stops (design §2).
///
/// Mirrors the official web `E9t` lists (research §8.2): the three activity
/// kinds share one counter, and [keys] carries every ended key outside the
/// desktop baseline — locally seen ones included — so the page can prune its
/// local read memory.
@immutable
class EndedActivitySummary {
  const EndedActivitySummary({
    required this.failed,
    required this.stopped,
    required this.keys,
  });

  /// Unseen failed items, summed over the three kinds.
  final int failed;

  /// Unseen stopped items, summed over the three kinds.
  final int stopped;

  /// Keys of every ended failed/stopped item outside the baseline, including
  /// the ones this client already recorded as seen.
  final Set<String> keys;
}

const _bashPrefix = 'bash:';
const _workflowPrefix = 'workflow:';
const _agentPrefix = 'agent:';

/// Reads one id-list member of `activitySummaryDismissed` (design §2.1):
/// elements are stringified, trimmed, and empty entries dropped; a
/// non-list member reads as empty.
Set<String> _baselineIds(Object? dismissed, String member) {
  if (dismissed is! Map) return const {};
  final list = dismissed[member];
  if (list is! List) return const {};
  final ids = <String>{};
  for (final value in list) {
    if (value == null) continue;
    final id = '$value'.trim();
    if (id.isNotEmpty) ids.add(id);
  }
  return ids;
}

/// Trims one wire id; null when absent or blank (design §2.1: a blank id
/// would collapse into a colliding key such as `bash:`).
String? _trimmedId(Object? value) {
  if (value == null) return null;
  final id = '$value'.trim();
  return id.isEmpty ? null : id;
}

/// Whether `endedAt` is later than the baseline `at` (design §2.1: a
/// missing side reads as "not later").
bool _laterThanBaseline(Object? endedAt, Object? at) =>
    endedAt is num && at is num && endedAt > at;

/// Failed and stopped terminal tasks outside the desktop baseline (R1, R4).
///
/// Official `O`: `kind === 'bash' && status !== 'running' &&
/// !activitySummaryDismissed.workIds.includes(workId)`, narrowed to the
/// failed and cancelled terminal states this task covers (resultPending is a
/// PRD non-goal). Snapshot order is preserved; without a baseline the list
/// is empty, matching the capsule.
List<Map<String, dynamic>> endedFailedBashWorks(ConversationState state) {
  final dismissed = state.activitySummaryDismissed;
  if (dismissed == null) return const [];
  final seenWorkIds = _baselineIds(dismissed, 'workIds');
  final out = <Map<String, dynamic>>[];
  for (final work in state.backgroundWorks) {
    if (work['kind'] != 'bash') continue;
    final status = work['status'];
    if (status != 'failed' && status != 'cancelled') continue;
    final workId = _trimmedId(work['workId']);
    if (workId == null || seenWorkIds.contains(workId)) continue;
    out.add(work);
  }
  return out;
}

/// Failed and stopped items outside the baseline and not in [seenKeys] (R1).
///
/// Official `O` / `D` / `E` (research §8.2):
/// - terminal tasks: [endedFailedBashWorks];
/// - workflow runs: `status !== 'pending' && status !== 'running' &&
///   !workflowRunIds.includes(runId)`, narrowed to errored/stopped;
/// - subagents: `subagents.ended` entries whose `childSessionId` is not a
///   workflow actor session and either is missing from `subagentIds` or
///   ended after the baseline `at`.
EndedActivitySummary endedUnseenActivities(
  ConversationState state, {
  required Set<String> seenKeys,
}) {
  final dismissed = state.activitySummaryDismissed;
  if (dismissed == null) {
    return const EndedActivitySummary(failed: 0, stopped: 0, keys: {});
  }

  final keys = <String>{};
  var failed = 0;
  var stopped = 0;

  void record(String key, {required bool isFailed}) {
    keys.add(key);
    if (seenKeys.contains(key)) return;
    if (isFailed) {
      failed++;
    } else {
      stopped++;
    }
  }

  for (final work in endedFailedBashWorks(state)) {
    final workId = _trimmedId(work['workId'])!;
    record('$_bashPrefix$workId', isFailed: work['status'] == 'failed');
  }

  final seenRunIds = _baselineIds(dismissed, 'workflowRunIds');
  for (final run in state.workflowRuns.views) {
    final status = run.status;
    if (status != 'errored' && status != 'stopped') continue;
    final runId = run.runId.trim();
    if (runId.isEmpty || seenRunIds.contains(runId)) continue;
    record('$_workflowPrefix$runId', isFailed: status == 'errored');
  }

  final info = state.subagentsInfo;
  final ended = info?['ended'];
  if (ended is List) {
    final seenAgentIds = _baselineIds(dismissed, 'subagentIds');
    final workflowSessions = <String>{
      for (final run in state.workflowRuns.views)
        for (final actor in run.actors)
          if (actor.sessionId != null) actor.sessionId!,
    };
    for (final raw in ended) {
      if (raw is! Map) continue;
      final entry = raw.cast<String, dynamic>();
      final status = entry['status'];
      if (status != 'failed' && status != 'cancelled') continue;
      final childSessionId = _trimmedId(entry['childSessionId']);
      if (childSessionId == null) continue;
      if (workflowSessions.contains(childSessionId)) continue;
      if (seenAgentIds.contains(childSessionId) &&
          !_laterThanBaseline(entry['endedAt'], dismissed['at'])) {
        continue;
      }
      record('$_agentPrefix$childSessionId', isFailed: status == 'failed');
    }
  }

  return EndedActivitySummary(failed: failed, stopped: stopped, keys: keys);
}

/// In-memory read record of failed and stopped ended items (design §3).
///
/// The desktop rewrites `activitySummaryDismissed` when a real user message
/// lands; opening the management sheet records locally instead (there is no
/// dismiss RPC). [unread] runs during build and only writes fields.
class EndedActivityMemory {
  final Set<String> _seen = {};
  Object? _summaryAt;

  /// Unseen failed/stopped item counts. Safe to call from build: only
  /// fields change.
  ({int failed, int stopped}) unread(ConversationState state) {
    _syncBaseline(state);
    final summary = endedUnseenActivities(state, seenKeys: _seen);
    // An item back to running is no longer in the ended set: forget it so
    // its next end prompts again (the official runtime removes such ids from
    // the baseline lists too).
    _seen.retainAll(summary.keys);
    return (failed: summary.failed, stopped: summary.stopped);
  }

  /// Opening the management sheet: every currently unseen failed/stopped
  /// item becomes seen.
  void markSeen(ConversationState state) {
    _syncBaseline(state);
    _seen.addAll(endedUnseenActivities(state, seenKeys: const {}).keys);
  }

  /// The desktop lists are authoritative: a changed baseline `at` — or the
  /// baseline disappearing — drops every local record.
  ///
  /// A separate copy of `at` is unavoidable: `_unreadCompletedCount` runs
  /// first and already advances the page's own watermark, so reusing it
  /// would never observe a change.
  void _syncBaseline(ConversationState state) {
    final summaryAt = state.activitySummaryDismissed?['at'];
    if (summaryAt == _summaryAt) return;
    _summaryAt = summaryAt;
    _seen.clear();
  }
}
