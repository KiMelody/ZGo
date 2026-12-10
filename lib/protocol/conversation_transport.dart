// Newer style lints are suppressed so this file keeps its protocol
// handling readable as a single, self-contained unit. `annotate_overrides`
// is suppressed because the 35 command methods mirror [ConversationCommands]
// verbatim — annotations would only add noise to the bundle-diff anchor.
// ignore_for_file: use_null_aware_elements, prefer_initializing_formals
// ignore_for_file: annotate_overrides
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'channel_client.dart';
import 'command_ledger.dart';
import 'conversation_command_query.dart';
import 'conversation_commands.dart';
import 'conversation_state.dart';
import 'conversation_subscription.dart';
import 'id.dart';
import 'method_probe.dart';
import 'remote_client.dart';
import 'replayable_queue.dart';

// Bundle anchor: the official web bundle's ConversationTransport class —
// the V4 wire commands, hello/initialize handshake, attachment chunking,
// plus the native blocks kept distinguishable per ADR-0013 (sendTextOrQueue
// / SendTextResult, ack predicates, rowsRange response parsing). Split out
// of the former single-file conversation.dart; bundle diffs for these
// functions land here (see docs/adr/0013 appendix for the grep procedure).
//
// The named command surface is exposed through [ConversationCommands]
// (native interface, task 10-29-conversation-commands-grouping): UI code
// holds that type, so the raw sendCommand envelope and the bridge session
// stay out of its reach. The implementations and wire payloads below are
// unchanged.
class ConversationTransport implements ConversationCommands {
  static const channel = Channels.zcodeAgent;

  final BridgeSession session;
  final Map<String, dynamic> scope;
  final String appVersion;

  /// Desktop version gate (>=3.12.3, `params.atLeast(3, 12, 3)` at the
  /// RemoteClient) that also decides whether clientHello carries a
  /// `capabilities` map at all. The strict hello schema of older desktops
  /// is untested against unknown fields, so pre-3.12.3 desktops receive no
  /// `capabilities` key (never `false` values). For 3.12.3+ the official
  /// schema actually accepts TWO keys —
  /// `{workspaceHookReviewUi, workflowRunDeltas}` (`e.object({…}).strict()
  /// .optional()`, renderer @270331886); the old note claiming "exactly one
  /// key" is obsolete. The same gate also decides replayable-queue
  /// availability ([replayableQueue]).
  final bool workspaceHookReviewUi;

  /// Sticky downgrade latch: a 3.12.3+ desktop that rejects the
  /// `workflowRunDeltas` capability ([handshake] retries the clientHello
  /// once without it) disables the key for the transport's lifetime —
  /// connections always win over the feature (never brick the link).
  bool _workflowRunDeltasDegraded = false;

  /// Whether the wire carries the `workflowRunDeltas` capability: true on
  /// desktops that accept clientHello capabilities (>=[workspaceHookReviewUi]
  /// gate) and not yet downgraded. Read by [ConversationSubscription] to
  /// decide the conversationSubscribe body key (official @270820092).
  bool get workflowRunDeltas =>
      workspaceHookReviewUi && !_workflowRunDeltasDegraded;

  /// Whether the desktop's hello broadcast the `historyFirst` capability
  /// (`hello.capabilities.historyFirst === true`, official 4.0.0). Reset at
  /// every new handshake start and set only from that broadcast — the
  /// capability is hello-gated, never version-gated. Read by [subscribe]
  /// (to decide whether a `retryInitialization` argument may ride the
  /// subscribe frame) and by [workflowRunDeltas]' sibling declaration logic
  /// in [handshake].
  bool _serverHistoryFirst = false;

  /// See [_serverHistoryFirst] — read-only: the declaration gate is the
  /// hello broadcast alone.
  bool get serverHistoryFirst => _serverHistoryFirst;

  /// [ConversationCommands.degraded] — the bridge session's degradation
  /// flag, the one session member the UI still reads (loading placeholder).
  @override
  ValueListenable<String?> get degraded => session.degraded;

  /// [ConversationCommands.commandOutcomes] — the ledger's terminal
  /// settlements, the UI chip's upgrade source (task 11-13). Read-only
  /// accessor: the ledger itself and its wiring are unchanged.
  @override
  Stream<CommandLedgerOutcome> get commandOutcomes => ledger.outcomes;

  final void Function(String line)? onLog;

  /// Link-failure ledger hooks for the send paths ([sendCommand] /
  /// [_replayableWireCall]), injected by the host so chat sends feed the
  /// same failure ledger its callChannel path uses. Null = report nothing
  /// (pre-ledger behavior). The transport only reports wire facts — a
  /// success, or a TimeoutException / channel-missing rejection — the
  /// failure-TIER classification (bridge gate expiry vs per-channel
  /// failure) stays on the receiving side; this layer never imports the
  /// ledger type.
  final void Function(String channel, Object error)? onLinkLevelFailure;
  final void Function(String channel)? onChannelSuccess;

  /// Subscribe-ack watchdog bound for the subscriptions this transport
  /// creates ([subscribe] / [subscribeSessionsIndex]): a subscribe call
  /// silent this long is abandoned and resubscribed. The desktop can park a
  /// subscribe in session hydration for minutes (2026-09-19 live evidence:
  /// 47s+ conversation acks vs <1s sessions-index) while the 60s channel
  /// timeout merely waits — the watchdog detects the stall earlier.
  /// Injectable so tests can shrink it (protocol tests are fake_async-free).
  final Duration subscribeAckTimeout;

  /// Per-call timeout for the handshake RPCs (hello + initialize). A live
  /// bridge answers in well under a second; a reply that died with a
  /// degraded bridge must not park every send behind the default 30s —
  /// the timeout clears the cached handshake future so the next send
  /// re-handshakes on the fresh channel (2026-10-27 draft-send stall).
  /// Injectable so tests can shrink it.
  final Duration handshakeCallTimeout;

  /// Cadence of the subscription watchdog tick (default 10s). Injectable so
  /// tests can shrink it (protocol tests drive real timers, no fake_async).
  final Duration watchdogTickInterval;

  /// Content-silence threshold for the no-content watchdog criterion
  /// (11-04 R2, default 20s): a turn that is active by
  /// [ConversationState.activeStrict] while [ConversationState.contentChangeSeq]
  /// has not moved for this long is resynced. Injectable like
  /// [subscribeAckTimeout]; the adaptive escalation lives in
  /// [contentSilenceBackoff].
  final Duration contentSilenceThreshold;

  /// Desktop project id for a workspace path (3.16.2 project attribution,
  /// design 10-21 Part 2) — consulted ONLY by [createSession], whose outer
  /// channel parameters accept `projectId` as a sibling of `workspacePath`
  /// (the desktop's own createTask v4 shape). Null disables the feature:
  /// pre-3.16.2 desktops and every non-create command keep the old payload.
  final Future<String?> Function(String workspacePath)? projectIdFor;

  /// Reconciliation-ledger tuning (task 11-13): lifetime of a suspended
  /// command, the unknown-bucket second-confirmation delay, and the
  /// query-failure backoff schedule. Injectable so protocol tests can shrink
  /// them (real timers, no fake_async); production uses the design values.
  final Duration commandLedgerTtl;
  final Duration commandLedgerSecondConfirmDelay;
  final List<Duration> commandLedgerQueryRetryDelays;

  final String clientId = generateUuid();
  bool _handshaken = false;
  Future<void>? _handshakeFuture;

  /// From the server hello — required for attachment uploads.
  String? connectionId;

  ConversationTransport({
    required this.session,
    required this.scope,
    this.appVersion = '3.6.5',
    this.workspaceHookReviewUi = false,
    this.subscribeAckTimeout = const Duration(seconds: 10),
    this.handshakeCallTimeout = const Duration(seconds: 10),
    this.watchdogTickInterval = const Duration(seconds: 10),
    this.contentSilenceThreshold = const Duration(seconds: 20),
    this.projectIdFor,
    this.commandLedgerTtl = const Duration(minutes: 2),
    this.commandLedgerSecondConfirmDelay = const Duration(seconds: 5),
    this.commandLedgerQueryRetryDelays = const [
      Duration(seconds: 5),
      Duration(seconds: 15),
    ],
    this.onLog,
    this.onLinkLevelFailure,
    this.onChannelSuccess,
    CommandLedgerResend? ledgerResend,
  }) : _ledgerResend = ledgerResend {
    // A reopened bridge has no handshake state — start over (the cache is
    // per service instance).
    session.recovered.addListener(_onBridgeRecovered);
  }

  void _onBridgeRecovered() {
    _handshaken = false;
    _handshakeFuture = null;
    connectionId = null;
    _prep = null;
    // The rebuilt bridge re-negotiates capabilities from scratch: a downgrade
    // attributed to the dead bridge's desktop must not stick for the
    // transport's lifetime (the hello retry is one-shot, so re-arming the key
    // cannot loop).
    _workflowRunDeltasDegraded = false;
    // Compensation trigger (task 11-13): the recovered wave retries every
    // suspended command. Fire-and-forget — the ledger's query callback
    // awaits [handshake] first, so this never races the reset above.
    unawaited(ledger.reconcile());
  }

  /// Internal: exposed for the subscription files split out of this
  /// library; not public API.
  ChannelClient get channels => session.channels;

  /// Internal: exposed for the subscription files split out of this
  /// library; not public API.
  void log(String line) => onLog?.call(line);

  /// Failure-retry backoff for the subscriptions' resubscribe loop: the
  /// [failedAttempts]-th consecutive failure waits `3s → 6s → 12s` (3*2^n,
  /// capped at 12s). Scope boundary (10-11 R2): this ONLY governs the
  /// failure-retry queue in `_SubscriptionBase._resubscribe` — the bridge
  /// recovery wave (`_onBridgeRecovered`) resubscribes directly without a
  /// timer, and the first `start()` reports to its caller instead of
  /// retrying. A successful subscribe (ack) resets the attempt count.
  /// Injectable so tests can shrink it (protocol tests drive real timers).
  /// The base class is shared by the conversation AND sessions-index
  /// subscriptions, so both retry queues back off (the storm-pressure
  /// argument is generic); the sessionNotFound terminal classification is
  /// marker-scoped and cannot hit an index subscribe (its refusals carry
  /// no session phrase).
  Duration resubscribeBackoff(int failedAttempts) {
    final step = failedAttempts.clamp(0, 2).toInt();
    return Duration(seconds: 3 << step);
  }

  /// Escalating window of the no-content watchdog criterion (11-04 R2,
  /// design §3.2): consecutive triggers with the content still frozen double
  /// the wait `20s → 40s → 80s`, capped at 120s — a resync storm must not
  /// form while the desktop has genuinely nothing new to say. Any
  /// [ConversationState.contentChangeSeq] movement resets the streak (the
  /// caller drops its level back to 0). The no-frames and never-ready
  /// criteria do NOT escalate: each has its own reconnect chain behind it.
  ///
  /// [consecutiveSilences] is the number of already-fired no-content
  /// triggers in the current streak (0 = the base [contentSilenceThreshold]).
  Duration contentSilenceBackoff(int consecutiveSilences) {
    final step = consecutiveSilences.clamp(0, 3).toInt();
    final scaled = contentSilenceThreshold * (1 << step);
    return scaled > _contentSilenceCap ? _contentSilenceCap : scaled;
  }

  /// 6× the stock 20s base threshold.
  static const Duration _contentSilenceCap = Duration(seconds: 120);

  Future<void> handshake() {
    if (_handshaken) return Future.value();
    return _handshakeFuture ??=
        () async {
          // A new negotiation starts from the desktop's fresh broadcast: the
          // historyFirst declaration is hello-gated per handshake, never
          // carried over from the dead bridge.
          _serverHistoryFirst = false;
          final hello = await channels.call(
            channel,
            'helloConversationV4',
            [],
            // A light RPC on a live bridge answers in well under a second;
            // the default 30s would silently stall every command behind a
            // handshake whose reply died with a degraded bridge
            // (2026-10-27 draft-send stall).
            timeout: handshakeCallTimeout,
          );
          log('[v4] hello: $hello');
          if (hello is Map) {
            connectionId = hello['connectionId'] as String?;
            // 4.0.0 broadcasts the historyFirst capability in the hello
            // (official `createHello`); older desktops omit it at all.
            final helloCaps = hello['capabilities'];
            if (helloCaps is Map && helloCaps['historyFirst'] == true) {
              _serverHistoryFirst = true;
            }
          }
          final clientHello = <String, dynamic>{
            'kind': 'clientHello',
            'protocolVersion': 3,
            'clientId': clientId,
            'clientKind': 'mobileApp',
            'appVersion': appVersion,
          };
          // 3.12.3+ strict schema: the capabilities map accepts
          // workspaceHookReviewUi + workflowRunDeltas + historyFirst (the
          // last only when the hello broadcast it). Pre-3.12.3 desktops get
          // no capabilities key at all.
          Map<String, dynamic> capabilities() => {
            if (workspaceHookReviewUi) 'workspaceHookReviewUi': true,
            if (workflowRunDeltas) 'workflowRunDeltas': true,
            if (_serverHistoryFirst) 'historyFirst': true,
          };
          var caps = capabilities();
          if (caps.isNotEmpty) clientHello['capabilities'] = caps;
          // Connection-first single-key downgrade: a rejected capability is
          // stripped and the hello retried — the link is worth more than the
          // feature. historyFirst is tried first (the newest key), then
          // workflowRunDeltas (the long-standing retry); each key at most
          // once, and a rejection with nothing left to strip propagates
          // unchanged.
          while (true) {
            try {
              await channels.call(channel, 'initializeConversationV4', [
                clientHello,
              ], timeout: handshakeCallTimeout);
              break;
            } on ChannelRpcError catch (e) {
              if (_serverHistoryFirst) {
                _serverHistoryFirst = false;
                log('[v4] hello rejected (${e.message}); retrying without '
                    'historyFirst');
              } else if (workflowRunDeltas) {
                _workflowRunDeltasDegraded = true;
                log('[v4] hello rejected (${e.message}); retrying without '
                    'workflowRunDeltas');
              } else {
                rethrow;
              }
              caps = capabilities();
              if (caps.isEmpty) {
                clientHello.remove('capabilities');
              } else {
                clientHello['capabilities'] = caps;
              }
            }
          }
          _handshaken = true;
        }().catchError((e) {
          _handshakeFuture = null;
          throw e;
        });
  }

  Future<ConversationSubscription> subscribe(
    String sessionId, {
    String? retryInitialization,
  }) async {
    await handshake();
    final subscription = ConversationSubscription(
      this,
      sessionId,
      retryInitialization: retryInitialization,
    );
    try {
      await subscription.start();
    } catch (e) {
      // The failed initial subscribe is never tracked, so nothing else
      // would dispose it — yet its constructor already armed the fragment
      // cleanup timer, the frame listener and the bridge-recovery hook
      // (10-11: a sessionNotFound refusal makes this a recurring path —
      // every open of a dead session would leak one timer forever).
      await subscription.dispose();
      rethrow;
    }
    _subscriptions[sessionId] = subscription;
    return subscription;
  }

  /// Internal: exposed for the subscription files split out of this
  /// library; not public API.
  void untrackSubscription(String sessionId) {
    _subscriptions.remove(sessionId);
  }

  /// Commands that require `baseRevision` (CAS) plus row-target commands
  /// that also require `baseLogEpoch` (revision-guarded).
  /// All of them are compare-and-swap sends.
  static const _casCommands = {
    'applyFileRewind',
    'forkAssistant',
    'editUserQuery',
    'retryTurn',
    'setAssistantFeedback',
    'sendQueuedNow',
    'editQueueItem',
    'reorderQueueItem',
    'deleteQueueItem',
    'setAutoDrain',
    'switchModelConfig',
    'switchCollaborationMode',
    'setFollowupMode',
    'pauseGoal',
    'resumeGoal',
  };
  static const _rowTargetCommands = {
    'applyFileRewind',
    'forkAssistant',
    'editUserQuery',
    'retryTurn',
    'setAssistantFeedback',
  };

  /// Live subscriptions by sessionId — source of the current
  /// revision/logEpoch for CAS commands.
  final _subscriptions = <String, ConversationSubscription>{};

  /// Highest revision seen from command acks (`revisionAtDecision`) —
  /// acks land before the follow-up `state.updated` frame, and the next
  /// CAS command must not go stale.
  final _ackedRevisions = <String, int>{};

  /// V4 command reconciliation ledger (task 11-13, R7): created lazily and
  /// DETACHABLE. A whole-link rebuild moves the same instance onto the next
  /// transport, so suspended chains survive the bridge replacement; the
  /// outcome stream stays the same object, so UI chip subscriptions survive
  /// too. [configureLedger] lets the host supply its preflight-aware resend
  /// callback (the default is this transport's own re-entry).
  CommandLedger? _ledger;
  CommandLedgerResend? _ledgerResend;
  Duration? _ledgerTtlOverride;
  Duration? _ledgerSecondConfirmOverride;
  List<Duration>? _ledgerRetryDelaysOverride;

  CommandLedger get ledger {
    final existing = _ledger;
    if (existing != null) return existing;
    final created = CommandLedger(
      query: queryCommands,
      resend: _ledgerResend ?? _resendFromLedger,
      ttl: _ledgerTtlOverride ?? commandLedgerTtl,
      secondConfirmDelay:
          _ledgerSecondConfirmOverride ?? commandLedgerSecondConfirmDelay,
      queryRetryDelays:
          _ledgerRetryDelaysOverride ?? commandLedgerQueryRetryDelays,
      onLog: log,
    );
    _ledger = created;
    return created;
  }

  /// Host seam (R7): bind the preflight-aware resend callback and optional
  /// test timings before the ledger is first touched.
  void configureLedger({
    required CommandLedgerResend resend,
    Duration? ttl,
    Duration? secondConfirmDelay,
    List<Duration>? queryRetryDelays,
  }) {
    _ledgerResend = resend;
    _ledgerTtlOverride = ttl ?? _ledgerTtlOverride;
    _ledgerSecondConfirmOverride =
        secondConfirmDelay ?? _ledgerSecondConfirmOverride;
    _ledgerRetryDelaysOverride =
        queryRetryDelays ?? _ledgerRetryDelaysOverride;
    _ledger?.rebind(query: queryCommands, resend: resend, onLog: log);
  }

  /// Detaches the ledger for a lifetime move. Null when this transport never
  /// touched it (nothing to preserve). The reference is deliberately KEPT:
  /// a send that was already in flight when the teardown began must still
  /// settle its entry on the shared instance the next transport adopts —
  /// clearing it here used to turn that late settle into a StateError.
  CommandLedger? detachLedger() => _ledger;

  /// Adopts a ledger detached from a previous transport: entries, timers and
  /// the outcome stream move over; query/resend ride this transport (and its
  /// configured host resend) from now on.
  void adoptLedger(CommandLedger adopted) {
    _ledger = adopted;
    adopted.rebind(
      query: queryCommands,
      resend: _ledgerResend ?? _resendFromLedger,
      onLog: log,
    );
  }

  /// Ledger re-entry binding: a suspended command is re-sent THROUGH
  /// [sendCommand] (fresh commandId, fresh CAS base) instead of replaying the
  /// old envelope. The stale bucket seeds `_ackedRevisions` first so the
  /// re-entry does not immediately hit the same stale decision.
  Future<void> _resendFromLedger(CommandResendRequest request) async {
    final sessionId = request.sessionId;
    final seed = request.seedRevision;
    if (sessionId != null && seed != null) {
      if (seed > (_ackedRevisions[sessionId] ?? 0)) {
        _ackedRevisions[sessionId] = seed;
      }
    }
    await sendCommand(
      sessionId,
      request.kind,
      request.payload,
      channelExtra: request.channelExtra,
      attempt: request.attempt,
      rootCommandId: request.rootCommandId,
      reconcile: request.reconcile,
      supersedeCommandId: request.commandId,
      ledgerSentAt: request.sentAt,
      notFoundRetries: request.notFoundRetries,
    );
  }

  /// Host-facing re-entry for the ledger handed off to this transport (the
  /// DeviceSession's preflight-aware resend calls this).
  Future<void> resendFromLedger(CommandResendRequest request) =>
      _resendFromLedger(request);

  Future<dynamic> sendCommand(
    String? sessionId,
    String type,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 30),
    Map<String, dynamic>? channelExtra,
    int attempt = 0,
    String? rootCommandId,
    bool reconcile = true,
    String? supersedeCommandId,
    DateTime? ledgerSentAt,
    int notFoundRetries = 0,
  }) async {
    // The ledger hooks bracket the whole path (handshake + health gate +
    // wire call): a TimeoutException or channel-missing rejection anywhere
    // on it is a link fact for the host's failure ledger (ADR-0009), while
    // deterministic RPC errors are normal answers and report nothing. The
    // suspension sentinel is exempted FIRST: a suspended command is not a
    // link failure (task 11-13).
    //
    // The item is recorded BEFORE the gates so the handshake/waitHealthy
    // failure paths also have an item to clear (R1: no inflight leftovers);
    // `reconcile:false` is the gate-close handoff and records nothing.
    final initialCommandId = generateUuid();
    String? activeCommandId;
    if (reconcile &&
        ledger.record(
          commandId: initialCommandId,
          sessionId: sessionId,
          kind: type,
          semanticPayload: payload,
          channelExtra: channelExtra,
          attempt: attempt,
          rootCommandId: rootCommandId,
          supersedeCommandId: supersedeCommandId,
          sentAt: ledgerSentAt,
          notFoundRetries: notFoundRetries,
        )) {
      activeCommandId = initialCommandId;
    }
    try {
      await handshake();
      // Gate on a healthy bridge: during a relay drop/recovery the old bridge
      // is dead and requests would otherwise hang until timeout. Once the
      // bridge recovers, the send goes through on the fresh transport.
      await session.waitHealthy(timeout: const Duration(seconds: 45));
      final sub = sessionId == null ? null : _subscriptions[sessionId];
      final baseRevision = sessionId == null
          ? null
          : [
              sub?.state.revision ?? 0,
              _ackedRevisions[sessionId] ?? 0,
            ].reduce((a, b) => a > b ? a : b);
      final envelope = {
        'commandId': initialCommandId,
        'clientId': clientId,
        'sessionId': sessionId,
        if (_casCommands.contains(type)) 'baseRevision': baseRevision,
        if (_rowTargetCommands.contains(type) && sub?.state.logEpoch != null)
          'baseLogEpoch': sub!.state.logEpoch,
        'type': type,
        'payload': payload,
        'issuedAt': DateTime.now().millisecondsSinceEpoch,
      };
      final commandId = initialCommandId;
      log('[v4] command $type');
      var res = await _sendCommandWithRetry(
        envelope,
        timeout,
        channelExtra: channelExtra,
        reconcile: reconcile,
      );
      // Runtime events (turn completion etc.) also bump the revision, so a
      // CAS base can go stale even with ack tracking. The stale ack tells
      // the server's current revision — retry once with it (stale-revision
      // retry).
      final staleRetry = sessionId != null &&
          res is Map &&
          res['status'] == 'stale' &&
          res['revisionAtDecision'] is num;
      // R7: a resend refused with sessionNotFound never executed (the
      // session was not live on the bridge). Keep the chain and schedule one
      // preflight+resend cycle instead of reporting a terminal failure.
      final recoverableNotFound =
          reconcile &&
          rootCommandId != null &&
          res is Map &&
          res['status'] == 'rejected' &&
          res['reasonCode'] == commandSessionNotFoundReasonCode;
      if (reconcile) {
        if (staleRetry) {
          // The stale ack is not terminal: the internal one-shot retry below
          // continues the same logical command, so clear silently.
          ledger.discard(commandId);
        } else if (recoverableNotFound) {
          ledger.recoverableSessionNotFound(commandId, res);
        } else {
          ledger.settleFromAck(commandId, res);
        }
      }
      if (staleRetry) {
        final serverRevision = (res['revisionAtDecision'] as num).toInt();
        log('[v4] command $type stale, retry at rev $serverRevision');
        if (serverRevision > (_ackedRevisions[sessionId] ?? 0)) {
          _ackedRevisions[sessionId] = serverRevision;
        }
        final retryEnvelope = {
          ...envelope,
          'commandId': generateUuid(),
          'baseRevision': serverRevision,
          'issuedAt': DateTime.now().millisecondsSinceEpoch,
        };
        final retryCommandId = '${retryEnvelope['commandId']}';
        if (reconcile &&
            ledger.record(
              commandId: retryCommandId,
              sessionId: sessionId,
              kind: type,
              semanticPayload: payload,
              channelExtra: channelExtra,
              attempt: attempt,
              rootCommandId: rootCommandId,
              sentAt: ledgerSentAt,
              notFoundRetries: notFoundRetries,
            )) {
          activeCommandId = retryCommandId;
        }
        res = await _sendCommandWithRetry(
          retryEnvelope,
          timeout,
          channelExtra: channelExtra,
          reconcile: reconcile,
        );
        if (reconcile) {
          if (rootCommandId != null &&
              res is Map &&
              res['status'] == 'rejected' &&
              res['reasonCode'] == commandSessionNotFoundReasonCode) {
            ledger.recoverableSessionNotFound(retryCommandId, res);
          } else {
            ledger.settleFromAck(retryCommandId, res);
          }
        }
      }
      if (sessionId != null &&
          res is Map &&
          res['revisionAtDecision'] is num) {
        final rev = (res['revisionAtDecision'] as num).toInt();
        final status = res['status'];
        // revisionAtDecision is the base at decision time; an accepted
        // command bumps the revision by one, so the next CAS base is +1.
      final floor =
          (status == 'accepted' || status == 'noop' || status == 'duplicate')
          ? rev + 1
          : rev;
        if (floor > (_ackedRevisions[sessionId] ?? 0)) {
          _ackedRevisions[sessionId] = floor;
        }
      }
      // The wire answered the command — proof enough of a live channel for
      // the ledger (a rejected ack is still a healthy link).
      onChannelSuccess?.call(channel);
      return res;
    } catch (e) {
      final commandId = activeCommandId;
      if (e is! CommandSuspendedException) {
        if (commandId != null) {
          // Non-suspension failure path: clear the tracked item before the
          // caller sees the error. A resend-chain item emits its terminal
          // `failed` outcome here; a fresh send clears silently.
          ledger.settleFromAck(commandId, const {'status': 'failed'});
        }
        if (e is TimeoutException || isChannelMissingError(e)) {
          onLinkLevelFailure?.call(channel, e);
        }
      }
      rethrow;
    }
  }

  /// Session-creating commands (no sessionId of their own yet): the
  /// desktop dedupes them by commandId (`retryAck` answers `duplicate`
  /// carrying the original result), so a timed-out send can safely replay
  /// with the SAME commandId. Everything else (sendText...) is not
  /// idempotent — those keep the fresh-commandId conservative retry.
  static const _idempotentCommands = {
    'createSession',
    'createSelectionSideSession',
  };

  /// Sends one command envelope; on timeout (likely a relay drop
  /// mid-flight) waits for bridge recovery and retries. Session-creating
  /// commands replay with their original commandId (server-side dedupe),
  /// everything else with a fresh one.
  ///
  /// Task 11-13: when the timeout happened inside a degraded-bridge window
  /// and the ledger gate is open, a tracked (non-idempotent) command is
  /// SUSPENDED instead: [CommandLedger.suspend] throws the sentinel at once
  /// and starts the first query fire-and-forget. `attempt >= 1` items never
  /// suspend again (terminal, no loop); `reconcile:false` and a closed gate
  /// keep the legacy blind-resend implementation.
  Future<dynamic> _sendCommandWithRetry(
    Map<String, dynamic> envelope,
    Duration timeout, {
    Map<String, dynamic>? channelExtra,
    bool reconcile = true,
  }) async {
    final sendStart = DateTime.now();
    try {
      return await channels.call(channel, 'sendConversationCommandV4', [
        {
          ...scope,
          if (channelExtra != null) ...channelExtra,
          'envelope': envelope,
        },
      ], timeout: timeout);
    } on TimeoutException {
      // Retry only when a relay drop plausibly ate the response: the bridge
      // is degraded right now, OR it degraded during this command's flight
      // and already recovered. The second case is the desktop's ~45.3s
      // pendulum: the response dies with the old bridge while the degraded
      // flag clears within 1-2s, so by the time a 90s command times out the
      // flag is always null — the timestamp is what catches it. If the
      // bridge stayed healthy the whole flight, rethrow (a retry would
      // double-deliver, e.g. sendText).
      final degradedAt = session.lastDegradedAt;
      final degradedInFlight = session.degraded.value != null ||
          (degradedAt != null && !degradedAt.isBefore(sendStart));
      if (!degradedInFlight) rethrow;
      final commandId = '${envelope['commandId']}';
      if (reconcile && ledger.canSuspend) {
        final tracked = ledger.entry(commandId);
        if (tracked != null) {
          if (!ledger.shouldSuspend(commandId)) rethrow;
          log(
            '[v4] command timed out during drop, suspending for '
            'reconciliation',
          );
          throw ledger.suspend(commandId);
        }
      } else if (ledger.ledgerDisabled) {
        // Gate closed: existing suspended items fall back to the legacy
        // blind-resend implementation instead of waiting for the TTL.
        unawaited(ledger.handOffSuspended());
      }
      log(
        '[v4] command timed out during drop, waiting for recovery and '
        'retrying',
      );
      await session.waitHealthy(timeout: const Duration(seconds: 45));
      final fresh = _idempotentCommands.contains('${envelope['type']}')
          ? envelope
          : {
              ...envelope,
              'commandId': generateUuid(),
              'issuedAt': DateTime.now().millisecondsSinceEpoch,
            };
      return channels.call(channel, 'sendConversationCommandV4', [
        {
          ...scope,
          if (channelExtra != null) ...channelExtra,
          'envelope': fresh,
        },
      ], timeout: timeout);
    }
  }

  /// Creates a new session (the composer's first-send path):
  /// command `createSession` with `{workspaceId, firstInput:{text}}` and a
  /// null envelope sessionId. Returns the new sessionId on `accepted` —
  /// or on `duplicate`, the retryAck replay of a command that reached the
  /// server but lost its response (same commandId retry), which carries
  /// the original result.
  ///
  /// 3.16.2 project attribution (design 10-21 Part 2): when [projectIdFor]
  /// answers an id, it rides the OUTER channel parameters as `projectId` —
  /// the desktop's own `createTask` v4 shape, a sibling of `workspacePath`
  /// and outside the envelope. The desktop's `reserveCreatedTask` then
  /// inserts the row with that project. If the desktop rejects the mapping
  /// (stale index → `project.cwd-not-in-roots`, or any other `project.*`
  /// reason), the command is resent ONCE without the field so creation can
  /// never fail because of this feature.
  Future<String> createSession(
    String workspaceId, {
    String? firstText,
    List<Map<String, dynamic>>? attachments,
    Map<String, dynamic>? config,
    String? runtimeModel,
    List<String>? mcpServers,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final payload = {
      'workspaceId': workspaceId,
      if (firstText != null)
        'firstInput': {
          'text': firstText,
          if (attachments != null && attachments.isNotEmpty)
            'attachments': attachments,
        },
      if (config != null) 'config': config,
      if (runtimeModel != null) 'runtimeModel': runtimeModel,
      if (mcpServers != null && mcpServers.isNotEmpty) 'mcpServers': mcpServers,
    };
    final projectId = await _resolveProjectId();
    Future<dynamic> send(String? projectId) => sendCommand(
          null,
          'createSession',
          payload,
          timeout: timeout,
          channelExtra: projectId == null ? null : {'projectId': projectId},
        );

    dynamic res;
    var retriedWithoutProject = false;
    try {
      res = await send(projectId);
    } on Object catch (e) {
      // A thrown channel error carrying the desktop's `project.*` reason is
      // the same validation refusal — one retry without the field, then the
      // second answer (or this error) is final.
      if (projectId == null || !_isProjectFailure('$e')) rethrow;
      log('[v4] createSession failed on project attribution ($e), '
          'retrying without projectId');
      res = await send(null);
      retriedWithoutProject = true;
    }
    // The ack-rejection resend runs OUTSIDE the catch's protection: each
    // form (rejected ack, thrown error) fires at most ONE resend, and the
    // resend's own failure is final — repeating a payload that already
    // lacks the field cannot help.
    if (!retriedWithoutProject) {
      final rejection = projectId == null ? null : _projectRejection(res);
      if (rejection != null) {
        log('[v4] createSession rejected by project attribution '
            '($rejection), retrying without projectId');
        res = await send(null);
      }
    }
    final map = res is Map ? res.cast<String, dynamic>() : null;
    final status = map?['status'];
    if (status != 'accepted' && status != 'duplicate') {
      throw StateError(
        'createSession rejected: ${map?['reasonCode'] ?? status} ${map?['message'] ?? ''}',
      );
    }
    final result = map?['result'];
    final sessionId = result is Map ? result['sessionId'] : null;
    if (sessionId is! String || sessionId.isEmpty) {
      throw StateError('createSession: missing sessionId in result');
    }
    return sessionId;
  }

  /// Project id for the transport scope, or null when the feature is
  /// disabled / unavailable. Never throws: attribution must never block a
  /// creation.
  Future<String?> _resolveProjectId() async {
    final resolve = projectIdFor;
    if (resolve == null) return null;
    final workspacePath = scope['workspacePath'];
    if (workspacePath is! String || workspacePath.isEmpty) return null;
    try {
      return await resolve(workspacePath);
    } catch (e) {
      log('[v4] project resolution failed ($e) — creating without projectId');
      return null;
    }
  }

  /// The desktop's `project.*` validation family (reserveCreatedTask).
  static final _projectCode = RegExp(r'^[a-z][a-z-]*');

  static bool _isProjectFailure(String message) {
    final at = message.indexOf('project.');
    if (at < 0) return false;
    // Require an identifier-shaped tail so free text mentioning a dot does
    // not trigger a pointless retry.
    return at + 8 < message.length &&
        _projectCode.hasMatch(message.substring(at + 8));
  }

  /// The rejection reason of a non-accepted ack when it is a project
  /// validation refusal, else null.
  static String? _projectRejection(Object? res) {
    if (res is! Map) return null;
    final status = res['status'];
    if (status == 'accepted' || status == 'duplicate') return null;
    final reason = '${res['reasonCode'] ?? ''} ${res['message'] ?? ''}';
    return _isProjectFailure(reason) ? reason.trim() : null;
  }

  /// Creates a selection-side (auxiliary) chat attached to [parentSessionId]
  /// (command `createSelectionSideSession` — "ask in side chat"). Returns the
  /// new sessionId.
  ///
  /// The payload schema is `{firstInput?: {text, modelSelection?}}` (one
  /// optional direct-ask input — runtime @1440615 neighbouring schema; the
  /// side chat's selection history is derived server-side from the current
  /// turn, never sent). [firstText] null/blank omits `firstInput` entirely
  /// (the official "create empty, wait for the user" shape); a non-blank
  /// [firstText] sends it, optionally with [modelSelection]. The schema's
  /// `text` is `trim().min(1)`, so a blank text is never sent as a payload.
  Future<String> createSelectionSideSession(
    String parentSessionId, {
    String? firstText,
    Map<String, dynamic>? modelSelection,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final text = firstText?.trim();
    final res = await sendCommand(
      parentSessionId,
      'createSelectionSideSession',
      {
        if (text != null && text.isNotEmpty)
          'firstInput': {
            'text': text,
            if (modelSelection != null) 'modelSelection': modelSelection,
          },
      },
      timeout: timeout,
    );
    final map = res is Map ? res.cast<String, dynamic>() : null;
    final status = map?['status'];
    if (status != 'accepted' && status != 'duplicate') {
      throw StateError(
        'createSelectionSideSession rejected: ${map?['reasonCode'] ?? status} ${map?['message'] ?? ''}',
      );
    }
    final result = map?['result'];
    final sessionId = result is Map ? result['sessionId'] : null;
    if (sessionId is! String || sessionId.isEmpty) {
      throw StateError(
        'createSelectionSideSession: missing sessionId in result',
      );
    }
    return sessionId;
  }

  Future<dynamic> sendText(
    String sessionId,
    String text, {
    List<Map<String, dynamic>>? attachments,
    /// Structured selection quotes (`conversationQuotes`, official renderer
    /// @316542246 / runtime @1296577). The desktop assembles the
    /// `# userselect` prompt fence itself; this client only ships the field.
    List<Map<String, dynamic>>? conversationQuotes,
    String? heldQueueDisposition,
    List<String>? expectedHeldQueueItemIds,
    String? automationId,
    String? offPeakTaskId,
    String? offPeakRunType,
    String? botDeliveryTarget,
    List<String>? toolDisallowlist,
  }) => sendCommand(sessionId, 'sendText', {
    'text': text,
    if (attachments != null && attachments.isNotEmpty)
      'attachments': attachments,
    if (conversationQuotes != null && conversationQuotes.isNotEmpty)
      'conversationQuotes': conversationQuotes,
    if (heldQueueDisposition != null)
      'heldQueueDisposition': heldQueueDisposition,
    if (expectedHeldQueueItemIds != null && expectedHeldQueueItemIds.isNotEmpty)
      'expectedHeldQueueItemIds': expectedHeldQueueItemIds,
    if (automationId != null) 'automationId': automationId,
    if (offPeakTaskId != null) 'offPeakTaskId': offPeakTaskId,
    if (offPeakRunType != null) 'offPeakRunType': offPeakRunType,
    if (botDeliveryTarget != null) 'botDeliveryTarget': botDeliveryTarget,
    if (toolDisallowlist != null && toolDisallowlist.isNotEmpty)
      'toolDisallowlist': toolDisallowlist,
  });

  Future<dynamic> sendGoalCommand(
    String sessionId,
    String text, {
    String? displayText,
    String? heldQueueDisposition,
    List<String>? expectedHeldQueueItemIds,
  }) => sendCommand(sessionId, 'sendGoalCommand', {
    'text': text,
    if (displayText != null) 'displayText': displayText,
    if (heldQueueDisposition != null)
      'heldQueueDisposition': heldQueueDisposition,
    if (expectedHeldQueueItemIds != null && expectedHeldQueueItemIds.isNotEmpty)
      'expectedHeldQueueItemIds': expectedHeldQueueItemIds,
  });

  Future<dynamic> pauseGoal(String sessionId) =>
      sendCommand(sessionId, 'pauseGoal', {});

  Future<dynamic> resumeGoal(String sessionId) =>
      sendCommand(sessionId, 'resumeGoal', {});

  /// Official stop payload: `{}` or `{expectedForegroundExecutionId}` only
  /// (desktop schema `string().min(1)`, so an empty string is not sent —
  /// research official-stop-command Q1).
  Future<dynamic> stop(
    String sessionId, {
    String? expectedForegroundExecutionId,
  }) => sendCommand(sessionId, 'stop', {
    if (expectedForegroundExecutionId != null &&
        expectedForegroundExecutionId.isNotEmpty)
      'expectedForegroundExecutionId': expectedForegroundExecutionId,
  });

  Future<dynamic> compact(String sessionId) =>
      sendCommand(sessionId, 'compact', {});

  /// Switch model config. All of provider/model/thought are required by the
  /// protocol schema — pass current values for the ones not changing.
  /// Thought levels differ per model family (GLM-5.2: max/high/nothink;
  /// Turbo: enabled/off), so on `Unsupported reasoning effort` we retry
  /// with the other family's default.
  Future<dynamic> switchModelConfig(
    String sessionId, {
    required String provider,
    required String model,
    required String thought,
  }) async {
    var res = await sendCommand(sessionId, 'switchModelConfig', {
      'provider': provider,
      'model': model,
      'thought': thought,
    });
    final message = res is Map ? '${res['message'] ?? ''}' : '';
    if (message.contains('Unsupported reasoning effort')) {
      final fallback = (thought == 'enabled' || thought == 'off')
          ? 'max'
          : 'enabled';
      log('[v4] switchModelConfig retry with thought=$fallback');
      res = await sendCommand(sessionId, 'switchModelConfig', {
        'provider': provider,
        'model': model,
        'thought': fallback,
      });
    }
    return res;
  }

  /// build / edit / plan / yolo.
  Future<dynamic> switchCollaborationMode(String sessionId, String mode) =>
      sendCommand(sessionId, 'switchCollaborationMode', {'mode': mode});

  /// queue / guide followup.
  Future<dynamic> setFollowupMode(String sessionId, String mode) =>
      sendCommand(sessionId, 'setFollowupMode', {'mode': mode});

  /// like / dislike / null on an assistant row. Target is
  /// `{rowId, entityId}` (entityId optional for some row kinds).
  Future<dynamic> setAssistantFeedback(
    String sessionId,
    Map<String, dynamic> target,
    String? feedback,
  ) => sendCommand(sessionId, 'setAssistantFeedback', {
    'target': target,
    'feedback': feedback,
  });

  Future<dynamic> retryTurn(String sessionId, Map<String, dynamic> target) =>
      sendCommand(sessionId, 'retryTurn', {'target': target});

  Future<dynamic> sendQueuedNow(String sessionId, String queueItemId) =>
      sendCommand(sessionId, 'sendQueuedNow', {'queueItemId': queueItemId});

  Future<dynamic> editQueueItem(
    String sessionId,
    String queueItemId,
    String newText,
  ) => sendCommand(sessionId, 'editQueueItem', {
    'queueItemId': queueItemId,
    'newText': newText,
  });

  Future<dynamic> deleteQueueItem(String sessionId, String queueItemId) =>
      sendCommand(sessionId, 'deleteQueueItem', {'queueItemId': queueItemId});

  Future<dynamic> setAutoDrain(String sessionId, bool autoDrain) =>
      sendCommand(sessionId, 'setAutoDrain', {'autoDrain': autoDrain});

  /// Moves [queueItemId] directly before [beforeQueueItemId] in the held
  /// queue (`null` = move to the end). CAS command per the web schema.
  Future<dynamic> reorderQueueItem(
    String sessionId,
    String queueItemId,
    String? beforeQueueItemId,
  ) => sendCommand(sessionId, 'reorderQueueItem', {
    'queueItemId': queueItemId,
    'beforeQueueItemId': beforeQueueItemId,
  });

  /// Defers the interaction auto-resolution timer (desktop setting
  /// 「提问自动继续」≈ 5 minutes). No CAS fields in the web schema.
  Future<dynamic> snoozeInteractionAutoResolution(
          String sessionId, String interactionId) =>
      sendCommand(sessionId, 'snoozeInteractionAutoResolution', {
        'interactionId': interactionId,
      });

  /// Cancels a background work item (terminal / subagent banner ✕).
  Future<dynamic> cancelBackgroundWork(String sessionId, String workId) =>
      sendCommand(sessionId, 'cancelBackgroundWork', {'workId': workId});

  /// Stops one running subagent (`stopSubagent`, official 4.2.0, research
  /// official-subagent-management §6). The wire schema is strict
  /// `{taskId, executionId}` (both min 1); the answer is the raw command
  /// ack map, classified by the caller.
  Future<Map<String, dynamic>> stopSubagent(
    String sessionId, {
    required String taskId,
    required String executionId,
  }) async {
    final res = await sendCommand(sessionId, 'stopSubagent', {
      'taskId': taskId,
      'executionId': executionId,
    });
    return _commandAck(res);
  }

  /// Resumes a stopped workflow run (`resumeWorkflowRun`, official 4.0.0
  /// command; `workId` is the run's `runId`, research
  /// workflow-controls-evidence §R1). Answers the FULL ack map so callers
  /// classify capability / business refusals by `reasonCode` and read
  /// `result.{runId, toolCallId, supersededRunId?}`. `name` ships only when
  /// non-empty (the wire schema marks it optional).
  Future<Map<String, dynamic>> resumeWorkflowRun(
    String sessionId, {
    required String workId,
    String? name,
  }) async {
    final res = await sendCommand(sessionId, 'resumeWorkflowRun', {
      'workId': workId,
      if (name != null && name.isNotEmpty) 'name': name,
    });
    return _commandAck(res);
  }

  /// Re-tunes a live workflow run (`amendWorkflowRunSettings`, official
  /// 4.0.0; `workId` is the run's `runId`). Only supplied fields go on the
  /// wire — the schema's `maxConcurrency` is an int >= 1, enforced by the
  /// caller. An omitted model keeps the run's current model; the explicit
  /// session-model choice rides as `'subagentModel': null`
  /// (`useSessionModel`, mutually exclusive with `subagentModel`).
  /// Answers the FULL ack map like [resumeWorkflowRun].
  Future<Map<String, dynamic>> amendWorkflowRunSettings(
    String sessionId, {
    required String workId,
    String? subagentModel,
    int? maxConcurrency,
    bool useSessionModel = false,
  }) async {
    assert(
      !useSessionModel || subagentModel == null,
      'useSessionModel and subagentModel are mutually exclusive',
    );
    final res = await sendCommand(sessionId, 'amendWorkflowRunSettings', {
      'workId': workId,
      if (useSessionModel)
        'subagentModel': null
      else if (subagentModel != null)
        'subagentModel': subagentModel,
      if (maxConcurrency != null) 'maxConcurrency': maxConcurrency,
    });
    return _commandAck(res);
  }

  /// Typed ack view of a V4 command: a non-Map answer (never expected from
  /// the envelope, possible from an older bridge) normalizes to an empty
  /// map instead of leaking `dynamic`.
  static Map<String, dynamic> _commandAck(Object? res) =>
      res is Map ? res.cast<String, dynamic>() : const <String, dynamic>{};

  /// Runtime probe for [backgroundBashOutput]. Probing this V4 method is an
  /// explicit PRD R3 requirement — a deliberate exception to the `*V4`
  /// hardcode exemption in `.trellis/spec/protocol/method-probing.md` §4.
  late final MethodProbe _backgroundBashOutputProbe = MethodProbe(
    (method, args) => channels.call(channel, method, args),
  );

  /// `backgroundBashOutputV4` (desktop 4.0.0): one poll of a background
  /// bash work item's live output. Payload is `{...scope, sessionId,
  /// workId}`; the answer is `{kind:'output', status, output}` or
  /// `{kind:'unsupported', workId}`.
  ///
  /// Only the desktop's exact `Method not found:` wording naming THIS
  /// method (or an explicit `kind:'unsupported'` body) downgrades to the
  /// unsupported verdict — `MethodProbe.missingMethod` is deliberately not
  /// consulted here because a bare `not found` must not disable the
  /// feature for the session. Every other error (network / timeout /
  /// permission) propagates unchanged.
  @override
  Future<BackgroundBashOutput> backgroundBashOutput(
    String sessionId, {
    required String workId,
  }) async {
    await handshake();
    try {
      final res = await _backgroundBashOutputProbe.run(
        'backgroundBashOutput',
        const ['backgroundBashOutputV4'],
        argsOf: (method) => <Object?>[
          {...scope, 'sessionId': sessionId, 'workId': workId},
        ],
      );
      if (res is! Map) return const BackgroundBashOutput(kind: '');
      if (res['kind'] == 'unsupported') {
        return const BackgroundBashOutput(kind: 'unsupported');
      }
      return BackgroundBashOutput(
        kind: '${res['kind'] ?? ''}',
        status: '${res['status'] ?? ''}',
        output: '${res['output'] ?? ''}',
      );
    } on ChannelRpcError catch (e) {
      // Tightened unknown-method verdict (method-probing.md §3a): the
      // consequence is a session-lifetime disable, so only the exact
      // wording prefix AND this method name may match.
      if (e.message.contains('Method not found:') &&
          e.message.contains('backgroundBashOutputV4')) {
        return const BackgroundBashOutput(kind: 'unsupported');
      }
      rethrow;
    }
  }

  /// Deletes the whole session (chat「更多」menu, confirm first).
  Future<dynamic> deleteSession(String sessionId) =>
      sendCommand(sessionId, 'deleteSession', {});

  /// Renames the session via the envelope (zcode-task.renameTask is the
  /// task-list twin of the same operation).
  Future<dynamic> renameSession(String sessionId, String title) =>
      sendCommand(sessionId, 'renameSession', {'title': title});

  /// sendText delivery semantics: 'startNow' | 'queue' | 'guide' (web
  /// composer ⌘+Enter behavior, driven by zcodeInteractionBehavior).
  Future<dynamic> sendTextWithDelivery(
    String sessionId,
    String text, {
    required String requestedDelivery,
    String? heldQueueDisposition,
    List<String>? expectedHeldQueueItemIds,
  }) => sendCommand(sessionId, 'sendText', {
    'text': text,
    'requestedDelivery': requestedDelivery,
    if (heldQueueDisposition != null)
      'heldQueueDisposition': heldQueueDisposition,
    if (expectedHeldQueueItemIds != null &&
        expectedHeldQueueItemIds.isNotEmpty)
      'expectedHeldQueueItemIds': expectedHeldQueueItemIds,
  });

  Future<dynamic> forkAssistant(
    String sessionId,
    Map<String, dynamic> target,
  ) => sendCommand(sessionId, 'forkAssistant', {'target': target});

  /// `workspaceMode` is the 3.14+ edit-rewind switch (F1: wire enum
  /// `["preserve","rewind"]`, desktop执行侧 `workspaceMode ?? "preserve"`):
  /// **preserve is the wire default — omit the field** so old desktops see
  /// the exact legacy payload; only 'rewind' goes on the wire.
  Future<dynamic> editUserQuery(
    String sessionId,
    Map<String, dynamic> target,
    String newText, {
    String? workspaceMode,
  }) => sendCommand(sessionId, 'editUserQuery', {
    'target': target,
    'newText': newText,
    if (workspaceMode != null && workspaceMode != 'preserve')
      'workspaceMode': workspaceMode,
  });

  Future<dynamic> applyFileRewind(
    String sessionId,
    Map<String, dynamic> target,
  ) => sendCommand(sessionId, 'applyFileRewind', {'target': target});

  Future<dynamic> plans(String sessionId) async {
    await handshake();
    return channels.call(channel, 'conversationPlansV4', [
      {...scope, 'sessionId': sessionId},
    ]);
  }

  /// `conversationWorkflowRunsV4` (desktop 4.0.0): workflow run summaries
  /// the conversation mirror may not cover (research
  /// workflow-controls-evidence §R2). One argument object, `limit` clamped
  /// to 1..64 per the wire schema; the answer carries `{runs: [header]}`.
  /// Reads degrade to an empty list — a desktop without the method (or one
  /// refusing it) must not crash the list surface, the mirror stays shown.
  Future<List<Map<String, dynamic>>> conversationWorkflowRunsV4(
    String sessionId, {
    int? limit,
  }) async {
    try {
      await handshake();
      final res = await channels.call(channel, 'conversationWorkflowRunsV4', [
        {
          ...scope,
          'sessionId': sessionId,
          if (limit != null) 'limit': limit.clamp(1, 64).toInt(),
        },
      ]);
      return _entriesOf(res, 'runs');
    } catch (e) {
      log('[v4] conversationWorkflowRunsV4 unavailable: $e');
      return const [];
    }
  }

  /// `conversationWorkflowRunArtifactsV4` (desktop 4.0.0): one run's
  /// artifact list. Same payload family (`{...scope, sessionId, runId}`),
  /// same empty degrade on an unsupported / missing method.
  Future<List<Map<String, dynamic>>> conversationWorkflowRunArtifactsV4(
    String sessionId, {
    required String runId,
  }) async {
    try {
      await handshake();
      final res = await channels.call(
        channel,
        'conversationWorkflowRunArtifactsV4',
        [
          {...scope, 'sessionId': sessionId, 'runId': runId},
        ],
      );
      return _entriesOf(res, 'artifacts');
    } catch (e) {
      log('[v4] conversationWorkflowRunArtifactsV4 unavailable: $e');
      return const [];
    }
  }

  /// Entries of a read answer: the named member when the answer wraps them
  /// (`{runs: [...]}` / `{artifacts: [...]}`), or a bare list.
  static List<Map<String, dynamic>> _entriesOf(Object? res, String key) {
    final raw = res is Map ? res[key] : res;
    if (raw is! List) return const [];
    return [
      for (final e in raw)
        if (e is Map) e.cast<String, dynamic>(),
    ];
  }

  Future<dynamic> fileChanges(
    String sessionId, {
    required Map<String, dynamic> target,
    int? baseRevision,
    String? baseLogEpoch,
  }) async {
    await handshake();
    return channels.call(channel, 'conversationFileChangesV4', [
      {
        ...scope,
        'sessionId': sessionId,
        'target': target,
        if (baseRevision != null) 'baseRevision': baseRevision,
        if (baseLogEpoch != null) 'baseLogEpoch': baseLogEpoch,
      },
    ]);
  }

  Future<dynamic> fileRewindPreview(
    String sessionId, {
    required Map<String, dynamic> target,
    int? baseRevision,
    String? baseLogEpoch,
  }) async {
    await handshake();
    return channels.call(channel, 'conversationFileRewindPreviewV4', [
      {
        ...scope,
        'sessionId': sessionId,
        'target': target,
        if (baseRevision != null) 'baseRevision': baseRevision,
        if (baseLogEpoch != null) 'baseLogEpoch': baseLogEpoch,
      },
    ]);
  }

  // ------------------------------------------------------------ attachments

  /// Chunk size of the attachment upload (the official web client's
  /// 384 KiB; the protocol cap is 512 KiB). Public so the frame-size
  /// invariant test pins it (design 3.3): a max chunk base64-encodes to
  /// 512 KiB, which plus the envelope stays far below the desktop's 1 MiB
  /// frame cap.
  static const attachmentChunkBytes = 384 * 1024;

  /// In-flight attachment uploads (design 3.2), grouped by session: begun,
  /// not yet committed or aborted. The connection id is kept per entry —
  /// abort must use the id the upload began with.
  final Map<String, Map<String, String>> _inFlightUploads = {};

  void _trackUpload(String sessionId, String uploadId, String connectionId) {
    (_inFlightUploads[sessionId] ??= {})[uploadId] = connectionId;
  }

  void _untrackUpload(String sessionId, String uploadId) {
    final bySession = _inFlightUploads[sessionId];
    if (bySession == null) return;
    bySession.remove(uploadId);
    if (bySession.isEmpty) _inFlightUploads.remove(sessionId);
  }

  /// Uploads an attachment (begin/chunk/commit).
  /// Returns the attachment descriptor `{ref, fileName, mime, bytes}` to be
  /// passed to sendText/createSession.
  Future<Map<String, dynamic>> attachmentPut(
    String sessionId, {
    required String fileName,
    required String mime,
    required Uint8List bytes,
    void Function(double progress)? onProgress,
    void Function(String uploadId)? onBegin,
  }) async {
    await handshake();
    final connId = connectionId;
    if (connId == null) {
      throw StateError('attachmentPut: missing connectionId');
    }
    final uploadId = 'upload-${generateUuid()}';
    final base = {
      'connectionId': connId,
      'uploadId': uploadId,
      'sessionId': sessionId,
    };
    final totalChunks =
        (bytes.length + attachmentChunkBytes - 1) ~/ attachmentChunkBytes;
    final checksum = 'sha256:${sha256.convert(bytes).toString()}';

    final beginRes = await channels.call(channel, 'attachmentBeginV4', [
      {
        ...scope,
        ...base,
        'fileName': fileName,
        'mime': mime,
        'totalBytes': bytes.length,
        'totalChunks': totalChunks,
        'checksum': checksum,
      },
    ]);
    // Registration only after begin succeeded: a begun upload is server-side
    // state that must be aborted, a failed begin leaves none behind.
    _trackUpload(sessionId, uploadId, connId);
    try {
      onBegin?.call(uploadId);
      if (beginRes is Map && beginRes['state'] == 'committed') {
        // Dedupe hit (content already staged): nothing left to commit or
        // abort.
        _untrackUpload(sessionId, uploadId);
        onProgress?.call(1);
        return {
          'ref': beginRes['ref'],
          'fileName': fileName,
          'mime': mime,
          'bytes': bytes.length,
        };
      }
      var nextChunk = beginRes is Map
          ? (beginRes['nextChunkIndex'] as num?)?.toInt() ?? 0
          : 0;
      for (var n = nextChunk; n < totalChunks; n++) {
        final start = n * attachmentChunkBytes;
        final end = start + attachmentChunkBytes > bytes.length
            ? bytes.length
            : start + attachmentChunkBytes;
        final chunkRes = await channels.call(channel, 'attachmentChunkV4', [
          {
            ...scope,
            ...base,
            'chunkIndex': n,
            'dataBase64': base64.encode(Uint8List.sublistView(bytes, start, end)),
          },
        ]);
        nextChunk = chunkRes is Map
            ? (chunkRes['nextChunkIndex'] as num?)?.toInt() ?? n + 1
            : n + 1;
        if (nextChunk != n + 1) {
          throw StateError('fault.attachment.invalidServerProgress');
        }
        onProgress?.call(nextChunk / totalChunks);
      }
      onProgress?.call(1);
      final commitRes = await channels.call(channel, 'attachmentCommitV4', [
        {...scope, ...base},
      ]);
      _untrackUpload(sessionId, uploadId);
      final ref = commitRes is Map ? commitRes['ref'] : null;
      return {
        'ref': ref,
        'fileName': fileName,
        'mime': mime,
        'bytes': bytes.length,
      };
    } catch (e) {
      // Design 3.2 trigger 1: anything thrown after begin leaves a staged
      // upload behind — abort it (logged, never thrown), rethrow the rest.
      await attachmentAbort(sessionId, uploadId);
      rethrow;
    }
  }

  /// Aborts one staged upload (`v4/attachment/abort`, design 3.2). The
  /// payload is the transport scope's workspace fields plus
  /// `{connectionId, uploadId, sessionId}`, like begin/chunk/commit: the
  /// desktop handler chain resolves the workspace from those fields when it
  /// opens the read-only client. The connection id is the one the upload
  /// began with. Failures (including the method missing on old desktops) are
  /// logged only.
  Future<void> attachmentAbort(String sessionId, String uploadId) async {
    final connId = _inFlightUploads[sessionId]?[uploadId];
    _untrackUpload(sessionId, uploadId);
    if (connId == null) {
      // Nothing in flight (already committed or aborted): no RPC.
      return;
    }
    try {
      await channels.call(channel, 'attachmentAbortV4', [
        {
          ...scope,
          'connectionId': connId,
          'uploadId': uploadId,
          'sessionId': sessionId,
        },
      ]);
    } catch (e) {
      log('[attach] abort $uploadId failed: $e');
    }
  }

  /// Aborts every begun, not yet committed upload of [sessionId].
  Future<void> attachmentAbortInFlight(String sessionId) async {
    final ids = _inFlightUploads[sessionId]?.keys.toList() ?? const <String>[];
    for (final uploadId in ids) {
      await attachmentAbort(sessionId, uploadId);
    }
  }

  /// Reads an attachment (for previews). Returns `{bytes, mediaType}`.
  Future<({Uint8List bytes, String? mediaType})> attachmentRead(
    String sessionId, {
    required String ref,
  }) async {
    await handshake();
    final chunks = <int>[];
    var offset = 0;
    String? mediaType;
    for (var round = 0; round < 1024; round++) {
      final res = await channels.call(channel, 'attachmentReadV4', [
        {
          ...scope,
          'sessionId': sessionId,
          'ref': ref,
          'offset': offset,
          'limit': attachmentChunkBytes,
        },
      ]);
      if (res is! Map) break;
      mediaType ??= res['mediaType'] as String?;
      final data = res['dataBase64'] as String?;
      if (data != null && data.isNotEmpty) {
        chunks.addAll(base64.decode(data));
      }
      final next = (res['nextOffset'] as num?)?.toInt();
      final total = (res['totalBytes'] as num?)?.toInt();
      if (next == null || next <= offset) break;
      offset = next;
      if (total != null && offset >= total) break;
    }
    return (bytes: Uint8List.fromList(chunks), mediaType: mediaType);
  }

  Future<dynamic> resolveInteraction(
    String sessionId,
    String interactionId, {
    String? optionId,
    String? freeText,
    String? action,
    Map<String, dynamic>? content,
  }) => sendCommand(sessionId, 'resolveInteraction', {
    'interactionId': interactionId,
    'answer': {
      if (optionId != null) 'optionId': optionId,
      if (freeText != null) 'freeText': freeText,
      if (action != null) 'action': action,
      if (content != null) 'content': content,
    },
  });

  /// Answers the `workspaceHookReview` interaction (3.12.3 workspace
  /// hooks). [frame] is the interaction payload — identity fields are
  /// passed back verbatim into the strict payload; [reviewItemIds] carries
  /// the checked hooks. The decision schema has exactly one action
  /// (`trust_selected`, >=1 deduped ids); declining means not answering
  /// and letting the interaction time out server-side.
  Future<dynamic> respondWorkspaceHookReview(
    String sessionId,
    Map<String, dynamic> frame,
    List<String> reviewItemIds,
  ) => sendCommand(sessionId, 'respondWorkspaceHookReview', {
    'sessionId': '${frame['sessionId'] ?? sessionId}',
    'taskId': '${frame['taskId'] ?? ''}',
    'runId': '${frame['runId'] ?? ''}',
    if (frame['remoteSessionId'] is String &&
        (frame['remoteSessionId'] as String).isNotEmpty)
      'remoteSessionId': frame['remoteSessionId'],
    'workspaceIdentity': '${frame['workspaceIdentity'] ?? ''}',
    'bundleDigest': '${frame['bundleDigest'] ?? ''}',
    'reviewFlowId': '${frame['reviewFlowId'] ?? ''}',
    'generation': (frame['generation'] as num?)?.toInt() ?? 0,
    'interactionId': '${frame['interactionId'] ?? ''}',
    'decision': {
      'action': 'trust_selected',
      'reviewItemIds': reviewItemIds.toSet().toList(),
    },
  });

  /// Asks the desktop to open the pending workspace-hook review (R4,
  /// design 11-24 §4). Strict payload: exactly the three fields the desktop
  /// schema declares — an extra key rejects the command. Not in any
  /// command group (no CAS, no row target, not replayable).
  Future<dynamic> requestWorkspaceHookReview(
    String sessionId, {
    required String workspaceIdentity,
    required String bundleDigest,
  }) => sendCommand(sessionId, 'requestWorkspaceHookReview', {
    'sessionId': sessionId,
    'workspaceIdentity': workspaceIdentity,
    'bundleDigest': bundleDigest,
  });

  Future<dynamic> rowsRange(
    String sessionId, {
    int? beforeRowId,
    int limit = 60,
  }) async {
    await handshake();
    return channels.call(channel, 'conversationRowsRangeV4', [
      {
        ...scope,
        'sessionId': sessionId,
        if (beforeRowId != null) 'beforeRowId': beforeRowId,
        'limit': limit,
      },
    ]);
  }

  /// Per-query wire timeout (task 11-13): the reconciliation budget assumes
  /// at most 10s per attempt (three attempts + backoff still fit the 2min
  /// TTL). The channel default (30s) would blow that budget.
  static const Duration commandQueryTimeout = Duration(seconds: 10);

  /// `zcode-agent.queryConversationCommandsV4` — inbox outcome lookup for
  /// commands this client already delivered (reconciliation entry point).
  ///
  /// Single-leg addressing `{sessionId, commandId}`: live 3.18.2 proved the
  /// `sessionId:null` leg only ever addresses global/clock commands and
  /// answers `"unknown"` for every session command (research/query-shape.md
  /// §4). Arrays over [commandQueryBatchSize] are split into schema-legal
  /// batches (`commands` accepts 1-64) and merged back by address.
  ///
  /// Batch failures propagate: the ledger treats a failed round as a
  /// QUERY-side failure and retries with backoff — never as a command
  /// verdict. [handshake] runs first, matching every other V4 RPC wrapper
  /// (the bridge recovery wave clears the handshake state).
  Future<CommandQueryOutcome> queryCommands(
    List<CommandAddress> commands, {
    Duration timeout = commandQueryTimeout,
  }) async {
    if (commands.isEmpty) return CommandQueryOutcome.empty();
    await handshake();
    final outcomes = <CommandQueryOutcome>[];
    for (final batch in commandQueryBatches(commands)) {
      final result = await channels.call(
        channel,
        'queryConversationCommandsV4',
        [commandQueryPayload(scope, batch)],
        timeout: timeout,
      );
      outcomes.add(CommandQueryOutcome.parse(result, batch));
    }
    return CommandQueryOutcome.merge(outcomes);
  }

  // ------------------------------------------------------ sessions-index

  /// Subscribes the sessions-index of this workspace
  /// (`subscribeSessionsIndexV4` + `onDynamicSessionsIndexFrame`).
  /// Provides the live session list with title/phase/lastAssistantPreview.
  ///
  /// [scope] addresses a DIFFERENT workspace over the same bridge (design
  /// 10-28 sidecar subscriptions; live-probed: the subscribe self-addresses
  /// by scope, ack + snapshot + topic carry that workspace). Omitted = the
  /// transport's own scope, byte-identical to the pre-10-28 shape.
  /// [onSubscribeFailure] forwards automatic-resubscribe failures to the
  /// caller's classifier (cold-runtime cooldown); initial failures rethrow.
  /// [omitRuntimePolicy] drops `runtimePolicy` from this subscription's
  /// subscribe frame only, which the desktop treats as the default
  /// `start-if-needed` policy (wire-3-18-2.md §1) — the wake fallback for
  /// desktops without `initializeWorkspace`. Default keeps `existing-only`.
  Future<SessionsIndexSubscription> subscribeSessionsIndex({
    Map<String, dynamic>? scope,
    void Function(Object error)? onSubscribeFailure,
    bool omitRuntimePolicy = false,
  }) async {
    await handshake();
    final subscription = SessionsIndexSubscription(
      this,
      scope: scope,
      onSubscribeFailure: onSubscribeFailure,
      omitRuntimePolicy: omitRuntimePolicy,
    );
    try {
      await subscription.start();
    } catch (e) {
      // Same leak guard as [subscribe]: the constructor already armed the
      // fragment-cleanup timer and the bridge-recovery hook, and the
      // cold-runtime sidecar path now hits this failure repeatedly.
      await subscription.dispose();
      rethrow;
    }
    return subscription;
  }

  // ----------------------------------------------- workspace presentation

  WorkspacePrep? _prep;

  /// `zcode-task.prepareWorkspace` — returns configOptions (model/mode/
  /// thought selects) and slashCommands (builtin + custom skills/MCP).
  Future<WorkspacePrep> prepareWorkspace({bool refresh = false}) async {
    final cached = _prep;
    if (cached != null && !refresh) return cached;
    final res = await channels.call(Channels.zcodeTask, 'prepareWorkspace', [
      scope,
    ]);
    final prep = WorkspacePrep(res is Map ? res : const {});
    _prep = prep;
    return prep;
  }

  /// `zcode-agent.readWorkspacePresentation` — the 3.12.3+ slash-command
  /// source (builtin + custom).
  /// One-shot RPC, no subscription lifecycle. Null on non-Map answer or
  /// channel rejection — a presentation miss must not fail the caller
  /// (slashCommands stay empty instead).
  Future<Map<String, dynamic>?> readWorkspacePresentation() async {
    try {
      final res = await channels.call(
        channel,
        'readWorkspacePresentation',
        [scope],
      );
      return res is Map ? Map<String, dynamic>.from(res) : null;
    } catch (_) {
      return null;
    }
  }

  /// `skills.list` — enabled skills of this workspace.
  /// Skills are invoked in the composer as
  /// `$name`. Returns an empty list when the channel rejects or returns no
  /// skill data.
  /// Last successful skills.list result (mention picker reads this
  /// synchronously without a fresh RPC).
  List<SkillEntry> lastSkills = const [];

  Future<List<SkillEntry>> skills() async {
    final res = await channels.call(Channels.skills, 'list', [
      {
        'workspacePath': scope['workspacePath'],
        if (scope['workspaceIdentity'] != null)
          'workspaceIdentity': scope['workspaceIdentity'],
        'provider': 'glm',
      },
    ], timeout: const Duration(seconds: 20));
    final raw = res is List ? res : (res is Map ? res['skills'] : null);
    if (raw is! List) return const [];
    return lastSkills = [
      for (final item in raw.whereType<Map>())
        SkillEntry(item.cast<String, dynamic>()),
    ].where((s) => s.name.isNotEmpty).toList();
  }

  ReplayableCommandQueue? _replayableQueue;

  /// Offline replayable-command queue (`zcode-task.enqueueTaskCommand`
  /// family, desktop 3.12.3). Lazily created on first access — the send
  /// path ([sendTextOrQueue]) and the chat queue bar touch it only on the
  /// send-failure path. Null on pre-3.12.3 desktops: the gate rides
  /// [workspaceHookReviewUi], the same `params.atLeast(3, 12, 3)` version
  /// flag the RemoteClient stamps on the bridge (DeviceSession re-checks
  /// it live for its ConversationPort getter) — older desktops never queue,
  /// zero behavior change (ADR-0010).
  ReplayableCommandQueue? get replayableQueue => workspaceHookReviewUi
      ? (_replayableQueue ??= ReplayableCommandQueue(
          call: _replayableWireCall,
          scope: scope,
          clientId: clientId,
          recovered: session.recovered,
          onLog: log,
        ))
      : null;

  /// Wire binding for [replayableQueue]: the zcode-task channel, gated on
  /// the same handshake + bridge-health as [sendCommand] so a drain during
  /// a reconnect window waits for recovery instead of hanging on a dead
  /// bridge. Reports the same link facts to the host's ledger hooks as
  /// [sendCommand] does for the zcode-agent channel.
  Future<dynamic> _replayableWireCall(
    String method,
    List<Object?> args,
  ) async {
    try {
      await handshake();
      await session.waitHealthy(timeout: const Duration(seconds: 45));
      final res = await channels.call(Channels.zcodeTask, method, args);
      onChannelSuccess?.call(Channels.zcodeTask);
      return res;
    } catch (e) {
      if (e is TimeoutException || isChannelMissingError(e)) {
        onLinkLevelFailure?.call(Channels.zcodeTask, e);
      }
      rethrow;
    }
  }

  // ---------------------------------------- send + replayable queue (native)
  //
  // Native addition, NOT line-by-line ported code — keep this block
  // distinguishable from the ported body above (ADR-0013). ADR-0010: the
  // queueable-failure decision lives in [sendTextOrQueue] and only there;
  // UI layers must not inline channel-error enqueue judgments.

  /// Sends one `sendText` and classifies the outcome as a sealed
  /// [SendTextResult] — the chat composer's plain-send path.
  ///
  /// Design B boundary (ADR-0010): only THIS call is queueable.
  /// createSession / slash / goal / attachment-upload paths surface their
  /// errors themselves and never queue.
  ///
  /// A thrown error parks the message in [replayableQueue] (returns
  /// [SendTextQueued] after [ReplayableCommandQueue.queueLocal]) exactly
  /// when ALL of these hold:
  /// - the error came from the [sendText] call itself — this method's body
  ///   is that call's scope, replacing the former UI `sendTextInFlight`
  ///   flag;
  /// - the error is NOT a [CommandSuspendedException] (task 11-13: a
  ///   suspended command belongs to the reconciliation ledger, never to the
  ///   offline queue);
  /// - [replayableQueue] != null (the 3.12.3 version gate — null on older
  ///   desktops, which then never queue);
  /// - [text] is non-empty;
  /// - [attachments] is null/empty (the enqueue schema is text-only);
  /// - `isChannelLevelError(e)` holds.
  /// A suspension answers [SendTextSuspended]; any other thrown error
  /// surfaces as [SendTextFailed] carrying the original error; a wire-shaped
  /// ack rejection becomes [SendTextRejected] via [ackRejected] /
  /// [ackReason].
  Future<SendTextResult> sendTextOrQueue(
    String sessionId,
    String text, {
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? conversationQuotes,
    String? heldQueueDisposition,
  }) async {
    dynamic res;
    try {
      res = await sendText(
        sessionId,
        text,
        attachments: attachments,
        conversationQuotes: conversationQuotes,
        heldQueueDisposition: heldQueueDisposition,
      );
    } catch (e) {
      // Task 11-13: a degraded-window timeout was handed to the
      // reconciliation ledger. It is NOT a queueable channel failure — the
      // ledger owns the retry, so enqueueing would double-track the message.
      // This check must precede isChannelLevelError (the sentinel IS a
      // TimeoutException).
      if (e is CommandSuspendedException) {
        return SendTextResult.suspended(e.commandId);
      }
      final queue = replayableQueue;
      if (queue != null &&
          text.isNotEmpty &&
          (attachments == null || attachments.isEmpty) &&
          isChannelLevelError(e)) {
        return SendTextResult.queued(
          queue.queueLocal(
            taskId: sessionId,
            content: text,
            conversationQuotes: conversationQuotes,
          ),
        );
      }
      return SendTextResult.failed(e);
    }
    if (ackRejected(res)) return SendTextResult.rejected(ackReason(res));
    return SendTextResult.sent(res);
  }
}


/// Outcome of [ConversationTransport.sendTextOrQueue], switched over by the
/// chat composer — one variant per former `_send` handling branch, so the
/// UI maps them 1:1. Native addition, distinct from the line-by-line ported
/// body of this file (ADR-0013); the queueable-failure decision behind
/// [SendTextQueued] is single-sourced in sendTextOrQueue (ADR-0010).
sealed class SendTextResult {
  const SendTextResult._();

  /// ack passed (`accepted` / `noop` / `duplicate`); [res] is the raw
  /// command ack.
  const factory SendTextResult.sent(dynamic res) = SendTextSent;

  /// Wire-shaped ack rejection ([ackRejected]); [reason] is the [ackReason]
  /// extraction for the toast.
  const factory SendTextResult.rejected(String reason) = SendTextRejected;

  /// Channel-level sendText failure parked in the replayable queue;
  /// [item] is already enqueued ([ReplayableCommandQueue.queueLocal]).
  const factory SendTextResult.queued(ReplayableQueueItem item) =
      SendTextQueued;

  /// Degraded-window timeout handed to the reconciliation ledger (task
  /// 11-13). [commandId] identifies the suspended command (the UI chip binds
  /// this as its root); this result is NEVER enqueued.
  const factory SendTextResult.suspended(String commandId) =
      SendTextSuspended;

  /// Not queueable — non-channel error, attachments present, empty text,
  /// or null queue on pre-3.12.3 desktops. [error] is the original failure
  /// for the toast.
  const factory SendTextResult.failed(Object error) = SendTextFailed;
}

class SendTextSent extends SendTextResult {
  final dynamic res;
  const SendTextSent(this.res) : super._();
}

class SendTextRejected extends SendTextResult {
  final String reason;
  const SendTextRejected(this.reason) : super._();
}

class SendTextQueued extends SendTextResult {
  final ReplayableQueueItem item;
  const SendTextQueued(this.item) : super._();
}

class SendTextSuspended extends SendTextResult {
  final String commandId;
  const SendTextSuspended(this.commandId) : super._();
}

class SendTextFailed extends SendTextResult {
  final Object error;
  const SendTextFailed(this.error) : super._();
}

/// Wire-shaped command-ack rejection: a `status` that is present and none
/// of the pass values. Moved verbatim from the former chat-page
/// `_ackRejected` (behavior frozen; the /goal path shares it).
bool ackRejected(dynamic res) =>
    res is Map &&
    res['status'] != null &&
    res['status'] != 'accepted' &&
    res['status'] != 'noop' &&
    res['status'] != 'duplicate';

/// Human-readable reason of a command ack: `reasonCode` → `message` →
/// `status`; non-Map answers stringify verbatim. Former chat-page
/// `_ackReason`, moved with [ackRejected].
String ackReason(dynamic res) {
  if (res is! Map) return '$res';
  return '${res['reasonCode'] ?? res['message'] ?? res['status']}';
}

/// New-session id carried by a `forkAssistant` command ack — null on any
/// other shape. Native helper (ADR-0013): the desktop's command ack union
/// is `{status, result:{type, sessionId}}` and both `accepted` and
/// `duplicate` carry the result (`duplicate` = the commandId dedupe
/// replaying the original result, same as createSession) — evidence: asar
/// command ack union + fork bundle ack part, task research.md R1.
/// Defensive by design: the ack is dynamic wire data, nothing is cast.
String? forkSessionIdOf(dynamic ack) {
  if (ack is! Map) return null;
  final status = ack['status'];
  if (status != 'accepted' && status != 'duplicate') return null;
  final result = ack['result'];
  if (result is! Map || result['type'] != 'forkAssistant') return null;
  final sessionId = result['sessionId'];
  if (sessionId is! String || sessionId.isEmpty) return null;
  return sessionId;
}

// ---------------------------------------- rowsRange paging (native)
//
// Native addition, NOT line-by-line ported code — keep this block
// distinguishable from the ported body below (ADR-0013). Single home for
// the conversationRowsRangeV4 response fallback chain that used to live
// as three private copies (chat `_loadOlderSettled` / subagent-sheet
// `_loadEarlier` / subagent-detail `_loadOlder`). Pure parsing only:
// each caller runs its own identity guard (state replaced by a
// resubscribe → drop the page silently) and applies epoch-drifted pages
// anyway behind a `chat.loadOlder.stale` toast (round 23 generalized
// 2026-10-07), plus its own cursor decisions.

/// Parsed [parseRowsRangeResponse] outcome. `rows` is already cast to
/// `Map<String, dynamic>` (non-Map elements dropped); null means the
/// response carried no recognizable row list. `epochMatches` folds the
/// envelope-missing case (`atLogEpoch == null`) into a match — the web
/// store's lenient [ConversationState.rangeEnvelopeMatches] semantics.
typedef RowsRangePage = ({
  List<Map<String, dynamic>>? rows,
  bool? hasMore,
  dynamic atLogEpoch,
  bool epochMatches,
});

/// Parses one conversationRowsRangeV4 response: the frozen fallback chain
/// `rows.window ?? rows.rows` → bare `rows` List → top-level
/// `items ?? window` → `res is List` → unrecognizable (null), plus cast
/// and an optional rowId-ascending sort ([sortOldestFirst]; the subagent
/// sheet pages in response order and passes false). The epoch verdict is
/// computed against the [state] the fetch was made on; reporting drift is
/// this function's job — acting on it stays with the caller.
RowsRangePage parseRowsRangeResponse(
  dynamic res, {
  required ConversationState state,
  bool sortOldestFirst = true,
}) {
  List? rows;
  bool? hasMore;
  dynamic atLogEpoch;
  if (res is Map) {
    hasMore = res['hasMore'] as bool?;
    atLogEpoch = res['atLogEpoch'];
    final rowsObj = res['rows'];
    if (rowsObj is Map) {
      rows = rowsObj['window'] as List? ?? rowsObj['rows'] as List?;
    } else if (rowsObj is List) {
      rows = rowsObj;
    }
    rows ??= res['items'] as List? ?? res['window'] as List?;
  } else if (res is List) {
    rows = res;
  }
  List<Map<String, dynamic>>? cast;
  if (rows != null) {
    cast = rows.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList();
    if (sortOldestFirst) {
      cast.sort(
        (a, b) => ((a['rowId'] as num?) ?? 0).compareTo(
          (b['rowId'] as num?) ?? 0,
        ),
      );
    }
  }
  return (
    rows: cast,
    hasMore: hasMore,
    atLogEpoch: atLogEpoch,
    epochMatches: atLogEpoch == null || atLogEpoch == state.logEpoch,
  );
}
