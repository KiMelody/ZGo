import 'package:flutter/foundation.dart';

import '../protocol/conversation_state.dart';
import '../state/device_session.dart';
import '../state/task_directory.dart';

/// Activity window of the dual-tier task order (2026-10-31, widened 60 s →
/// 120 s on 2026-11-21): a card or row counts as ACTIVE while its most recent
/// activity lies closer to `now` than this window; everything else is IDLE.
///
/// 120 s is an empirical value and stays tunable (real-device acceptance
/// observes it). It covers two stutter sources the 60 s window could not:
/// - the pause of a long tool call: a streaming turn must not drop out of the
///   active tier — and back in — between two output frames;
/// - a transient live-layer disappearance: the sidecar stale TTL is 60 s
///   (`SidecarIndexManager.staleTtl`), so a row whose live overlay blips
///   falls back to its relay `updatedAt`; with the window at 120 s that
///   fallback usually still lands inside the active tier, so the row does not
///   cross tiers twice.
///
/// The 「刚刚」 label still switches to `N分` at 60 s (`relativeTimeShort`):
/// the tier now runs wider than the label on purpose — it only governs order,
/// never the printed time.
///
/// Crossing the window demotes on the NEXT rebuild — the page runs no ticker
/// for this (its own cadence is the ~30 s overview timer), so the demotion
/// rides the next build; no timer is added.
@visibleForTesting
const Duration activeOrderWindow = Duration(seconds: 120);

/// Whether an epoch-millisecond activity stamp is inside [activeOrderWindow]
/// at the [now] snapshot. A null key (workspace without a directory) is never
/// active.
@visibleForTesting
bool isActiveForOrder(int? lastActivityAt, DateTime now) =>
    lastActivityAt != null &&
    now.millisecondsSinceEpoch - lastActivityAt <
        activeOrderWindow.inMilliseconds;

/// Sort key of the row order's title leg: the RELAY overview title stamped
/// by the merge layer (`raw['relayTitle']`), null while the session has not
/// reached the overview yet.
///
/// The display title ([SessionEntry.title]) churns while a fresh session is
/// being auto-named (every live frame carries the current draft name), and
/// the live/relay sources can spell it differently — keying the order on the
/// display title would move the row on each change. The relay title only
/// changes on a relay refresh, so the order survives both. A row without a
/// relay title sorts by session id (the caller's `?? ''` + id tiebreak), and
/// takes its single allowed jump once the relay title arrives; a rename is
/// reflected no earlier than the next relay refresh (display stays instant).
///
/// Data preference only — never position memory: the comparator must remain
/// a pure function of the rows (cross-layer-thinking-guide: derived state is
/// recomputed from the source every build).
@visibleForTesting
String? orderTitle(SessionEntry entry) {
  final relayTitle = entry.raw['relayTitle'];
  if (relayTitle is! String || relayTitle.isEmpty) return null;
  return relayTitle;
}

/// Codepoint-order title comparison of two rows, on [orderTitle]: a row
/// without a relay title compares as the empty string, so it sorts first in
/// its tier and breaks ties on the session id.
int _compareOrderTitle(SessionEntry a, SessionEntry b) =>
    (orderTitle(a) ?? '').compareTo(orderTitle(b) ?? '');

/// Plain recency comparator with a session-id tiebreak, for consumers that
/// keep the "most recently active first" semantics without the active name
/// tier (the task search page, 11-21). No title leg: the search page's order
/// is a recency list, and titles are not a stable key anyway — the tiebreak
/// only makes the order total so equal/absent stamps cannot flip rows.
int compareSessionEntriesByRecency(SessionEntry a, SessionEntry b) {
  final byActivity = b.lastActivityAt.compareTo(a.lastActivityAt);
  if (byActivity != 0) return byActivity;
  return a.sessionId.compareTo(b.sessionId);
}

/// Card comparator of the activity card order: the active tier (see
/// [activeOrderWindow]) first, by [workspaceTitle] codepoint order with the
/// workspace key as tiebreak — the millisecond activity key does NOT order
/// the front tier, so concurrent streaming cards cannot swap places frame by
/// frame. Idle cards follow by key descending (the pre-10-31 recency order;
/// their key no longer changes), null keys last. Idle and null ties break on
/// the title then the key, exactly as before, so the order is total.
///
/// [fallbackActivityA]/[fallbackActivityB] are the PERSISTED activity keys
/// (design 11-01 §4), used for the idle order while a card has no live rows
/// yet (cold start: its sidecar sessions-index has not delivered). They never
/// join the active tier — the window only accepts live keys, so a restored
/// key can only stabilize the idle layer.
int compareWorkspaceCardsByActivity(
  Map<String, dynamic> a,
  int? activityA,
  Map<String, dynamic> b,
  int? activityB,
  DateTime now, {
  int? fallbackActivityA,
  int? fallbackActivityB,
}) {
  final activeA = isActiveForOrder(activityA, now);
  final activeB = isActiveForOrder(activityB, now);
  if (activeA != activeB) return activeA ? -1 : 1;
  if (!activeA) {
    final keyA = activityA ?? fallbackActivityA;
    final keyB = activityB ?? fallbackActivityB;
    if (keyA != keyB) {
      if (keyA == null) return 1;
      if (keyB == null) return -1;
      return keyB.compareTo(keyA);
    }
  }
  final byTitle = workspaceTitle(a).compareTo(workspaceTitle(b));
  if (byTitle != 0) return byTitle;
  return (workspaceKeyOf(a) ?? '').compareTo(workspaceKeyOf(b) ?? '');
}

/// Row comparator of the 更新时间 order. With [stabilizeActive] the rows are
/// two-tiered like the cards: rows active within [activeOrderWindow] sort
/// first by [orderTitle] codepoint order with [SessionEntry.sessionId] as
/// tiebreak (missing/equal titles still get a total order — Dart's sort is
/// not stable, a missing tiebreak would be a fresh swap source); idle rows
/// follow by `lastActivityAt` descending, then the same relay-title key, then
/// session id. Without [stabilizeActive] this is the plain recency comparator,
/// so archive rows keep their pre-10-31 order.
int compareSessionEntriesByUpdated(
  SessionEntry a,
  SessionEntry b, {
  required DateTime now,
  bool stabilizeActive = false,
}) {
  final byActivity = b.lastActivityAt.compareTo(a.lastActivityAt);
  if (!stabilizeActive) return byActivity;
  final activeA = isActiveForOrder(a.lastActivityAt, now);
  final activeB = isActiveForOrder(b.lastActivityAt, now);
  if (activeA != activeB) return activeA ? -1 : 1;
  final byTitle = _compareOrderTitle(a, b);
  if (activeA) {
    if (byTitle != 0) return byTitle;
    return a.sessionId.compareTo(b.sessionId);
  }
  if (byActivity != 0) return byActivity;
  if (byTitle != 0) return byTitle;
  return a.sessionId.compareTo(b.sessionId);
}
