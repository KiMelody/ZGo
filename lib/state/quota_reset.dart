import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../protocol/id.dart';
import 'entitlement_poller.dart';

/// Reset-pool identifiers accepted by `useCodingPlanReset`
/// (research/quota-reset-bundle-analysis.md).
const quotaResetTypeFiveHour = 'FIVE_HOUR';
const quotaResetTypeWeek = 'WEEK';

/// Reset windows a `quota.limits` row can map onto — the same mapping
/// [poolVisible] applies when deciding pool visibility (unit 3 + number 5
/// → five-hour, unit 6 → week). A row matching neither (e.g. the monthly
/// TIME_LIMIT tool quota's `unit 5 number 1`) maps to no window and the
/// reset surfaces must treat it as "cannot reset this window".
enum QuotaWindowKind { fiveHour, week }

/// The reset window a raw limit row maps onto; null when the row's
/// unit/number shape matches no pool window.
QuotaWindowKind? quotaWindowKindOf(Map<Object?, Object?> raw) {
  if (raw['unit'] == 6) return QuotaWindowKind.week;
  if (raw['unit'] == 3 && raw['number'] == 5) return QuotaWindowKind.fiveHour;
  return null;
}

/// The `useCodingPlanReset` argument for a window.
String quotaResetTypeOf(QuotaWindowKind kind) =>
    kind == QuotaWindowKind.fiveHour
        ? quotaResetTypeFiveHour
        : quotaResetTypeWeek;

/// Gateway surface the reset controller needs — implemented by
/// [DeviceSession] (device_session.dart); fakes implement just these four.
abstract interface class QuotaResetGateway {
  /// Raw `getCodingPlanResetStatus` payload; caching lives in
  /// [QuotaResetController].
  Future<Object?> quotaResetStatus({bool force = false});

  /// Consumes one reset opportunity (`useCodingPlanReset`).
  Future<void> useQuotaReset(
    String resetType,
    String idempotencyKey, {
    String? preferredProviderId,
  });

  /// Asks for a new reset opportunity (`requestCodingPlanResetOpportunity`,
  /// hardcoded: same family/channel as [useQuotaReset], present since the
  /// 3.12.1-era bundle, and the controller only calls it on the
  /// `_scopePlan` wire). The raw `{granted, nextTryAt}` answer is
  /// interpreted by [QuotaResetController] — the session never parses it.
  Future<Object?> requestResetOpportunity(
    String idempotencyKey, {
    String? preferredProviderId,
  });

  Future<EntitlementView> entitlementSnapshot({bool force = false});
}

/// One reset pool (5-hour / weekly) projected from the status snapshot.
class QuotaResetPool {
  /// Unexpired opportunities (`expireAt` > now, bundle aggregation
  /// semantics).
  final int count;

  /// Earliest expiry (ms epoch) among the unexpired opportunities.
  final int? earliestExpireAt;

  /// When this pool was last reset via a consumed opportunity
  /// (`latestXxxResetHistory.usedAt`, ms epoch; null = never / unreadable).
  final int? lastUsedAt;

  /// Optimistic in-flight flag — set locally while `useCodingPlanReset`
  /// runs, merged over the parsed snapshot by the controller.
  final bool processing;

  const QuotaResetPool({
    this.count = 0,
    this.earliestExpireAt,
    this.lastUsedAt,
    this.processing = false,
  });

  QuotaResetPool withProcessing(bool value) => QuotaResetPool(
        count: count,
        earliestExpireAt: earliestExpireAt,
        lastUsedAt: lastUsedAt,
        processing: value,
      );
}

/// Both pools projected from one status snapshot.
class QuotaResetPools {
  final QuotaResetPool fiveHour;
  final QuotaResetPool week;

  /// True when any whitelisted pool field was readable in the snapshot —
  /// distinguishes "no opportunities" from "no usable desktop data".
  final bool hasData;

  const QuotaResetPools({
    this.fiveHour = const QuotaResetPool(),
    this.week = const QuotaResetPool(),
    this.hasData = false,
  });

  bool get hasAnyOpportunity => fiveHour.count > 0 || week.count > 0;

  QuotaResetPools withProcessing(Set<String> processing) => QuotaResetPools(
        fiveHour: fiveHour.withProcessing(
            processing.contains(quotaResetTypeFiveHour)),
        week: week.withProcessing(processing.contains(quotaResetTypeWeek)),
        hasData: hasData,
      );
}

/// Defensive projection over the raw `getCodingPlanResetStatus` payload.
/// Only the research whitelist is read (`availableFiveHourResets` /
/// `availableWeekResets` with each item's `expireAt`, plus the pools'
/// `latestFiveHourResetHistory` / `latestWeekResetHistory` `usedAt`);
/// missing or mistyped fields degrade that pool to count=0 — never throws.
QuotaResetPools parseQuotaResetPools(Map? raw, {DateTime? now}) {
  final at = now ?? clock.now();

  QuotaResetPool poolOf(String key, String historyKey) {
    final entries = raw?[key];
    int? lastUsedAt;
    final history = raw?[historyKey];
    if (history is Map && history['usedAt'] is num) {
      lastUsedAt = (history['usedAt'] as num).toInt();
    }
    if (entries is! List) {
      return QuotaResetPool(lastUsedAt: lastUsedAt);
    }
    final unexpired = <int>[];
    for (final e in entries) {
      if (e is! Map) continue;
      final expireAt = e['expireAt'];
      if (expireAt is! num) continue;
      if (DateTime.fromMillisecondsSinceEpoch(expireAt.toInt()).isAfter(at)) {
        unexpired.add(expireAt.toInt());
      }
    }
    return QuotaResetPool(
      count: unexpired.length,
      earliestExpireAt:
          unexpired.isEmpty ? null : unexpired.reduce(min),
      lastUsedAt: lastUsedAt,
    );
  }

  return QuotaResetPools(
    fiveHour: poolOf('availableFiveHourResets', 'latestFiveHourResetHistory'),
    week: poolOf('availableWeekResets', 'latestWeekResetHistory'),
    hasData: raw?['availableFiveHourResets'] is List ||
        raw?['availableWeekResets'] is List,
  );
}

/// Token-class limit types: a `TOKENS_LIMIT` query also matches
/// `CREDIT_LIMIT` rows (the alias set behind `YYe`/`MF`).
const _tokensLimitTypes = {'TOKENS_LIMIT', 'CREDIT_LIMIT'};

/// Whether one reset pool may be offered, derived from the
/// bundle (`_I` aggregate + `hI` entry) over the entitlement snapshot's
/// `quota['limits']`:
///
/// 1. the plan exposes the pool's window row:
///    [quotaResetTypeFiveHour] → `TOKENS_LIMIT unit 3 number 5`,
///    [quotaResetTypeWeek] → `TOKENS_LIMIT unit 6` (no number constraint).
///    A V1 plan ships no weekly row, so its weekly coupon — which the
///    account may still hold — must not be offered.
/// 2. [count] > 0: an unexpired opportunity exists (the
///    opportunity visibility flag).
/// 3. the window is not untouched (remaining percent < 100 — i.e.
///    some usage, so a reset is worth offering). A missing /
///    non-numeric / non-finite `percentage` counts as not-full too,
///    i.e. treated as resettable. The guard below never throws on
///    malformed input.
///
/// [processing] is the optimistic exception (the entry is kept
/// alive while a use is in flight, or before its confirmation refresh):
/// such a pool must not disappear mid-flight.
bool poolVisible({
  required List? limits,
  required String poolType,
  required int count,
  required bool processing,
}) {
  if (processing) return true;
  if (count <= 0) return false;
  final int unit;
  final int? number;
  switch (poolType) {
    case quotaResetTypeFiveHour:
      unit = 3;
      number = 5;
    case quotaResetTypeWeek:
      unit = 6;
      number = null;
    default:
      return false;
  }
  for (final entry in limits ?? const <Object?>[]) {
    if (entry is! Map) continue;
    if (!_tokensLimitTypes.contains(entry['type'])) continue;
    if (entry['unit'] != unit) continue;
    if (number != null && entry['number'] != number) continue;
    final percentage = entry['percentage'];
    return percentage is! num || !percentage.isFinite || percentage > 0;
  }
  return false;
}

/// Session-wide reset-opportunity controller (usage page card + chat
/// banner action). Same shape as EntitlementPoller: staleness-cached
/// status fetch, force bypass, errors never cached and never thrown —
/// plus the optimistic-use flow (research 状态机): validate →
/// fresh idempotency key → optimistic processing → RPC → on success
/// force-confirm the status and force-refresh the entitlement so the
/// pill/banner flip immediately; on failure roll the flag back and
/// surface [error] for the failed toast.
class QuotaResetController extends ChangeNotifier {
  final QuotaResetGateway gateway;
  final Duration staleness;

  /// Bound on one status fetch — same 2026-09-21 diagnosis as the
  /// entitlement poller's timeout: a relay-bridge rebuild can lose the
  /// response and pin [_inFlight] forever. Must stay under the quota-watch
  /// controller's rpcTimeout.
  final Duration timeout;

  static const defaultStaleness = Duration(seconds: 10);
  static const defaultTimeout = Duration(seconds: 10);

  /// Official opportunity-probe cooldowns (bundle `ipn`/`apn`): a granted
  /// or unclassifiable answer waits 10 minutes; retryable transport
  /// failures wait 5 and reuse the idempotency key.
  static const _opportunityCooldown = Duration(minutes: 10);
  static const _opportunityRetryCooldown = Duration(minutes: 5);

  QuotaResetPools? _pools;
  DateTime? _fetchedAt;
  String? _scopeProviderId;
  Map<String, dynamic>? _scopePlan;
  final Set<String> _processing = {};
  String? _error;
  Future<void>? _inFlight;

  /// Opportunity probe state (all in memory, official parity): the next
  /// try deadline, the key a retryable transport failure keeps for reuse,
  /// the single in-flight request, and the provider id it was sent under
  /// (a scope switch discards its result).
  DateTime? _opportunityNextTryAt;
  String? _opportunityKey;
  Future<void>? _opportunityInFlight;
  String? _opportunityScopeId;

  /// Completed-edge baseline: the previous successful snapshot's usedAt
  /// values, and whether this fetch discovered a completion. [updateScope]
  /// clears the baselines so another provider's history cannot leak in.
  int? _lastFiveUsedAt;
  int? _lastWeekUsedAt;
  bool _resetJustCompleted = false;

  /// Dispose guard: status/probe awaits can outlive the controller; every
  /// post-await branch re-checks before touching state or notifying.
  bool _disposed = false;

  QuotaResetController({
    required this.gateway,
    this.staleness = defaultStaleness,
    this.timeout = defaultTimeout,
  });

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// Latest pools with the optimistic processing flags merged in; null
  /// until a snapshot landed or while the scope is unavailable.
  QuotaResetPools? get pools => _pools?.withProcessing(_processing);

  /// Last failure of a status fetch or use call (UI renders the failed
  /// toast / degraded copy from it; nothing is ever thrown).
  String? get error => _error;

  /// `preferredProviderId` injected from the entitlement ok snapshot;
  /// null disables the feature — no request is issued and [pools] reads
  /// null (the UI shows the degraded copy instead of hiding the entry).
  String? get scopeProviderId => _scopeProviderId;

  /// The full `{providerId, accountAccess}` pair the scope was injected
  /// with (routed wire); null when only a bare provider id was supplied
  /// (legacy wire / callers without a plan). The session forwards the
  /// reset RPCs from this pair so `preferredProviderId` and
  /// `accountAccess` can never disagree (design 10-25).
  Map<String, dynamic>? get scopePlan => _scopePlan;

  /// Test-only view of the single in-flight opportunity probe, including
  /// the forced status re-fetch a grant triggers. Tests await this instead
  /// of guessing pump timing (design §2.1); production callers never do.
  @visibleForTesting
  Future<void>? get opportunityInFlight => _opportunityInFlight;

  bool get _cacheFresh {
    final at = _fetchedAt;
    return at != null && clock.now().difference(at) < staleness;
  }

  /// Called after each entitlement fetch: injects the provider id and,
  /// on the routed wire, the plan access it was fetched for, dropping
  /// stale state when the scope changes. A parsed plan is deterministic
  /// per provider id, so comparing the ids keeps same-value calls a
  /// no-op (no notify storm).
  void updateScope(
    String? preferredProviderId, {
    Map<String, dynamic>? plan,
  }) {
    if (_scopeProviderId == preferredProviderId &&
        '${_scopePlan?['providerId']}' == '${plan?['providerId']}') {
      return;
    }
    _scopeProviderId = preferredProviderId;
    _scopePlan = plan;
    _pools = null;
    _fetchedAt = null;
    _error = null;
    // The probe's memory belongs to the old scope: its cooldown, reusable
    // key and completed-edge baselines must not leak into the new one
    // (design §2.3). An in-flight probe is discarded by the scope-id check
    // in [_sendOpportunity].
    _opportunityNextTryAt = null;
    _opportunityKey = null;
    _lastFiveUsedAt = null;
    _lastWeekUsedAt = null;
    _resetJustCompleted = false;
    notifyListeners();
  }

  /// Status fetch with a staleness cache; [force] bypasses it. Skipped
  /// entirely when the scope is unavailable. Concurrent callers share one
  /// in-flight fetch.
  ///
  /// [requestOpportunity] gates the official auto-probe that starts after
  /// a successful fetch (design §2.1). It stays outside [_fetchNow] so the
  /// granted confirmation refresh cannot await itself; `use` passes false
  /// on its confirmation refresh.
  Future<void> refresh({
    bool force = false,
    bool requestOpportunity = true,
  }) async {
    if (_scopeProviderId == null || _disposed) return;
    if (!force && _cacheFresh) return;
    await (_inFlight ??= _fetchNow());
    if (_disposed || !requestOpportunity) return;
    if (_fetchedAt == null) return; // this fetch failed
    if (_opportunityInFlight != null) return; // share one probe
    if (_resetJustCompleted) return; // just used / external completion
    if (_scopePlan == null || _processing.isNotEmpty) return;
    final nextTryAt = _opportunityNextTryAt;
    if (nextTryAt != null && clock.now().isBefore(nextTryAt)) return;
    _requestOpportunity();
  }

  Future<void> _fetchNow() async {
    try {
      if (_disposed) return;
      final res = await gateway.quotaResetStatus().timeout(timeout);
      if (_disposed) return;
      final firstFetch = _pools == null;
      final pools = parseQuotaResetPools(res is Map ? res : null);
      final fiveUsedAt = pools.fiveHour.lastUsedAt;
      final weekUsedAt = pools.week.lastUsedAt;
      // Completed edge (design §2.1): a non-null usedAt that differs from
      // the previous baseline means a reset just went through — usually an
      // external desktop use, so this refresh must not probe. The first
      // fetch of a scope only establishes the baseline.
      _resetJustCompleted = !firstFetch &&
          ((fiveUsedAt != null && fiveUsedAt != _lastFiveUsedAt) ||
              (weekUsedAt != null && weekUsedAt != _lastWeekUsedAt));
      _lastFiveUsedAt = fiveUsedAt;
      _lastWeekUsedAt = weekUsedAt;
      _pools = pools;
      _fetchedAt = clock.now();
      _error = null;
    } catch (e) {
      if (_disposed) return;
      // Keep the previous pools visible, but never cache the failure:
      // the next plain refresh re-fetches.
      _fetchedAt = null;
      _error = '$e';
    } finally {
      _inFlight = null;
    }
    if (_disposed) return;
    notifyListeners();
  }

  /// Consumes one opportunity of [resetType]. Returns whether the reset
  /// went through; the confirmation refresh failures never flip it.
  Future<bool> use(String resetType) async {
    if (resetType != quotaResetTypeFiveHour &&
        resetType != quotaResetTypeWeek) {
      return false;
    }
    final scope = _scopeProviderId;
    final pools = this.pools;
    final pool =
        resetType == quotaResetTypeWeek ? pools?.week : pools?.fiveHour;
    if (scope == null ||
        pools == null ||
        pool == null ||
        pool.count <= 0 ||
        pool.processing) {
      return false;
    }
    // UUID v4 (`randomUUID` with a hand-rolled
    // v4 fallback in the bundle); the cloud `/use` endpoint returns
    // business code 3001 for other shapes even though the client-side
    // check is merely non-empty ≤64 (2026-09-20).
    final key = generateUuid();
    _processing.add(resetType);
    _error = null;
    notifyListeners();
    try {
      await gateway.useQuotaReset(resetType, key, preferredProviderId: scope);
    } catch (e) {
      _processing.remove(resetType);
      _error = '$e';
      notifyListeners();
      return false;
    }
    _processing.remove(resetType);
    // Official parity: a use never probes for another opportunity; the
    // completed-edge check would skip it too, this is the explicit guard.
    await refresh(force: true, requestOpportunity: false);
    // The poller itself never throws; a hiccup there must not report the
    // (already successful) reset as failed.
    try {
      await gateway.entitlementSnapshot(force: true);
    } catch (_) {}
    notifyListeners();
    return true;
  }

  /// Starts one opportunity probe unless one is already in flight. The
  /// future is assigned synchronously before the first await, so
  /// concurrent refreshes share a single probe and
  /// [opportunityInFlight] is observable right after `await refresh()`.
  /// Callers never await it.
  void _requestOpportunity() {
    if (_disposed || _opportunityInFlight != null) return;
    final scopeId = _scopeProviderId;
    _opportunityScopeId = scopeId;
    _opportunityInFlight = _sendOpportunity(scopeId).whenComplete(() {
      _opportunityInFlight = null;
    });
  }

  /// One `requestCodingPlanResetOpportunity` round. Never throws and never
  /// writes [_error]: throttling and failures stay invisible (official
  /// parity); only the in-memory cooldown and key reuse change.
  Future<void> _sendOpportunity(String? scopeId) async {
    final key = _opportunityKey ?? generateUuid();
    // Only a retryable transport failure keeps the key for the next try.
    _opportunityKey = null;
    var granted = false;
    DateTime? deadline;
    var keepKey = false;
    try {
      final raw = await gateway
          .requestResetOpportunity(key, preferredProviderId: scopeId)
          .timeout(timeout);
      if (_disposed) return;
      final result = raw is Map ? raw : null;
      granted = result?['granted'] == true;
      if (!granted) {
        final nextTryAt = result?['nextTryAt'];
        if (nextTryAt is num && nextTryAt.isFinite && nextTryAt > 0) {
          deadline = _nextTryAfter(nextTryAt.toInt());
        }
      }
    } on TimeoutException {
      // Official retryable bucket: 5 minutes, same key.
      deadline = clock.now().add(_opportunityRetryCooldown);
      keepKey = true;
    } catch (e) {
      final message = '$e';
      if (message.contains('coding_plan_reset_opportunity_throttled') ||
          message.contains('coding_plan_reset_api_error:429')) {
        deadline = clock.now().add(_opportunityCooldown); // throttled
      } else if (message.contains('coding_plan_reset_api_error:2007')) {
        deadline = clock.now().add(_opportunityRetryCooldown);
        keepKey = true;
      } else {
        // Shape mismatch and every other answer: 10 minutes, fresh key.
        deadline = clock.now().add(_opportunityCooldown);
      }
    }
    // A scope switch during the probe discards its outcome entirely: no
    // cooldown, no key, no forced re-fetch (design §2.3).
    if (_disposed || _opportunityScopeId != _scopeProviderId) return;
    if (keepKey) _opportunityKey = key;
    _opportunityNextTryAt =
        deadline ?? clock.now().add(_opportunityCooldown);
    if (granted) {
      // No optimistic card update: the confirmation refresh re-reads the
      // snapshot, which then carries the granted card. Never probes again.
      await refresh(force: true, requestOpportunity: false);
      if (_disposed) return;
    }
    notifyListeners();
  }

  /// `max(nextTryAt, now + 5min)` — the official `hpn` floor; [nextTryAt]
  /// is a millisecond epoch.
  DateTime _nextTryAfter(int nextTryAt) {
    final floor = clock.now().add(_opportunityRetryCooldown);
    final at = DateTime.fromMillisecondsSinceEpoch(nextTryAt);
    return at.isAfter(floor) ? at : floor;
  }
}
